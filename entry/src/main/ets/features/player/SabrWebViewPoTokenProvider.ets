import type {
  PlaybackAuthSnapshot,
  SabrPoTokenProvider,
  SessionPoTokenHook,
  YoutubeSabrInfo,
  YoutubeSabrStreamState
} from 'youtube_core';
import {
  captureCurrentPlaybackAuthSnapshot,
  currentSabrAuthContextKey,
  getPlaybackAuthSnapshot,
  SessionIdentityManager
} from 'youtube_core';
import { AppLog } from '../../common/AppLog';
import { LocalDomTokenRecord, poTokenBytesToString } from './SabrLocalDomPoTokenGenerator';

const logger = AppLog.getInstance('SabrLocalDomProvider');

interface CachedPoToken {
  token: Uint8Array;
  mintedAtMs: number;
}

interface CachedDashPoToken {
  /** base64url-encoded string for pot= URL param */
  tokenStr: string;
  mintedAtMs: number;
}

/** Player-request PoToken (content binding: per videoId; session binding: shared). */
interface CachedPlayerPoToken {
  tokenStr: string;
  visitorData: string;
  videoId: string;
  mintedAtMs: number;
}

export type LocalDomMintFn = (
  ctxKey: string,
  identifier: string,
  forceRefresh: boolean,
  urgent: boolean,
  authSnapshot?: PlaybackAuthSnapshot
) => Promise<Uint8Array | undefined>;

/** Drops the generator's bootstrap/minter of `ctxKey` (expectedGeneration guards a newer minter). */
export type LocalDomInvalidateFn = (ctxKey: string, expectedGeneration?: number) => void;
/** Drops every context's bootstrap/minter (credential change). */
export type LocalDomInvalidateAllFn = () => void;
/** Looks up the minter generation + context that produced a cached/recent token. */
export type LocalDomGenerationOfFn = (token: Uint8Array) => LocalDomTokenRecord | undefined;

/**
 * PoToken provider, scoped by SabrAuthContext.
 *
 * 进程内可能同时存在多个播放鉴权上下文（匿名播放 + 登录态预取、端点切换、
 * 换号等）。token 缓存、auth epoch、身份 pin 与 minter 一律按上下文隔离：
 * 跨上下文复用 token 会让服务端判 attestation required（永久 2s backoff）。
 * 缓存键里的 ctxKey 不含任何凭据材料，可安全打日志。
 */
export class SabrWebViewPoTokenProvider implements SabrPoTokenProvider, SessionPoTokenHook {
  private static instance: SabrWebViewPoTokenProvider = new SabrWebViewPoTokenProvider();
  /** UMP per-video token, keyed `${ctxKey}|${videoId}`. */
  private cache: Map<string, CachedPoToken> = new Map();
  /** DASH `pot=` injection, keyed `${ctxKey}|${videoId}`. */
  private dashCache: Map<string, CachedDashPoToken> = new Map();
  /** /player token, keyed `${ctxKey}|${clientName}|${clientVersion}|${videoId}`. */
  private playerTokenCache: Map<string, CachedPlayerPoToken> = new Map();
  private mint?: LocalDomMintFn;
  private invalidateMinter?: LocalDomInvalidateFn;
  private invalidateAllMinters?: LocalDomInvalidateAllFn;
  private generationOfToken?: LocalDomGenerationOfFn;
  private mintPromise?: Promise<Uint8Array | undefined>;
  /** ctxKey + videoId the in-flight mint is bound to (sole cache key for its result). */
  private mintCtxKey: string = '';
  private mintVideoId: string = '';
  /** Consecutive mint timeouts — the wedged ArkWeb-bridge signature. */
  private mintTimeoutStreak: number = 0;
  /** Circuit breaker: while set, getPoToken fails fast instead of re-entering a wedged WebView. */
  private mintBrokenUntilMs: number = 0;
  /** Layer 1: BotGuard runtime pre-init state, per auth context (startup warm-up). */
  private runtimeWarmedContexts: Set<string> = new Set<string>();
  private pendingWarm: boolean = false;
  private pendingWarmVisitorData: string = '';
  /**
   * Per-context auth/identity epoch. Bumped by resetForContext /
   * resetForAuthChange / invalidatePoTokenIdentity / invalidateRejectedToken;
   * a mint that resolves across the bump belongs to the old state and must not
   * be cached or returned.
   */
  private authEpochs: Map<string, number> = new Map();
  /** Hard cap for one mint; covers cold BotGuard init (att/get + interpreter + GenerateIT). */
  private static readonly MINT_TIMEOUT_MS: number = 30000;
  private static readonly MINT_BREAKER_MS: number = 30000;
  private static readonly MINT_BREAKER_STREAK: number = 2;
  /** Player PoToken mint cap. Usually warm-runtime fast, but logs show real
   * cold/contended WebView mints blowing past 5s; 15s stays under the UMP
   * backoff scale and the mint breaker still bounds repeat wedges. */
  private static readonly PLAYER_MINT_TIMEOUT_MS: number = 15000;
  /** Cold-runtime /player budget: never let the first play eat the whole
   * BotGuard bootstrap (measured ~3.8s). On timeout the request proceeds
   * without the session pot while the bootstrap keeps running in background;
   * a later request/retry picks the token up. */
  private static readonly PLAYER_COLD_MINT_TIMEOUT_MS: number = 2000;

