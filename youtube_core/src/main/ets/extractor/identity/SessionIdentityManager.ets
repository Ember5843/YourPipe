import { YTCoreLogger } from '../../common/YTCoreLogger';
import { SessionIdentity } from './SessionIdentity';
import { currentSabrAuthContextKey } from './SabrAuthContext';

const logger = YTCoreLogger.getInstance('SessionIdentityManager');

/**
 * Player-request PoToken source (stage 2), injected from entry at startup.
 * Binding follows the YouTube home page experiment flags (PipePipe 5.3.0):
 * content binding mints per videoId, session binding returns the pre-minted
 * session token (DataSync ID when signed in, bootstrap visitorData when
 * anonymous). Must be fast: extraction cold start never waits for BotGuard
 * init — an unavailable/slow hook returns undefined and the /player request
 * goes out without serviceIntegrityDimensions.
 *
 * `ctxKey` is the {@link SabrAuthContext} isolation key: the hook mints against
 * the identity of THAT context, never the current global one (a mid-playback
 * re-probe must stay on the session's own credential state).
 */
export interface SessionPoTokenHook {
  getPlayerPoToken(
    clientName: string,
    clientVersion: string,
    userAgent: string,
    visitorData: string,
    videoId: string,
    ctxKey: string,
    requiresToken: boolean
  ): Promise<string | undefined>;
}

/**
 * Owner of the pinned session identities — ONE PER AUTH CONTEXT.
 *
 * 进程内可能同时存在多个播放鉴权上下文（例如匿名播放 + 登录态预取），每个上下文
 * 有自己的 visitorData pin；跨上下文共用一个 pin 会让 /player、UMP 与 PoToken
 * 落在不同身份上（服务端判 attestation required）。省略 ctxKey 时取当前上下文。
 * Never log the visitorData value itself.
 */
export class SessionIdentityManager {
  private static identities: Map<string, SessionIdentity> = new Map();
  /** Keys marked by invalidate(); the next pin prefers the fresh player-response
   *  value over the prewarmed one so an identity rotation actually lands on a
   *  new visitorData instead of re-pinning the (stale) prewarmed identity. */
  private static invalidatedSinceLastPin: Set<string> = new Set();

  private static resolveKey(ctxKey?: string): string {
    return ctxKey && ctxKey.length > 0 ? ctxKey : currentSabrAuthContextKey();
  }

  static current(ctxKey?: string): SessionIdentity | undefined {
    return SessionIdentityManager.identities.get(SessionIdentityManager.resolveKey(ctxKey));
  }

  /** True between invalidate() and the next pin — callers should prefer the
   *  player-response visitorData over the prewarmed value for that pin. */
  static wasInvalidatedSinceLastPin(ctxKey?: string): boolean {
    return SessionIdentityManager.invalidatedSinceLastPin.has(
      SessionIdentityManager.resolveKey(ctxKey));
  }

  static pin(visitorData: string, ctxKey?: string): SessionIdentity {
    const key = SessionIdentityManager.resolveKey(ctxKey);
    SessionIdentityManager.invalidatedSinceLastPin.delete(key);
    const existing = SessionIdentityManager.identities.get(key);
    if (existing && existing.visitorData === visitorData) {
      return existing;
    }
    const identity: SessionIdentity = {
      visitorData: visitorData,
      clientName: '',
      clientVersion: ''
    };
    SessionIdentityManager.identities.set(key, identity);
    return identity;
  }

  static invalidate(ctxKey?: string): void {
    const key = SessionIdentityManager.resolveKey(ctxKey);
    SessionIdentityManager.invalidatedSinceLastPin.add(key);
    if (SessionIdentityManager.identities.delete(key)) {
      logger.info('[Identity] invalidate session identity');
    }
  }

  /** 凭据变更（登录 / 登出 / 换号）：所有上下文的 pin 一起作废。 */
  static invalidateAll(): void {
    for (const key of SessionIdentityManager.identities.keys()) {
      SessionIdentityManager.invalidatedSinceLastPin.add(key);
    }
    if (SessionIdentityManager.identities.size > 0) {
      logger.info(`[Identity] invalidate all session identities count=${
        SessionIdentityManager.identities.size}`);
    }
    SessionIdentityManager.identities.clear();
  }

  private static playerPoTokenHook?: SessionPoTokenHook;

  static setPlayerPoTokenHook(hook?: SessionPoTokenHook): void {
    SessionIdentityManager.playerPoTokenHook = hook;
  }

  /**
   * Mint a player PoToken via the injected hook against the identity pinned for
   * `ctxKey` (current context when omitted). undefined when no hook is
   * available.
   *
   * A context that has NO pin yet (fresh state after a switch, or the startup
   * prewarm identity was dropped) must still be able to mint: the provider
   * bootstraps the home page and pins the identity it minted against, so the
   * caller re-reads `current(ctxKey)` afterwards and writes THAT visitorData
   * into the request body.
   */
  static async getPlayerPoToken(
    clientName: string,
    clientVersion: string,
    userAgent: string,
    videoId: string,
    ctxKey?: string,
    requiresToken: boolean = false
  ): Promise<string | undefined> {
    const hook = SessionIdentityManager.playerPoTokenHook;
    if (!hook) {
      return undefined;
    }
    const key = SessionIdentityManager.resolveKey(ctxKey);
    const identity = SessionIdentityManager.identities.get(key);
    const token = await hook.getPlayerPoToken(
      clientName, clientVersion, userAgent, identity?.visitorData ?? '', videoId, key,
      requiresToken);
    if (token) {
      const pinned = SessionIdentityManager.identities.get(key);
      if (pinned) {
        pinned.playerPoToken = token;
      }
    }
    return token;
  }
}
