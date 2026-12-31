import { AppLog } from '../common/AppLog';
import { customAnimationUtil } from '../common/AnimationUtil';
import window from '@ohos.window';
import common from '@ohos.app.ability.common';
import { i18n } from '@kit.LocalizationKit';
import { preferences } from '@kit.ArkData';
import { fileIo as fs } from '@kit.CoreFileKit';
import type { BusinessError } from '@kit.BasicServicesKit';
import { deviceInfo, SuppressWarnings, SuppressWarningsType } from '@kit.BasicServicesKit';
import { util } from '@kit.ArkTS';
import { ActionHub, ActionHubEvent } from '../common/ActionHub';
import { AuthSessionManager, ChallengeCookies, CHALLENGE_COOKIE_STORAGE_NAME, SearchChannelItem,
  SearchPlaylistItem, YoutubeJavaScriptPlayerManager, YOUTUBE_COOKIE_STORAGE_NAME, AUTH_STORAGE_NAME } from 'youtube_core';
import { VideoItem } from 'youtube_core';
import { SubscriptionUser } from '../common/SubscriptionModel';
import { LocalStore } from '../common/LocalStore';
import { PreferencesStore } from '../common/PreferencesStore';
import { TranslationService } from '../common/TranslationService';
import { SettingsRuntime } from '../common/SettingsRuntime';
import { AppDataEpoch } from '../common/AppDataEpoch';
import { PlaylistItem, StoredLocalQueue } from '../common/PlaylistModel';
import { WatchHistoryItem, WatchHistoryStore } from '../common/WatchHistoryStore';
import { LocalMediaProgressStore } from '../common/LocalMediaProgressStore';
import { DownloadManager, DownloadTask } from '../common/DownloadManager';
import { LocalMediaStore } from '../common/LocalMediaStore';
import { SearchHistoryStore } from '../common/SearchHistoryStore';
import { AppLogStore } from '../common/AppLogStore';
import { LocalMediaProxy, PlaybackState, PlayerState, PlayerModel } from 'mediaservice';
import { DownloadDialog, DownloadSelection, buildDownloadTaskFromSelection } from '../features/player/components/DownloadDialog';
import { DownloadPrepareDialog } from '../common/components/DownloadPrepareDialog';
import { SearchPage, SearchPageLaunchParams } from '../features/search/SearchPage';
import { SubscriptionManagePage } from '../features/subscription/SubscriptionManagePage';
import { SubscriptionFeedPage } from '../features/subscription/SubscriptionFeedPage';
import { SubscriptionFeedStore } from '../common/SubscriptionFeedStore';
import { SubscriptionScrollCoordinator } from '../features/subscription/SubscriptionScrollCoordinator';
import { FavoritesScrollCoordinator } from '../features/favorites/FavoritesScrollCoordinator';
import { LocalScrollCoordinator } from '../features/local/LocalScrollCoordinator';
import { FavoritesPage } from '../features/favorites/FavoritesPage';
import { LocalPage } from '../features/local/LocalPage';
import { UserPage } from '../features/user/UserPage';
import { PlaylistDetailPage } from '../features/playlist/PlaylistDetailPage';
import { VideoPlayerPage } from '../features/player/PlayerPage';
import { ShortsPage } from '../features/shorts/ShortsPage';
import { ShortsFeedService } from '../features/shorts/ShortsFeedService';
import { PlayerPresentation } from '../common/PlayerPresentation';
import { SabrPoTokenWebRuntime } from '../features/player/SabrPoTokenWebRuntime';
import { YouTubePlayService } from '../features/player/YouTubePlayService';
import { AuthStateHelper } from '../common/AuthStateHelper';
import { sharePlainText } from '../common/utils/ShareUtil';
import { LanguageManager } from '../common/LanguageManager';
import { FeedServiceProvider } from '../common/FeedServiceProvider';
import { YoutubeData } from '../common/model/SupportedCountry';
import { HomeTabContent, HomeTabController } from '../features/home/HomeTabContent';
import { OptionsSheetActions, OptionsSheetHost } from '../features/options/OptionsSheetHost';
import { COLOR_PRESETS, ThemeManager } from '../common/ThemeManager';
import { HelpGuidePage, PREF_HELP_GUIDE_SEEN } from '../features/help/HelpGuidePage';
import { NetworkProxyConfig } from '../common/NetworkProxyConfig';
import { LanguagePickerItem } from '../common/components/LanguagePickerDialog';
import {
  BlurStrategy,
  HdsBarStyle,
  HdsNavigation,
  HdsNavDestination,
  HdsTabs,
  HdsTabsController,
  HdsTabsFloatingStyle,
  hdsMaterial,
  HdsNavigationTitleMode,
  SystemMaterialParams
} from '@kit.UIDesignKit';
import { MediaThumb } from '../common/components/MediaThumb';
import { TipsDialog, curves, LengthMetrics, SymbolGlyphModifier } from '@kit.ArkUI';
import { UIConfig, YourtubeDarkMode } from '../common/AppState';
import { ColorModeManager } from '../common/ColorModeManager';
import { buildTitleMenu, buildYourTubeTitleBar } from '../common/components/HdsTitleBar';
import { MaterialUtil } from '../common/utils/MaterialUtil';
import { PlaybackConfig } from '../common/PlaybackConfig';
import { ExperimentalConfig } from '../common/experimental/ExperimentalConfig';
import { SponsorBlockSkipper } from '../common/experimental/SponsorBlockSkipper';
import { SponsorBlockClient } from '../common/experimental/SponsorBlockClient';
import { DeArrowClient } from '../common/experimental/DeArrowClient';
import { AiListStore } from '../common/experimental/AiListStore';
import { UpdateChecker } from '../common/UpdateChecker';
import {
  markStartupUpdatePrompted,
  resetStartupUpdatePrompted,
  shouldPromptStartupUpdate,
  showUpdateAvailableDialog
} from '../common/UpdatePrompt';
import { LlmTranslateConfig } from '../common/LlmTranslateConfig';
import { SubtitleTranslationService } from '../features/player/translate/SubtitleTranslationService';
import { AsrModelManager } from '../features/player/asr/AsrModelManager';
import { AsrLiveCaptionService } from '../features/player/asr/AsrLiveCaptionService';
import { PlayerSession } from '../common/PlayerSession';
import { PiPManager } from '../features/player/pip/PiPManager';
import { PlayQueueManager, QueueSourceType, PlayQueueSourceHint } from '../features/player/PlayQueueManager';
import {
  PlaybackContinuationRestoreRequest,
  PlaybackContinuationService
} from '../features/player/PlaybackContinuationService';
import { PlaybackRestoreGuard } from '../common/PlaybackRestoreGuard';

const logger = AppLog.getInstance('Index');
const DOWNLOAD_CONCURRENCY_VALUES: number[] = [1, 2, 3, 4];
/** Preferences: user chose not to show Secure Shield (坚盾) JIT warning again. */
const PREF_SECURE_SHIELD_DONT_SHOW: string = 'cfg_secureShieldDontShow';


@Entry
@Component
@Preview
@SuppressWarnings({ rules: [SuppressWarningsType.SYSCAP] })
struct Index {
  @Provide('safeAreaTop') safeAreaTop: number = 0;
  @Provide('safeAreaBottom') safeAreaBottom: number = 0;
  @State topSafeHeight: number = 0;
  @State bottomSafeHeight: number = 0;
  @State naviIndicatorHeight: number = 0;
  @State activeTabIndex: number = 0;
  @State navPathStack: NavPathStack = new NavPathStack();
  private tabsController: HdsTabsController = new HdsTabsController();
  @State selectedVideo: VideoItem | null = null;
  @StorageLink('uiConfig') uiConfig: UIConfig = new UIConfig();
  @StorageProp('startupUpdatePromptAt') @Watch('onStartupUpdatePrompt') startupUpdatePromptAt: number = 0;
  @StorageLink('playbackConfig') playbackConfig: PlaybackConfig = new PlaybackConfig();
  @StorageLink('pendingPlaybackContinuation') @Watch('onPendingContinuationChanged') pendingPlaybackContinuation: string = '';
  @Provide('actionHub') actionHub: ActionHub = new ActionHub();
  @State showOptions: boolean = false;
  /** 首次启动帮助引导全屏覆盖层（cfg_help_seen 未读时显示） */
  @State showHelpGuide: boolean = false;
  @State selectedLanguageCode: string = LanguageManager.DEFAULT_LANGUAGE;
  @State systemLanguageCode: string = LanguageManager.LANGUAGE_EN_LATN;
  /** 首页 tab 的 feed 重置/滚动句柄宿主（实现由 HomeTabContent 挂载时注册） */
  private homeTabController: HomeTabController = new HomeTabController();
  /** 短视频 tab 的 feed 重置/滚动句柄宿主 */
  private shortsTabController: HomeTabController = new HomeTabController();
  private shortsTabLoaded: boolean = false;
  /** Options sheet 栈清理动作（实现由 OptionsSheetHost 挂载时注册） */
  private optionsSheetActions: OptionsSheetActions = new OptionsSheetActions();

  @StorageProp('themePrimaryColor') themePrimary: string = COLOR_PRESETS[0].primary;
  @StorageProp('immersiveMaterialLevel') @Watch('onImmersiveMaterialLevelChanged') immersiveMaterialLevel: string = 'adaptive';
  // 沉浸光感材质效果（首页标题栏 + HdsTabs 底栏共用）。
  // 在 aboutToAppear 里通过 MaterialUtil 检测设备能力后注入；
  // 不支持的设备为 undefined，调用方走降级路径。
  @State immersiveMaterialEffect: SystemMaterialParams | undefined = undefined;

  private onImmersiveMaterialLevelChanged(): void {
    this.immersiveMaterialEffect = MaterialUtil.getSystemMaterialEffect(this.immersiveMaterialLevel);
  }
  // 视频播放器状态
  @State isPlayerFullLandscapeScreen: boolean = false;
  @State isRepliesOpen: boolean = false;
  /** 仅音频后台迷你栏状态（严格与 PiP 互斥，仅 phone/tablet/2in1 生效） */
  @StorageProp('isMiniBarActive') @Watch('onMiniBarActiveChanged') isMiniBarActive: boolean = false;
  @StorageProp('isPiPActive') isPiPActive: boolean = false;
  @StorageProp('isPipHandoffPending') isPipHandoffPending: boolean = false;
  @StorageProp('isPipRestoring') isPipRestoring: boolean = false;
  @StorageProp('playerPageVisible') isPlayerPageVisible: boolean = false;
  @StorageProp('selectedVideo') activeSessionVideo: VideoItem | null = null;
  @State private miniBarIsPlaying: boolean = false;
  @State private miniBarExpanded: boolean = false;
  @State private miniBarPlayTrigger: number = -1;
  private readonly miniBarPlaySymbolEffect: ReplaceSymbolEffect =
    new ReplaceSymbolEffect(EffectScope.WHOLE, ReplaceEffectType.CROSS_FADE);
  private miniBarPlaybackListener = (state: PlaybackState): void => {
    this.miniBarIsPlaying = state.isPlaying;
  };
  private miniBarSubscribedController: object | null = null;

  private syncMiniBarPlaybackSubscription(): void {
    const ctrl = PlayerSession.getInstance().controller;
    if (this.miniBarSubscribedController !== ctrl) {
      this.miniBarSubscribedController = ctrl;
      ctrl.subscribePlaybackState(this.miniBarPlaybackListener);
    }
    this.miniBarIsPlaying = ctrl.getPlaybackState().isPlaying;
  }

  private onMiniBarActiveChanged(): void {
    if (this.isMiniBarActive) {
      this.syncMiniBarPlaybackSubscription();
    } else {
      this.miniBarExpanded = false;
    }
  }

  private shouldShowMiniBar(): boolean {
    if (!MaterialUtil.isHandednessAdaptiveDevice()) {
      return false;
    }
    if (!this.isMiniBarActive || this.isPiPActive || this.isPipHandoffPending
      || this.isPipRestoring || this.isPlayerPageVisible) {
      return false;
    }
    return this.activeSessionVideo !== null || PlayerSession.getInstance().currentVideo !== null;
  }