  static getInstance(): SabrWebViewPoTokenProvider {
    return SabrWebViewPoTokenProvider.instance;
  }

  setMinter(
    mint?: LocalDomMintFn,
    invalidate?: LocalDomInvalidateFn,
    generationOf?: LocalDomGenerationOfFn,
    invalidateAll?: LocalDomInvalidateAllFn
  ): void {
    this.mint = mint;
    this.invalidateMinter = invalidate;
    this.generationOfToken = generationOf;
    this.invalidateAllMinters = invalidateAll;
    if (mint && this.pendingWarm) {
      const visitorData = this.pendingWarmVisitorData;
      this.pendingWarm = false;
      this.pendingWarmVisitorData = '';
      this.warmRuntime(visitorData);
    }
  }

  private static resolveCtx(ctxKey?: string): string {
    return ctxKey && ctxKey.length > 0 ? ctxKey : currentSabrAuthContextKey();
  }

  /** Immutable auth snapshot for ctxKey; never reads another context's live state. */
  private resolveSnapshot(ctxKey: string): PlaybackAuthSnapshot | undefined {
    const existing = getPlaybackAuthSnapshot(ctxKey);
    if (existing) {
      return existing;
    }
    if (ctxKey === currentSabrAuthContextKey()) {
      return captureCurrentPlaybackAuthSnapshot();
    }
    return undefined;
  }

  private epochOf(ctxKey: string): number {
    return this.authEpochs.get(ctxKey) ?? 0;
  }

  private bumpEpoch(ctxKey: string): number {
    const next = this.epochOf(ctxKey) + 1;
    this.authEpochs.set(ctxKey, next);
    return next;
  }

  private resetBreaker(): void {
    this.mintTimeoutStreak = 0;
    this.mintBrokenUntilMs = 0;
  }

  /** Drop every cached token of one context (no minter change). */
  private clearContextCaches(ctxKey: string): void {
    const prefix = `${ctxKey}|`;
    const drop = (key: string): boolean => key.startsWith(prefix);
    this.cache.forEach((_v: CachedPoToken, key: string) => {
      if (drop(key)) {
        this.cache.delete(key);
      }
    });
    this.dashCache.forEach((_v: CachedDashPoToken, key: string) => {
      if (drop(key)) {
        this.dashCache.delete(key);
      }
    });
    this.playerTokenCache.forEach((_v: CachedPlayerPoToken, key: string) => {
      if (drop(key)) {
        this.playerTokenCache.delete(key);
      }
    });
  }

  /**
   * PipePipe SabrAttestationRetryHandler parity: invalidate ONLY the minter
   * generation that produced the rejected token **of this context**, leaving
   * other contexts' tokens and a newer minter untouched.
   */
  invalidateRejectedToken(token: Uint8Array, videoId: string, ctxKey: string): boolean {
    const key = SabrWebViewPoTokenProvider.resolveCtx(ctxKey);
    const record = this.generationOfToken ? this.generationOfToken(token) : undefined;
    this.cache.delete(`${key}|${videoId}`);
    this.dashCache.delete(`${key}|${videoId}`);
    this.clearContextCaches(key);
    this.bumpEpoch(key);
    this.resetBreaker();
    if (record && record.ctxKey === key) {
      this.runtimeWarmedContexts.delete(key);
      this.invalidateMinter?.(key, record.generation);
      logger.info(`invalidateRejectedToken video=${videoId} ctx=${key} gen=${record.generation}: `
        + 'invalidated rejected minter');
      return true;
    }
    logger.info(`invalidateRejectedToken video=${videoId} ctx=${key}: `
      + 'generation unknown for this context, cleared token caches only');
    return false;
  }

