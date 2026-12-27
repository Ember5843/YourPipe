import { AuthSessionManager } from '../../auth/AuthSessionManager';
import { PlaybackAuthSnapshot, registerPlaybackAuthSnapshot } from '../../auth/PlaybackAuthSnapshot';
import { YoutubePlayerClientConfig } from '../../model/YoutubePlayerClientConfig';

/**
 * 播放鉴权上下文（SabrAuthContext）。
 *
 * 我们的鉴权维度比参考实现丰富得多：凭据存在性（web cookie / TV OAuth / 两者 /
 * 无）× 总开关 × 「用户数据鉴权」× 「播放鉴权」× 账号版本 × 播放端点。SABR 的
 * 身份 pin、PoToken minter、token 缓存与会话租约必须挂在**同一个**上下文上，
 * 跨上下文共享会让服务端把 token 判为无效（attestation required）。
 *
 * 关键点：minter / 身份 / token 一律按**播放**鉴权取态，绝不能读「用户数据」
 * 策略 —— 否则「已登录但关闭播放鉴权」会用登录身份给匿名流发 token。
 */
export interface SabrAuthContext {
  /** 播放鉴权是否生效（authEnabled && useAuthForPlayback && 有凭据）。 */
  playbackAuth: boolean;
  /** 该状态下 /player 实际走的凭据轨。 */
  rail: 'none' | 'web' | 'tv';
  /** 显式账号版本（登录 / 登出 / 导入）。 */
  revision: number;
  /** 该状态的稳定播放端点（忽略一次性 fallback override）。 */
  client: string;
}

/** 当前进程状态下的播放鉴权上下文。 */
export function currentSabrAuthContext(): SabrAuthContext {
  const session = AuthSessionManager.getInstance();
  return {
    playbackAuth: session?.isAuthEnabledForPlayback() === true,
    rail: session?.preferredPlaybackRail() ?? 'none',
    revision: session?.getCredentialRevision() ?? 0,
    client: YoutubePlayerClientConfig.getBaseYoutubePlayerClient()
  };
}

/** 上下文隔离键；不含任何凭据材料，可安全打日志。 */
export function sabrAuthContextKey(ctx: SabrAuthContext): string {
  return `${ctx.playbackAuth ? 'auth' : 'guest'}|${ctx.rail}|c${ctx.revision}|${ctx.client}`;
}

/** 当前状态下的上下文隔离键。 */
export function currentSabrAuthContextKey(): string {
  return sabrAuthContextKey(currentSabrAuthContext());
}

/** Guest (anonymous) contexts are the only ones allowed to seed from the
 *  anonymous prewarm watch page's visitorData. Auth contexts must pin their
 *  own /player or authenticated home-bootstrap identity. */
export function isGuestAuthContextKey(contextKey: string): boolean {
  return contextKey.startsWith('guest|');
}

/**
 * Capture ONE immutable playback auth snapshot / context key and register it
 * for reprobe/reload lookups. Applies the per-state default client first so the
 * captured key matches the state the extraction is about to use. A one-shot
 * extraction fallback override does not alter the captured base client/key.
 */
export function captureCurrentPlaybackAuthSnapshot(): PlaybackAuthSnapshot {
  const session = AuthSessionManager.getInstance();
  const playbackAuth = session?.isAuthEnabledForPlayback() === true;
  const hasWeb = session?.hasWebAuthForPlayback() === true;
  const hasTv = session?.hasTvAuthForPlayback() === true;
  // Preserve existing key semantics: effective playback rail is none when
  // playback auth is off (hasWeb/hasTv getters already honor the toggles).
  const rail: 'none' | 'web' | 'tv' = hasWeb ? 'web' : (hasTv ? 'tv' : 'none');
  YoutubePlayerClientConfig.applyAuthDefault(hasWeb || hasTv, hasTv && !hasWeb);
  const client = YoutubePlayerClientConfig.getBaseYoutubePlayerClient();
  const clientKey = String(client);
  const revision = session?.getCredentialRevision() ?? 0;
  const contextKey = `${playbackAuth ? 'auth' : 'guest'}|${rail}|c${revision}|${clientKey}`;
  const snapshot = session
    ? session.capturePlaybackAuthSnapshot(contextKey, clientKey, playbackAuth, rail, hasWeb, hasTv)
    : PlaybackAuthSnapshot.guest(contextKey, clientKey);
  registerPlaybackAuthSnapshot(snapshot);
  return snapshot;
}
