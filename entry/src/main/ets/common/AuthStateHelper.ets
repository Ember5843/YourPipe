import {
  AuthSessionManager,
  AuthAccountStatus,
  YoutubeJavaScriptPlayerManager,
  YoutubePlayerClientConfig,
  currentSabrAuthContextKey,
  clearPlaybackAuthSnapshots
} from 'youtube_core';
import web_webview from '@ohos.web.webview';
import { sabrSessionStore } from 'mediaservice';
import { SabrWebViewPoTokenProvider } from '../features/player/SabrWebViewPoTokenProvider';
import { AppLog } from './AppLog';

const logger = AppLog.getInstance('AuthStateHelper');

export class AuthStateHelper {
  /**
   * Credential-rail fingerprint of the last observed auth state. Only tracks
   * rail, explicit account revision and playback-auth policy; never credential material.
   */
  private static lastCredentialFingerprint: string = '';
  /** Last active playback auth context key (captured AFTER endpoint reconcile). */
  private static lastContextKey: string = '';

  /**
   * Single entry point after any auth-state mutation. Reconciles the per-state
   * playback endpoint FIRST, then computes the effective context key, then
   * handles credential-change retirement. Callers must not call
   * reconcilePlaybackClient()/reset after this in a different order.
   */
  static refresh(): void {
    const session = AuthSessionManager.getInstance() ?? undefined;
    AuthStateHelper.reconcileInternal(session);
    const status = session ? session.getStatus() : new AuthAccountStatus();
    AppStorage.setOrCreate('authStatus', status);
    AuthStateHelper.resetIdentityIfCredentialChanged(session);
  }

  /**
   * 登录态/鉴权开关变化后的统一后置动作：按当前有效播放鉴权重置 stream
   * client 选择（PipePipe reconcileYoutubePlayerClient：登录 → 配置的 auth
   * 端点（默认 mweb SABR），游客 → 配置的 guest 端点（默认 visionos）；
   * 清除手动 pin）。启动、登录、登出、鉴权开关都必须走这里。
   */
  static reconcilePlaybackClient(): void {
    const session = AuthSessionManager.getInstance() ?? undefined;
    AuthStateHelper.reconcileInternal(session);
    AuthStateHelper.lastContextKey = currentSabrAuthContextKey();
  }

  private static reconcileInternal(session?: AuthSessionManager): void {
    const usePlaybackAuth = session?.isAuthEnabledForPlayback() === true;
    const oauthOnly = session?.hasTvAuthForPlayback() === true && session?.hasWebAuthForPlayback() !== true;
    YoutubePlayerClientConfig.resetToAuthDefault(usePlaybackAuth, oauthOnly);
    logger.info(`playback client reconciled state=${usePlaybackAuth ? 'auth' : 'guest'} `
      + `oauthOnly=${oauthOnly} client=${YoutubePlayerClientConfig.getYoutubePlayerClient()}`);
  }

  /**
   * 播放端点设置变更（Options → 播放端点）的统一后置动作：更新 per-state
   * 配置并按当前鉴权态重选端点；端点不同会落到新的上下文隔离键，旧上下文的
   * 身份/token 缓存保留给旧播放源与来回切换复用，不中止正在进行的旧会话。
   * 若只改了另一个状态的端点（当前活动端点未变），当前上下文完全不受影响。
   */
  static applyPlayerClientConfig(guestClient: string, authClient: string): void {
    const session = AuthSessionManager.getInstance() ?? undefined;
    const prevCtx = currentSabrAuthContextKey();
    YoutubePlayerClientConfig.setConfiguredClients(guestClient, authClient);
    AuthStateHelper.reconcileInternal(session);
    const nextCtx = currentSabrAuthContextKey();
    AuthStateHelper.lastContextKey = nextCtx;
    if (prevCtx !== nextCtx) {
      // Warm the newly active context in the background; old context caches are
      // kept intact (isolated by context key) for switch-back / still-playing source.
      SabrWebViewPoTokenProvider.getInstance().warmRuntime();
    }
    logger.info(`player client config applied guest=${guestClient} auth=${authClient} `
      + `active=${YoutubePlayerClientConfig.getYoutubePlayerClient()} prevCtx=${prevCtx} nextCtx=${nextCtx}`);
  }