  /**
   * Layer 1: pre-initialize the BotGuard runtime at app startup so the first
   * real mint (a mid-playback SABR protected response) is only mintIdentifier.
   * Runs OUTSIDE the shared mintPromise so a concurrent real mint is never
   * handed a token minted for the warmup identifier. Non-urgent: it never
   * evicts a minter another context is actively using.
   */
  warmRuntime(visitorData: string = ''): void {
    const ctxKey = currentSabrAuthContextKey();
    if (this.runtimeWarmedContexts.has(ctxKey)) {
      return;
    }
    if (!this.mint) {
      // WebView not attached yet; setMinter will re-trigger once it is.
      this.pendingWarm = true;
      this.pendingWarmVisitorData = visitorData;
      logger.info('warmRuntime: queued until WebView attaches');
      return;
    }
    const snapshot = this.resolveSnapshot(ctxKey);
    if (!snapshot) {
      logger.warn(`warmRuntime: no auth snapshot for ctx=${ctxKey}`);
      return;
    }
    this.runtimeWarmedContexts.add(ctxKey);
    // The local-DOM generator ignores this visitorData and re-parses the home
    // page, pinning the fresh identity itself (SabrLocalDomPoTokenGenerator
    // .doInitialize → SessionIdentityManager.pin). So starting the warm-up
    // before any visitorData is known is safe: it is the runtime/attestation
    // bootstrap we need, not an identity-bound token.
    logger.info(`warmRuntime: BotGuard pre-init start ctx=${ctxKey} `
      + `hasVisitorData=${visitorData.length > 0}`);
    this.mint(ctxKey, '__warmup__', false, false, snapshot).then((token: Uint8Array | undefined) => {
      logger.info(`warmRuntime: BotGuard pre-init done ok=${!!token} ctx=${ctxKey}`);
    }).catch((e: Error) => {
      this.runtimeWarmedContexts.delete(ctxKey);
      logger.warn(`warmRuntime: BotGuard pre-init failed ctx=${ctxKey}: ${e.message || e}`);
    });
  }

  /**
   * 凭据变更（登录 / 登出 / 换号）：所有上下文的 token、epoch 与 minter 一起失效。
   * PipePipe LocalDomPoTokenProvider credential-bound cache isolation.
   */
  resetForAuthChange(): void {
    this.cache.clear();
    this.dashCache.clear();
    this.playerTokenCache.clear();
    this.authEpochs.clear();
    this.runtimeWarmedContexts.clear();
    this.pendingWarm = false;
    this.pendingWarmVisitorData = '';
    this.resetBreaker();
    this.invalidateAllMinters?.();
    logger.info('resetForAuthChange: all contexts — token caches + BotGuard warm state cleared');
  }

  /**
   * 策略 / 端点变更：只失效这一个上下文，其它上下文进行中的会话不受影响。
   */
  resetForContext(ctxKey: string): void {
    const key = SabrWebViewPoTokenProvider.resolveCtx(ctxKey);
    this.clearContextCaches(key);
    this.bumpEpoch(key);
    this.runtimeWarmedContexts.delete(key);
    this.resetBreaker();
    this.invalidateMinter?.(key);
    logger.info(`resetForContext ctx=${key}: token caches + minter cleared`);
  }

