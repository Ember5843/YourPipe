import { AppLog } from '../../common/AppLog';
/*
 * Copyright (c) 2024 Huawei Device Co., Ltd.
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

import { uiObserver, window, curves, LengthMetrics } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { deviceInfo } from '@kit.BasicServicesKit';
import { harmonyShare, systemShare } from '@kit.ShareKit';
import { uniformTypeDescriptor as utd } from '@kit.ArkData';
import { fileUri, fileIo as fs } from '@kit.CoreFileKit';
import { http } from '@kit.NetworkKit';
import { CommonConstants as Const, ChapterInfo, PlaybackState, PlayerState, VideoData } from 'mediaservice';
import { WindowUtil } from '../../common/utils/WindowUtil';
import { VideoPlayer } from './components/AVPlayer';
// 播放器错误统一由 VideoPlayer / AVPlayer 内部处理，不再使用 ErrorPage 短路
import { HttpDownloader, VideoItem, AuthAccountStatus } from 'youtube_core';
import { ActionHub, ActionHubEvent } from '../../common/ActionHub';
import { AvPlayerController, PlayerUiViewModel } from 'mediaservice';
import { PlayerSession } from '../../common/PlayerSession';
import { PLAYER_HAS_STREAMS_KEY } from '../../common/PlayerReviveSignal';
import { PlayerInfoPanel } from './components/PlayerInfoPanel';
import { PiPManager } from './pip/PiPManager';
import { PlaybackConfig } from '../../common/PlaybackConfig';
import { UIConfig } from '../../common/AppState';
import { MediaThumb } from '../../common/components/MediaThumb';
import { ErrorInfo } from '../../common/model/ErrorInfo';
import { SabrBackoffNotice } from './components/SabrBackoffNotice';
import {
  ErrorRecoveryPlan,
  buildErrorRecoveryPlan,
  executeErrorRecoveryAction,
  snapshotPlaybackAuthAndEndpoint
} from './PlayerErrorRecovery';

const logger = AppLog.getInstance('PlayerPage');

const TAG: string = '[PlayerLog][VideoPlayerPage]';

/** 长时间后台 / 锁屏回来后，媒体管线已死时延后多久复核并重进（毫秒）。 */
const STALE_SESSION_REVIVE_DELAY_MS: number = 6000;
/** 同一会话 + 同一视频最多重进几次，防止在真故障上无限重试。 */
const MAX_STALE_SESSION_REVIVES: number = 2;
/** 起播链路还在飞时不能立刻判死（提取可能只是慢）：排一次更长的强制复核，到点仍灰就重进。 */
const STALE_SESSION_FORCED_DELAY_MS: number = 30000;
const PLACEHOLDER_SECONDARY_PILL_BG: string = '#2EFFFFFF';
const PLACEHOLDER_SECONDARY_PILL_BORDER: string = '#4DFFFFFF';

@Component
export struct VideoPlayerPage {
  @StorageProp('themePrimaryColor') themePrimary: string = '#E53935';
  @StorageProp('selectedVideo') @Watch('onVideoChange') video: VideoItem | null = null;
  /** Bumped by every external open; reloads even when the same video is re-opened. */
  @StorageProp('playerOpenSeq') @Watch('onOpenRequested') openSeq: number = 0;
  // statusBarHeight 由 WindowUtil 在 avoidAreaChange 时实时更新（TYPE_SYSTEM / TYPE_CUTOUT max）
  @StorageProp('statusBarHeight') statusBarHeight: number = 0;
  /** 复活请求时间戳：EntryAbility.onForeground（锁屏/后台回来）与灰态播放键写入；@Watch 只吃字面量键。 */
  @StorageProp('playerReviveRequestAt') @Watch('onReviveRequested') reviveRequestedAt: number = 0;
  // Index Provide 的 safeAreaTop 作为兜底，避免 Storage 尚未写入时 inset 为 0
  @Consume('safeAreaTop') safeAreaTop: number = 0;
  // 三种布局状态（全部由下方方法声明式派生，输入：@Env 窗口尺寸/二维断点 + 视频比例）：
  //   isFullLandscapeScreen → 沉浸全屏（视频 100%）：分屏，或手动全屏且朝向已 settle
  //   isWideLayout          → 宽窗口侧栏布局（左视频自适应 + 右信息固定宽）
  //   都为 false            → 竖屏/窄横屏（上视频 + 下 Tab）
  // isManualFullscreen：用户点了全屏按钮（事件驱动，唯一保留的布局 @State）。
  @State isManualFullscreen: boolean = false;
  /** 全屏/分屏/挤压铺满态下，信息面板 sheet 的可见性（入口在播放器菜单"视频信息"） */
  @State showInfoPanel: boolean = false;
  /** 仅分屏：视频默认铺满分屏窗口 */
  @StorageProp('isSplitScreen') @Watch('onSplitScreenChange') isSplitScreen: boolean = false;
  /** 悬浮窗：不沉浸、不隐藏系统栏 */
  @StorageProp('isFloatingWindow') isFloatingWindow: boolean = false;
  /** 响应式窗口尺寸（vp，API 23+）：布局派生的尺寸输入 */
  @Env(SystemProperties.WINDOW_SIZE) winSize: window.SizeInVP;
  /** 响应式系统二维断点（API 22+）：横向宽断点 + 纵向高宽比断点 */
  @Env(SystemProperties.BREAK_POINT) winBp: uiObserver.WindowSizeLayoutBreakpointInfo;
  @Consume('actionHub') actionHub: ActionHub;
  onFullScreenChange?: (isFullScreen: boolean) => void;

  @State videoSource: VideoData = {
    name: $r('app.string.module_desc'),
    description: '',
    time: '00:00',
    auto: true,
    head: $r('app.media.foreground'),
    likeCount: '0',
    commentCount: '0',
    shareCount: '0',
    play: false,
    index: 0
  };
  @State controller: AvPlayerController = PlayerSession.getInstance().controller;
  @State vm: PlayerUiViewModel = PlayerSession.getInstance().controller.vm;
  @State isPageShow: boolean = false;
  @State videoDescriptionError: string | null = null;
  @State errorInfo: ErrorInfo | null = null;
  @State detailLikeCount: string = '0';
  @State detailDislikeCount: string = '';
  @State detailChannelId: string = '';
  @State detailChannelAvatarUrl: string = '';
  @State chapters: ChapterInfo[] = [];
  @State isRetrying: boolean = false;
  @StorageLink('playerLoading') isLoading: boolean = false;
  /** 画中画是否激活（引擎/返回键逻辑；占位层见 showPipPlaceholder） */
  @StorageLink('isPiPActive') isPiPActive: boolean = false;
  /**
   * Only true when PiP owns the surface and page is not mid handoff/restore.
   * Prevents flash of "画中画运行中" on startPiP+pop and on restore.
   */
  @StorageLink('showPipPlaceholder') showPipPlaceholder: boolean = false;
  /** 会话级仅音频：封面 + 耳机层，禁止 PiP */
  @StorageLink('isAudioOnlyMode') @Watch('onAudioOnlyModeChange') isAudioOnlyMode: boolean = false;
  /** 播放设置（含 pipOnReturn） */
  @StorageLink('playbackConfig') playbackConfig: PlaybackConfig = new PlaybackConfig();
  @StorageLink('uiConfig') uiConfig: UIConfig = new UIConfig();
  @StorageLink('authStatus') authStatus: AuthAccountStatus = new AuthAccountStatus();
  @StorageProp('isAppBackground') @Watch('onAppBackgroundChange') isAppBackground: boolean = false;
  private preOptionsAuthEndpointSnap: string = '';
  private cachedRecoveryPlanKey: string = '';
  private cachedRecoveryPlan: ErrorRecoveryPlan = { actionKind: 'none' };