  private getMiniBarVideo(): VideoItem | null {
    return this.activeSessionVideo ?? PlayerSession.getInstance().currentVideo;
  }

  private resumeFromMiniBar(): void {
    const session = PlayerSession.getInstance();
    const targetVideo = this.getMiniBarVideo();
    if (!session.isMiniBarActive || !targetVideo) {
      session.exitMiniBarMode();
      return;
    }
    AppStorage.setOrCreate('selectedVideo', targetVideo);
    const names = this.navPathStack.getAllPathName();
    if (names.indexOf('PlayerPage') >= 0) {
      this.navPathStack.moveToTop('PlayerPage');
    } else {
      this.navPathStack.pushPath({ name: 'PlayerPage' });
    }
  }

  private onMiniBarCoverTap(): void {
    if (!this.miniBarExpanded) {
      if (MaterialUtil.isHandednessAdaptiveDevice()
        && canIUse('SystemCapability.UIDesign.HDSComponent.Core')) {
        this.tabsController.applyMiniBarStyle(HdsBarStyle.EXPAND);
      }
      return;
    }
    this.resumeFromMiniBar();
  }

  @Builder
  AudioMiniBarBuilder() {
    Row({ space: 8 }) {
      Stack({ alignContent: Alignment.Center }) {
        MediaThumb({
          imageUrl: this.getMiniBarVideo()?.thumbnailUrl ?? '',
          placeholderColor: this.getMiniBarVideo()?.thumbnailColor ?? '',
          widthVp: 40,
          heightVp: 40,
          borderRadiusVp: 20,
          useCoverBackdrop: true
        })
      }
      .width(44)
      .height(44)
      .margin({ left: 4 })
      .flexShrink(0)
      .onClick(() => {
        this.onMiniBarCoverTap();
      })

      Column({ space: 2 }) {
        Text(this.getMiniBarVideo()?.title ?? '')
          .fontSize(13)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.yourtube_text_primary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        if ((this.getMiniBarVideo()?.author ?? '').length > 0) {
          Text(this.getMiniBarVideo()?.author ?? '')
            .fontSize(11)
            .fontColor($r('app.color.yourtube_text_secondary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)
      .onClick(() => {
        this.resumeFromMiniBar();
      })

      Stack({ alignContent: Alignment.Center }) {
        SymbolGlyph(this.miniBarIsPlaying ? $r('sys.symbol.pause') : $r('sys.symbol.play_fill'))
          .fontSize(20)
          .fontColor([$r('app.color.yourtube_text_primary')])
          .symbolEffect(
            this.miniBarPlaySymbolEffect,
            this.uiConfig.isAnimation ? this.miniBarPlayTrigger : -1
          )
      }
      .width(36)
      .height(36)
      .borderRadius(18)
      .flexShrink(0)
      .accessibilityText($r('app.string.yt_action_audio_only_play'))
      .onClick(() => {
        if (this.uiConfig.isAnimation) {
          this.miniBarPlayTrigger += 1;
        }
        const ctrl = PlayerSession.getInstance().controller;
        if (ctrl.getPlaybackState().isPlaying) {
          ctrl.syncPause();
        } else {
          ctrl.syncPlay();
        }
      })

      Stack({ alignContent: Alignment.Center }) {
        SymbolGlyph($r('sys.symbol.xmark'))
          .fontSize(15)
          .fontColor([$r('app.color.yourtube_text_secondary')])
      }
      .width(32)
      .height(32)
      .borderRadius(16)
      .margin({ right: 6 })
      .flexShrink(0)
      .accessibilityText($r('app.string.yt_action_close'))
      .onClick(() => {
        PlayerSession.getInstance().stopPlayback();
      })
    }
    .width('100%')
    .height(52)
    .alignItems(VerticalAlign.Center)
    .onAreaChange((_oldArea: Area, newArea: Area) => {
      this.miniBarExpanded = Number(newArea.width) >= 120;
    })
  }
  /** Monotonic sequence guard against concurrent/double-tap openVideoDetail() calls across async awaits. */
  private openVideoSeq: number = 0;
  /** Re-entrancy guard while back-key PiP init/startPiP() is in flight. */
  private pipStartInFlight: boolean = false;

  // 语言与地区选项数据
  @State private appLangItems: LanguagePickerItem[] = [];
  @State private contentLangItems: LanguagePickerItem[] = [];
  @State private contentCountryItems: LanguagePickerItem[] = [];

  // 三个 picker 的对话框控制器
  private appLangDialogCtrl: CustomDialogController | null = null;
  private contentLangDialogCtrl: CustomDialogController | null = null;
  private contentCountryDialogCtrl: CustomDialogController | null = null;
  // 坚盾守护模式提示（JIT 禁用 → 本地 JSVM 不可用，走远端解密）
  private secureShieldDialogCtrl: CustomDialogController | null = null;
  private secureShieldDontShowAgain: boolean = false;

  private buildPickerItems(): void {
    const followSystem = getContext().resourceManager.getStringSync($r('app.string.yt_lang_follow_system').id);

    // App UI 语言 - 使用固定的原生名称，不依赖当前 UI 语言进行翻译
    const appCodes = ['default', 'zh-Hans', 'zh-HK', 'zh-TW', 'en-Latn', 'ru', 'de', 'fr', 'es', 'ar', 'ja', 'ko', 'pt-BR', 'it'];
    this.appLangItems = appCodes.map((code: string): LanguagePickerItem => {
      if (code === 'default') {
        return new LanguagePickerItem('default', followSystem, followSystem);
      }
      let native = code;
      // 使用语言自己的原生名称，而不是翻译成当前 UI 语言
      if (code === 'zh-Hans') {
        native = '简体中文';
      } else if (code === 'zh-HK') {
        native = '繁體中文（香港）';
      } else if (code === 'zh-TW') {
        native = '繁體中文（台灣）';
      } else if (code === 'en-Latn') {
        native = 'English';
      } else if (code === 'ru') {
        native = 'Русский';
      } else if (code === 'de') {
        native = 'Deutsch';
      } else if (code === 'fr') {
        native = 'Français';
      } else if (code === 'es') {
        native = 'Español';
      } else if (code === 'ar') {
        native = 'العربية';
      } else if (code === 'ja') {
        native = '日本語';
      } else if (code === 'ko') {
        native = '한국어';
      } else if (code === 'pt-BR') {
        native = 'Português (Brasil)';
      } else if (code === 'it') {
        native = 'Italiano';
      } else {
        try { native = i18n.System.getDisplayLanguage(code, code.split('-')[0]); } catch (_e) {}
      }
      // localized 和 native 使用相同的值，避免依赖当前语言重新翻译
      return new LanguagePickerItem(code, native, native);
    });

    // 内容语言（YouTube SUPPORTED_LANGUAGES）- 使用固定名称
    const defaultLangItem: LanguagePickerItem = new LanguagePickerItem('default', followSystem, followSystem);
    const langMapped: LanguagePickerItem[] = YoutubeData.SUPPORTED_LANGUAGES.map((l): LanguagePickerItem => {
      const code = l.getLanguageCode();
      let native = code;
      // 使用固定的语言名称，避免翻译
      if (code === 'zh-CN') {
        native = '简体中文';
      } else if (code === 'zh-HK') {
        native = '繁體中文（香港）';
      } else if (code === 'zh-TW') {
        native = '繁體中文（台灣）';
      } else {
        // 使用语言自己的原生名称
        try { native = i18n.System.getDisplayLanguage(code, code.split('-')[0]); } catch (_e) {}
      }
      return new LanguagePickerItem(code, native, native);
    });
    this.contentLangItems = [defaultLangItem].concat(langMapped);

    // 内容地区（YouTube SUPPORTED_COUNTRIES）- 使用英文名称
    const defaultCountryItem: LanguagePickerItem = new LanguagePickerItem('default', followSystem, followSystem);
    const countryMapped: LanguagePickerItem[] = YoutubeData.SUPPORTED_COUNTRIES.map((c): LanguagePickerItem => {
      const code = c.getCountryCode();
      let native = code;
      // 使用英文的国家名称，避免依赖当前语言翻译
      try { native = i18n.System.getDisplayCountry(code, 'en'); } catch (_e) {}
      return new LanguagePickerItem(code, native, native);
    });
    this.contentCountryItems = [defaultCountryItem].concat(countryMapped);
  }

  /**
   * 就地修改 UIConfig 并持久化。
   *
   * <p>UIConfig 是 `@Observed` + `@Track` 的响应式对象：直接改字段就会让
   * 读该字段的组件重绘，**不需要** clone + 整体替换。旧写法（clone 出新
   * 对象再赋值）有两个坑：clone 逐字段手抄，**漏抄的字段会被静默重置**；
   * 整体替换会让整棵子树重渲染，开关的动画被重启（表现为"打开又关闭"）。
   */
  private updateUiConfig(mutator: (cfg: UIConfig) => void): void {
    const prevSubLang = this.uiConfig.subtitleTranslateLanguage;
    const prevTransLang = this.uiConfig.translationLanguage;
    const prevUserLang = this.uiConfig.userLanguage;
    mutator(this.uiConfig);
    this.applyAndSaveConfig(this.uiConfig);
    if (this.uiConfig.subtitleTranslateLanguage !== prevSubLang
      || this.uiConfig.translationLanguage !== prevTransLang
      || this.uiConfig.userLanguage !== prevUserLang) {
      TranslationService.clearCache();
      const hostContext = this.getUIContext()?.getHostContext() as common.UIAbilityContext | undefined;
      if (hostContext) {
        YouTubePlayService.getInstance(hostContext).clearPrefetchCache();
      }
      PlayerSession.getInstance().refreshAutoTranslatedSubtitleTracks();
    }
  }

  private updatePlaybackConfig(mutator: (cfg: PlaybackConfig) => void): void {
    mutator(this.playbackConfig);
    this.savePlaybackConfig(this.playbackConfig);
  }

  /** 实验性功能配置：就地改字段 → 落盘 → 让正在播放的 SponsorBlock 立即生效。 */
  private updateExperimentalConfig(mutator: (cfg: ExperimentalConfig) => void): void {
    const cfg = AppStorage.get<ExperimentalConfig>('experimentalConfig') ?? new ExperimentalConfig();
    mutator(cfg);
    cfg.saveToPreferences();
    const session = PlayerSession.getInstance();
    const skipper = SponsorBlockSkipper.getInstance();
    if (session.currentVideo && session.controller.isActive()) {
      skipper.reconnect(session.controller, session.currentVideo);
    } else {
      skipper.onPlaybackStopped();
    }
    AiListStore.getInstance().syncIfNeeded();
  }

  /** 播放端点变更：应用 per-state 配置、重置身份/pot 缓存、清 prefetch（旧端点抓的流 URL 不可复用）。 */
  private onPlayerClientChanged(guest: string, auth: string): void {
    AuthStateHelper.applyPlayerClientConfig(guest, auth);
    const hostContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
    if (hostContext) {
      YouTubePlayService.getInstance(hostContext).clearPrefetchCache();
    }
  }

  /** 持久化到 Preferences（配置对象本身已是响应式的，这里只落盘）。 */
  private applyAndSaveConfig(next: UIConfig): void {
    UIConfig.saveToPreferences(next);
    DownloadManager.getInstance().refreshTaskPool();
  }

  /** 恢复默认配置；登录凭据保存在独立数据库中，不受这里影响。 */
  private applyDefaultConfigs(): void {
    // 1. 重置 UIConfig 为默认值
    const defaultUiConfig = new UIConfig();
    this.uiConfig = defaultUiConfig;
    UIConfig.saveToPreferences(defaultUiConfig);
    ThemeManager.apply(defaultUiConfig.colorPreset);
    MaterialUtil.setPreferredLevel(defaultUiConfig.immersiveMaterialLevel);

    // 2. 重置 PlaybackConfig 为默认值
    const defaultPlaybackConfig = new PlaybackConfig();
    this.playbackConfig = defaultPlaybackConfig;
    PlaybackConfig.saveToPreferences(defaultPlaybackConfig);
    AppStorage.setOrCreate('autoPlayQueue', defaultPlaybackConfig.autoPlayNext);
    DownloadManager.getInstance().refreshTaskPool();

    // 2.1 实验性功能默认全部关闭，并停止正在生效的跳过/缓存
    const defaultExperimentalConfig = new ExperimentalConfig();
    defaultExperimentalConfig.saveToPreferences();
    AppStorage.setOrCreate('experimentalConfig', defaultExperimentalConfig);
    SponsorBlockSkipper.getInstance().onPlaybackStopped();
    SponsorBlockClient.getInstance().clearCache();
    DeArrowClient.getInstance().clearCache();
    AiListStore.getInstance().clear();

    // 播放端点恢复默认（visionos/tv_downgraded）并使身份/pot 缓存失效
    AuthStateHelper.applyPlayerClientConfig(defaultPlaybackConfig.guestPlayerClient, defaultPlaybackConfig.authPlayerClient);

    // 3. 重置网络代理
    const defaultProxy = NetworkProxyConfig.resetToDefault();
    AppStorage.setOrCreate('networkProxyConfig', defaultProxy);

    // 4. 下次启动重新显示引导
    PreferencesStore.setString(PREF_HELP_GUIDE_SEEN, 'false');
    // 更新提示去重也复位：恢复默认后同一版本可以再次提示
    resetStartupUpdatePrompted();
    // 订阅信息流快速模式与安全提示弹窗也是独立 Preferences 键，一并复位
    PreferencesStore.setString('cfg_feed_fast_mode', 'false');
    PreferencesStore.setString(PREF_SECURE_SHIELD_DONT_SHOW, 'false');
    // AI 字幕翻译配置（含 apiKey）复位；翻译缓存不属于配置，保留
    LlmTranslateConfig.reset();

    // 5. 应用深色模式
    Promise.resolve().then(() => {
      const colorMode = ColorModeManager.resolveMode(defaultUiConfig.darkMode);
      AppStorage.setOrCreate('currentColorMode', colorMode);
      const uiContext = this.getUIContext();
      const hostContext = uiContext?.getHostContext() as common.UIAbilityContext;
      if (hostContext) {
        hostContext.getApplicationContext().setColorMode(colorMode);
        ColorModeManager.publishEffectiveColorMode(hostContext, defaultUiConfig.darkMode);
      }
    });

  }

  /** 恢复所有配置为默认值 */
  private async runRecovery(clearData: boolean): Promise<void> {
    let lease = -1;
    try {
      lease = AppDataEpoch.beginRecovery();
      if (clearData) await this.clearAllAppData();
      else await this.resetAllConfigs();
    } catch (e) {
      logger.error(`Data recovery failed clearData=${clearData}: ${(e as Error).message}`);
      this.getUIContext().getPromptAction().showToast({ message: $r('app.string.yt_recovery_failed'), duration: 3000 });
    } finally {
      if (lease >= 0) AppDataEpoch.finishRecovery(lease);
    }
  }

  private async resetAllConfigs(): Promise<void> {
    this.applyDefaultConfigs();
    TranslationService.clearCache();
    ShortsFeedService.getInstance().invalidate('reset_configs');
    await PreferencesStore.flushPending();
    await SettingsRuntime.applyPersisted();
    this.getUIContext().getPromptAction().showToast({
      message: $r('app.string.yt_toast_reset_settings_done'),
      duration: 2000
    });
    logger.info('All configs reset to default');
  }

  /** 清除应用全部数据 */
  private async clearAllAppData(): Promise<void> {
    PlayerSession.getInstance().stopPlayback();
    PlayQueueManager.getInstance().clear();
    // 1. 停止本地媒体代理服务器
    LocalMediaProxy.stopAll();

    // 2. 清除登录状态（独立的 Preferences 数据库 + ArkWeb cookie 存储）
    AuthSessionManager.getInstance()?.signOut();
    AuthStateHelper.clearWebViewCookies('clear-all-data');
    AuthStateHelper.refresh();
    this.refreshHomeAfterAuthChange();

    // 3. 清除所有 Preferences 数据库
    await PreferencesStore.clearAll();
    const hostContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
    if (hostContext) {
      try {
        const cookiePrefs = preferences.getPreferencesSync(hostContext, { name: YOUTUBE_COOKIE_STORAGE_NAME });
        cookiePrefs.clearSync();
        await cookiePrefs.flush();
      } catch (e) {
        logger.warn('Failed to clear cookie preferences:', JSON.stringify(e));
        throw new Error('Cookie storage could not be cleared');
      }
      // prefs 清除够不到 extractor 持有的内存 cookie jar，同步清内存网络状态
      YouTubePlayService.getInstance(hostContext).resetNetworkState();
      ChallengeCookies.clear();
      try {
        const challengePrefs = preferences.getPreferencesSync(hostContext, { name: CHALLENGE_COOKIE_STORAGE_NAME });
        challengePrefs.clearSync();
        await challengePrefs.flush();
      } catch (e) {
        logger.warn('Failed to clear challenge cookie preferences:', JSON.stringify(e));
      }
      try {
        const authPrefs = preferences.getPreferencesSync(hostContext, { name: AUTH_STORAGE_NAME });
        authPrefs.clearSync();
        await authPrefs.flush();
      } catch (e) {
        logger.warn('Failed to clear auth preferences:', JSON.stringify(e));
        throw new Error('Account storage could not be cleared');
      }
    }

    // 4. 清理下载临时文件
    if (hostContext) {
      try {
        const tempDir = hostContext.tempDir;
        if (tempDir && fs.accessSync(tempDir)) {
          const files = fs.listFileSync(tempDir);
          for (const f of files) {
            const filePath = tempDir + '/' + f;
            try {
              if (fs.accessSync(filePath)) {
                fs.unlinkSync(filePath);
              }
            } catch (_e) {
              // 忽略单个文件删除错误
            }
          }
        }
      } catch (e) {
        logger.warn('Failed to clean temp dir:', JSON.stringify(e));
      }

      // Cache data is disposable. Preserve filesDir/downloads: downloaded media
      // belongs to the user and intentionally survives "clear all app data".
      try {
        const cacheDir = hostContext.cacheDir;
        if (cacheDir && fs.accessSync(cacheDir)) {
          const files = fs.listFileSync(cacheDir);
          for (const f of files) {
            if (/^thumb_.*\.jpg$/.test(f)) {
              try { fs.unlinkSync(cacheDir + '/' + f); } catch (_e) {}
            }
          }
        }
      } catch (e) {
        logger.warn('Failed to clean thumbnail cache:', JSON.stringify(e));
      }
      YoutubeJavaScriptPlayerManager.clearPersistentCache()
        .catch((e: Error) => logger.warn(`Failed to clear cipher cache: ${e.message || e}`));
      // AI 字幕翻译：磁盘缓存（cacheDir/ai_subtitle）+ 内存缓存
      SubtitleTranslationService.clearPersistentCache();
      // 端侧 ASR：识别模型（filesDir/asr_models）+ 识别缓存
      AsrModelManager.clearAll();
      AsrLiveCaptionService.clearCaches();
    }

    // 5. 重置内存中的状态为默认值
    const defaultUiConfig = new UIConfig();
    this.uiConfig = defaultUiConfig;
    const defaultPlaybackConfig = new PlaybackConfig();
    this.playbackConfig = defaultPlaybackConfig;
    AppStorage.setOrCreate('autoPlayQueue', defaultPlaybackConfig.autoPlayNext);
    const defaultExperimentalConfig = new ExperimentalConfig();
    defaultExperimentalConfig.saveToPreferences();
    AppStorage.setOrCreate('experimentalConfig', defaultExperimentalConfig);
    SponsorBlockSkipper.getInstance().onPlaybackStopped();
    SponsorBlockClient.getInstance().clearCache();
    DeArrowClient.getInstance().clearCache();
    AiListStore.getInstance().clear();
    const defaultProxy = NetworkProxyConfig.resetToDefault();
    AppStorage.setOrCreate('networkProxyConfig', defaultProxy);
    ShortsFeedService.getInstance().invalidate('clear_all_data');

    AuthStateHelper.applyPlayerClientConfig(defaultPlaybackConfig.guestPlayerClient, defaultPlaybackConfig.authPlayerClient);

    // 6. 清空各业务数据
    AppStorage.setOrCreate<SubscriptionUser[]>('subscriptions', []);
    SubscriptionFeedStore.clear();
    AppStorage.setOrCreate<VideoItem[]>('favorites', []);
    AppStorage.setOrCreate<PlaylistItem[]>('playlists', []);
    AppStorage.setOrCreate<StoredLocalQueue[]>('localQueues', []);
    WatchHistoryStore.clear();
    LocalMediaProgressStore.clearAll();
    // 用户明确要求「清除应用全部数据」同时删除已下载视频与本地导入文件。
    await DownloadManager.getInstance().clearAllTasksAndFiles();
    await LocalMediaStore.clearAll();
    SearchHistoryStore.clearSearchHistory();
    AppLogStore.clear();

    // 7. 应用深色模式（恢复默认）
    Promise.resolve().then(() => {
      const colorMode = ColorModeManager.resolveMode(defaultUiConfig.darkMode);
      AppStorage.setOrCreate('currentColorMode', colorMode);
      if (hostContext) {
        hostContext.getApplicationContext().setColorMode(colorMode);
        ColorModeManager.publishEffectiveColorMode(hostContext, defaultUiConfig.darkMode);
      }
    });

    // 8. 提示用户
    TranslationService.clearCache();
    await PreferencesStore.flushPending();
    await SettingsRuntime.applyPersisted();
    this.getUIContext().getPromptAction().showToast({
      message: $r('app.string.yt_toast_clear_all_data_done'),
      duration: 2000
    });
    logger.info('All app data cleared');

    // 9. 延迟 3 秒后退出应用
    setTimeout(() => {
      const uiContext = this.getUIContext();
      const ctx = uiContext?.getHostContext() as common.UIAbilityContext;
      if (ctx) {
        ctx.terminateSelf();
      }
    }, 3000);
  }

  //@Provider backPressedDispatcher: BackPressedDispatcher = new BackPressedDispatcher()

  private onStartupUpdatePrompt(): void {
    this.tryPromptStartupUpdate();
  }

  /** 启动静默检查发现新版本时弹一次（同一版本只提示一次）。 */
  private tryPromptStartupUpdate(): void {
    if (!this.uiConfig.checkGithubUpdates || !this.uiConfig.checkUpdatesOnStartup) {
      return;
    }
    const result = UpdateChecker.getLastResult();
    if (!result || !shouldPromptStartupUpdate(result)) {
      return;
    }
    markStartupUpdatePrompted(result);
    logger.info(`startup update prompt version=${result.remoteVersionName} `
      + `code=${result.remoteVersionCode}`);
    showUpdateAvailableDialog(this.getUIContext(), result);
  }

  onPageShow(): void {
    this.dismissRestoredPlayerPage();
  }

  /**
   * 清理系统还原出来的残留播放页。
   *
   * setRestoreEnabled(true) 让系统连页面栈一起还原：保存时刻栈里的播放页会被带回来，
   * 而我们自己的续播 payload 已经有「显式停止」守卫拦截，页面栈这一路没有 —— 结果就是
   * 用户主动退出应用后再打开，仍然会跳回之前那个视频（而且是个点不动的空播放页）。
   *
   * 判据收紧到「本进程还没打开过任何视频 + 会话空闲」才弹，避免误踢用户正在看的页面：
   * 在播放页按停止后 selectedVideo 仍在 AppStorage 里，不会命中。
   */
  private dismissRestoredPlayerPage(): void {
    if (!PlaybackRestoreGuard.isExplicitlyStopped()) {
      return;
    }
    if (AppStorage.get<VideoItem>('selectedVideo')) {
      return;
    }
    const session = PlayerSession.getInstance();
    if (session.hasInFlightPlayback || session.currentVideo) {
      return;
    }
    const names = this.navPathStack.getAllPathName();
    if (names.indexOf('PlayerPage') < 0) {
      return;
    }
    const removed = this.navPathStack.removeByName('PlayerPage');
    logger.info(`dismissed ${removed} restored PlayerPage(s): user explicitly stopped playback`);
  }

  aboutToAppear() {
    this.ensureStores();
    setTimeout(() => this.tryPromptStartupUpdate(), 1000);
    // 重启对账：从持久化索引恢复已完成下载条目（文件缺失的条目自动丢弃）。
    DownloadManager.getInstance().restoreTasks();
    // 本地导入库独立索引：文件缺失的条目启动时丢弃。
    LocalMediaStore.restore();
    this.buildPickerItems();
    // 默认首页：Options「启动时进入订阅」→ 首帧后切到订阅 tab（0=首页，1=短视频，2=订阅）。
    if (PreferencesStore.getString('cfg_default_home_tab', 'home') === 'subs') {
      logger.info('default home tab = subscriptions, switching after first layout');
      setTimeout(() => {
        this.switchRootTab(2);
      }, 60);
    }
    // 首次启动帮助引导：只看 cfg_help_seen 持久化变量，与是否首次安装无关。
    // 延迟到首帧之后置位：aboutToAppear 里同步置 true 时 bindContentCover 可能不弹出。
    if (PreferencesStore.getString(PREF_HELP_GUIDE_SEEN, 'false') !== 'true') {
      logger.info('help guide unseen, scheduling first-launch cover');
      setTimeout(() => {
        this.showHelpGuide = true;
      }, 500);
    }
    this.initLanguageSettings();
    this.bindActionHub();
    // 沉浸光感能力检测：按用户档位注入，不支持的设备返回 undefined（让 HdsTabs / titleBar 走默认渲染）
    MaterialUtil.setPreferredLevel(this.uiConfig.immersiveMaterialLevel);
    this.immersiveMaterialEffect = MaterialUtil.getSystemMaterialEffect(this.uiConfig.immersiveMaterialLevel);
    this.syncMiniBarPlaybackSubscription();
    // PiP 恢复：不手动 push 播放页。系统经 navigationId 自动还原出一个播放页，
    // 新页面 XComponent onLoad 会把新 surfaceId 透传给引擎，由 native 运行时把 mpv
    // 重定向到新 surface（见 player_napi SetVideoSurfaceId 的 surface-redirect 分支）。
    // 之前这里再 pushPath 一个 PlayerPage，与系统还原的那个叠加 => 栈里出现两个播放页
    // （上层黑屏、返回后露出下层），故移除。
    PiPManager.getInstance().onPipRestore = () => {
      logger.info('onPipRestore: rely on system navigationId restore, no manual push');
    };
    const uiContext = this.getUIContext();
    const hostContext = uiContext?.getHostContext() as common.UIAbilityContext;
    if (!hostContext) {
      return;
    }
    window.getLastWindow(hostContext).then((windowClass) => {
      try {
        windowClass.setWindowLayoutFullScreen(true);
        const isDarkMode = ColorModeManager.isEffectiveDarkMode(hostContext);
        const contentColor = isDarkMode ? '#FFFFFF' : '#000000';
        const dt = deviceInfo.deviceType;
        if (dt !== deviceInfo.DeviceTypes.TYPE_TV && dt !== deviceInfo.DeviceTypes.TYPE_2IN1) {
          windowClass.setWindowSystemBarProperties({
            statusBarContentColor: contentColor,
            navigationBarColor: '#00000000',
            navigationBarContentColor: contentColor
          });
        }

        const type = window.AvoidAreaType.TYPE_SYSTEM;
        const avoidArea = windowClass.getWindowAvoidArea(type);
        this.topSafeHeight = this.getUIContext().px2vp(avoidArea.topRect.height);
        this.safeAreaTop = this.topSafeHeight;
        this.bottomSafeHeight = this.getUIContext().px2vp(avoidArea.bottomRect.height);
        this.safeAreaBottom = this.bottomSafeHeight;

        const naviArea = windowClass.getWindowAvoidArea(window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR);
        this.naviIndicatorHeight = this.getUIContext().px2vp(naviArea.bottomRect.height);

        windowClass.on('avoidAreaChange', (data) => {
          if (data.type === window.AvoidAreaType.TYPE_SYSTEM) {
            this.topSafeHeight = this.getUIContext().px2vp(data.area.topRect.height);
            this.safeAreaTop = this.topSafeHeight;
            this.bottomSafeHeight = this.getUIContext().px2vp(data.area.bottomRect.height);
            this.safeAreaBottom = this.bottomSafeHeight;
          } else if (data.type === window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR) {
            this.naviIndicatorHeight = this.getUIContext().px2vp(data.area.bottomRect.height);
          }
        });
      } catch (exception) {
        logger.error('Failed to set the window layout to full-screen. Cause: ' + JSON.stringify(exception));
      }
    });

    // 首个网络工作（首页加载 / 续播恢复 / 云端同步）前先等代理就绪：socks5 模式下
    // loopback 桥是异步 listen 的，不等会让启动窗口内的请求静默直连。
    // 代理不可用时 HttpProxyOptions 会抛 ProxyUnavailableError（请求快速失败，绝不静默直连），
    // 所以这里必须兜住「失败」与「一直不 settle」两种情况：否则续播恢复永远不执行，
    // 系统已经恢复出来的播放页就只剩一排点不动的灰按钮。
    let startupWorkStarted = false;
    const runStartupNetworkWork = (): void => {
      if (startupWorkStarted) {
        return;
      }
      startupWorkStarted = true;
      this.homeTabController.resetFeed(false, true);
      this.consumePendingPlaybackContinuation();
      if (this.uiConfig.syncUserLibraryOnLaunch !== false) {
        this.syncUserLibraryAfterLogin();
      }
    };
    NetworkProxyConfig.awaitReady().then(() => {
      runStartupNetworkWork();
    }).catch((e: Error) => {
      logger.warn(`startup proxy gate failed: ${e?.message || e}; continuing (requests fail fast, never go direct)`);
      runStartupNetworkWork();
    });
    setTimeout(() => {
      if (!startupWorkStarted) {
        logger.warn('startup proxy gate did not settle in time; continuing');
        runStartupNetworkWork();
      }
    }, 15000);
    // 首帧后再弹：CustomDialog 依赖 UI 就绪
    setTimeout(() => {
      this.maybeShowSecureShieldDialog();
    }, 400);
  }

  /**
   * 系统「坚盾守护」开启时全局禁 JIT，本地 JSVM 签名解密不可用，
   * 会回退到 PipePipe 远端解密，起播可能更慢。启动时提示一次。
   */
  private maybeShowSecureShieldDialog(): void {
    if (PreferencesStore.getString(PREF_SECURE_SHIELD_DONT_SHOW, 'false') === 'true') {
      return;
    }
    let shieldOn = false;
    try {
      shieldOn = YoutubeJavaScriptPlayerManager.isSecureShieldMode();
    } catch (e) {
      logger.warn(`Secure Shield probe failed: ${JSON.stringify(e)}`);
      return;
    }
    if (!shieldOn) {
      logger.info('Secure Shield mode: off');
      return;
    }
    logger.warn('Secure Shield mode: on — local JSVM cipher unavailable, remote decrypt expected');
    this.secureShieldDontShowAgain = false;
    this.secureShieldDialogCtrl = new CustomDialogController({
      builder: TipsDialog({
        // System SymbolGlyph resource (not media); enlarge past default 64vp.
        imageRes: $r('sys.symbol.key_shield_fill'),
        imageSize: { width: 96, height: 96 },
        title: $r('app.string.yt_secure_shield_title'),
        content: $r('app.string.yt_secure_shield_content'),
        checkTips: $r('app.string.yt_secure_shield_dont_show'),
        isChecked: false,
        onCheckedChange: (checked: boolean) => {
          this.secureShieldDontShowAgain = checked;
        },
        primaryButton: {
          value: $r('app.string.yt_action_got_it'),
          action: () => {
            if (this.secureShieldDontShowAgain) {
              PreferencesStore.setString(PREF_SECURE_SHIELD_DONT_SHOW, 'true');
            }
            this.secureShieldDialogCtrl?.close();
          },
        },
      }),
      autoCancel: true,
      alignment: DialogAlignment.Center,
    });
    this.secureShieldDialogCtrl.open();
  }

  private refreshHomeAfterAuthChange(): void {
    this.homeTabController.resetFeed(true, true);
    if (this.shortsTabLoaded) {
      this.shortsTabController.resetFeed(true, this.activeTabIndex === 1);
      if (this.activeTabIndex !== 1) {
        this.shortsTabLoaded = false;
      }
    }
  }

  /** 首页内容源（推荐/直播）变更：无论当前在哪个 tab 都立即重载，回来即可看到新源。 */
  private refreshHomeAfterFeedStyleChange(): void {
    this.homeTabController.resetFeed(true, true);
    if (this.shortsTabLoaded) {
      this.shortsTabController.resetFeed(true, this.activeTabIndex === 1);
      if (this.activeTabIndex !== 1) {
        this.shortsTabLoaded = false;
      }
    }
  }

  private onPendingContinuationChanged(): void {
    this.consumePendingPlaybackContinuation();
  }

  private ensureStores(): void {
    if (!AppStorage.get<SubscriptionUser[]>('subscriptions')) {
      AppStorage.setOrCreate('subscriptions', []);
    }
    if (!AppStorage.get<VideoItem[]>('favorites')) {
      AppStorage.setOrCreate('favorites', []);
    }
    if (!AppStorage.get<PlaylistItem[]>('playlists')) {
      AppStorage.setOrCreate('playlists', []);
    }
    if (!AppStorage.get<WatchHistoryItem[]>('watchHistory')) {
      AppStorage.setOrCreate('watchHistory', []);
    }
    if (!AppStorage.get<DownloadTask[]>('downloadTasks')) {
      AppStorage.setOrCreate('downloadTasks', []);
    }
    if (!AppStorage.get<StoredLocalQueue[]>('localQueues')) {
      AppStorage.setOrCreate('localQueues', []);
    }
    LocalStore.loadSubscriptionsToAppStorage();
    LocalStore.loadFavoritesToAppStorage();
    LocalStore.loadPlaylistsToAppStorage();
    LocalStore.loadLocalQueuesToAppStorage();
    WatchHistoryStore.loadToAppStorage();
  }

  private getSubscriptions(): SubscriptionUser[] {
    return AppStorage.get<SubscriptionUser[]>('subscriptions') ?? [];
  }

  private setSubscriptions(items: SubscriptionUser[]): void {
    AppStorage.setOrCreate<SubscriptionUser[]>('subscriptions', items);
  }

  private getFavorites(): VideoItem[] {
    return AppStorage.get<VideoItem[]>('favorites') ?? [];
  }

  private setFavorites(items: VideoItem[]): void {
    AppStorage.setOrCreate<VideoItem[]>('favorites', items);
  }

  private getPlaylists(): PlaylistItem[] {
    return AppStorage.get<PlaylistItem[]>('playlists') ?? [];
  }

  private setPlaylists(items: PlaylistItem[]): void {
    AppStorage.setOrCreate<PlaylistItem[]>('playlists', items);
  }

  private getLocalQueues(): StoredLocalQueue[] {
    return AppStorage.get<StoredLocalQueue[]>('localQueues') ?? [];
  }

  private setLocalQueues(items: StoredLocalQueue[]): void {
    AppStorage.setOrCreate<StoredLocalQueue[]>('localQueues', items);
  }

  /**
   * 登录成功统一后置动作（WebView / QR / Cookie 导入三条路径共用）：
   * 刷新会话状态、按播放鉴权重置 stream client、刷新首页、同步云端历史与订阅。
   */
  private handleLoginSuccess(): void {
    AuthStateHelper.refresh();
    this.refreshHomeAfterAuthChange();
    this.syncUserLibraryAfterLogin();
  }

  /** 登录后用 cookie 同步云端历史 + 订阅频道列表（不阻塞首页）。 */
  private async syncUserLibraryAfterLogin(): Promise<void> {
    if (AuthSessionManager.getInstance()?.hasAuthForUserData() !== true) {
      return;
    }
    const session = AuthSessionManager.getInstance()!;
    const revision = session.getUserDataContextKey();
    const epoch = AppDataEpoch.capture();
    const current = (): boolean => AppDataEpoch.isCurrent(epoch) &&
      session.getUserDataContextKey() === revision && session.hasAuthForUserData();
    try {
      const library = FeedServiceProvider.getInstance().getUserLibraryService();
      try {
        const historyPage = await library.fetchWatchHistory(1);
        if (!current()) return;
        if (historyPage.items.length > 0) {
          WatchHistoryStore.mergeRemoteHistory(library.toWatchHistoryItems(historyPage.items));
        }
      } catch (historyErr) {
        logger.error('syncUserLibrary history failed:', JSON.stringify(historyErr));
      }
      if (!current()) return;
      try {
        const channels = await library.fetchSubscribedChannels();
        if (!current()) return;
        if (channels.length > 0) {
          const map: Record<string, SubscriptionUser> = {};
          this.getSubscriptions().forEach((item: SubscriptionUser) => {
            map[item.channelId] = item;
          });
          channels.forEach((item) => {
            const id = (item.channelId || '').trim();
            if (!id) {
              return;
            }
            const prev = map[id];
            if (prev) {
              map[id] = new SubscriptionUser(
                id,
                item.displayName || prev.displayName,
                item.avatarUrl || prev.avatarUrl,
                item.subscriberText || prev.subscriberText,
                item.videoCountText || prev.videoCountText,
                item.description || prev.description,
                item.thumbnailColor || prev.thumbnailColor
              );
            } else {
              map[id] = item;
            }
          });
          const merged: SubscriptionUser[] = [];
          Object.keys(map).forEach((key) => {
            merged.push(map[key]);
          });
          this.setSubscriptions(merged);
          LocalStore.persistSubscriptions();
        }
      } catch (channelErr) {
        logger.error('syncUserLibrary channels failed:', JSON.stringify(channelErr));
      }
    } catch (err) {
      logger.error('syncUserLibraryAfterLogin failed:', JSON.stringify(err));
    }
  }

  /** Save the current play queue as a local playlist */
  private saveCurrentQueueAsLocal(name: string): void {
    const qm = PlayQueueManager.getInstance();
    const entry = qm.saveAsLocal(name);
    this.setLocalQueues([...this.getLocalQueues(), entry]);
    LocalStore.persistLocalQueues();
  }

  /** Delete a locally saved queue by id */
  private deleteLocalQueue(id: string): void {
    customAnimationUtil.animateListMutation(this.uiConfig, () => {
      this.setLocalQueues(this.getLocalQueues().filter((q: StoredLocalQueue) => q.id !== id));
    }, this.getUIContext());
    LocalStore.persistLocalQueues();
  }

  /** Generate a local queue id with the `local_` prefix used to distinguish local lists. */
  private generateLocalQueueId(): string {
    return `local_${util.generateRandomUUID(true)}`;
  }

  /** Create a new local playlist seeded with a single video. */
  private createLocalQueueWithVideo(name: string, video: VideoItem): void {
    const entry: StoredLocalQueue = {
      id: this.generateLocalQueueId(),
      name: name,
      videos: [video],
      createdAt: Date.now(),
    };
    this.setLocalQueues([...this.getLocalQueues(), entry]);
    LocalStore.persistLocalQueues();
  }

  /** Add a video to an existing local playlist (deduplicated by videoId). */
  private addVideoToLocalQueue(queueId: string, video: VideoItem): void {
    this.setLocalQueues(this.getLocalQueues().map((q: StoredLocalQueue) => {
      if (q.id !== queueId) {
        return q;
      }
      if (q.videos.some((v) => v.videoId === video.videoId)) {
        return q;
      }
      const updated: StoredLocalQueue = {
        id: q.id,
        name: q.name,
        videos: [...q.videos, video],
        createdAt: q.createdAt,
      };
      return updated;
    }));
    LocalStore.persistLocalQueues();
  }

  /** Remove a video from a local playlist by videoId. */
  private removeVideoFromLocalQueue(queueId: string, videoId: string): void {
    this.setLocalQueues(this.getLocalQueues().map((q: StoredLocalQueue) => {
      if (q.id !== queueId) {
        return q;
      }
      const updated: StoredLocalQueue = {
        id: q.id,
        name: q.name,
        videos: q.videos.filter((v) => v.videoId !== videoId),
        createdAt: q.createdAt,
      };
      return updated;
    }));
    LocalStore.persistLocalQueues();
  }

  private bindActionHub(): void {
    this.actionHub.openSearch = (initialQuery?: string) => {
      this.openSearchPage(initialQuery);
    };
    this.actionHub.openOptionsTarget = (route: string, highlightKey?: string) => {
      AppStorage.setOrCreate('optionsHighlightKey', highlightKey ?? '');
      if (this.showOptions) {
        this.optionsSheetActions.openRoute(route);
      } else {
        this.optionsSheetActions.pendingRoute = route;
        this.showOptions = true;
      }
    };
    this.actionHub.openShorts = () => {
      this.openShortsPage();
    };
    this.actionHub.openVideo = async (video: VideoItem, sourceHint?: PlayQueueSourceHint, audioOnly?: boolean) => {
      await this.openVideoDetail(video, sourceHint, false, audioOnly === true);
    };
    this.actionHub.openChannel = async (channel: SearchChannelItem) => {
      this.openUserPage(channel);
    };
    this.actionHub.openChannelById = async (channelId: string, channelName: string, channelAvatarUrl: string, channelHandle: string) => {
      await this.openChannelById(channelId, channelName, channelAvatarUrl, channelHandle);
    };
    this.actionHub.openPlaylist = (playlist: SearchPlaylistItem) => {
      this.openPlaylistPage(playlist);
    };
    this.actionHub.openSubscriptionFeed = () => {
      this.showOptions = false;
      this.navPathStack.pushPath({ name: 'SubscriptionFeedPage' });
    };
    this.actionHub.closePage = () => {
      this.closeCurrentPage();
    };
    this.actionHub.addFavorite = (video: VideoItem) => {
      this.addFavorite(video);
    };
    this.actionHub.removeFavorite = (videoId: string) => {
      this.removeFavorite(videoId);
    };
    this.actionHub.addSubscription = (channel: SearchChannelItem) => {
      this.addSubscription(channel);
    };
    this.actionHub.removeSubscription = (channelId: string) => {
      this.removeSubscription(channelId);
    };
    this.actionHub.addPlaylist = (playlist: SearchPlaylistItem) => {
      this.addPlaylist(playlist);
    };
    this.actionHub.removePlaylist = (playlistId: string) => {
      this.removePlaylist(playlistId);
    };
    this.actionHub.saveCurrentQueueAsLocal = (name: string) => {
      this.saveCurrentQueueAsLocal(name);
    };
    this.actionHub.deleteLocalQueue = (id: string) => {
      this.deleteLocalQueue(id);
    };
    this.actionHub.createLocalQueueWithVideo = (name: string, video: VideoItem) => {
      this.createLocalQueueWithVideo(name, video);
    };
    this.actionHub.addVideoToLocalQueue = (queueId: string, video: VideoItem) => {
      this.addVideoToLocalQueue(queueId, video);
    };
    this.actionHub.removeVideoFromLocalQueue = (queueId: string, videoId: string) => {
      this.removeVideoFromLocalQueue(queueId, videoId);
    };
    this.actionHub.loadLocalQueue = (queueId: string, startVideoId?: string) => {
      const queue = this.getLocalQueues().find((q: StoredLocalQueue) => q.id === queueId);
      if (queue && queue.videos.length > 0) {
        const startVid = startVideoId
          ? queue.videos.find(v => v.videoId === startVideoId)
          : queue.videos[0];
        if (startVid) {
          const hint: PlayQueueSourceHint = {
            type: 'local',
            playlistId: queue.id,
            playlistName: queue.name,
          };
          this.openVideoDetail(startVid, hint);
        }
      }
    };
    this.actionHub.shareVideo = (video: VideoItem) => {
      this.shareVideo(video);
    };
    this.actionHub.shareChannel = (channel: SearchChannelItem) => {
      this.shareChannel(channel);
    };
    this.actionHub.sharePlaylist = (playlist: SearchPlaylistItem) => {
      this.sharePlaylist(playlist);
    };
    this.actionHub.downloadVideo = (video: VideoItem) => {
      this.startCardDownload(video);
    };
    this.actionHub.on(ActionHubEvent.IS_REPLIES_OPEN_CHANGE, (isOpen: boolean) => {
      this.isRepliesOpen = isOpen;
    });

  }

  private isSubscribed(channelId: string): boolean {
    const trimmed = (channelId || '').trim();
    if (!trimmed) {
      return false;
    }
    return this.getSubscriptions().some((item: SubscriptionUser) => item.channelId === trimmed);
  }

  private addSubscription(channel: SearchChannelItem): void {
    const channelId = (channel.channelId || '').trim();
    if (!channelId) {
      return;
    }
    if (this.isSubscribed(channelId)) {
      return;
    }
    const displayName = channel.name && channel.name.length > 0 ? channel.name : channelId;
    this.setSubscriptions([...this.getSubscriptions(), new SubscriptionUser(
      channelId,
      displayName,
      channel.avatarUrl || '',
      channel.subscriberText || '',
      channel.videoCountText || '',
      channel.description || '',
      channel.thumbnailColor || ''
    )]);
    LocalStore.persistSubscriptions();
  }

  private removeSubscription(channelId: string): void {
    const trimmed = (channelId || '').trim();
    if (!trimmed) {
      return;
    }
    customAnimationUtil.animateListMutation(this.uiConfig, () => {
      this.setSubscriptions(this.getSubscriptions().filter((item: SubscriptionUser) => item.channelId !== trimmed));
    }, this.getUIContext());
    LocalStore.persistSubscriptions();
  }

  private reloadHomeForSearchLocaleChange(): void {
    FeedServiceProvider.getInstance().invalidate();
    this.homeTabController.resetFeed(true, this.activeTabIndex === 0);
    if (this.shortsTabLoaded) {
      this.shortsTabController.resetFeed(true, this.activeTabIndex === 1);
      if (this.activeTabIndex !== 1) {
        this.shortsTabLoaded = false;
      }
    }
  }

  private openSearchPage(initialQuery: string = ''): void {
    this.showOptions = false;
    const normalizedQuery = initialQuery.trim();
    logger.info(`openSearchPage: source=${normalizedQuery.length > 0 ? 'tag' : 'manual'} query=${normalizedQuery}`);
    this.navPathStack.pushPath({
      name: 'SearchPage',
      param: new SearchPageLaunchParams(normalizedQuery)
    });
  }

  private isPlayerPageAtTop(): boolean {
    const names = this.navPathStack.getAllPathName();
    return names.length > 0 && names[names.length - 1] === 'PlayerPage';
  }

  private async openVideoDetail(
    video: VideoItem,
    sourceHint?: PlayQueueSourceHint,
    preserveQueue: boolean = false,
    audioOnly: boolean = false
  ): Promise<void> {
    const seq = ++this.openVideoSeq;
    this.pipStartInFlight = false;
    const queueManager = PlayQueueManager.getInstance();
    const session = PlayerSession.getInstance();
    const hadPiP = session.isPiPActive || session.isPipHandoffPending || session.isPipRestoring
      || PiPManager.getInstance().isReady;
    const playerPageAtTop = this.isPlayerPageAtTop();
    logger.info(`openVideoDetail: seq=${seq} video=${video.videoId} source=${sourceHint ? sourceHint.type : 'adhoc'} `
      + `queueType=${queueManager.sourceType} audioOnly=${audioOnly} hadPiP=${hadPiP} atTop=${playerPageAtTop}`);

    AppStorage.setOrCreate('playerLoading', true);
    // Orderly PiP teardown: invalidate old PiP controller immediately and wait briefly
    // for system stopPiP() to release the old PiP surface before opening the new session.
    await PiPManager.getInstance().destroyAndAwaitStop(250);
    if (seq !== this.openVideoSeq) {
      logger.info(`openVideoDetail superseded during PiP stop: seq=${seq} current=${this.openVideoSeq} video=${video.videoId}`);
      return;
    }

    const latestAtTop = this.isPlayerPageAtTop();
    // Every external open starts an independent playback session (new sessionId, fresh
    // config snapshot from Settings, independent queue). Detach old native surface whenever
    // PiP was active or PlayerPage is not already mounted at top so MPV waits for the new
    // page's XComponent.onLoad instead of loading onto a dying surface.
    session.startNewSession({
      audioOnly: audioOnly,
      preserveQueue: preserveQueue,
      clearSurface: hadPiP || !latestAtTop,
    });

    // If a source hint is provided, pre-load the queue from that source.
    // Fire-and-forget: do NOT await — the player page must open immediately.
    // PlayQueueList will update reactively when the queue loads in the background.
    if (sourceHint && sourceHint.type === 'local') {
      const queue = this.getLocalQueues().find((q: StoredLocalQueue) => q.id === sourceHint.playlistId);
      if (queue && queue.videos.length > 0) {
        queueManager.setLocalQueue(queue.videos, queue.name, queue.id, video.videoId);
      } else {
        queueManager.setAdhocQueue([video], 0);
      }
    } else if (sourceHint && (sourceHint.type === 'downloads' || sourceHint.type === 'localFiles'
      || sourceHint.type === 'localMedia')) {
      // 下载库 / 本地导入库整份注入队列：点击项为起点，开启「自动连播」即顺放整个列表。
      // 两类来源都只含本地文件，不会混入在线推荐。
      const items = sourceHint.loadedItems ?? [];
      if (items.length > 0) {
        const startIndex = sourceHint.startIndex ?? items.findIndex((it: VideoItem) => it.videoId === video.videoId);
        queueManager.setAdhocQueue(items, startIndex >= 0 ? startIndex : 0);
      } else {
        queueManager.setAdhocQueue([video], 0);
      }
    } else if (sourceHint && sourceHint.type === 'playlist') {
      if (sourceHint.loadedItems && sourceHint.loadedItems.length > 0) {
        queueManager.setRemotePlaylistSnapshot(
          sourceHint.playlistId,
          sourceHint.loadedItems,
          video.videoId,
          sourceHint.playlistName,
          sourceHint.startIndex ?? -1,
          sourceHint.nextPageToken ?? null,
          sourceHint.visitorData || ''
        );
      } else {
        logger.info(`openVideoDetail: start remote playlist load playlist=${sourceHint.playlistId} start=${video.videoId}`);
        queueManager.loadFromRemotePlaylist(sourceHint.playlistId, video.videoId, sourceHint.playlistName);
      }
    } else if (!preserveQueue) {
      queueManager.setAdhocQueue([video], 0);
    }

    PlayerPresentation.onAudioOnlyModeChanged(audioOnly);

    // Arm prepare BEFORE mutating selectedVideo / playerOpenSeq so any mounted PlayerPage
    // @Watch callback immediately joins this exact session & preparePromise without racing.
    if (video.localMediaPath) {
      session.beginLocalPrepare(video);
    } else {
      session.beginPrepare(video);
    }

    this.selectedVideo = video;
    this.showOptions = false;
    AppStorage.setOrCreate('selectedVideo', video);
    // Always bump playerOpenSeq on every external open (before push/moveToTop):
    // HarmonyOS AceNavigation caches/reserves a popped PiP PlayerPage node, so
    // pushPath('PlayerPage') can reuse the existing component without firing
    // aboutToAppear(), and re-opening the same VideoItem won't trigger @Watch('video').
    AppStorage.setOrCreate('playerOpenSeq', (AppStorage.get<number>('playerOpenSeq') ?? 0) + 1);

    const movedIndex = this.navPathStack.moveToTop('PlayerPage');
    if (movedIndex === -1) {
      this.navPathStack.pushPath({ name: 'PlayerPage' });
    } else {
      logger.info('PlayerPage moved to top or already at top, reloading for new session');
    }
  }

  private consumePendingPlaybackContinuation(): void {
    const raw = this.pendingPlaybackContinuation
      || AppStorage.get<string>(PlaybackContinuationService.APP_STORAGE_PENDING_KEY);
    if (!raw) {
      return;
    }
    this.pendingPlaybackContinuation = '';
    AppStorage.setOrCreate(PlaybackContinuationService.APP_STORAGE_PENDING_KEY, '');
    const payload = PlaybackContinuationService.parsePayload(raw);
    if (!payload) {
      logger.warn('Pending continuation payload is invalid');
      return;
    }
    const restoreRequest = PlaybackContinuationService.toRestoreRequest(payload);
    if (!restoreRequest) {
      logger.warn('Pending continuation restore request is invalid');
      return;
    }
    setTimeout(() => {
      this.restorePlaybackContinuation(restoreRequest);
    }, 0);
  }

  private async restorePlaybackContinuation(request: PlaybackContinuationRestoreRequest): Promise<void> {
    const qm = PlayQueueManager.getInstance();
    qm.restoreSnapshot({
      items: request.queue.items,
      currentIndex: request.queue.currentIndex,
      sourceType: request.queue.sourceType,
      sourceId: request.queue.sourceId,
      sourceName: request.queue.sourceName
    });
    PlayerSession.getInstance().setContinuationRestoreOptions(request.progressSec, request.wasPlaying);
    await this.openVideoDetail(request.video, undefined, true);
    logger.info(`Restored playback continuation video=${request.video.videoId} progress=${request.progressSec}`);
  }

  private async openUserPage(channel: SearchChannelItem): Promise<void> {
    this.showOptions = false;
    this.navPathStack.pushPath({ name: 'UserPage', param: channel });
  }

  /**
   * 主页悬浮球 → 全屏 Shorts 页。
   * 只有一次 push；页面自己负责 feed 加载与会话复用。
   */
  private openShortsPage(): void {
    this.showOptions = false;
    logger.info('[Shorts] open_page from_tab=0');
    this.navPathStack.pushPath({ name: 'ShortsPage' });
  }

  private async openChannelById(channelId: string, channelName: string, channelAvatarUrl: string, channelHandle: string): Promise<void> {
    this.showOptions = false;
    // 只创建基本的频道对象，只填写ID和名称，其他信息由UserPage后期填充
    const channel = new SearchChannelItem(0, channelId, channelName, '', '', channelAvatarUrl, '', '#CCCCCC', channelHandle);

    this.navPathStack.pushPath({ name: 'UserPage', param: channel });
  }

  private openPlaylistPage(playlist: SearchPlaylistItem): void {
    this.showOptions = false;
    this.navPathStack.pushPath({ name: 'PlaylistDetailPage', param: playlist });
  }

  private closeCurrentPage(): void {
    this.navPathStack.pop();
  }

  private addFavorite(video: VideoItem): void {
    const current = this.getFavorites();
    const exists = current.some((item: VideoItem) => item.videoId === video.videoId);
    if (exists) {
      return;
    }
    customAnimationUtil.animateListMutation(this.uiConfig, () => {
      this.setFavorites([...current, video]);
    }, this.getUIContext());
    LocalStore.persistFavorites();
  }

  private removeFavorite(videoId: string): void {
    customAnimationUtil.animateListMutation(this.uiConfig, () => {
      this.setFavorites(this.getFavorites().filter((item: VideoItem) => item.videoId !== videoId));
    }, this.getUIContext());
    LocalStore.persistFavorites();
  }

  private addPlaylist(playlist: SearchPlaylistItem): void {
    const playlistId = (playlist.playlistId || '').trim();
    if (!playlistId) {
      return;
    }
    const current = this.getPlaylists();
    const exists = current.some((item: PlaylistItem) => item.playlistId === playlistId);
    if (exists) {
      return;
    }
    const next = new PlaylistItem(
      playlistId,
      playlist.name || playlistId,
      playlist.coverUrl || ''
    );
    customAnimationUtil.animateListMutation(this.uiConfig, () => {
      this.setPlaylists([...current, next]);
    }, this.getUIContext());
    LocalStore.persistPlaylists();
  }

  private removePlaylist(playlistId: string): void {
    const trimmed = (playlistId || '').trim();
    if (!trimmed) {
      return;
    }
    customAnimationUtil.animateListMutation(this.uiConfig, () => {
      this.setPlaylists(this.getPlaylists().filter((item: PlaylistItem) => item.playlistId !== trimmed));
    }, this.getUIContext());
    LocalStore.persistPlaylists();
  }

  private shareVideo(video: VideoItem): void {
    const videoId = (video.videoId || '').trim();
    const title = video.title || '';
    const url = videoId ? `https://www.youtube.com/watch?v=${videoId}` : '';
    sharePlainText(this.getUIContext(), title, url);
  }

  private shareChannel(channel: SearchChannelItem): void {
    const channelId = (channel.channelId || '').trim();
    const name = channel.name || getContext().resourceManager.getStringSync($r('app.string.yt_label_user').id);
    const url = channelId ? `https://www.youtube.com/channel/${channelId}` : '';
    sharePlainText(this.getUIContext(), name, url);
  }

  private sharePlaylist(playlist: SearchPlaylistItem): void {
    const playlistId = (playlist.playlistId || '').trim();
    const name = playlist.name || getContext().resourceManager.getStringSync($r('app.string.yt_filter_playlists').id);
    const url = playlistId ? `https://www.youtube.com/playlist?list=${playlistId}` : '';
    sharePlainText(this.getUIContext(), name, url);
  }

  // ── 卡片长按「下载」：提取可下载流 → 闸门（失败/直播/无流 toast）→ DownloadDialog ──
  private downloadPrepareController: CustomDialogController | null = null;
  private cardDownloadDialogController: CustomDialogController | null = null;

  private startCardDownload(video: VideoItem): void {
    const videoId = (video.videoId || '').trim();
    if (!videoId) {
      return;
    }
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    if (!ctx) {
      return;
    }
    logger.info(`startCardDownload video=${videoId}`);
    this.downloadPrepareController?.close();
    this.downloadPrepareController = new CustomDialogController({
      builder: DownloadPrepareDialog(),
      alignment: DialogAlignment.Center,
      customStyle: true,
      autoCancel: false
    });
    this.downloadPrepareController.open();
    YouTubePlayService.getInstance(ctx).extractForDownload(videoId)
      .then((result) => {
        this.downloadPrepareController?.close();
        this.downloadPrepareController = null;
        if (!result.success || !result.videoInfo) {
          logger.warn(`startCardDownload extract failed video=${videoId} code=${result.errorCode || '-'}`);
          this.getUIContext().getPromptAction().showToast({
            message: result.error?.message ?? $r('app.string.yt_error_network')
          });
          return;
        }
        // 直播不可下载。权威判定取 player_response 的 isLive；列表角标
        // item.isLive 会误伤直播回放（与 VideoDetails.isCurrentlyLive 同规）。
        if (result.videoInfo.isLive) {
          this.getUIContext().getPromptAction().showToast({ message: $r('app.string.yt_error_live_not_downloadable') });
          return;
        }
        const categories = PlayerModel.classifyForDownload(result.playerStreams ?? []);
        const subtitles = result.subtitleTracks ?? [];
        if (categories.video.length === 0 && categories.progressive.length === 0
          && categories.hlsManifest.length === 0 && subtitles.length === 0) {
          this.getUIContext().getPromptAction().showToast({ message: $r('app.string.yt_error_no_downloadable_stream') });
          return;
        }
        DownloadManager.getInstance().setContext(ctx);
        this.cardDownloadDialogController = new CustomDialogController({
          builder: DownloadDialog({
            streamCategories: categories,
            subtitleTracks: subtitles,
            videoId: videoId,
            videoTitle: video.title,
            videoAuthor: video.author,
            thumbnailUrl: video.thumbnailUrl,
            onConfirm: (selection: DownloadSelection) => {
              const task = buildDownloadTaskFromSelection(videoId, video.title, video.author,
                video.thumbnailUrl, selection);
              if (task) {
                task._context = ctx;
                DownloadManager.getInstance().addTask(task);
              }
            },
            onCancel: () => {}
          }),
          alignment: DialogAlignment.Center,
          customStyle: true,
          autoCancel: true
        });
        this.cardDownloadDialogController?.open();
      })
      .catch((e: Error) => {
        this.downloadPrepareController?.close();
        this.downloadPrepareController = null;
        logger.warn(`startCardDownload exception video=${videoId}: ${e.message || e}`);
        this.getUIContext().getPromptAction().showToast({ message: $r('app.string.yt_error_network') });
      });
  }

  private initLanguageSettings(): void {
    const sysLang = LanguageManager.normalizeLanguageCode(i18n.System.getSystemLanguage());
    this.systemLanguageCode = sysLang;
    this.selectedLanguageCode = this.uiConfig.userLanguage || LanguageManager.DEFAULT_LANGUAGE;
    const appliedLanguage = this.selectedLanguageCode === LanguageManager.DEFAULT_LANGUAGE
      ? sysLang
      : this.selectedLanguageCode;
    i18n.System.setAppPreferredLanguage(appliedLanguage);
  }

  private applyLanguageSelection(languageCode: string): void {
    const sysLang = LanguageManager.normalizeLanguageCode(i18n.System.getSystemLanguage());
    this.systemLanguageCode = sysLang;
    this.selectedLanguageCode = languageCode;
    this.updateUiConfig(cfg => { cfg.userLanguage = languageCode; cfg.systemLanguage = sysLang; });
    const appliedLanguage = languageCode === LanguageManager.DEFAULT_LANGUAGE
      ? sysLang
      : languageCode;
    i18n.System.setAppPreferredLanguage(appliedLanguage);
    // 不需要重新构建 pickerItems：
    // 1. 语言名称已使用固定的原生名称，不依赖当前 UI 语言
    // 2. 用户在 LanguagePickerPage 选完返回后，该页面已不在渲染树中
    // 3. setAppPreferredLanguage 触发的 onConfigurationUpdate 不会重复调用此方法
  }



  private getTabLabel(index: number): ResourceStr {
    switch (index) {
      case 0:
        return $r('app.string.yt_tab_home');
      case 1:
        return $r('app.string.yt_home_mode_short');
      case 2:
        return $r('app.string.yt_tab_subscriptions');
      case 3:
        return $r('app.string.yt_tab_favorites');
      case 4:
        return $r('app.string.yt_tab_local');
      default:
        return $r('app.string.yt_tab_home');
    }
  }

  private switchRootTab(index: number): void {
    this.tabsController.changeIndex(index);
    this.activeTabIndex = index;
    if (index === 1 && !this.shortsTabLoaded) {
      this.shortsTabLoaded = true;
      this.shortsTabController.resetFeed(false, true);
    }
  }

  private buildHdsTabsFloatingStyle(): HdsTabsFloatingStyle | undefined {
    // HDS 悬浮页签栏对 TV 不可用；TV 走不传平铺样式的降级路径。
    if (deviceInfo.deviceType === deviceInfo.DeviceTypes.TYPE_TV) {
      return undefined;
    }
    // 悬浮页签栏与屏幕底边的间距：有手势条时贴在其上方；无手势条（记为 0）时给 24vp
    // 下限——原 8vp 会让整条栏"沉"在屏幕底边（观感重心向下）。
    const bottomMargin = this.naviIndicatorHeight > 0
      ? Math.max(this.naviIndicatorHeight, 16)
      : 24;
    const base: HdsTabsFloatingStyle = {
      barBottomMargin: bottomMargin
    };
    if (MaterialUtil.isHandednessAdaptiveDevice()
      && canIUse('SystemCapability.UIDesign.HDSComponent.Core')) {
      base.adaptToHandedness = true;
    }
    if (this.immersiveMaterialEffect !== undefined) {
      base.systemMaterialEffect = this.immersiveMaterialEffect;
    }
    if (this.shouldShowMiniBar() && canIUse('SystemCapability.UIDesign.HDSComponent.Core')) {
      base.miniBar = {
        miniBarBuilder: (): void => {
          this.AudioMiniBarBuilder();
        },
        onBarStyleChange: (miniBarStyle: HdsBarStyle): void => {
          this.miniBarExpanded = miniBarStyle === HdsBarStyle.EXPAND;
        }
      };
    }
    return base;
  }

  build() {
    HdsNavigation(this.navPathStack) {
      Stack({ alignContent: Alignment.TopStart }) {
        HdsTabs({ controller: this.tabsController }) {
          TabContent() { this.TabContentSection(0) }
            .tabBar(this.buildTabStyle(0))

          TabContent() { this.TabContentSection(1) }
            .tabBar(this.buildTabStyle(1))

          TabContent() { this.TabContentSection(2) }
            .tabBar(this.buildTabStyle(2))

          TabContent() { this.TabContentSection(3) }
            .tabBar(this.buildTabStyle(3))

          TabContent() { this.TabContentSection(4) }
            .tabBar(this.buildTabStyle(4))
        }
        .barPosition(BarPosition.End)
        .vertical(false)
        .scrollable(true)
        .barOverlap(true)
        .barBackgroundBlurStyle(BlurStyle.COMPONENT_THICK)
        .blurStrategy(BlurStrategy.ADAPTIVE)
        // 内容页切换动画：系统规定"页签用 BottomTabBarStyle 时 animationDuration 默认 0"
        // （表现为直接闪现）。这里显式恢复 300ms——点击切换的默认曲线即官方非线性
        // cubicBezierCurve(0.2, 0.0, 0.1, 1.0)。
        // 换 spring 等自定义曲线需要原生 Tabs 的 animationCurve（API 20+），
        // 但 HdsTabsAttribute 未声明该属性（applyNormalAttribute 也只收 HdsTabsAttribute，
        // TabsOptions 构造参数无曲线字段），故 HdsTabs 下不可设置；关闭「界面动画」时置 0。
        .animationDuration(this.uiConfig.isAnimation ? 300 : 0)
        .barFloatingStyle(this.buildHdsTabsFloatingStyle())
        .width('100%')
        .height('100%')
        .onChange((index: number) => {
          if (index === 1 && !this.shortsTabLoaded) {
            this.shortsTabLoaded = true;
            this.shortsTabController.resetFeed(false, true);
          }
          if (this.uiConfig.isAnimation) {
            this.getUIContext()?.animateTo({
              duration: 350,
              curve: curves.springMotion(0.4, 0.8)
            }, () => {
              this.activeTabIndex = index;
            });
          } else {
            this.activeTabIndex = index;
          }
        })

        // 主页 Shorts 悬浮球：**已停用**（全屏 Shorts 模式下线，入口改为
        // 标题栏的长/短视频切换）。FloatingShortsBall 组件代码保留在
        // features/shorts/components/，恢复时把这里的挂载放回去即可。

        // 首次启动帮助引导：全屏覆盖层（if 增删组件，不依赖模态系统的挂载时序；
        // 实测 bindSheet/bindContentCover 在启动早期绑 Navigation 体系节点均不生效）
        if (this.showHelpGuide) {
          HelpGuidePage({
            params: {
              mode: 'firstLaunch',
              onResetSettings: () => {
                this.showResetSettingsConfirmDialog();
              },
              onFinish: () => {
                this.showHelpGuide = false;
              }
            }
          })
            .width('100%')
            .height('100%')
            .transition(this.uiConfig.isAnimation
              ? TransitionEffect.OPACITY.animation({ duration: 250 })
              : TransitionEffect.IDENTITY)
        }

      }
      .width('100%')
      .height('100%')
      .backgroundColor($r('app.color.yourtube_bg_page'))

      SabrPoTokenWebRuntime()
        .position({ x: 0, y: 0 })

    }
    .id('mainNavigation')
    .mode(NavigationMode.Stack)
    .navDestination(this.PageMap)
    .titleMode(HdsNavigationTitleMode.MINI)
    .titleBar(buildYourTubeTitleBar({
      title: this.getTabLabel(this.activeTabIndex),
      onBack: () => {
        this.showOptions = true;
      },
      backIcon: $r('sys.symbol.gearshape_fill'),
      backLabel: $r('app.string.yt_option_title'),
      materialEffect: this.immersiveMaterialEffect,
      avoidLayoutSafeArea: true,
      menus: [
        buildTitleMenu($r('sys.symbol.magnifyingglass'), $r('app.string.yt_placeholder_search'), () => {
          this.openSearchPage();
        })
      ]
    }))
    .bindToScrollable([this.homeTabController.gridScroller, this.homeTabController.listScroller,
      this.shortsTabController.gridScroller, this.shortsTabController.listScroller,
      SubscriptionScrollCoordinator.scroller, FavoritesScrollCoordinator.scroller,
      LocalScrollCoordinator.scroller])
    .bindSheet($$this.showOptions, this.OptionsSheet(), {
      detents: [SheetSize.LARGE],
      dragBar: true,
      backgroundColor: $r('sys.color.background_secondary'),
      preferType: SheetType.CENTER,
      showClose: false,
      scrollSizeMode: ScrollSizeMode.CONTINUOUS,
      radius: LengthMetrics.vp(32),
      onDisappear: () => {
        this.optionsSheetActions.clearPath();
        AppStorage.setOrCreate('optionsHighlightKey', '');
        this.actionHub.emit(ActionHubEvent.OPTIONS_SHEET_CLOSED);
      }
    })
    .ignoreLayoutSafeArea([LayoutSafeAreaType.SYSTEM], [LayoutSafeAreaEdge.TOP, LayoutSafeAreaEdge.BOTTOM])
  }

  @Builder
  PageMap(name: string, param: Object) {
    if (name === 'SearchPage') {
      SearchPage({
        initialQuery: (param as SearchPageLaunchParams)?.initialQuery ?? ''
      })
    } else if (name === 'ShortsPage') {
      HdsNavDestination() {
        ShortsPage()
      }
      .hideTitleBar(true)
      .ignoreLayoutSafeArea([LayoutSafeAreaType.SYSTEM], [LayoutSafeAreaEdge.TOP, LayoutSafeAreaEdge.BOTTOM])
      .onShown(() => {
        AppStorage.setOrCreate('shortsPageVisible', true);
        // 从频道页/分享页返回：恢复被 onHidden 暂停的短视频。
        if (AppStorage.get<boolean>('shortsPausedOnHide') === true) {
          AppStorage.setOrCreate('shortsPausedOnHide', false);
          PlayerSession.getInstance().controller.syncPlay();
        }
      })
      .onHidden(() => {
        AppStorage.setOrCreate('shortsPageVisible', false);
        // 打开二级页（频道/分享）时 Shorts 页只是隐藏，不销毁：显式暂停，
        // 返回时再恢复，避免短视频音频在别的页面上继续播放。
        const session = PlayerSession.getInstance();
        if (session.controller.vm.isPlaying) {
          session.controller.syncPause();
          AppStorage.setOrCreate('shortsPausedOnHide', true);
        }
      })
      .onDisAppear(() => {
        AppStorage.setOrCreate('shortsPageVisible', false);
        AppStorage.setOrCreate('shortsPausedOnHide', false);
      })
    } else if (name === 'PlayerPage') {
      HdsNavDestination() {
        VideoPlayerPage({
          onFullScreenChange: (isFullScreen: boolean) => {
            this.isPlayerFullLandscapeScreen = isFullScreen;
          }
        })
      }
      .hideTitleBar(true)
      // Full-bleed destination: player owns status-bar inset (see PlayerPage top spacer).
      .ignoreLayoutSafeArea([LayoutSafeAreaType.SYSTEM], [LayoutSafeAreaEdge.TOP, LayoutSafeAreaEdge.BOTTOM])
      .onShown(() => {
        AppStorage.setOrCreate('playerPageVisible', true);
      })
      .onHidden(() => {
        AppStorage.setOrCreate('playerPageVisible', false);
      })
      .onDisAppear(() => {
        this.isRepliesOpen = false;
        // Do NOT force-close the options sheet here. Player pop animation can
        // finish after the user already opened settings on the main page, which
        // would set showOptions=false and make the sheet flash then dismiss.
      })
      .onBackPressed(() => {
        if (this.isRepliesOpen) {
          this.actionHub.emit(ActionHubEvent.EXIT_COMMENT_REPLIES);
          return true;
        } else if (this.isPlayerFullLandscapeScreen) {
          // 仅手动全屏生效中返回=退出全屏；分屏/挤压铺满 PlayerPage 不发布，返回直接离开播放页
          this.actionHub.emit(ActionHubEvent.EXIT_FULLSCREEN);
          return true;
        } else {
          const session = PlayerSession.getInstance();
          const pip = PiPManager.getInstance();
          if (this.pipStartInFlight) {
            logger.info('onBackPressed ignored: PiP startup already in flight');
            return true;
          }
          const backState = session.playerState;
          // 返回键进入画中画（方案 B）：pipOnReturn 且设备支持且未激活，且已有真实播放上下文——
          // 正在播放/暂停/缓冲/就绪，或已提交源正在加载（LOADING/IDLE + hasCommittedSource）；
          // 明确排除 ERROR / RELEASED / 提取中（未拿到 URL），避免弹出无法恢复的空/错小窗。
          // 仅音频会话：禁止 PiP，任何返回直接 release。
          const hasLivePlaybackContext = backState !== PlayerState.ERROR
            && backState !== PlayerState.RELEASED
            && (backState === PlayerState.PLAYING
              || backState === PlayerState.PAUSED
              || backState === PlayerState.BUFFERING
              || backState === PlayerState.READY
              || session.hasCommittedSource);
          const canEnterPiP = this.playbackConfig.pipOnReturn
            && pip.isPiPSupported()
            && !session.isPiPActive
            && !session.isAudioOnlyMode
            && hasLivePlaybackContext;
          logger.info(`onBackPressed canEnterPiP=${canEnterPiP} | pipOnReturn=${this.playbackConfig.pipOnReturn} supported=${pip.isPiPSupported()} isReady=${pip.isReady} isPiPActive=${session.isPiPActive} audioOnly=${session.isAudioOnlyMode} state=${backState} inFlight=${session.hasInFlightPlayback} committed=${session.hasCommittedSource}`);
          if (canEnterPiP) {
            const backSessionId = session.sessionId;
            this.pipStartInFlight = true;
            // 返回 = 弹 PiP：先锁定 PIP 呈现态（视频保持 ON），再 startPiP + pop。
            PlayerPresentation.onPipStarted();
            session.beginPipHandoff();
            const cancelPipStart = (reason: string): void => {
              this.pipStartInFlight = false;
              if (session.sessionId === backSessionId) {
                session.cancelPipHandoff();
                PlayerPresentation.onPipStopped(false);
              }
              logger.warn(`${reason}; keeping PlayerPage visible`);
            };
            const startAndPop = (): void => {
              if (session.sessionId !== backSessionId || !this.isPlayerPageAtTop()) {
                this.pipStartInFlight = false;
                logger.info(`onBackPressed PiP start aborted before startPiP: session changed (${backSessionId} -> ${session.sessionId})`);
                return;
              }
              pip.startPiP().then((started: boolean) => {
                this.pipStartInFlight = false;
                if (session.sessionId !== backSessionId) {
                  logger.info(`onBackPressed PiP start superseded after startPiP (${backSessionId} -> ${session.sessionId})`);
                  if (started) {
                    pip.stopPiP().catch(() => {});
                  }
                  return;
                }
                if (!started) {
                  cancelPipStart('startPiP on back failed');
                  return;
                }
                if (this.isPlayerPageAtTop()) {
                  this.navPathStack.pop();
                }
              }).catch((e: Error) => {
                cancelPipStart(`startPiP on back failed: ${e.message}`);
              });
            };
            if (pip.isReady) {
              startAndPop();
            } else {
              const hostContext = this.getUIContext()?.getHostContext() as common.UIAbilityContext;
              pip.init(hostContext, 16, 9).then((ok: boolean) => {
                if (session.sessionId !== backSessionId || !this.isPlayerPageAtTop()) {
                  this.pipStartInFlight = false;
                  logger.info(`onBackPressed PiP init superseded (${backSessionId} -> ${session.sessionId})`);
                  return;
                }
                if (ok && pip.isReady) {
                  startAndPop();
                  return;
                }
                cancelPipStart('PiP controller init on back failed');
              }).catch((e: Error) => {
                cancelPipStart(`PiP init on back failed: ${e.message}`);
              });
            }
            return true;
          }
          // 仅音频模式返回：若在支持的手机/平板/2in1 且存在存活播放上下文，保留音频会话并退回主界面显示 HdsTabs 迷你栏；
          // 严格与画中画互斥（canEnterPiP 已排除 audioOnly 且 !session.isPiPActive）。
          const canEnterMiniBar = session.isAudioOnlyMode
            && !session.isPiPActive
            && !session.isPipHandoffPending
            && !session.isPipRestoring
            && hasLivePlaybackContext
            && MaterialUtil.isHandednessAdaptiveDevice();
          if (canEnterMiniBar) {
            logger.info(`onBackPressed enterMiniBarMode video=${session.currentVideo?.videoId || ''} state=${backState}`);
            session.enterMiniBarMode();
            this.navPathStack.pop();
            return true;
          }
          session.release(true);
          this.navPathStack.pop();
          return true;
        }
      })
    } else if (name === 'UserPage') {
      UserPage({
        channel: (param as SearchChannelItem) ?? new SearchChannelItem(0, '', 'Unknown', '', '', '', '', '#CCCCCC')
      })
    } else if (name === 'PlaylistDetailPage') {
      PlaylistDetailPage({
        playlist: (param as SearchPlaylistItem) ?? new SearchPlaylistItem(0, '', 'Untitled', '', '', '', '', '#CCCCCC')
      })
    } else if (name === 'SubscriptionFeedPage') {
      SubscriptionFeedPage()
    }
  }

  @Builder TabContentSection(index: number) {
    if (index === 0) {
      HomeTabContent({
        controller: this.homeTabController,
        feedMode: 'long'
      })
    } else if (index === 1) {
      HomeTabContent({
        controller: this.shortsTabController,
        feedMode: 'short'
      })
    } else if (index === 2) {
      SubscriptionManagePage()
    } else if (index === 3) {
      FavoritesPage()
    } else if (index === 4) {
      LocalPage({
        onSwitchOuterTab: (targetIndex: number) => {
          this.switchRootTab(targetIndex);
        }
      })
    }
  }

  /** Options sheet 内容宿主（原 OptionsPanel）：导航栈与各子页 destination 归 OptionsSheetHost */
  @Builder
  OptionsSheet() {
    OptionsSheetHost({
      params: {
        actions: this.optionsSheetActions,
        appLangItems: this.appLangItems,
        contentLangItems: this.contentLangItems,
        contentCountryItems: this.contentCountryItems,
        onClose: () => {
          this.showOptions = false;
        },
        updateUiConfig: (mutator: (cfg: UIConfig) => void) => {
          this.updateUiConfig(mutator);
        },
        updatePlaybackConfig: (mutator: (cfg: PlaybackConfig) => void) => {
          this.updatePlaybackConfig(mutator);
        },
        updateExperimentalConfig: (mutator: (cfg: ExperimentalConfig) => void) => {
          this.updateExperimentalConfig(mutator);
        },
        applyLanguageSelection: (languageCode: string) => {
          this.applyLanguageSelection(languageCode);
        },
        applyDarkModeSelection: (mode: YourtubeDarkMode) => {
          this.applyDarkModeSelection(mode);
        },
        reloadHomeForSearchLocaleChange: () => {
          this.reloadHomeForSearchLocaleChange();
        },
        refreshHomeAfterAuthChange: () => {
          this.refreshHomeAfterAuthChange();
        },
        refreshHomeAfterFeedStyleChange: () => {
          this.refreshHomeAfterFeedStyleChange();
        },
        handleLoginSuccess: () => {
          this.handleLoginSuccess();
        },
        onPlayerClientChanged: (guest: string, auth: string) => {
          this.onPlayerClientChanged(guest, auth);
        },
        onResetSettings: () => {
          this.showResetSettingsConfirmDialog();
        },
        onClearAllData: () => {
          this.showClearAllDataConfirmDialog();
        }
      }
    })
  }


  private applyDarkModeSelection(mode: YourtubeDarkMode): void {
    this.updateUiConfig(cfg => cfg.darkMode = mode);

    // 延迟设置颜色模式，避免干扰 Select 组件的当前帧更新
    Promise.resolve().then(() => {
      const colorMode = ColorModeManager.resolveMode(mode);
      AppStorage.setOrCreate('currentColorMode', colorMode);
      const uiContext = this.getUIContext();
      const hostContext = uiContext?.getHostContext() as common.UIAbilityContext;
      if (hostContext) {
        hostContext.getApplicationContext().setColorMode(colorMode);
        ColorModeManager.publishEffectiveColorMode(hostContext, mode);
      }
    });
  }

  /**
   * 官方底部页签样式（BottomTabBarStyle + TabBarSymbol）：
   * - normal / selected 各给一版 symbol（线框 → 实心），切页签时由系统播放
   *   自带的图标切换动效（无需手写 symbolEffect）；
   * - 图标与文字的选中/未选中颜色仍走本 App 主题色；
   * - 不再使用自定义 tabBar 画法（主色底块 / 阴影 / 位移），保持官方观感。
   */
  private buildTabStyle(index: number): BottomTabBarStyle {
    const normalIcons: Resource[] = [
      $r('sys.symbol.house'), $r('sys.symbol.play_circle'),
      $r('sys.symbol.person_2'), $r('sys.symbol.heart'), $r('sys.symbol.folder')
    ];
    const selectedIcons: Resource[] = [
      $r('sys.symbol.house_fill'), $r('sys.symbol.play_circle_fill'),
      $r('sys.symbol.person_2_fill'), $r('sys.symbol.heart_fill'), $r('sys.symbol.folder_fill')
    ];
    const normal = new SymbolGlyphModifier(normalIcons[index])
      .fontColor([$r('app.color.yourtube_text_primary')]);
    const selected = new SymbolGlyphModifier(selectedIcons[index])
      .fontColor([this.themePrimary]);
    const style = new BottomTabBarStyle({ normal: normal, selected: selected }, this.getTabLabel(index));
    style.labelStyle({
      unselectedColor: $r('app.color.yourtube_text_primary'),
      selectedColor: this.themePrimary,
      font: { size: 11 }
    });
    return style;
  }

  private savePlaybackConfig(next: PlaybackConfig): void {
    // 配置对象是响应式的（@Observed + @Track），这里只落盘 + 同步会话级开关。
    PlaybackConfig.saveToPreferences(next);
    // 设置变更立即对当前会话的队列自动播放开关生效
    AppStorage.setOrCreate('autoPlayQueue', next.autoPlayNext);
  }

  private showResetSettingsConfirmDialog(): void {
    const uiContext: UIContext = this.getUIContext();
    uiContext.showAlertDialog({
      title: $r('app.string.yt_option_reset_settings'),
      message: $r('app.string.yt_confirm_reset_settings'),
      autoCancel: true,
      alignment: DialogAlignment.Center,
      offset: { dx: 0, dy: -20 },
      buttonDirection: DialogButtonDirection.HORIZONTAL,
      buttons: [
        {
          value: $r('app.string.yt_action_cancel'),
          action: () => {}
        },
        {
          value: $r('app.string.yt_action_confirm'),
          action: () => {
            this.runRecovery(false);
          }
        }
      ],
      cancel: () => {},
      onWillDismiss: (dismissDialogAction: DismissDialogAction) => {
        if (dismissDialogAction.reason === DismissReason.PRESS_BACK) {
          dismissDialogAction.dismiss();
        }
        if (dismissDialogAction.reason === DismissReason.TOUCH_OUTSIDE) {
          dismissDialogAction.dismiss();
        }
      }
    });
  }

  private showClearAllDataConfirmDialog(): void {
    const uiContext: UIContext = this.getUIContext();
    uiContext.showAlertDialog({
      title: $r('app.string.yt_option_clear_all_data'),
      message: $r('app.string.yt_confirm_clear_all_data'),
      autoCancel: true,
      alignment: DialogAlignment.Center,
      offset: { dx: 0, dy: -20 },
      buttonDirection: DialogButtonDirection.HORIZONTAL,
      buttons: [
        {
          value: $r('app.string.yt_action_cancel'),
          action: () => {}
        },
        {
          value: $r('app.string.yt_action_clear'),
          fontColor: this.themePrimary,
          action: () => {
            this.runRecovery(true);
          }
        }
      ],
      cancel: () => {},
      onWillDismiss: (dismissDialogAction: DismissDialogAction) => {
        if (dismissDialogAction.reason === DismissReason.PRESS_BACK) {
          dismissDialogAction.dismiss();
        }
        if (dismissDialogAction.reason === DismissReason.TOUCH_OUTSIDE) {
          dismissDialogAction.dismiss();
        }
      }
    });
  }

}