  /**
   * Player-request PoToken (SessionPoTokenHook). PipePipe 5.3.0 binding:
   * content binding mints per videoId, session binding reuses the pre-minted
   * session token (the generator resolves the binding from the home page
   * experiment flags). Pot-requiring paths send the pot on /player, so a cold
   * BotGuard runtime must NOT silently skip — SABR cannot start unattested.
   * When cold we attempt one bounded cold mint (BotGuard init runs inline
   * inside SabrLocalDomPoTokenGenerator); PLAYER_MINT_TIMEOUT_MS below plus the
   * caller-side race in ConfiguredPlayerClient bound the delay.
   */
  async getPlayerPoToken(
    clientName: string,
    clientVersion: string,
    _userAgent: string,
    visitorData: string,
    videoId: string,
    ctxKey: string,
    requiresToken: boolean = false
  ): Promise<string | undefined> {
    const key = SabrWebViewPoTokenProvider.resolveCtx(ctxKey);
    const cacheKey = `${key}|${clientName}|${clientVersion}|${videoId}`;
    const cached = this.playerTokenCache.get(cacheKey);
    // An empty caller-side visitorData means "this context has no pin yet"
    // (fresh state / prewarm identity dropped): the mint bootstraps the home
    // page and pins the identity itself, so do NOT bail out here — SABR cannot
    // start without a token.
    if (cached && (visitorData.length === 0 || cached.visitorData === visitorData)
      && Date.now() - cached.mintedAtMs < 6 * 60 * 60 * 1000) {
      return cached.tokenStr;
    }
    if (!this.mint) {
      logger.debug('getPlayerPoToken: Local DOM ArkWeb is not attached');
      return undefined;
    }
    if (Date.now() < this.mintBrokenUntilMs) {
      // Breaker open (UMP mint path detected a wedged WebView): fail fast with
      // the same skip semantics as a mint timeout instead of burning 5s here.
      logger.warn(`getPlayerPoToken: mint breaker open client=${clientName} `
        + `remaining=${this.mintBrokenUntilMs - Date.now()}ms`);
      return undefined;
    }
    const coldStart = !this.runtimeWarmedContexts.has(key);
    if (coldStart) {
      // Cold BotGuard: try one bounded cold mint instead of skipping (see doc
      // above). Mark warm optimistically so concurrent calls take this path;
      // a mint failure below resets the flag so the next call retries cold.
      logger.info(`getPlayerPoToken: BotGuard runtime cold ctx=${key}, attempting bounded cold mint`);
      this.runtimeWarmedContexts.add(key);
    }
    const snapshot = this.resolveSnapshot(key);
    if (!snapshot) {
      if (coldStart) {
        this.runtimeWarmedContexts.delete(key);
      }
      logger.warn(`getPlayerPoToken: auth context retired ctx=${key}`);
      return undefined;
    }
    const epoch = this.epochOf(key);
    // A cold BotGuard gets a short budget only when the caller can proceed
    // without a token. SABR-capable clients cannot: the UMP session refuses to
    // start unattested, so they get the full budget even on a cold runtime.
    const mintBudgetMs = coldStart && !requiresToken
      ? SabrWebViewPoTokenProvider.PLAYER_COLD_MINT_TIMEOUT_MS
      : SabrWebViewPoTokenProvider.PLAYER_MINT_TIMEOUT_MS;
    logger.info(`getPlayerPoToken: mint start client=${clientName} version=${clientVersion} `
      + `ctx=${key} cold=${coldStart} requiresToken=${requiresToken} budgetMs=${mintBudgetMs}`);
    let timerId: number = -1;
    let raw: Uint8Array | undefined = undefined;
    try {
      const timeout = new Promise<never>((_resolve, reject) => {
        timerId = setTimeout(() => reject(new Error('mint timeout')), mintBudgetMs);
      });
      // /player of the item being played is playback-critical: urgent.
      raw = await Promise.race([this.mint(key, videoId, false, true, snapshot), timeout]);
    } catch (e) {
      if (coldStart) {
        this.runtimeWarmedContexts.delete(key);
      }
      logger.warn(`getPlayerPoToken: mint error client=${clientName} cold=${coldStart}: ${String(e)}`);
      return undefined;
    } finally {
      clearTimeout(timerId);
    }
    if (!raw || raw.length === 0) {
      logger.warn(`getPlayerPoToken: mint returned empty client=${clientName} ctx=${key}`);
      return undefined;
    }
    if (epoch !== this.epochOf(key)) {
      logger.info(`getPlayerPoToken: discard token minted across context reset client=${clientName}`);
      return undefined;
    }
    const tokenStr = poTokenBytesToString(raw);
    // Cache against the identity the token was actually minted for: a cold
    // bootstrap pins its own visitorData, which may differ from the (possibly
    // empty) value the caller passed in.
    const mintedVisitorData = SessionIdentityManager.current(key)?.visitorData || visitorData;
    this.playerTokenCache.set(cacheKey, {
      tokenStr: tokenStr,
      visitorData: mintedVisitorData,
      videoId: videoId,
      mintedAtMs: Date.now()
    });
    logger.info(`getPlayerPoToken: success client=${clientName} ctx=${key} len=${tokenStr.length} `
      + `hasVisitorData=${mintedVisitorData.length > 0}`);
    return tokenStr;
  }