  private getErrorRecoveryPlan(): ErrorRecoveryPlan {
    if (!this.errorInfo) {
      return { actionKind: 'none' };
    }
    const s = this.authStatus;
    const key = `${this.errorInfo.errorCode}|${s.hasCredential}|${s.hasCookieCredential}|${s.hasRefreshToken}|${s.stage}|${s.authEnabled}|${s.useAuthForPlayback}`;
    if (key !== this.cachedRecoveryPlanKey) {
      this.cachedRecoveryPlanKey = key;
      this.cachedRecoveryPlan = buildErrorRecoveryPlan(this.errorInfo.errorCode, this.authStatus);
    }
    return this.cachedRecoveryPlan;
  }

  private isFixedOrientationDevice(): boolean {
    return deviceInfo.deviceType === deviceInfo.DeviceTypes.TYPE_2IN1
      || deviceInfo.deviceType === deviceInfo.DeviceTypes.TYPE_TV;
  }

  private currentSourceAuthContextKey(): string {
    const streams = this.videoSource.streams || [];
    for (let i = 0; i < streams.length; i++) {
      const key = streams[i].sabrInfo?.authContextKey || '';
      if (key.length > 0) {
        return key;
      }
    }
    return '';
  }
  private handleOptionsSheetClosed: () => void = () => {
    const prev = this.preOptionsAuthEndpointSnap;
    this.preOptionsAuthEndpointSnap = '';
    if (!prev || this.pageDestroyed) {
      return;
    }
    const next = snapshotPlaybackAuthAndEndpoint();
    if (prev !== next && (this.errorInfo !== null || this.videoDescriptionError !== null || this.controller.vm.userVisibleErrorMsg.length > 0)) {
      logger.info(`${TAG} auth/endpoint changed in OptionsSheet (${prev} -> ${next}); auto-retrying current video`);
      this.retryLoadVideo();
    }
  };
  private windowUtil: WindowUtil = WindowUtil.getInstance();
  /** 页面已销毁（aboutToDisappear 后置位）：销毁后到达的延迟重放一律丢弃。 */
  private pageDestroyed: boolean = false;
  /** 隐藏前是否在播（管线死后 vm.isPlaying 会变 false，必须提前记下来）。 */
  private wasPlayingBeforeHide: boolean = false;
  /** 陈旧会话重进看门狗：序号（取消用）+ 计数（预算用）+ 当前 key。 */
  private staleReviveSeq: number = 0;
  private staleReviveAttempts: number = 0;
  private staleReviveKey: string = '';
  /** Independent playback session ID bound to this PlayerPage instance. */
  private boundSessionId: number = 0;
  /** Last playerOpenSeq already handled by aboutToAppear or onVideoChange (dedups @Watch). */
  private handledOpenSeq: number = 0;
  private handleExitFullscreen: () => void = () => {
    this.handleFullScreenExit();
  };
  private cachedThumbnailUri: string = '';
  private pagePlaybackStateListener = (state: PlaybackState): void => {
    if (state.errorMsg) {
      this.isLoading = false;
      return;
    }
    if (this.isLoading && (state.isBuffered || (state.isReady && !state.isBuffering))) {
      this.isLoading = false;
      logger.info(`${TAG} first playable frame ready; loading cover dismissed`);
    }
  };

