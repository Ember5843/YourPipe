import { AppLog } from '../common/AppLog';
import { AbilityConstant, UIAbility, Want, Configuration } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { i18n } from '@kit.LocalizationKit';
import { PreferencesStore } from '../common/PreferencesStore';
import { AppState, UIConfig, YourtubeDarkMode } from '../common/AppState';
import { AiListStore } from '../common/experimental/AiListStore';
import { PlaybackConfig } from '../common/PlaybackConfig';
import { ColorModeManager } from '../common/ColorModeManager';
import { LanguageManager } from '../common/LanguageManager';
import { BackgroundTaskManager, AvPlayerController, LocalMediaProxy, PlayerState } from 'mediaservice';
import { EnhancedLogger, PlaybackPreferences, ContextProvider } from 'mediaservice';
import { AuthSessionManager, ChallengeCookies, YTCoreLogger, YoutubeJavaScriptPlayerManager,
  YoutubePlayerClientConfig, getPlaybackAuthSnapshot } from 'youtube_core';
import { AuthStateHelper } from '../common/AuthStateHelper';
import { AppLogStore } from '../common/AppLogStore';
import { PlaybackContinuationService } from '../features/player/PlaybackContinuationService';
import { NetworkProxyConfig } from '../common/NetworkProxyConfig';
import { UpdateChecker, UpdateCheckResult } from '../common/UpdateChecker';
import { NetworkHandoverService } from '../common/NetworkHandoverService';
import { PlayerSession } from '../common/PlayerSession';
import { WatchHistoryStore } from '../common/WatchHistoryStore';
import { PlayerPresentation } from '../common/PlayerPresentation';
import { YouTubePlayService } from '../features/player/YouTubePlayService';
import { SabrWebViewPoTokenProvider } from '../features/player/SabrWebViewPoTokenProvider';
import { SubtitleTranslationService } from '../features/player/translate/SubtitleTranslationService';
import { PlaybackRestoreGuard } from '../common/PlaybackRestoreGuard';
import { PLAYER_REVIVE_REQUEST_KEY } from '../common/PlayerReviveSignal';
import type { EngineConfig, PlaybackPreferencesSnapshot } from 'mediaservice';

const logger = AppLog.getInstance('EntryAbility');