  /**
   * Cached (or first) token for this context + video. The session applies it
   * only when it has none — it never force-refreshes on its own any more
   * (PipePipe `fix/sabr-status-recovery`).
   */
  async getPoToken(
    info: YoutubeSabrInfo,
    _streamState: YoutubeSabrStreamState
  ): Promise<Uint8Array | undefined> {
    if (!info.visitorData) {
      logger.warn(`missing visitorData video=${info.videoId}`);
      return undefined;
    }
    const key = SabrWebViewPoTokenProvider.resolveCtx(info.authContextKey);
    const cached = this.cache.get(`${key}|${info.videoId}`);
    if (cached && Date.now() - cached.mintedAtMs < 6 * 60 * 60 * 1000) {
      return cached.token;
    }
    return await this.mintForContext(key, info.videoId, false);
  }

  /**
   * PipePipe `SabrAttestationRetryHandler.prepareRetry`: the server refused
   * `rejectedToken`. Tokens minted by the minter that produced it are refused
   * as well, so invalidate THAT generation — scoped to this session's auth
   * context, never another one — and mint a fresh token. The coordinator then
   * resets the session's protocol state and installs the result.
   */
  async mintFreshPoToken(
    info: YoutubeSabrInfo,
    _streamState: YoutubeSabrStreamState,
    rejectedToken: Uint8Array
  ): Promise<Uint8Array | undefined> {
    if (!info.visitorData) {
      logger.warn(`mintFreshPoToken: missing visitorData video=${info.videoId}`);
      return undefined;
    }
    const key = SabrWebViewPoTokenProvider.resolveCtx(info.authContextKey);
    this.invalidateRejectedToken(rejectedToken, info.videoId, key);
    return await this.mintForContext(key, info.videoId, true);
  }

  private async mintForContext(key: string, videoId: string,
    forceRefresh: boolean): Promise<Uint8Array | undefined> {
    const cacheKey = `${key}|${videoId}`;
    if (forceRefresh) {
      this.cache.delete(cacheKey);
    }
    if (!this.mint) {
      logger.warn('Local DOM ArkWeb is not attached');
      return undefined;
    }
    if (Date.now() < this.mintBrokenUntilMs) {
      logger.warn(`mint breaker open video=${videoId} remaining=${this.mintBrokenUntilMs - Date.now()}ms`);
      return undefined;
    }
    const snapshot = this.resolveSnapshot(key);
    if (!snapshot) {
      logger.warn(`mint rejected: auth context retired video=${videoId} ctx=${key}`);
      return undefined;
    }
    const epoch = this.epochOf(key);
    if (!this.mintPromise) {
      logger.info(`mint start video=${videoId} ctx=${key} force=${forceRefresh}`);
      this.mintCtxKey = key;
      this.mintVideoId = videoId;
      // A live SABR session asked for it: playback-critical, urgent.
      const tracked = this.awaitMint(
        this.mint(key, videoId, forceRefresh, true, snapshot), key, videoId, epoch);
      this.mintPromise = tracked;
      try {
        return await tracked;
      } finally {
        if (this.mintPromise === tracked) {
          this.mintPromise = undefined;
          this.mintCtxKey = '';
          this.mintVideoId = '';
        }
      }
    }
    if (this.mintCtxKey === key && this.mintVideoId === videoId) {
      // Same context + content binding: join the in-flight mint; awaitMint
      // caches the result under the initiating key only.
      const joined = await this.mintPromise;
      return epoch === this.epochOf(key) ? joined : undefined;
    }
    // Different context / videoId: a content-bound token minted for another
    // video is invalid for this one, and caching it here would poison the
    // cache. Queue behind the in-flight mint (bounded by its own timeout and
    // the breaker), then re-enter to mint for this key once it settles.
    logger.info(`mint queued video=${videoId} ctx=${key} behind ctx=${this.mintCtxKey} `
      + `video=${this.mintVideoId}`);
    await this.mintPromise;
    return this.mintForContext(key, videoId, forceRefresh);
  }