  private async cacheThumbnail(videoId: string, thumbnailUrl: string): Promise<void> {
    if (!videoId || !thumbnailUrl) {
      this.cachedThumbnailUri = '';
      return;
    }
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const localPath = `${context.cacheDir}/thumb_${videoId}.jpg`;
    try {
      if (fs.accessSync(localPath)) {
        this.cachedThumbnailUri = fileUri.getUriFromPath(localPath);
        return;
      }
    } catch (e) {
      logger.debug(`${TAG} thumbnail cache skipped: ${e}`);
    }
    try {
      const downloader = http.createHttp();
      const options: http.HttpRequestOptions = {
        method: http.RequestMethod.GET,
        expectDataType: http.HttpDataType.ARRAY_BUFFER,
        connectTimeout: 5000,
        readTimeout: 8000,
      };
      HttpDownloader.applyProxyToOptions(options, thumbnailUrl);
      const data = await downloader.request(thumbnailUrl, options);
      downloader.destroy();
      if (data.responseCode === 200 && data.result instanceof ArrayBuffer) {
        const file = fs.openSync(localPath, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
        fs.writeSync(file.fd, data.result);
        fs.closeSync(file);
        this.cachedThumbnailUri = fileUri.getUriFromPath(localPath);
        logger.info(`${TAG} thumbnail cached: ${localPath}`);
      }
    } catch (e) {
      this.cachedThumbnailUri = '';
      logger.warn(`${TAG} cacheThumbnail failed: ${e}`);
    }
  }

  private knockShareCallback = (sharableTarget: harmonyShare.SharableTarget): void => {
    try {
      const video = PlayerSession.getInstance().currentVideo;
      // 本地文件没有 YouTube 链接可分享。
      if (!video || !video.videoId || video.localMediaPath) {
        return;
      }
      const url = `https://www.youtube.com/watch?v=${video.videoId}`;
      const shareData: systemShare.SharedData = new systemShare.SharedData({
        utd: utd.UniformDataType.HYPERLINK,
        content: url,
        title: video.title || '',
        description: video.author || '',
        thumbnailUri: this.cachedThumbnailUri || ''
      });
      sharableTarget.share(shareData);
    } catch (err) {
      logger.error(`${TAG} knockShare failed: ${JSON.stringify(err)}`);
    }
  };

  private onAppBackgroundChange(): void {
    if (this.isAppBackground) {
      harmonyShare.off('knockShare', this.knockShareCallback);
    } else {
      harmonyShare.on('knockShare', this.knockShareCallback);
    }
  }

  /** 信息栏目标宽 = 窗口宽 × 1/3 */
  private static readonly PANEL_WIDTH_RATIO: number = 1 / 3;
  /** 信息栏宽度区间（vp）：超宽屏不膨胀、窄横屏不被挤没 */
  private static readonly PANEL_MIN_WIDTH_VP: number = 320;
  private static readonly PANEL_MAX_WIDTH_VP: number = 480;
  /** 侧栏准入的横版视频高度填充率保险值：仅挡极端方形窗口 */
  private static readonly SIDE_MIN_VIDEO_FILL: number = 0.45;

  /** 视频宽高比；尺寸未知时回退 16:9 */
  private getVideoAspect(): number {
    if (this.videoSource.width && this.videoSource.height) {
      return this.videoSource.width / this.videoSource.height;
    }
    return 16 / 9;
  }

  /** 信息栏宽度：窗口 1/3，clamp [320, 480] */
  private getInfoPanelWidthVp(): number {
    return Math.min(Math.max(this.winSize.width * VideoPlayerPage.PANEL_WIDTH_RATIO,
      VideoPlayerPage.PANEL_MIN_WIDTH_VP), VideoPlayerPage.PANEL_MAX_WIDTH_VP);
  }

  /**
   * 侧栏准入：真横屏（系统纵向断点 sm，H/W<0.8）+ 窗口宽 ≥ md（600vp）
   * + 横版视频弱填充率保险（(W−P) ≥ a·H·0.45，仅挡极端方形窗口）。
   * 类方形窗口（纵向断点 md，如双折内屏）与竖向窗口不侧栏。
   * 竖版视频高度天然用满，直接放行。
   */
  private isSideAdmission(): boolean {
    const widthBp = this.winBp.widthBreakpoint;
    if (widthBp === WidthBreakpoint.WIDTH_XS || widthBp === WidthBreakpoint.WIDTH_SM) {
      return false;
    }
    if (this.winBp.heightBreakpoint !== HeightBreakpoint.HEIGHT_SM) {
      return false;
    }
    const aspect = this.getVideoAspect();
    if (aspect < 1) {
      return true;
    }
    return (this.winSize.width - this.getInfoPanelWidthVp())
      >= aspect * this.winSize.height * VideoPlayerPage.SIDE_MIN_VIDEO_FILL;
  }

  /**
   * 挤压强制铺满（第四态）：非竖向窗口但容不下侧栏（过窄/过方）——
   * 视频像分屏一样铺满窗口，信息区不挂载，经播放器菜单"视频信息"以 sheet 打开。
   */
  private isCrampedFull(): boolean {
    if (this.winBp.heightBreakpoint === HeightBreakpoint.HEIGHT_LG) {
      return false;
    }
    return !this.isSideAdmission();
  }

  /**
   * 沉浸全屏（视频铺满）：分屏；手动全屏且窗口朝向已与视频比例 settle
   * （复刻 willRotate 等待语义）；或挤压窗口强制铺满。
   */
  private isFullLandscapeScreen(): boolean {
    if (this.isSplitScreen || this.windowUtil.isSplitScreenMode()) {
      return true;
    }
    if (this.isManualFullscreen) {
      if (this.isFixedOrientationDevice()) {
        return true;
      }
      return (this.winSize.width > this.winSize.height) === (this.getVideoAspect() >= 1);
    }
    return this.isCrampedFull();
  }

  /** 宽窗口侧栏布局：未被铺满状态接管，且满足侧栏准入。 */
  private isWideLayout(): boolean {
    if (this.isFullLandscapeScreen()) {
      return false;
    }
    return this.isSideAdmission();
  }

  /** 沉浸（顶部 inset 归零）：全屏铺满；或侧栏布局下短边<600vp 且非悬浮窗 */
  private isImmersive(): boolean {
    if (this.isFullLandscapeScreen()) {
      return true;
    }
    if (!this.isWideLayout()) {
      return false;
    }
    return Math.min(this.winSize.width, this.winSize.height) < 600 && !this.isFloatingWindow;
  }

  private getVideoHeightVp(): number {
    // 宽布局或全屏 → 撑满（build 中实际传 100%，此处兜底）
    if (this.isWideLayout() || this.isFullLandscapeScreen()) {
      return Math.max(this.winSize.width, this.winSize.height);
    }
    const shortSide = Math.min(this.winSize.width, this.winSize.height);
    const maxHeight = Math.max(this.winSize.width, this.winSize.height) * 0.45;
    // 按视频实际比例计算容器高度（比例未知时 getVideoAspect 回退 16:9）
    const rawHeight = shortSide / this.getVideoAspect();
    return Math.max(200, Math.min(maxHeight, rawHeight));
  }

  /** Non-immersive top inset under status bar / punch-hole. Immersive → 0. */
  private getTopSafeInsetVp(): number {
    if (this.isImmersive()) {
      return 0;
    }
    return Math.max(this.statusBarHeight || 0, this.safeAreaTop || 0);
  }

  /**
   * 重试加载视频信息（从获取视频详细信息和流开始）
   */
  private async retryLoadVideo(): Promise<void> {
    if (this.isRetrying || !this.video) return;
    this.isRetrying = true;
    const session = PlayerSession.getInstance();
    this.isLoading = true;
    session.retryCurrentVideo(this.video);
    try {
      await this.onVideoChange();
    } finally {
      this.isRetrying = false;
    }
  }

  private openInBrowser(url: string): void {
    try {
      logger.info(`Opening URL in browser: ${url}`);
      const context = getContext(this) as common.UIAbilityContext;
      context.openLink(url, {
        appLinkingOnly: false
      });
    } catch (err) {
      logger.error(`Failed to open browser: ${JSON.stringify(err)}`);
    }
  }

  private syncDetailStateFromSource(source: VideoData): void {
    this.detailLikeCount = source.likeCount || '0';
    this.detailDislikeCount = source.dislikeCount || '';
    this.detailChannelId = source.channelId || this.video?.channelId || '';
    this.detailChannelAvatarUrl = this.video?.channelAvatarUrl || '';
    this.chapters = (source.chapters || []).slice();
  }

  private snapshotVideoSource(source: VideoData): VideoData {
    return {
      mediaSource: source.mediaSource,
      url: source.url,
      headers: source.headers,
      name: source.name,
      description: source.description,
      author: source.author,
      channelId: source.channelId,
      videoDescription: source.videoDescription,
      time: source.time,
      controller: source.controller,
      auto: source.auto,
      head: source.head,
      likeCount: source.likeCount,
      dislikeCount: source.dislikeCount,
      commentCount: source.commentCount,
      shareCount: source.shareCount,
      play: source.play,
      index: source.index,
      width: source.width,
      height: source.height,
      error: source.error,
      streams: source.streams ? source.streams.slice() : [],
      subtitleTracks: source.subtitleTracks ? source.subtitleTracks.slice() : [],
      chapters: source.chapters ? source.chapters.slice() : [],
      storyboard: source.storyboard,
      heatmap: source.heatmap ? source.heatmap.slice() : [],
      isLive: source.isLive, isLiveReplay: source.isLiveReplay,
      hlsUrl: source.hlsUrl,
      dashMpdUrl: source.dashMpdUrl,
      thumbnailUrl: source.thumbnailUrl,
      videoId: source.videoId,
      viewCount: source.viewCount,
      publishDate: source.publishDate,
      tags: source.tags ? source.tags.slice() : []
    };
  }

  private createPendingVideoSource(video: VideoItem): VideoData {
    return {
      name: this.videoSource.name,
      description: video.title || '',
      author: video.author || '',
      channelId: video.channelId || '',
      videoDescription: '',
      time: '00:00',
      auto: true,
      head: this.videoSource.head,
      likeCount: '0',
      dislikeCount: '',
      commentCount: '0',
      shareCount: '0',
      play: false,
      index: 0,
      streams: [],
      chapters: [],
      storyboard: undefined,
      heatmap: [],
      thumbnailUrl: video.thumbnailUrl || '',
      videoId: video.videoId,
      viewCount: 0,
      publishDate: '',
      tags: []
    };
  }

  private playbackExtrasListener = (source: VideoData): void => {
    if (!source || (this.video && source.videoId && source.videoId !== this.video.videoId)) {
      return;
    }
    // PlayerSession updates extras in place. Publish a new identity so ArkUI
    // refreshes view count/date even when the underlying source object is reused.
    this.videoSource = this.snapshotVideoSource(source);
    this.syncDetailStateFromSource(source);
  };

  async aboutToAppear(): Promise<void> {
    this.pageDestroyed = false;
    this.handledOpenSeq = this.openSeq;
    const session = PlayerSession.getInstance();
    this.boundSessionId = session.sessionId;
    this.controller = session.controller;
    this.vm = session.controller.vm;
    session.subscribePlaybackExtras(this.playbackExtrasListener);
    this.controller.subscribePlaybackState(this.pagePlaybackStateListener);

    // PiP restore: system recreates this page while media/queue must stay alive.
    // Attach to the live session first; do not treat as cold open / force re-extract.
    // Capture retain before attachRestoredMediaSession completes restore flags.
    const pipRestoreAttach = session.shouldRetainMediaOnPageDisappear();
    if (pipRestoreAttach) {
      this.attachRestoredMediaSession(session);
    } else if (session.playerState === PlayerState.IDLE && this.video) {
      this.isLoading = true;
    }

    // 进入播放页：不改朝向、不声明横向多窗；仅按当前窗口尺寸 + 是否分屏算布局
    this.isManualFullscreen = false;
    this.windowUtil.setPlayerFullscreenImmersive(false);
    this.windowUtil.setPlayerStatusBarStyle(true);
    this.windowUtil.disableLandscapeMultiWindow();
    this.windowUtil.setMainWindowOrientation(window.Orientation.AUTO_ROTATION_RESTRICTED);

    logger.info(`${TAG} entered layout full=${this.isFullLandscapeScreen()} wide=${this.isWideLayout()} split=${this.isSplitScreen}`
      + ` win=${Math.round(this.winSize.width)}x${Math.round(this.winSize.height)}`
      + ` wBp=${this.winBp.widthBreakpoint} hBp=${this.winBp.heightBreakpoint}`
      + ` aspect=${this.getVideoAspect().toFixed(2)} panel=${Math.round(this.getInfoPanelWidthVp())}`);

    // Restore path already bound videoSource above; skip extract unless missing.
    if (!pipRestoreAttach) {
      this.onVideoChange().catch((e: Error) => {
        logger.error(`${TAG} deferred onVideoChange failed: ${e.message || e}`);
        this.isLoading = false;
      });
    } else if (!this.videoSource.streams || this.videoSource.streams.length === 0) {
      this.onVideoChange().catch((e: Error) => {
        logger.error(`${TAG} restore fallback onVideoChange failed: ${e.message || e}`);
        this.isLoading = false;
      });
    }

    this.actionHub.on(ActionHubEvent.EXIT_FULLSCREEN, this.handleExitFullscreen);
    this.actionHub.on(ActionHubEvent.OPTIONS_SHEET_CLOSED, this.handleOptionsSheetClosed);

    harmonyShare.on('knockShare', this.knockShareCallback);
  }

  /**
   * PiP → full page: reuse live controller + cached VideoData/queue.
   * Completes restore retain so subsequent real navigation can tear down.
   */
  private attachRestoredMediaSession(session: PlayerSession): void {
    this.controller = session.controller;
    this.vm = session.controller.vm;
    const cached = session.cachedVideoSource;
    if (cached && (!this.video || !cached.videoId || cached.videoId === this.video.videoId)) {
      this.videoSource = this.snapshotVideoSource(cached);
      this.syncDetailStateFromSource(cached);
    } else if (session.currentVideo && !this.video) {
      // System restore may rebuild page before selectedVideo AppStorage is wired;
      // keep queue identity via session current video.
      AppStorage.setOrCreate('selectedVideo', session.currentVideo);
    }
    const playbackState = this.controller.getPlaybackState();
    this.isLoading = !(playbackState.isBuffered
      || (playbackState.isReady && !playbackState.isBuffering));
    logger.info(`${TAG} Session restore attach video=${this.video?.videoId || session.currentVideo?.videoId || cached?.videoId || '(none)'} `
      + `state=${session.playerState} streams=${this.videoSource.streams?.length ?? 0} miniBar=${session.isMiniBarActive}`);
    // Defer restore/miniBar exit one frame so concurrent old-page aboutToDisappear
    // still sees shouldRetainMediaOnPageDisappear() == true.
    const wasMiniBar = session.isMiniBarActive;
    setTimeout(() => {
      if (wasMiniBar) {
        PlayerSession.getInstance().exitMiniBarMode();
      } else {
        PiPManager.getInstance().completePageRestore();
      }
    }, 0);
  }

  aboutToDisappear(): void {
    this.pageDestroyed = true;
    const session = PlayerSession.getInstance();
    session.unsubscribePlaybackExtras(this.playbackExtrasListener);
    this.controller.unsubscribePlaybackState(this.pagePlaybackStateListener);
    harmonyShare.off('knockShare', this.knockShareCallback);
    // 离开播放页：清除沉浸全屏标志，恢复主题状态栏颜色
    this.windowUtil.setPlayerFullscreenImmersive(false);
    this.windowUtil.setPlayerStatusBarStyle(false);
    this.windowUtil.disableLandscapeMultiWindow();
    this.windowUtil.setMainWindowOrientation(window.Orientation.AUTO_ROTATION_RESTRICTED);
    this.actionHub.off(ActionHubEvent.EXIT_FULLSCREEN, this.handleExitFullscreen);
    this.actionHub.off(ActionHubEvent.OPTIONS_SHEET_CLOSED, this.handleOptionsSheetClosed);

    // 退出播放页：关闭 PiP 自动启动（避免非播放页 home 键误启），注销生命周期回调
    const pip = PiPManager.getInstance();
    pip.setAutoStart(false);
    pip.unregisterPipStateChangeListener();

    if (session.shouldRetainMediaOnPageDisappear()) {
      // Back→PiP: STARTED kept handoff pending so placeholder stayed hidden;
      // page is gone now — complete handoff while retaining media.
      if (session.isPipHandoffPending) {
        session.completePipHandoff();
      }
      logger.info(`${TAG} page disappeared for PiP handoff/restore; retaining media session`);
      return;
    }
    if (session.consumeExplicitPageCloseHandled(this.boundSessionId)) {
      // Only destroy PiP if no newer independent session has started after our explicit close.
      const noNewerSessionStarted = this.boundSessionId === 0
        || session.sessionId === this.boundSessionId
        || (session.sessionId === this.boundSessionId + 1
          && !session.currentVideo
          && session.preparingVideoId.length === 0);
      if (noNewerSessionStarted) {
        pip.destroy();
      }
      logger.info(`${TAG} explicit page close already handled boundSession=${this.boundSessionId} curSession=${session.sessionId}`);
      return;
    }
    // Primary session-ownership check: if a newer independent session has already
    // started before this old page finished disappearing, NEVER touch the new
    // session or destroy the new session's PiP controller.
    if (this.boundSessionId > 0 && this.boundSessionId !== session.sessionId) {
      logger.info(`${TAG} stale page disappear: pageSession=${this.boundSessionId} `
        + `currentSession=${session.sessionId}; keep new session`);
      return;
    }
    // Secondary fallback when same session switched video mid-disappear.
    const pageVideoId = this.video?.videoId || '';
    const currentVideoId = session.currentVideo?.videoId || '';
    const preparingVideoId = session.preparingVideoId;
    if (pageVideoId.length > 0
      && ((currentVideoId.length > 0 && currentVideoId !== pageVideoId)
        || (preparingVideoId.length > 0 && preparingVideoId !== pageVideoId))) {
      logger.info(`${TAG} stale page disappear: page=${pageVideoId} `
        + `current=${currentVideoId || '-'} preparing=${preparingVideoId || '-'}; keep session`);
      return;
    }
    session.closeForNavigation();
    pip.destroy();
  }

  private onOpenRequested(): void {
    if (this.pageDestroyed || this.openSeq === this.handledOpenSeq) {
      return;
    }
    this.handledOpenSeq = this.openSeq;
    this.onVideoChange().catch((e: Error) => {
      logger.error(`${TAG} open-request onVideoChange failed: ${e.message || e}`);
      this.isLoading = false;
    });
  }

  // Guard against concurrent onVideoChange invocations (e.g. @Watch + explicit call)
  private isVideoChanging: boolean = false;
  private pendingVideoChange: boolean = false;

  private async onVideoChange(): Promise<void> {
    if (!this.video) return;
    this.handledOpenSeq = this.openSeq;
    if (this.isVideoChanging) {
      this.pendingVideoChange = true;
      logger.info(`${TAG} onVideoChange queued: already in progress`);
      return;
    }
    const session = PlayerSession.getInstance();
    const runSessionId = session.sessionId;
    const targetVideoId = this.video.videoId;
    this.boundSessionId = runSessionId;
    this.isVideoChanging = true;
    this.controller = session.controller;
    this.vm = session.controller.vm;

    // 同视频已就绪：直接同步，使用缓存数据
    const cachedSource = session.cachedVideoSource;
    if (session.currentVideo?.videoId === targetVideoId
      && cachedSource?.videoId === targetVideoId
      && (session.controller.vm.isReady || cachedSource.streams !== undefined)) {
      this.controller = session.controller;
      this.vm = session.controller.vm;
      this.videoSource = this.snapshotVideoSource(cachedSource);
      this.syncDetailStateFromSource(cachedSource);
      const playbackState = this.controller.getPlaybackState();
      this.isLoading = !(playbackState.isBuffered
        || (playbackState.isReady && !playbackState.isBuffering));
      this.isVideoChanging = false;
      return;
    }

    // 切换视频：清空旧流数据以显示加载占位图，清空元数据避免残留
    let waitForFirstFrame = false;
    try {
      const isSwitchingVideo = !!this.videoSource.videoId && this.videoSource.videoId !== targetVideoId;
      if (isSwitchingVideo) {
        session.controller.syncPause();
      }
      this.isLoading = true;
      this.videoDescriptionError = null;
      this.errorInfo = null;
      this.detailLikeCount = '0';
      this.detailDislikeCount = '';
      this.detailChannelId = this.video.channelId || '';
      this.detailChannelAvatarUrl = this.video.channelAvatarUrl || '';
      this.chapters = [];
      this.videoSource = this.createPendingVideoSource(this.video);
      // Keep an existing PiPController alive across in-page video switches (same
      // XComponentController & session); its aspect ratio updates via updateContentSize()
      // once the new stream resolves. Avoids stopPiP() errors on idle controllers.
      const newVideoSource = await session.play(this.video);

      // Superseded by a newer session/video or destroyed page: drop quietly without
      // mutating UI or flashing a false "播放失败" error banner.
      if (this.pageDestroyed || runSessionId !== session.sessionId || this.video?.videoId !== targetVideoId) {
        logger.info(`${TAG} onVideoChange superseded: runSession=${runSessionId} curSession=${session.sessionId} target=${targetVideoId}`);
        return;
      }

      this.controller = session.controller;
      this.vm = session.controller.vm;

      if (newVideoSource) {
        waitForFirstFrame = true;
        this.videoSource = this.snapshotVideoSource(newVideoSource);
        session.cachedVideoSource = newVideoSource;
        this.syncDetailStateFromSource(newVideoSource);
        this.cacheThumbnail(this.video.videoId, this.video.thumbnailUrl);
        if (this.controller.getPlaybackState().isBuffered || (this.vm.isReady && !this.vm.isBuffering)) {
          this.isLoading = false;
        }
        // 画中画：首次播放时创建 PiPController，切视频时更新 contentSize（调整 PiP 窗口比例）
        const pip = PiPManager.getInstance();
        if (pip.isPiPSupported()) {
          const vw = newVideoSource.width || 16;
          const vh = newVideoSource.height || 9;
          if (pip.isReady) {
            pip.updateContentSize(vw, vh);
          } else {
            const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
            pip.init(ctx, vw, vh).then((ok: boolean) => {
              if (ok) {
                logger.info(`${TAG} PiPController created for ${newVideoSource.videoId}`);
              }
            }).catch((e: Error) => {
              logger.warn(`${TAG} PiPController init failed: ${e.message}`);
            });
          }
        }
      } else {
        const err = session.lastPlayError;
        if (err === null) {
          this.videoDescriptionError = getContext().resourceManager.getStringSync(
            $r('app.string.yt_error_playback_failed').id);
          this.errorInfo = null;
        } else {
          this.errorInfo = err;
          this.videoDescriptionError = null;
        }
      }
    } catch (e) {
      logger.error(`${TAG} onVideoChange exception: ${e}`);
      this.videoDescriptionError = getContext().resourceManager.getStringSync(
        $r('app.string.yt_error_playback_failed').id);
    } finally {
      if (!waitForFirstFrame) {
        this.isLoading = false;
      }
      this.isVideoChanging = false;
      if (this.pendingVideoChange) {
        this.pendingVideoChange = false;
        setTimeout(() => {
          const liveSession = PlayerSession.getInstance();
          if (this.pageDestroyed || liveSession.isExplicitlyClosedFor(this.boundSessionId)) {
            logger.info(`${TAG} pending onVideoChange dropped: page destroyed or closed`);
            return;
          }
          this.onVideoChange();
        }, 0);
      }
    }
  }

  onPageHide(): void {
    this.isPageShow = false;
    this.wasPlayingBeforeHide = this.vm.isPlaying || this.vm.isBuffering;
    this.staleReviveSeq++;
    // onPageHide also fires when the ability goes to background. Do not disable
    // auto-start here or the Home gesture races against its own PiP request.
    // aboutToDisappear handles real navigation away from the player page.
  }

  onPageShow(): void {
    this.isPageShow = true;
    this.syncPiPAutoStart();

    const session = PlayerSession.getInstance();
    if (this.pageDestroyed || session.isExplicitlyClosedFor(this.boundSessionId)) {
      logger.info(`${TAG} onPageShow skipped: page destroyed or explicitly closed (boundSession=${this.boundSessionId})`);
      return;
    }
    // Restore may land here before aboutToAppear fully binds; never cold-reload
    // while PiP restore retain is active (would re-extract and thrash queue).
    if (session.shouldRetainMediaOnPageDisappear()) {
      this.controller = session.controller;
      this.vm = session.controller.vm;
      if (session.cachedVideoSource && (!this.videoSource.streams || this.videoSource.streams.length === 0)) {
        this.attachRestoredMediaSession(session);
      } else if (session.isMiniBarActive) {
        session.exitMiniBarMode();
      } else {
        PiPManager.getInstance().completePageRestore();
      }
      return;
    }
    if ((session.isReleased || session.playerState === PlayerState.IDLE) && this.video) {
      this.isLoading = true;
      logger.info(`${TAG} Media session is closed while hidden, reloading video`);
      this.onVideoChange().catch((e: Error) => {
        logger.error(`${TAG} hidden-session reload failed: ${e.message || e}`);
        this.isLoading = false;
      });
      return;
    }
    this.scheduleStaleSessionRevive('page-show');
  }

  /**
   * 长时间锁屏 / 后台冻结之后，媒体管线可能已经死掉（引擎 isReady 丢失、报错，或 UI 判据里的
   * hasStreams 掉了），但会话并没有被释放 —— 播放页控制条会一直停在「点不动的灰按钮」。
   * 这里延后复核一次：仍没活过来就按「重新点一次这个视频」的完整流程重进（新鲜提取 + 重新加载，
   * 保留队列与进度），而不是原地等一个不会再来的就绪边沿。
   *
   * allowInFlight=false 时若起播链路还在飞，不会立刻判死，而是排一次更长的强制复核；
   * 到点仍灰就重进 —— resetSession 会 bump 代际，旧的 prepare 结果被丢弃。
   */
  private scheduleStaleSessionRevive(reason: string, delayMs: number = STALE_SESSION_REVIVE_DELAY_MS,
    allowInFlight: boolean = false): void {
    if (!this.video || this.pageDestroyed) {
      return;
    }
    const session = PlayerSession.getInstance();
    if (session.isExplicitlyClosedFor(this.boundSessionId)) {
      return;
    }
    if (!allowInFlight && (session.hasInFlightPlayback || this.isVideoChanging)) {
      this.scheduleStaleSessionRevive(reason, STALE_SESSION_FORCED_DELAY_MS, true);
      return;
    }
    if (!this.isMediaDead(session)) {
      return;
    }
    const sessionId = session.sessionId;
    const videoId = this.video.videoId;
    const attemptKey = `${sessionId}:${videoId}`;
    if (this.staleReviveKey !== attemptKey) {
      this.staleReviveKey = attemptKey;
      this.staleReviveAttempts = 0;
    }
    if (this.staleReviveAttempts >= MAX_STALE_SESSION_REVIVES) {
      return;
    }
    const seq = ++this.staleReviveSeq;
    setTimeout(() => {
      if (this.pageDestroyed || seq !== this.staleReviveSeq || !this.isPageShow) {
        return;
      }
      const live = PlayerSession.getInstance();
      if (live.sessionId !== sessionId || (this.video?.videoId || '') !== videoId) {
        return;
      }
      if (live.shouldRetainMediaOnPageDisappear()) {
        return;
      }
      if (!allowInFlight && (live.hasInFlightPlayback || this.isVideoChanging)) {
        return;
      }
      if (!this.isMediaDead(live)) {
        logger.info(`${TAG} stale-session revive skipped: playback alive again`);
        return;
      }
      const target = this.video;
      if (!target) {
        return;
      }
      this.staleReviveAttempts++;
      // 卡住的换片标记会把重进门控掉：显式清掉，resetSession 会 bump 代际丢弃旧的 prepare 结果。
      this.isVideoChanging = false;
      const resumeSec = this.vm.currentTime > 0 ? this.vm.currentTime : -1;
      const autoPlay = this.wasPlayingBeforeHide || this.vm.isPlaying || this.vm.isBuffering;
      logger.warn(`${TAG} stale-session revive #${this.staleReviveAttempts}/${MAX_STALE_SESSION_REVIVES} `
        + `reason=${reason} video=${videoId} state=${live.playerState} ready=${this.vm.isReady} `
        + `error=${this.vm.errorMsg || '-'} resume=${resumeSec.toFixed(1)}s autoPlay=${autoPlay}`);
      this.isLoading = true;
      live.retryCurrentVideo(target, resumeSec, autoPlay);
      this.onVideoChange().catch((e: Error) => {
        logger.error(`${TAG} stale-session revive onVideoChange failed: ${e.message || e}`);
        this.isLoading = false;
      });
    }, delayMs);
  }

  /** 与播放键 / 进度条的可用性判据保持一致：报错、状态机 ERROR、未就绪，或 UI 侧已经没有流。 */
  private isMediaDead(session: PlayerSession): boolean {
    if (this.vm.errorMsg.length > 0 || session.playerState === PlayerState.ERROR) {
      return true;
    }
    if (!this.vm.isReady) {
      return true;
    }
    // 只有显式 false 才算缺流；undefined（AVPlayer 尚未发布）视为未知，不判死。
    return AppStorage.get<boolean>(PLAYER_HAS_STREAMS_KEY) === false;
  }

  /**
   * 复活请求（回到前台 / 用户点了灰态播放键）：已经死了就立刻重进；链路还在飞就给一次
   * 更长的强制复核，不打断正常的慢提取。
   */
  private onReviveRequested(): void {
    const session = PlayerSession.getInstance();
    const inFlight = session.hasInFlightPlayback || this.isVideoChanging;
    this.scheduleStaleSessionRevive('revive-request', inFlight ? STALE_SESSION_FORCED_DELAY_MS : 0, !inFlight);
  }  private onAudioOnlyModeChange(): void {
    this.syncPiPAutoStart();
  }

  /** pipOnReturn + 页可见 + 非仅音频 → 允许 Home 自动 PiP */
  private syncPiPAutoStart(): void {
    const pip = PiPManager.getInstance();
    if (this.isPageShow
      && pip.isPiPSupported()
      && this.playbackConfig.pipOnReturn
      && !this.isAudioOnlyMode) {
      pip.setAutoStart(true);
    } else {
      pip.setAutoStart(false);
    }
  }

  private lastPublishedFullscreen: boolean = false;

  /**
   * 推送"手动全屏生效中"给宿主（Index 返回键判定：true → 返回=退出全屏；
   * 分屏/挤压铺满不发布，返回直接离开播放页）。值变化才发；
   * 根节点 onAreaChange 与各副作用路径都会调用，覆盖旋转 settle 等窗口驱动变化。
   */
  private publishFullscreenState(): void {
    const active = this.isManualFullscreen && this.isFullLandscapeScreen();
    if (active === this.lastPublishedFullscreen) {
      return;
    }
    this.lastPublishedFullscreen = active;
    if (this.onFullScreenChange) {
      this.onFullScreenChange(active);
    }
  }

  private onSplitScreenChange(): void {
    // 分屏状态是布局派生输入之一（isFullLandscapeScreen getter），此处只需同步副作用
    this.syncFullscreenSideEffects();
  }

  /** 全屏副作用收口：系统栏沉浸标志 + 通知宿主；仅随手动全屏/分屏状态变化调用 */
  private syncFullscreenSideEffects(): void {
    this.windowUtil.setPlayerFullscreenImmersive(
      this.isManualFullscreen || this.isSplitScreen || this.windowUtil.isSplitScreenMode());
    this.publishFullscreenState();
  }

  /** 临界阻尼弹簧（damping=1.0，无过冲回弹）：避免全屏收放时 XComponent 过冲抽动。 */
  private animateFullscreenLayout(change: () => void): void {
    if (!this.uiConfig.isAnimation) {
      change();
      return;
    }
    this.getUIContext().animateTo({ curve: curves.springMotion(0.32, 1.0) }, change);
  }

  private enterImmersiveFullscreen(): void {
    // 分屏已铺满，不锁朝向
    if (this.isSplitScreen || this.windowUtil.isSplitScreenMode()) {
      this.isManualFullscreen = false;
      this.syncFullscreenSideEffects();
      return;
    }

    // 仅用户主动全屏：按视频比例锁朝向（默认打开路径不会走到这里）
    const isLandscapeVideo = this.getVideoAspect() >= 1;
    const orientationAlreadyMatches = (this.winSize.width > this.winSize.height) === isLandscapeVideo;
    const keepFullscreenOnLockFail = orientationAlreadyMatches || this.isFixedOrientationDevice();
    const targetOrientation = isLandscapeVideo
      ? window.Orientation.LANDSCAPE
      : window.Orientation.PORTRAIT;

    // animateTo 帧内：视频区收放 + InfoPanel 转场联动；需旋转时 settle 前布局不变、不触发本动画
    this.animateFullscreenLayout(() => {
      this.isManualFullscreen = true;
    });
    this.windowUtil.setPlayerFullscreenImmersive(true);
    this.windowUtil.enableLandscapeMultiWindow();
    this.windowUtil.setMainWindowOrientation(targetOrientation, undefined, () => {
      if (keepFullscreenOnLockFail || ((this.winSize.width > this.winSize.height) === isLandscapeVideo)) {
        logger.info(`${TAG} orientation lock failed on fixed-orientation or matched window; keeping manual fullscreen`);
        this.publishFullscreenState();
        return;
      }
      // 锁向失败（如不支持旋转且窗口方向与视频比例不匹配）：回滚全屏状态，避免卡在竖屏"全屏"小窗
      logger.warn(`${TAG} orientation lock failed; rolling back manual fullscreen`);
      this.isManualFullscreen = false;
      this.windowUtil.disableLandscapeMultiWindow();
      this.windowUtil.setPlayerFullscreenImmersive(false);
      this.publishFullscreenState();
    });
    // 布局由 getter 派生：窗口朝向 settle 后自动铺满，此处只需通知宿主
    this.publishFullscreenState();
  }

  handleFullScreenExit(): void {
    this.animateFullscreenLayout(() => {
      this.isManualFullscreen = false;
    });
    this.windowUtil.disableLandscapeMultiWindow();
    this.windowUtil.setMainWindowOrientation(window.Orientation.AUTO_ROTATION_RESTRICTED);
    this.syncFullscreenSideEffects();
  }

  @Builder
  VideoPlaceholder() {
    Stack({ alignContent: Alignment.Center }) {
      if (this.video) {
        MediaThumb({
          imageUrl: this.video.thumbnailUrl || '',
          placeholderColor: this.video.thumbnailColor || '#000000',
          thumbId: 'thumb_' + this.video.id,
          fillParent: true,
          borderRadiusVp: 0
        })
          .brightness(0.4)
      } else {
        Rect()
          .width('100%')
          .height('100%')
          .fill(Color.Black)
      }

      if (this.errorInfo) {
        Column({ space: 16 }) {
          SymbolGlyph(this.errorInfo.getIcon())
            .fontSize(40)
            .fontColor([Color.White])

          Text(this.errorInfo.message)
            .fontColor('#CCFFFFFF')
            .fontSize(14)
            .textAlign(TextAlign.Center)
            .maxLines(3)
            .padding({ left: 24, right: 24 })

          if (this.getErrorRecoveryPlan().dynamicHint || this.errorInfo.actionHint) {
            Text(this.getErrorRecoveryPlan().dynamicHint ?? this.errorInfo.actionHint!)
              .fontColor('#B3FFFFFF')
              .fontSize(12)
              .textAlign(TextAlign.Center)
              .maxLines(3)
              .padding({ left: 24, right: 24 })
          }

          if (this.errorInfo.endpoint) {
            Text($r('app.string.yt_error_endpoint_hint', this.errorInfo.endpoint))
              .fontColor('#80FFFFFF')
              .fontSize(11)
              .textAlign(TextAlign.Center)
              .maxLines(1)
              .padding({ left: 24, right: 24 })
          }

          Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.Center }) {
            if (this.getErrorRecoveryPlan().actionKind !== 'none') {
              Button() {
                Row({ space: 6 }) {
                  if (this.getErrorRecoveryPlan().actionIcon) {
                    SymbolGlyph(this.getErrorRecoveryPlan().actionIcon!)
                      .fontSize(16)
                      .fontColor([Color.White])
                  }
                  Text(this.getErrorRecoveryPlan().actionLabel!)
                    .fontSize(14)
                    .fontWeight(FontWeight.Medium)
                    .fontColor(Color.White)
                }
              }
              .height(36)
              .padding({ left: 18, right: 18 })
              .backgroundColor(this.themePrimary)
              .borderRadius(18)
              .margin({ left: 6, right: 6, top: 4, bottom: 4 })
              .hoverEffect(HoverEffect.Highlight)
              .onClick(() => {
                const plan = this.getErrorRecoveryPlan();
                this.preOptionsAuthEndpointSnap = snapshotPlaybackAuthAndEndpoint();
                executeErrorRecoveryAction(plan.actionKind, this.actionHub, () => {
                  this.retryLoadVideo();
                });
              })
            }

            if (this.errorInfo.isRetryable) {
              Button() {
                Row({ space: 6 }) {
                  SymbolGlyph($r('sys.symbol.arrow_clockwise'))
                    .fontSize(16)
                    .fontColor([Color.White])
                  Text($r('app.string.yt_action_retry'))
                    .fontSize(14)
                    .fontColor(Color.White)
                }
              }
              .height(36)
              .padding({ left: 18, right: 18 })
              .backgroundColor(this.getErrorRecoveryPlan().actionKind !== 'none'
                ? PLACEHOLDER_SECONDARY_PILL_BG : this.themePrimary)
              .border(this.getErrorRecoveryPlan().actionKind !== 'none'
                ? { width: 0.5, color: PLACEHOLDER_SECONDARY_PILL_BORDER }
                : { width: 0, color: Color.Transparent })
              .borderRadius(18)
              .margin({ left: 6, right: 6, top: 4, bottom: 4 })
              .hoverEffect(HoverEffect.Highlight)
              .onClick(() => { this.retryLoadVideo(); })
            }

            if (this.errorInfo.openInBrowserUrl) {
              Button() {
                Row({ space: 6 }) {
                  SymbolGlyph($r('sys.symbol.arrow_up_right'))
                    .fontSize(16)
                    .fontColor([Color.White])
                  Text($r('app.string.yt_action_open_browser'))
                    .fontSize(14)
                    .fontColor(Color.White)
                }
              }
              .height(36)
              .padding({ left: 18, right: 18 })
              .backgroundColor(PLACEHOLDER_SECONDARY_PILL_BG)
              .border({ width: 0.5, color: PLACEHOLDER_SECONDARY_PILL_BORDER })
              .borderRadius(18)
              .margin({ left: 6, right: 6, top: 4, bottom: 4 })
              .hoverEffect(HoverEffect.Highlight)
              .onClick(() => { this.openInBrowser(this.errorInfo!.openInBrowserUrl!); })
            }
          }
          .padding({ left: 16, right: 16 })
        }
      } else if (this.videoDescriptionError) {
        Column({ space: 12 }) {
          SymbolGlyph($r('sys.symbol.exclamationmark_triangle_fill'))
            .fontSize(40)
            .fontColor([Color.White])
          Text(this.videoDescriptionError)
            .fontColor('#CCFFFFFF')
            .fontSize(13)
            .textAlign(TextAlign.Center)
            .maxLines(3)
            .padding({ left: 24, right: 24 })
          Row({ space: 12 }) {
            Button($r('app.string.yt_action_retry'))
              .height(36)
              .padding({ left: 18, right: 18 })
              .backgroundColor(this.themePrimary)
              .borderRadius(18)
              .hoverEffect(HoverEffect.Highlight)
              .onClick(() => { this.retryLoadVideo(); })

            Button($r('app.string.yt_error_action_account_settings'))
              .height(36)
              .padding({ left: 16, right: 16 })
              .backgroundColor(PLACEHOLDER_SECONDARY_PILL_BG)
              .border({ width: 0.5, color: PLACEHOLDER_SECONDARY_PILL_BORDER })
              .fontColor(Color.White)
              .borderRadius(18)
              .hoverEffect(HoverEffect.Highlight)
              .onClick(() => {
                this.preOptionsAuthEndpointSnap = snapshotPlaybackAuthAndEndpoint();
                this.actionHub.openOptionsTarget('data_account', 'playback_auth');
              })
          }
        }
      } else if (this.isLoading) {
        Column() {
          LoadingProgress()
            .width(40)
            .height(40)
            .color(Color.White)

          SabrBackoffNotice({
            videoId: this.video?.videoId || this.videoSource.videoId || '',
            authContextKey: this.currentSourceAuthContextKey(),
            onOpenPlaybackAuthSettings: () => {
              this.preOptionsAuthEndpointSnap = snapshotPlaybackAuthAndEndpoint();
              this.actionHub.openOptionsTarget('data_account', 'playback_auth');
            }
          })
        }
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Center)
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(Color.Black)
  }