export default class EntryAbility extends UIAbility {
  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    AppStorage.setOrCreate('context', this.context);
    AppStorage.setOrCreate('playerLoading', false);
    try {
      this.context.setRestoreEnabled(true);
    } catch (err) {
      logger.warn(`setRestoreEnabled(true) failed: ${JSON.stringify(err)}`);
    }
    try {
      this.context.setMissionContinueState(AbilityConstant.ContinueState.INACTIVE);
    } catch (err) {
      logger.warn(`setMissionContinueState(INACTIVE) on create failed: ${JSON.stringify(err)}`);
    }
    try {
      let systemLanguage: string = i18n.System.getSystemLanguage();
      let systemRegion: string = i18n.System.getSystemRegion();
      logger.info(`System Language: ${systemLanguage}, Region: ${systemRegion}`);

      PreferencesStore.init(this.context);
      // 续播恢复必须排在 PreferencesStore.init 之后：PlaybackRestoreGuard 读的是持久化的
      // 「用户已显式停止」标记，而 getString 在未初始化时只会返回 fallback —— 守卫会静默失效，
      // 系统沙箱里 7 天内残留的旧备份就会把用户已经放下的视频重新顶回播放页。
      this.handleContinuationWant(want, launchParam);
      WatchHistoryStore.init(this.context.filesDir);
      AppState.init();
      AiListStore.getInstance().init(this.context);
      // 把 UIAbilityContext 读取注入 mediaservice（惰性 getter），
      // 避免 AvSessionManager / 后台长时任务直接 AppStorage.get('context')。
      ContextProvider.setProvider(() => this.context);
      // 把 UI 偏好读取注入 mediaservice，避免 controller 直接依赖 AppStorage
      PlaybackPreferences.setProvider(() => {
        const ui = AppStorage.get<UIConfig>('uiConfig') ?? new UIConfig();
        const pb = AppStorage.get<PlaybackConfig>('playbackConfig') ?? new PlaybackConfig();
        // Audio track ranking (PipePipe preferred_audio_language default "original").
        // Only use content language when user explicitly set it — never force en-GB.
        const contentLang = (ui.searchLanguage || '').trim();
        const preferredAudio = contentLang.length > 0 && contentLang !== 'default'
          ? contentLang
          : 'original';
        const snapshot: PlaybackPreferencesSnapshot = {
          searchLanguage: preferredAudio,
          defaultQuality: pb.defaultQuality,
          mobileQuality: pb.mobileQuality,
          subtitleOffsetMs: pb.subtitleOffsetMs,
          audioNormalizeEnabled: pb.audioNormalizeEnabled,
          audioDelayMs: pb.audioDelayMs,
          preferHdr: pb.preferHdr,
        };
        return snapshot;
      });
      // 注入字幕认证头提供者：tlang 自动翻译需要登录态 Cookie + SAPISIDHASH。
      // Use the CURRENT SOURCE's captured auth snapshot, not the live global
      // state: toggling playback auth while an old source is playing must not
      // mix new credentials into the old video's subtitle request.
      AvPlayerController.setSubtitleAuthHeaderProvider(async () => {
        const authHeaders: Record<string, string> = {};
        const ctxKey = PlayerSession.getInstance().getCurrentAuthContextKey();
        const snapshot = ctxKey.length > 0 ? getPlaybackAuthSnapshot(ctxKey) : undefined;
        if (snapshot) {
          if (!snapshot.hasWebAuth) {
            return authHeaders;
          }
          if (snapshot.webCookie.length > 0) {
            authHeaders['Cookie'] = snapshot.webCookie;
          }
          const authz = await snapshot.getWebAuthorizationHeader();
          if (authz && authz.length > 0) {
            authHeaders['Authorization'] = authz;
          }
          return authHeaders;
        }
        const mgr = AuthSessionManager.getInstance();
        if (!mgr) {
          return authHeaders;
        }
        const cookie = mgr.getCookieStringForPlayback();
        if (cookie && cookie.length > 0) {
          authHeaders['Cookie'] = cookie;
          const authz = await mgr.getWebAuthorizationHeader();
          if (authz && authz.length > 0) {
            authHeaders['Authorization'] = authz;
          }
        }
        return authHeaders;
      });
      // 注入字幕 PoToken 提供者：仅命中 exp=xpe/xpv 或首次 0-cue 时按需复用 SabrWebViewPoTokenProvider，不阻塞常规播放。
      AvPlayerController.setSubtitlePoTokenProvider(async (videoId: string): Promise<string | undefined> => {
        if (!videoId || videoId.length === 0) {
          return undefined;
        }
        const ctxKey = PlayerSession.getInstance().getCurrentAuthContextKey();
        const visitorData = YoutubeJavaScriptPlayerManager.getSessionVisitorData(
          undefined, ctxKey.length > 0 ? ctxKey : undefined) || '';
        if (visitorData.length === 0) {
          return undefined;
        }
        try {
          return await SabrWebViewPoTokenProvider.getInstance().getDashPoToken(
            visitorData, videoId, ctxKey.length > 0 ? ctxKey : undefined);
        } catch (e) {
          logger.warn(`subtitle PoToken provider failed video=${videoId}: ${(e as Error).message || e}`);
          return undefined;
        }
      });
      // 注入 tlang 429 降级处理器：未登录/共享 IP 命中 tlang 429 时自动改拉原生轨 + 客户端多路翻译，彻底绕开限流。
      AvPlayerController.setSubtitleTlangFallbackHandler(async (
        controller,
        videoId,
        failedTlangUrl,
        tracks,
        isSecondary
      ): Promise<boolean> => {
        return SubtitleTranslationService.getInstance().translateFallbackForTlang(
          controller,
          videoId,
          failedTlangUrl,
          tracks,
          isSecondary
        );
      });
      // 注入 MPV 引擎配置提供者
      AvPlayerController.setEngineConfigProvider(() => {
        const pb = AppStorage.get<PlaybackConfig>('playbackConfig') ?? new PlaybackConfig();
        return {
          mpvHwdecEnabled: pb.hwdecEnabled,
          mpvCacheSecs: parseInt(pb.cacheSecs, 10),
          mpvDemuxerReadaheadSecs: parseInt(pb.demuxerReadaheadSecs, 10),
          mpvDemuxerMaxBytes: parseInt(pb.demuxerMaxBytes, 10),
          mpvGpuApi: pb.gpuApi,
          mpvShaderCacheDir: `${this.context.cacheDir}/mpv-shader-cache`,
        } as EngineConfig;
      });
      // 日志初始化：尽早建立日志列表，根据持久化开关决定是否开始记录
      const logEnabled = PreferencesStore.getString('cfg_enableLogger', 'false') === 'true';
      AppLogStore.init(logEnabled, this.context.filesDir);
      AuthSessionManager.init(this.context);
      ChallengeCookies.init(this.context);
      // 凭据内部失效路径（invalid_grant / 服务端清除 SID 等）也触发状态刷新。
      AuthSessionManager.setAuthStateChangeListener(() => {
        AvPlayerController.clearTlangRateLimit();
        AuthStateHelper.refresh();
      });
      // Stream client per-state settings (Options → 播放端点): guest default
      // visionos, signed-in default mweb. Configure BEFORE the first refresh so
      // the initial context key is captured against the reconciled endpoint
      // (refresh() itself reconciles, so no refresh-before-reconcile drift).
      const pbConfig = AppStorage.get<PlaybackConfig>('playbackConfig') ?? new PlaybackConfig();
      YoutubePlayerClientConfig.setConfiguredClients(pbConfig.guestPlayerClient, pbConfig.authPlayerClient);
      AuthStateHelper.refresh();
      // 注入 EnhancedLogger sink，覆盖所有 mediaservice 调用
      EnhancedLogger.setSink((level, tag, message) => {
        AppLogStore.push(level, tag, message);
      });
      // 注入 YTCoreLogger sink，覆盖所有 youtube_core 调用
      YTCoreLogger.setSink((level, tag, message) => {
        AppLogStore.push(level, tag, message);
      });
      // Gate on proxy readiness (AppState.init() above already kicked off
      // applySystemAndProviders): startAppPrewarm hits the network (cipher JS /
      // watch fetch), and running it inside the async proxy-apply window would
      // go direct and leak the exit IP for proxy users. warmRuntime rides the
      // same chain and is gated with it.
      // Late visitorData arrival (background watch verify) also triggers the
      // BotGuard warm-up; warmRuntime is idempotent.
      YoutubeJavaScriptPlayerManager.setVisitorDataListener((visitorData: string) => {
        SabrWebViewPoTokenProvider.getInstance().warmRuntime(visitorData);
      });
      logger.debug('cipher prewarm gated on proxy readiness');
      NetworkProxyConfig.awaitReady()
        .then(() => YoutubeJavaScriptPlayerManager.startAppPrewarm(this.context))
        .then(() => {
          // Layer 1: BotGuard init belongs to app startup, not mid-playback.
          // Do NOT gate this on getPrewarmedVisitorData(): the cipher disk fast
          // path resolves before the background watch verify captures
          // visitorData, so the old check silently skipped the warm-up and the
          // first /player paid the whole cold mint (measured ~3.8s). The
          // local-DOM generator re-parses the home page and pins the fresh
          // identity itself, so starting without a known visitorData is safe.
          // The WebView may still be attaching; the provider queues the warm-up
          // until setMinter fires.
          SabrWebViewPoTokenProvider.getInstance().warmRuntime();
        })
        .catch((e: Error) => logger.warn(`Cipher prewarm failed: ${e.message || e}`));
      this.startPlaybackPrewarm();
      // Network-handover adaptation: on a default-network switch, abort stale
      // in-flight proxy/SABR connections so playback fails fast and recovers
      // on the new network instead of stalling until timeouts.
      NetworkHandoverService.start();
      this.scheduleStartupUpdateCheck();
      LanguageManager.applyPersistedLanguage();
      ColorModeManager.applyPersistedMode(this.context);
    } catch (err) {
      logger.error(`onCreate failed: ${JSON.stringify(err)}`);
    }
    logger.info('Ability onCreate');
  }

  /** 启动 4s 后静默检查一次 GitHub Releases；不弹 toast/对话框。 */
  private scheduleStartupUpdateCheck(): void {
    const cfg = AppStorage.get<UIConfig>('uiConfig');
    if (!cfg || cfg.checkGithubUpdates === false || cfg.checkUpdatesOnStartup === false) {
      logger.info('startup update check skipped by config');
      return;
    }
    setTimeout(() => {
      NetworkProxyConfig.awaitReady()
        .then(() => UpdateChecker.check('startup'))
        .then((result: UpdateCheckResult) => {
          logger.info(`startup update check status=${result.status} `
            + `remote=${result.remoteVersionName} rateLimited=${result.rateLimited}`);
          if (result.status === 'updateAvailable') {
            AppStorage.setOrCreate('startupUpdatePromptAt', Date.now());
          }
        })
        .catch((e: Error) => logger.warn(`startup update check failed: ${e.message}`));
    }, 4000);
  }

  private startPlaybackPrewarm(): void {    const startedAt = Date.now();
    PlayerSession.getInstance().prewarmPlaybackEngine().then(() => {
      logger.info(`Playback prewarm MPV ready elapsed=${Date.now() - startedAt}ms`);
    }).catch((e: Error) => {
      logger.warn(`Playback prewarm MPV failed: ${e.message || e}`);
    });
    LocalMediaProxy.warmup().then((ok: boolean) => {
      logger.info(`Playback prewarm proxy ready=${ok} elapsed=${Date.now() - startedAt}ms`);
    }).catch((e: Error) => {
      logger.warn(`Playback prewarm proxy failed: ${e.message || e}`);
    });
    const service = YouTubePlayService.getInstance(this.context);
    // P0-2 (TTFF): proxy-side startup gate — demand-side SIDX/segment fetches
    // wait for the pending pot injection without blocking play() submission.
    LocalMediaProxy.setStartupUrlGate(() => service.awaitPendingDashPoToken());
    // Gate the network parts (extractor bootstrap + clientVersion sw.js fetch)
    // on proxy readiness so they never run in the async proxy-apply window and
    // leak direct. MPV engine creation / loopback warmup above are local-only
    // and stay immediate.
    logger.debug('extractor prewarm gated on proxy readiness');
    NetworkProxyConfig.awaitReady()
      .then(() => service.initialize())
      .then(() => service.prewarmClientVersion())
      .then(() => {
        logger.info(`Playback prewarm extractor ready elapsed=${Date.now() - startedAt}ms`);
      }).catch((e: Error) => {
        logger.warn(`Playback prewarm extractor failed: ${e.message || e}`);
      });
  }

  onNewWant(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    this.handleContinuationWant(want, launchParam);
  }

  onSaveState(reason: AbilityConstant.StateType, wantParam: Record<string, Object>): AbilityConstant.OnSaveResult {
    try {
      WatchHistoryStore.flushIfDirty();
      // 系统因后台资源管控回收进程前保存播放现场；恢复时强制保持暂停态，避免次日点回突然出声。
      const ok = PlaybackContinuationService.writeWantParam(wantParam, true);
      logger.info(`onSaveState reason=${reason} saved=${ok}`);
      return ok ? AbilityConstant.OnSaveResult.ALL_AGREE : AbilityConstant.OnSaveResult.ALL_REJECT;
    } catch (err) {
      logger.error(`onSaveState failed: ${JSON.stringify(err)}`);
      return AbilityConstant.OnSaveResult.ALL_REJECT;
    }
  }

  onContinue(wantParam: Record<string, Object>): AbilityConstant.OnContinueResult {
    try {
      const ok = PlaybackContinuationService.writeWantParam(wantParam);
      if (!ok) {
        return AbilityConstant.OnContinueResult.REJECT;
      }
      PlayerSession.getInstance().controller.syncPause();
      return AbilityConstant.OnContinueResult.AGREE;
    } catch (err) {
      logger.error(`onContinue failed: ${JSON.stringify(err)}`);
      return AbilityConstant.OnContinueResult.REJECT;
    }
  }

  onDestroy(): void {
    NetworkHandoverService.stop();
    // 用户主动退出（返回键退出 / 多任务上滑清卡片 / terminateSelf）会走 onDestroy，
    // 系统因资源回收强制终止进程不会（官方「应用退出」文档）。所以这里落显式停止标记：
    // 主动退出后再打开不应跳回之前的视频（系统沙箱里的旧备份保留 7 天且无法事后清除）。
    // 「后台正在播被系统回收 → 播放器活过来」不经过 onDestroy，恢复能力不受影响。
    PlaybackRestoreGuard.markExplicitStop('ability-destroy');
    PlayerSession.getInstance().controller.releaseVideo(0);
    logger.info('Ability onDestroy');
  }

  onConfigurationUpdate(newConfig: Configuration): void {
    logger.info(`onConfigurationUpdate: ${JSON.stringify(newConfig)}`);
    // 配置更新回调：语言、深色模式等系统配置变化时触发。
    // 当用户选择跟随系统时，系统深色模式变化需要同步到 effectiveColorMode，
    // 否则退出播放页等场景的状态栏内容颜色会沿用旧值。
    const uiConfig: UIConfig = AppStorage.get<UIConfig>('uiConfig') ?? new UIConfig();
    if (uiConfig.darkMode === YourtubeDarkMode.SYSTEM) {
      ColorModeManager.publishEffectiveColorMode(this.context, YourtubeDarkMode.SYSTEM);
    }
    // 语言切换由 LanguageManager.applyPersistedLanguage() 在 onCreate 时应用，
    // 运行时切换由 Index.ets applyLanguageSelection() 调用 i18n.System.setAppPreferredLanguage() 完成。
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    // Main window is created, set main page for this ability
    logger.info('Ability onWindowStageCreate');

    windowStage.loadContent('product/Index', (err) => {
      if (err.code) {
        logger.error(`Failed to load the content. Cause: ${JSON.stringify(err)}`);
        return;
      }
      logger.info('Succeeded in loading the content.');
      const uiContext: UIContext | undefined = windowStage.getMainWindowSync().getUIContext();
      AppStorage.setOrCreate('uiContext', uiContext);
      // Initialize WindowUtil to set deviceWidth and deviceHeight
      import('../common/utils/WindowUtil').then((WindowUtilModule) => {
        WindowUtilModule.WindowUtil.getInstance().setWindowStage(windowStage);
      });
    });
  }

  onWindowStageDestroy(): void {
    // Main window is destroyed, release UI related resources
    logger.info('Ability onWindowStageDestroy');
  }

  onForeground(): void {
    logger.info('Ability onForeground');
    // PAGE + force video ON (also restores after share/cast sheets).
    PlayerPresentation.onAbilityForeground();
    // 回到前台时让播放页复核一次：长时间锁屏 / 后台冻结后媒体管线可能已死（灰按钮）。
    AppStorage.setOrCreate(PLAYER_REVIVE_REQUEST_KEY, Date.now());
  }

  onBackground(): void {
    logger.info('Ability onBackground');
    // 观看历史进度 tick 是延迟落盘的，退后台先把脏数据刷掉，防止被杀后丢进度。
    WatchHistoryStore.flushIfDirty();
    // 后台长时任务由 PlayerStateMachine 统一管理；此处保留兜底注册以应对极端时序
    // （重复注册返回 9800005 会被静默忽略，详见 BackgroundTaskManager）。
    // 仅在正在播放/起播缓冲时才兜底注册；暂停态不应反向申请 AUDIO_PLAYBACK 长时任务。
    const playerState = PlayerSession.getInstance().playerState;
    const isPlaybackActive = playerState === PlayerState.PLAYING
      || playerState === PlayerState.BUFFERING || playerState === PlayerState.READY
      || playerState === PlayerState.LOADING;
    if (isPlaybackActive) {
      BackgroundTaskManager.startContinuousTask(this.context);
    } else {
      logger.debug(`onBackground: skip safety-net continuous task, playerState=${playerState}`);
    }
    // BACKGROUND may arm delayed video-off; PiP/OVERLAY keep video ON.
    PlayerPresentation.onAbilityBackground();
  }

  private handleContinuationWant(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    const isContinuation = launchParam.launchReason === AbilityConstant.LaunchReason.CONTINUATION;
    const hasSavedPayload = !!(want?.parameters && typeof want.parameters[PlaybackContinuationService.WANT_PAYLOAD_KEY] === 'string');
    if (!isContinuation && !hasSavedPayload) {
      return;
    }
    if (PlaybackRestoreGuard.isExplicitlyStopped()) {
      logger.info('Restore/continuation launch ignored: user explicitly stopped playback');
      return;
    }
    const payload = PlaybackContinuationService.extractFromWantParameters(want.parameters);
    if (!payload) {
      logger.warn(`Restore/continuation launch ignored: payload missing or invalid (isContinuation=${isContinuation})`);
      return;
    }
    logger.info(`Queued playback restore from ${isContinuation ? 'continuation' : 'saved_state'} videoId=${payload.videoId}`);
    AppStorage.setOrCreate(PlaybackContinuationService.APP_STORAGE_PENDING_KEY, JSON.stringify(payload));
  }
}