  /**
   * Await one mint with a hard cap. A wedged ArkWeb JS bridge must never block
   * SABR playback forever: on timeout the caller discards the shared mintPromise
   * so the next caller starts a fresh mint instead of awaiting the poisoned one.
   * Two consecutive timeouts open a short circuit breaker so a dead WebView
   * fails fast (retryable error) instead of re-hanging every pump. Exactly one
   * awaitMint wraps each mint, so the timeout streak counts mints, not waiters.
   * The result is cached under `${ctxKey}|${videoId}` — always the INITIATING
   * key, since the token is content-bound to it (waiters for other keys never
   * join).
   */
  private async awaitMint(
    promise: Promise<Uint8Array | undefined>,
    ctxKey: string,
    videoId: string,
    epoch: number
  ): Promise<Uint8Array | undefined> {
    let timerId: number = -1;
    try {
      const timeout = new Promise<never>((_resolve, reject) => {
        timerId = setTimeout(() => reject(new Error('mint timeout')),
          SabrWebViewPoTokenProvider.MINT_TIMEOUT_MS);
      });
      const token = await Promise.race([promise, timeout]);
      if (epoch !== this.epochOf(ctxKey)) {
        logger.info(`mint result discarded across context reset video=${videoId} ctx=${ctxKey}`);
        return undefined;
      }
      if (token && token.length > 0) {
        this.cache.set(`${ctxKey}|${videoId}`, { token: token, mintedAtMs: Date.now() });
        this.resetBreaker();
        logger.info(`mint success video=${videoId} ctx=${ctxKey} bytes=${token.length}`);
      }
      return token;
    } catch (e) {
      const isTimeout = (e as Error).message === 'mint timeout';
      if (isTimeout) {
        this.mintTimeoutStreak++;
        if (this.mintTimeoutStreak >= SabrWebViewPoTokenProvider.MINT_BREAKER_STREAK) {
          this.mintBrokenUntilMs = Date.now() + SabrWebViewPoTokenProvider.MINT_BREAKER_MS;
          logger.error(`mint breaker opened streak=${this.mintTimeoutStreak} `
            + `window=${SabrWebViewPoTokenProvider.MINT_BREAKER_MS}ms`);
        }
      }
      logger.error(`mint failed video=${videoId} ctx=${ctxKey} timeout=${isTimeout} `
        + `streak=${this.mintTimeoutStreak}: ${String(e)}`);
      return undefined;
    } finally {
      clearTimeout(timerId);
    }
  }

  /**
   * Get a base64url-encoded PoToken for DASH segment URL injection (pot=).
   * DASH URLs are short-lived so keep TTL at 5 min. Non-urgent: a prefetch /
   * injection must never evict the playing context's minter.
   */
  async getDashPoToken(visitorData: string, videoId: string,
    ctxKey?: string): Promise<string | undefined> {
    if (!visitorData) {
      logger.warn(`getDashPoToken: missing visitorData video=${videoId}`);
      return undefined;
    }
    const key = SabrWebViewPoTokenProvider.resolveCtx(ctxKey);
    const cacheKey = `${key}|${videoId}`;
    const cached = this.dashCache.get(cacheKey);
    if (cached && Date.now() - cached.mintedAtMs < 5 * 60 * 1000) {
      return cached.tokenStr;
    }
    if (!this.mint) {
      logger.warn('getDashPoToken: Local DOM ArkWeb is not attached');
      return undefined;
    }
    if (Date.now() < this.mintBrokenUntilMs) {
      // Breaker open (UMP mint path detected a wedged WebView): skip the pot
      // injection instead of burning up to 30s on a dead bridge per segment.
      logger.warn(`getDashPoToken: mint breaker open video=${videoId} `
        + `remaining=${this.mintBrokenUntilMs - Date.now()}ms`);
      return undefined;
    }
    const snapshot = this.resolveSnapshot(key);
    if (!snapshot) {
      logger.warn(`getDashPoToken: auth context retired video=${videoId} ctx=${key}`);
      return undefined;
    }
    const epoch = this.epochOf(key);
    logger.info(`getDashPoToken: mint start video=${videoId} ctx=${key}`);
    let timerId: number = -1;
    let raw: Uint8Array | undefined = undefined;
    try {
      const timeout = new Promise<never>((_resolve, reject) => {
        timerId = setTimeout(() => reject(new Error('mint timeout')),
          SabrWebViewPoTokenProvider.MINT_TIMEOUT_MS);
      });
      raw = await Promise.race([this.mint(key, videoId, false, false, snapshot), timeout]);
    } catch (e) {
      logger.warn(`getDashPoToken: mint error video=${videoId} ctx=${key}: ${String(e)}`);
      return undefined;
    } finally {
      clearTimeout(timerId);
    }
    if (!raw || raw.length === 0) {
      logger.warn(`getDashPoToken: mint returned empty video=${videoId} ctx=${key}`);
      return undefined;
    }
    if (epoch !== this.epochOf(key)) {
      logger.info(`getDashPoToken: discard token minted across context reset video=${videoId}`);
      return undefined;
    }
    const tokenStr = poTokenBytesToString(raw);
    this.dashCache.set(cacheKey, { tokenStr: tokenStr, mintedAtMs: Date.now() });
    logger.info(`getDashPoToken: success video=${videoId} ctx=${key} len=${tokenStr.length}`);
    return tokenStr;
  }
}