  // ── 信息面板：竖屏下方 / 横屏侧栏内联；全屏态经 sheet 打开（内容组件 PlayerInfoPanel）──
  @Builder
  InfoPanel() {
    PlayerInfoPanel({
      video: this.video,
      videoDescription: this.videoSource.videoDescription,
      streams: this.videoSource.streams || [],
      // Extractor sets videoInfo.isLive from isLiveNow only (not isLiveContent).
      // List badge item.isLive must not hide download on 直播回放.
      isLiveNow: this.videoSource.isLive === true,
      isLiveReplay: this.videoSource.isLiveReplay === true,
      viewCount: this.videoSource.viewCount || 0,
      likeCount: this.detailLikeCount,
      dislikeCount: this.detailDislikeCount,
      publishDate: this.videoSource.publishDate || '',
      tags: this.videoSource.tags || [],
      channelId: this.detailChannelId,
      channelAvatarUrl: this.detailChannelAvatarUrl,
      vm: $vm,
    })
    // 宽布局：右栏固定宽（视频吃剩余空间）；竖屏/挤压态：占满剩余高度
    .width(this.isWideLayout() ? this.getInfoPanelWidthVp() : Const.WIDTH_FULL_PERCENT)
    .layoutWeight(this.isWideLayout() ? 0 : 1)
    .height(Const.HEIGHT_FULL_PERCENT)
    // 挂载/卸载转场：仅在开启界面动画的 animateTo 帧内播放（全屏进出），其余场景即时
    .transition(this.uiConfig.isAnimation
      ? TransitionEffect.asymmetric(
        TransitionEffect.OPACITY.combine(TransitionEffect.move(TransitionEdge.END)),
        TransitionEffect.OPACITY)
      : TransitionEffect.IDENTITY)
  }