  /**
   * - 凭据变更（登录 / 登出 / 换号 / 服务端清凭据）：所有旧上下文一起退役，
   *   清身份 pin + token 缓存 + minter + 旧快照，并关闭所有旧播放 lease
   *   （离线下载 `|dl` 不受影响）。
   * - 仅播放鉴权策略 / 端点变化（同一批凭据）：新旧上下文键不同，旧上下文的
   *   身份/token/minter 缓存保留给旧源与回切复用；不清理、不中止旧播放。
   */
  private static resetIdentityIfCredentialChanged(session?: AuthSessionManager): void {
    const fingerprint = AuthStateHelper.credentialFingerprint(session);
    const previous = AuthStateHelper.lastCredentialFingerprint;
    AuthStateHelper.lastCredentialFingerprint = fingerprint;
    const prevCtx = AuthStateHelper.lastContextKey;
    const nextCtx = currentSabrAuthContextKey();
    AuthStateHelper.lastContextKey = nextCtx;
    // First observation (app startup): nothing pinned yet in this process.
    if (previous.length === 0 || previous === fingerprint) {
      return;
    }
    const credentialChanged = AuthStateHelper.credentialPart(previous)
      !== AuthStateHelper.credentialPart(fingerprint);
    if (credentialChanged) {
      logger.info(`auth credentials changed (${previous} → ${fingerprint}); `
        + 'retiring every old context identity + pot caches + playback leases');
      YoutubeJavaScriptPlayerManager.resetAllSessionVisitorData();
      YoutubeJavaScriptPlayerManager.resetPrewarmedVisitorData();
      SabrWebViewPoTokenProvider.getInstance().resetForAuthChange();
      clearPlaybackAuthSnapshots();
      sabrSessionStore.closeAllPlaybackLeases('auth credentials changed');
    } else {
      // Policy toggle / endpoint change: old and new context keys differ, so
      // the old context stays isolated and reusable (fast switch-back, old
      // playing source keeps its own snapshot/session untouched).
      logger.info(`playback auth policy changed (${previous} → ${fingerprint}); `
        + `activating new ctx=${nextCtx} (old ctx=${prevCtx} kept isolated)`);
    }
    // Re-warm against the new state in the background.
    SabrWebViewPoTokenProvider.getInstance().warmRuntime();
  }

  /**
   * Drop the ArkWeb cookie store. The login page detects an existing session
   * from WebCookieManager; leaving the previous account's cookies behind makes
   * a post-sign-out login silently reuse that account (and re-save it).
   * The PoToken runtime is a loadData page in the same store — it re-bootstraps
   * on the next mint, which is exactly what the caller's warmRuntime does.
   */
  static clearWebViewCookies(reason: string): void {
    try {
      web_webview.WebCookieManager.clearAllCookiesSync();
      web_webview.WebCookieManager.clearSessionCookieSync();
      logger.info(`webview cookies cleared reason=${reason}`);
    } catch (e) {
      logger.warn(`clearWebViewCookies failed reason=${reason}: ${String(e)}`);
    }
  }

  private static credentialFingerprint(session?: AuthSessionManager): string {
    if (!session) {
      return 'none';
    }
    const web = session.hasWebSapisidStored();
    const oauth = session.hasOauthCredentialStored();
    const rail = web && oauth ? 'both' : (web ? 'web' : (oauth ? 'oauth' : 'none'));
    return `${rail}|c${session.getCredentialRevision()}|playback=${session.isAuthEnabledForPlayback()}`;
  }

  /** `rail|c{revision}` — the credential identity part of a fingerprint. */
  private static credentialPart(fingerprint: string): string {
    const parts = fingerprint.split('|');
    return parts.length >= 2 ? `${parts[0]}|${parts[1]}` : fingerprint;
  }
}