  // ── 全屏/分屏/挤压铺满态的信息 sheet：CENTER 大面板，与 VideoDetails 的 BOTTOM 内层 sheet 形态错开 ──
  @Builder
  PlayerInfoSheetContent() {
    Column() {
      this.InfoPanel()
    }
    .width('100%')
    .height('100%')
  }

  @Builder
  VideoPlayerContent() {
    Stack({ alignContent: Alignment.Center }) {
      VideoPlayer({
        controller: $controller,
        vm: $vm,
        isFullLandscapeScreen: this.isFullLandscapeScreen(),
        // 强制全屏（分屏 / 挤压强制铺满）下退出全屏无意义，隐藏全屏切换按钮；
        // 仅用户手动全屏（isManualFullscreen）时保留退出入口
        showFullscreenButton: !this.isFullLandscapeScreen() || this.isManualFullscreen,
        onShowInfoPanel: () => {
          this.showInfoPanel = true;
        },
        onFullScreenClick: () => {
          // Toggle guard: 当前已是全屏 → 退出
          if (this.isFullLandscapeScreen()) {
            this.handleFullScreenExit();
            return;
          }
          this.enterImmersiveFullscreen();
        },
        onRetry: () => {
          this.retryLoadVideo();
        },
        onOpenOptionsTarget: (route: string, highlightKey?: string) => {
          this.preOptionsAuthEndpointSnap = snapshotPlaybackAuthAndEndpoint();
          this.actionHub.openOptionsTarget(route, highlightKey);
        },
        onSurfaceReady: (xc: XComponentController) => {
          // 把播放页 XComponentController 注入 PiPManager 作为 PiP 的 componentController
          PiPManager.getInstance().setComponentController(xc);
        },
        curSource: $videoSource,
        chapters: this.chapters,
        curIndex: 0,
        index: 0,
      })

      if (this.isLoading || this.videoDescriptionError || !this.videoSource.streams || this.videoSource.streams.length === 0) {
        this.VideoPlaceholder()
      }

      // 仅驻留在栈上且 surface 已被 PiP 接管时显示；handoff/restore 过渡不显示，避免闪一下
      if (this.showPipPlaceholder && this.isPageShow) {
        this.PiPPlaceholderLayer()
      }
    }
  }

  @Builder
  PiPPlaceholderLayer() {
    Stack({ alignContent: Alignment.Center }) {
      Column({ space: 12 }) {
        SymbolGlyph($r('sys.symbol.play_circle'))
          .fontSize(40)
          .fontColor([Color.White])
        Text($r('app.string.yt_pip_playing'))
          .fontColor(Color.White)
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
        Text($r('app.string.yt_pip_restore_hint'))
          .fontColor('#99FFFFFF')
          .fontSize(13)
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(Color.Black)
    .hitTestBehavior(HitTestMode.None)
  }

  build() {
    // 非沉浸：视频画面整体下移 topSafeInset，不侵入状态栏/挖孔。
    // 沉浸全屏：系统栏隐藏，视频铺满。
    // 顶部 inset 不做高度动画，避免退出全屏时「先全屏再长出黑条」。
    // 状态栏图标在播放页强制白色（WindowUtil.setPlayerStatusBarStyle）。
    // XComponent SURFACE 可能溢出布局框，视频区 clip + 顶部黑条盖住避让区。
    Stack({ alignContent: Alignment.TopStart }) {
      Column() {
        // Opaque top spacer: reserves layout space AND paints black under status bar.
        Column()
          .width(Const.WIDTH_FULL_PERCENT)
          .height(this.getTopSafeInsetVp())
          .backgroundColor(Color.Black)

        Flex({
          direction: this.isSideAdmission()
            ? FlexDirection.Row : FlexDirection.Column
        }) {
          Stack() {
            this.VideoPlayerContent()
          }
          // 横屏侧栏窗口（含全屏态）：始终保持 Row + width(0) + layoutWeight(1)，
          // 切全屏/退全屏只收放右侧 InfoPanel，不在 Row/Column 与 width 0/100% 间离散突变导致画面抽动。
          .width(this.isSideAdmission() ? 0 : Const.WIDTH_FULL_PERCENT)
          .layoutWeight(this.isSideAdmission() ? 1 : 0)
          .height(this.isFullLandscapeScreen() || this.isSideAdmission()
            ? Const.HEIGHT_FULL_PERCENT
            : this.getVideoHeightVp())
          .clip(true)

          // 沉浸/分屏铺满时不占布局，避免详情 Tab 挤占小窗口高度
          if (!this.isFullLandscapeScreen()) {
            this.InfoPanel()
          }
        }
        .width(Const.WIDTH_FULL_PERCENT)
        .layoutWeight(1)
      }
      .width(Const.WIDTH_FULL_PERCENT)
      .height(Const.HEIGHT_FULL_PERCENT)

      // Extra cover: if native surface still paints above the spacer, this opaque
      // bar sits at the very top of the page stack and masks status-bar region.
      if (!this.isImmersive() && this.getTopSafeInsetVp() > 0) {
        Column()
          .width(Const.WIDTH_FULL_PERCENT)
          .height(this.getTopSafeInsetVp())
          .backgroundColor(Color.Black)
          .hitTestBehavior(HitTestMode.None)
      }
    }
    .width(Const.WIDTH_FULL_PERCENT)
    .height(Const.HEIGHT_FULL_PERCENT)
    .backgroundColor(Color.Black)
    .clip(true)
    // 布局变化（旋转 settle/分屏/全屏进出）后补发布"手动全屏生效中"（带变化去重）
    .onAreaChange(() => {
      this.publishFullscreenState();
    })
    // 全屏/分屏/挤压铺满态：信息面板以 CENTER sheet 打开（入口在播放器菜单"视频信息"）
    .bindSheet($$this.showInfoPanel, this.PlayerInfoSheetContent(), {
      detents: [SheetSize.LARGE],
      dragBar: true,
      preferType: SheetType.CENTER,
      // 关闭 sheet 自带的右上角关闭按钮：全屏态下它会与面板顶部 Tab 栏重叠，
      // 关闭交互由拖拽条（dragBar）和点击空白处承担
      showClose: false,
      radius: LengthMetrics.vp(32)
    })
  }
}
