import cipher from 'libyourpipe_cipher.so';
import { fileIo as fs } from '@kit.CoreFileKit';
import { common } from '@kit.AbilityKit';
import { YTCoreLogger } from '../../common/YTCoreLogger';
import { YouTubeHttpClient } from '../../network/YouTubeHttpClient';
import { PipePipeApiDecoder, PlayerMetadata, SolveResult } from './PipePipeApiDecoder';
import { WebClientVersionResolver } from '../../common/WebClientVersionResolver';
import { SessionIdentityManager } from '../identity/SessionIdentityManager';
import { currentSabrAuthContextKey, isGuestAuthContextKey } from '../identity/SabrAuthContext';

const logger = YTCoreLogger.getInstance('YoutubeJavaScriptPlayerManager');

interface EjsResponseEntry {
  type: string;
  data: Record<string, string>;
}

interface EjsResult {
  type: string;
  error?: string;
  responses: EjsResponseEntry[];
  preprocessed_player?: string;
}

interface NativePrepareResult {
  prepared: boolean;
  hasN: boolean;
  hasSig: boolean;
}

interface CipherDiskCache {
  version: number;
  playerId: string;
  playerJsUrl: string;
  preprocessedPlayer: string;
  validatedAt: number;
  /** Layer 0: startup playback metadata persisted beside the player JS so a
   *  cold start can POST /player without any watch/sw.js round trip first. */
  signatureTimestamp?: number;
  webClientVersion?: string;
}

export enum LocalCipherState {
  IDLE = 'IDLE',
  PREPARING = 'PREPARING',
  READY = 'READY',
  COOLDOWN = 'COOLDOWN',
  DISABLED = 'DISABLED'
}

export class YoutubeJavaScriptPlayerManager {
  private static readonly MAX_PLAYER_JS_BYTES: number = 8 * 1024 * 1024;
  private static readonly MAX_LOCAL_FAILURES: number = 3;
  private static readonly RETRY_DELAYS_MS: number[] = [5000, 30000];
  private static readonly PREWARM_VIDEO_ID: string = 'jNQXAC9IVRw';
  private static readonly CACHE_VERSION: number = 2;
  /** Layer 0: how long disk-persisted STS/clientVersion may be trusted before
   *  the background watch verify must confirm them again. */
  private static readonly STARTUP_META_TTL_MS: number = 6 * 60 * 60 * 1000;
  private static prepared: Set<string> = new Set();
  private static preparing: Map<string, Promise<boolean>> = new Map();
  private static failedUntil: Map<string, number> = new Map();
  private static states: Map<string, LocalCipherState> = new Map();
  private static failureCounts: Map<string, number> = new Map();
  private static cachePath: string = '';
  private static prewarmPromise: Promise<boolean> | undefined = undefined;
  /** visitorData parsed from the prewarm watch page; consumed by the PoToken
   *  runtime warm-up so BotGuard init happens at app start, not mid-playback. */
  private static prewarmedVisitorData: string = '';
  /** Optional sink for entry's BotGuard warm-up: fires when a visitorData is
   *  captured. The cipher disk fast path resolves before the background watch
   *  verify, so an entry-side startup warm may start without one; this lets the
   *  provider warm as soon as the identity actually arrives. */
  private static visitorDataListener?: (visitorData: string) => void;

  static setVisitorDataListener(listener?: (visitorData: string) => void): void {
    YoutubeJavaScriptPlayerManager.visitorDataListener = listener;
  }

  private static notifyVisitorData(visitorData: string): void {
    if (!visitorData || !YoutubeJavaScriptPlayerManager.visitorDataListener) {
      return;
    }
    try {
      YoutubeJavaScriptPlayerManager.visitorDataListener(visitorData);
    } catch (e) {
      logger.warn('[CipherWarmup] visitorData listener failed', e);
    }
  }

  static getPrewarmedVisitorData(): string {
    return YoutubeJavaScriptPlayerManager.prewarmedVisitorData;
  }

  /** Session-pinned visitorData. YouTube web keeps ONE visitorData per visit and
   *  mints every PoToken against it; our player responses instead return a fresh
   *  visitorData per video, which forced BotGuard to re-initialize (~2s) on every
   *  mint. Pin once per app session **per auth context**: prefer the prewarmed
   *  watch-page value, else adopt the first player-response value. After an
   *  identity invalidation (ROTATE_IDENTITY) the order flips — the fresh
   *  player-response value wins so the rotation lands on a new identity. The pin
   *  itself lives in SessionIdentityManager (keyed by ctxKey; omitted = current
   *  context). Never log the value itself. */
  static getSessionVisitorData(responseVisitorData?: string, ctxKey?: string): string {
    const resolvedKey = ctxKey && ctxKey.length > 0 ? ctxKey : currentSabrAuthContextKey();
    const existing = SessionIdentityManager.current(resolvedKey);
    if (existing) {
      return existing.visitorData;
    }
    const repinAfterInvalidate = SessionIdentityManager.wasInvalidatedSinceLastPin(resolvedKey);
    // The startup prewarm watch page is fetched anonymously; its visitorData
    // belongs to the guest context only. An authenticated context must pin its
    // own player-response or authenticated-home-bootstrap identity instead of
    // mixing an anonymous visitorData with an account-bound PoToken.
    const prewarmed = isGuestAuthContextKey(resolvedKey)
      ? YoutubeJavaScriptPlayerManager.prewarmedVisitorData : '';
    const pinned = repinAfterInvalidate
      ? (responseVisitorData || prewarmed || '')
      : (prewarmed || responseVisitorData || '');
    if (pinned) {
      SessionIdentityManager.pin(pinned, resolvedKey);
      if (repinAfterInvalidate) {
        const source = !!responseVisitorData && pinned === responseVisitorData
          ? 'player_response' : 'prewarm';
        logger.info(`[CipherWarmup] stage=visitorData repin_after_invalidate source=${source}`);
      } else {
        logger.info(`[CipherWarmup] stage=visitorData session_pin source=${
          prewarmed ? 'prewarm' : 'player_response'}`);
      }
    }
    return pinned;
  }

  /**
   * Drop the pinned session identity (ROTATE_IDENTITY). The next
   * getSessionVisitorData call re-pins from the prewarmed value or the fresh
   * player response, and tokens minted against the old identity must be
   * discarded by the caller's provider.
   */
  static resetSessionVisitorData(ctxKey?: string): void {
    SessionIdentityManager.invalidate(ctxKey);
  }

  /** 凭据变更（登录 / 登出 / 换号）：所有上下文的 pin 一起作废。 */
  static resetAllSessionVisitorData(): void {
    SessionIdentityManager.invalidateAll();
  }

  /**
   * Drop the startup-captured visitorData. It belongs to the credential state
   * it was captured under, so a context that has no pin yet must not adopt it
   * after a state switch — the next extraction pins its own player-response
   * value instead.
   */
  static resetPrewarmedVisitorData(): void {
    if (YoutubeJavaScriptPlayerManager.prewarmedVisitorData.length > 0) {
      logger.info('[CipherWarmup] prewarmed visitorData dropped (auth state changed)');
    }
    YoutubeJavaScriptPlayerManager.prewarmedVisitorData = '';
  }

  /**
   * Query system Secure Shield (坚盾守护) via Device Security Kit.
   * When on, JIT is disabled globally and local JSVM cipher is slow/unavailable.
   */
  static isSecureShieldMode(): boolean {
    try {
      return cipher.isSecureShieldMode() === true;
    } catch (e) {
      logger.warn(`[CipherRoute] isSecureShieldMode failed: ${String(e)}`);
      return false;
    }
  }

  static async startAppPrewarm(context: common.UIAbilityContext): Promise<boolean> {
    const client = new YouTubeHttpClient(context);
    await client.initialize();
    return YoutubeJavaScriptPlayerManager.startPrewarm(client, context.cacheDir);
  }

  static startPrewarm(client: YouTubeHttpClient, cacheDir: string): Promise<boolean> {
    if (YoutubeJavaScriptPlayerManager.prewarmPromise) {
      return YoutubeJavaScriptPlayerManager.prewarmPromise;
    }
    YoutubeJavaScriptPlayerManager.cachePath = `${cacheDir}/yourpipe_cipher_player.json`;
    const task = YoutubeJavaScriptPlayerManager.prewarm(client);
    YoutubeJavaScriptPlayerManager.prewarmPromise = task;
    return task;
  }

  private static async prewarm(client: YouTubeHttpClient): Promise<boolean> {
    const startedAt = Date.now();
    // Layer 0 fast path: fresh disk meta → inject STS/clientVersion and prepare the
    // JSVM straight from disk, so the first extraction can POST /player without
    // waiting for any watch/sw.js fetch. A background watch fetch still verifies
    // (and captures visitorData for the PoToken warm-up); staleness is covered
    // by the extractor's forceFreshPlayerMetadata retry.
    const disk = YoutubeJavaScriptPlayerManager.readDiskCache();
    if (disk && (disk.signatureTimestamp ?? 0) > 0
      && Date.now() - disk.validatedAt < YoutubeJavaScriptPlayerManager.STARTUP_META_TTL_MS) {
      try {
        const diskSts = disk.signatureTimestamp ?? 0;
        YoutubeJavaScriptPlayerManager.requireVariantFamily(disk.playerJsUrl, 'disk_meta', diskSts);
        const prepared = await cipher.preparePlayer(disk.playerId, disk.preprocessedPlayer) as NativePrepareResult;
        YoutubeJavaScriptPlayerManager.requireSolvers(prepared, 'disk_meta');
        YoutubeJavaScriptPlayerManager.prepared.add(disk.playerId);
        YoutubeJavaScriptPlayerManager.setReady(disk.playerId, 'disk');
        // Publish STS only AFTER local JSVM is confirmed READY so a failed 8-digit
        // tcl disk cache can never leak into the 5-digit remote decoder fallback.
        PipePipeApiDecoder.setLocalMetadata({
          playerId: disk.playerId,
          signatureTimestamp: diskSts
        });
        if (disk.webClientVersion && disk.webClientVersion.length > 0) {
          WebClientVersionResolver.setCached(disk.webClientVersion);
        }
        logger.info(`[CipherWarmup] stage=ready source=DISK_META player=${disk.playerId} `
          + `sts=${diskSts} elapsed=${Date.now() - startedAt}ms`);
        YoutubeJavaScriptPlayerManager.prewarmFromNetwork(client).then((ok: boolean) => {
          logger.info(`[CipherWarmup] stage=background_verify ok=${ok}`);
        }).catch((e: Error) => {
          logger.warn('[CipherWarmup] background verify failed', e);
        });
        return true;
      } catch (e) {
        logger.warn('[CipherWarmup] disk meta fast path failed, falling back to network', e);
      }
    }
    return YoutubeJavaScriptPlayerManager.prewarmFromNetwork(client);
  }

  private static async prewarmFromNetwork(client: YouTubeHttpClient): Promise<boolean> {
    const startedAt = Date.now();
    try {
      const url = `https://www.youtube.com/watch?v=${YoutubeJavaScriptPlayerManager.PREWARM_VIDEO_ID}`
        + '&bpctr=9999999999&has_verified=1&hl=en';
      const response = await client.get(url, undefined, false);
      if (response.responseCode !== 200 || typeof response.result !== 'string') {
        throw new Error(`prewarm watch HTTP ${response.responseCode}`);
      }
      const html = response.result as string;
      const urlMatch = /"PLAYER_JS_URL":"([^"]+)"/.exec(html);
      if (!urlMatch?.[1]) throw new Error('prewarm watch missing PLAYER_JS_URL');
      let playerJsUrl = urlMatch[1].replace(/\\\//g, '/');
      if (playerJsUrl.startsWith('/')) playerJsUrl = 'https://www.youtube.com' + playerJsUrl;
      const idMatch = /\/s\/player\/([^/]+)\//.exec(playerJsUrl);
      if (!idMatch?.[1]) throw new Error('prewarm watch has invalid Player JS URL');
      const playerId = idMatch[1];
      const stsMatch = /"STS"\s*:\s*(\d+)/.exec(html);
      const signatureTimestamp = stsMatch?.[1] ? parseInt(stsMatch[1], 10) : 0;
      const vdMatch = /"visitorData"\s*:\s*"([^"]+)"/.exec(html);
      if (vdMatch?.[1]) {
        YoutubeJavaScriptPlayerManager.prewarmedVisitorData = vdMatch[1];
        logger.info('[CipherWarmup] stage=visitorData captured');
        YoutubeJavaScriptPlayerManager.notifyVisitorData(vdMatch[1]);
      }
      const isExtendedSts = YoutubeJavaScriptPlayerManager.isExtendedStsFamily(signatureTimestamp);
      // 5-digit STS matches both local JSVM and the remote PipePipe decoder, so it is safe
      // to publish immediately. 8-digit `tcl` STS ONLY works with local JSVM — defer
      // publishing it until local prepare succeeds so a COOLDOWN/DISABLED fallback never
      // pairs an 8-digit tcl /player response with the remote 5-digit decoder (HTTP 403).
      if (signatureTimestamp > 0 && !isExtendedSts) {
        PipePipeApiDecoder.setLocalMetadata({
          playerId: playerId,
          signatureTimestamp: signatureTimestamp
        });
        // Layer 0: persist STS (+ whatever clientVersion is known) next to the
        // player JS so the next cold start can take the disk fast path.
        YoutubeJavaScriptPlayerManager.persistStartupMeta(signatureTimestamp, true);
        logger.info(`[CipherWarmup] stage=metadata player=${playerId} sts=${signatureTimestamp}`);
      } else if (signatureTimestamp > 0) {
        logger.info(`[CipherWarmup] stage=metadata_deferred player=${playerId} sts=${signatureTimestamp} family=tcl`);
      }

      const cached = YoutubeJavaScriptPlayerManager.readDiskCache();
      if (cached && cached.playerId === playerId
        && (cached.playerJsUrl === playerJsUrl
          || YoutubeJavaScriptPlayerManager.isTrustedPlayerJsUrl(playerId, cached.playerJsUrl))) {
        try {
          YoutubeJavaScriptPlayerManager.requireVariantFamily(cached.playerJsUrl, 'disk', signatureTimestamp);
          const prepared = await cipher.preparePlayer(playerId, cached.preprocessedPlayer) as NativePrepareResult;
          YoutubeJavaScriptPlayerManager.requireSolvers(prepared, 'disk');
          YoutubeJavaScriptPlayerManager.prepared.add(playerId);
          YoutubeJavaScriptPlayerManager.setReady(playerId, 'disk');
          if (signatureTimestamp > 0 && isExtendedSts) {
            PipePipeApiDecoder.setLocalMetadata({
              playerId: playerId,
              signatureTimestamp: signatureTimestamp
            });
            YoutubeJavaScriptPlayerManager.persistStartupMeta(signatureTimestamp, true);
          }
          logger.info(`[CipherWarmup] stage=ready source=DISK player=${playerId} elapsed=${Date.now() - startedAt}ms`);
          return true;
        } catch (e) {
          // A cached preprocessed player without solvers must not abort prewarm;
          // refetch the variant so prepareLocalPlayer can pick a usable one.
          logger.warn(`[CipherWarmup] stage=disk_cache_unusable player=${playerId} refetch=true`, e);
        }
      }
      const result = await YoutubeJavaScriptPlayerManager.prepareLocalPlayer(
        playerId, playerJsUrl, client, signatureTimestamp);
      if (result && signatureTimestamp > 0 && isExtendedSts) {
        PipePipeApiDecoder.setLocalMetadata({
          playerId: playerId,
          signatureTimestamp: signatureTimestamp
        });
        YoutubeJavaScriptPlayerManager.persistStartupMeta(signatureTimestamp, true);
        logger.info(`[CipherWarmup] stage=metadata_committed player=${playerId} sts=${signatureTimestamp} family=tcl`);
      } else if (!result && isExtendedSts) {
        logger.warn(`[CipherWarmup] stage=tcl_local_unavailable player=${playerId} sts=${signatureTimestamp} `
          + '— withholding 8-digit STS so extraction uses remote 5-digit latest-player');
      }
      logger.info(`[CipherWarmup] stage=ready source=NETWORK player=${playerId} success=${result} elapsed=${Date.now() - startedAt}ms`);
      return result;
    } catch (e) {
      logger.warn(`[CipherWarmup] stage=failed elapsed=${Date.now() - startedAt}ms`, e);
      return false;
    }
  }

  private static readDiskCache(): CipherDiskCache | undefined {
    if (!YoutubeJavaScriptPlayerManager.cachePath) return undefined;
    try {
      const raw = fs.readTextSync(YoutubeJavaScriptPlayerManager.cachePath);
      const cache = JSON.parse(raw) as CipherDiskCache;
      if (cache.version !== YoutubeJavaScriptPlayerManager.CACHE_VERSION
        || !cache.playerId || !cache.preprocessedPlayer) return undefined;
      return cache;
    } catch (_) {
      return undefined;
    }
  }

  private static writeDiskCache(playerId: string, playerJsUrl: string,
    preprocessedPlayer: string, expectedSts?: number): void {
    if (!YoutubeJavaScriptPlayerManager.cachePath) return;
    try {
      const meta = PipePipeApiDecoder.peekCachedMetadata();
      const sts = (expectedSts && expectedSts > 0) ? expectedSts : (meta?.signatureTimestamp ?? 0);
      const cache: CipherDiskCache = {
        version: YoutubeJavaScriptPlayerManager.CACHE_VERSION,
        playerId: playerId,
        playerJsUrl: playerJsUrl,
        preprocessedPlayer: preprocessedPlayer,
        validatedAt: Date.now(),
        signatureTimestamp: sts,
        webClientVersion: WebClientVersionResolver.peekCached()
      };
      const file = fs.openSync(YoutubeJavaScriptPlayerManager.cachePath,
        fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
      fs.writeSync(file.fd, JSON.stringify(cache));
      fs.closeSync(file);
    } catch (e) {
      logger.warn(`[CipherWarmup] stage=cache_write_failed player=${playerId}`, e);
    }
  }

  /**
   * Layer 0: read-modify-write the cipher disk cache to refresh startup playback
   * metadata (STS + WEB clientVersion) without touching the player payload.
   * markValidated is set only after a fresh watch fetch verified the player.
   */
  static persistStartupMeta(signatureTimestamp: number, markValidated: boolean): void {
    if (!YoutubeJavaScriptPlayerManager.cachePath) return;
    try {
      const existing = YoutubeJavaScriptPlayerManager.readDiskCache();
      if (!existing) return;
      const next: CipherDiskCache = {
        version: existing.version,
        playerId: existing.playerId,
        playerJsUrl: existing.playerJsUrl,
        preprocessedPlayer: existing.preprocessedPlayer,
        validatedAt: markValidated ? Date.now() : existing.validatedAt,
        signatureTimestamp: signatureTimestamp > 0
          ? signatureTimestamp : (existing.signatureTimestamp ?? 0),
        webClientVersion: WebClientVersionResolver.peekCached() || existing.webClientVersion
      };
      const file = fs.openSync(YoutubeJavaScriptPlayerManager.cachePath,
        fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
      fs.writeSync(file.fd, JSON.stringify(next));
      fs.closeSync(file);
    } catch (e) {
      logger.warn('[CipherWarmup] stage=meta_persist_failed', e);
    }
  }

  static async clearPersistentCache(): Promise<void> {
    const path = YoutubeJavaScriptPlayerManager.cachePath;
    YoutubeJavaScriptPlayerManager.prepared.clear();
    YoutubeJavaScriptPlayerManager.preparing.clear();
    YoutubeJavaScriptPlayerManager.failedUntil.clear();
    YoutubeJavaScriptPlayerManager.states.clear();
    YoutubeJavaScriptPlayerManager.failureCounts.clear();
    YoutubeJavaScriptPlayerManager.prewarmPromise = undefined;
    try {
      if (path && fs.accessSync(path)) fs.unlinkSync(path);
    } catch (e) {
      logger.warn('[CipherWarmup] stage=cache_clear_failed', e);
    }
    try {
      await cipher.shutdown();
      logger.info('[CipherWarmup] stage=cache_cleared');
    } catch (e) {
      logger.warn('[CipherWarmup] stage=runtime_shutdown_failed', e);
    }
  }

  static async ensurePlayer(html: string, _client: YouTubeHttpClient): Promise<PlayerMetadata> {
    // Local HTML extraction is the fast path; remote PipePipe is fallback.
    const match = /"STS"\s*:\s*(\d+)/.exec(html);
    if (match?.[1]) {
      const sts = parseInt(match[1], 10);
      if (sts > 0) {
        const urlMatch = /"PLAYER_JS_URL"\s*:\s*"([^"]+)"/.exec(html);
        const playerId = urlMatch?.[1]
          ? /\/s\/player\/([^/]+)\//.exec(urlMatch[1].replace(/\\\//g, '/'))?.[1]
          : undefined;
        const meta: PlayerMetadata = {
          playerId: playerId || '',
          signatureTimestamp: sts,
        };
        if (playerId) PipePipeApiDecoder.setLocalMetadata(meta);
        return meta;
      }
    }
    return PipePipeApiDecoder.getLatestPlayer();
  }

  static getLocalState(playerId: string): LocalCipherState {
    return YoutubeJavaScriptPlayerManager.states.get(playerId) ?? LocalCipherState.IDLE;
  }

  /** True when the local JSVM has a validated, solver-bearing player ready for this playerId. */
  static isLocalReady(playerId: string): boolean {
    return playerId.length > 0
      && YoutubeJavaScriptPlayerManager.getLocalState(playerId) === LocalCipherState.READY
      && YoutubeJavaScriptPlayerManager.prepared.has(playerId);
  }

  /**
   * True for YouTube's 8-digit `tcl` signatureTimestamp family (digits > 5).
   * Unlike the standard 5-digit family, 8-digit STS responses MUST be decoded by
   * the matching local `_tcl.vflset` JSVM — the remote PipePipe API decodes with
   * the 5-digit family and produces a wrong `n` that 403s on googlevideo.
   */
  static isExtendedStsFamily(sts: number): boolean {
    return sts > 0 && String(Math.floor(sts)).length > 5;
  }

  private static setReady(playerId: string, source: string): void {
    YoutubeJavaScriptPlayerManager.states.set(playerId, LocalCipherState.READY);
    YoutubeJavaScriptPlayerManager.failedUntil.delete(playerId);
    logger.info(`[CipherState] player=${playerId} state=READY source=${source}`);
  }

  private static markFailure(playerId: string, stage: string): void {
    const failures = (YoutubeJavaScriptPlayerManager.failureCounts.get(playerId) ?? 0) + 1;
    YoutubeJavaScriptPlayerManager.failureCounts.set(playerId, failures);
    YoutubeJavaScriptPlayerManager.prepared.delete(playerId);
    // Drop any cached 8-digit `tcl` metadata for this player so subsequent
    // extractions do not pair an 8-digit STS with the 5-digit remote decoder.
    const cached = PipePipeApiDecoder.peekCachedMetadata();
    if (cached && cached.playerId === playerId
      && YoutubeJavaScriptPlayerManager.isExtendedStsFamily(cached.signatureTimestamp)) {
      PipePipeApiDecoder.invalidatePlayerMetadata();
      logger.warn(`[CipherState] invalidated 8-digit tcl STS=${cached.signatureTimestamp} for failed player=${playerId}`);
    }
    if (failures >= YoutubeJavaScriptPlayerManager.MAX_LOCAL_FAILURES) {
      YoutubeJavaScriptPlayerManager.states.set(playerId, LocalCipherState.DISABLED);
      YoutubeJavaScriptPlayerManager.failedUntil.delete(playerId);
      logger.warn(`[CipherState] player=${playerId} state=DISABLED failures=${failures} stage=${stage} route=REMOTE`);
      return;
    }
    const delay = YoutubeJavaScriptPlayerManager.RETRY_DELAYS_MS[failures - 1];
    YoutubeJavaScriptPlayerManager.states.set(playerId, LocalCipherState.COOLDOWN);
    YoutubeJavaScriptPlayerManager.failedUntil.set(playerId, Date.now() + delay);
    logger.warn(`[CipherState] player=${playerId} state=COOLDOWN failures=${failures} retryInMs=${delay} stage=${stage} route=REMOTE`);
  }

  static async prepareLocalPlayer(playerId: string, playerJsUrl: string,
    client: YouTubeHttpClient, expectedSts?: number): Promise<boolean> {
    const state = YoutubeJavaScriptPlayerManager.getLocalState(playerId);
    if (state === LocalCipherState.READY && YoutubeJavaScriptPlayerManager.prepared.has(playerId)) return true;
    if (state === LocalCipherState.DISABLED) return false;
    if (state === LocalCipherState.COOLDOWN
      && (YoutubeJavaScriptPlayerManager.failedUntil.get(playerId) || 0) > Date.now()) return false;
    const existing = YoutubeJavaScriptPlayerManager.preparing.get(playerId);
    if (existing) return existing;
    YoutubeJavaScriptPlayerManager.states.set(playerId, LocalCipherState.PREPARING);
    logger.info(`[CipherState] player=${playerId} state=PREPARING attempt=${(YoutubeJavaScriptPlayerManager.failureCounts.get(playerId) ?? 0) + 1} sts=${expectedSts ?? 0}`);
    const task = YoutubeJavaScriptPlayerManager.prepareLocalPlayerInner(playerId, playerJsUrl, client, expectedSts);
    YoutubeJavaScriptPlayerManager.preparing.set(playerId, task);
    try { return await task; }
    finally { YoutubeJavaScriptPlayerManager.preparing.delete(playerId); }
  }

  private static isValidPlayerId(playerId: string): boolean {
    return playerId.length > 0 && /^[a-zA-Z0-9_-]+$/.test(playerId);
  }

  /**
   * Native prepare reports whether the bundled EJS actually extracted solvers.
   * A player JS variant the solver does not understand still warms cleanly but
   * yields zero solvers, so it must be treated as a prepare failure: otherwise
   * the cipher is marked READY with nothing to solve with, the tv-player-ias
   * fallback never runs, and every n/sig decode silently falls back to the
   * remote API (which may decode with a different player JS family than the
   * signatureTimestamp we sent, making googlevideo reject the request).
   */
  private static requireSolvers(prepared: NativePrepareResult, stage: string): void {
    if (!prepared.prepared) {
      throw new Error('Native JSVM rejected Player scripts');
    }
    if (!prepared.hasN || !prepared.hasSig) {
      throw new Error(`EJS extracted no solvers (${stage} hasN=${prepared.hasN} hasSig=${prepared.hasSig})`);
    }
  }

  private static isTrustedPlayerJsUrl(playerId: string, playerJsUrl: string): boolean {
    if (!YoutubeJavaScriptPlayerManager.isValidPlayerId(playerId) || !playerJsUrl) {
      return false;
    }
    const expected = new RegExp(
      '^https://(?:www\\.)?youtube\\.com/s/player/' + playerId
      + '/[^?#]+/(?:base|tv-player-ias)\\.js$'
    );
    return expected.test(playerJsUrl);
  }

  /**
   * YouTube splits player JS into families that carry different
   * signatureTimestamp widths, and googlevideo only accepts an `n` decoded by
   * the family matching the signatureTimestamp we send on /player: the `tcl`
   * variants use an 8-digit STS, every other variant 5. Preparing a variant
   * from the other family yields a well-formed but wrong `n`, which passes
   * every local validity check and then 403s on the media request — so a
   * family mismatch must fail instead of silently preparing.
   */
  private static variantMatchesStsFamily(playerJsUrl: string, sts: number): boolean {
    if (sts <= 0) {
      return true;
    }
    const isTcl = playerJsUrl.indexOf('_tcl.vflset/') >= 0;
    const digits = String(sts).length;
    return isTcl ? digits > 5 : digits <= 5;
  }

  /** Throws when the variant would decode `n` with a different family than the
   *  signatureTimestamp we send on /player (see variantMatchesStsFamily). */
  private static requireVariantFamily(playerJsUrl: string, stage: string, expectedSts?: number): void {
    const sts = (expectedSts && expectedSts > 0)
      ? expectedSts
      : (PipePipeApiDecoder.peekCachedMetadata()?.signatureTimestamp ?? 0);
    if (!YoutubeJavaScriptPlayerManager.variantMatchesStsFamily(playerJsUrl, sts)) {
      throw new Error(
        `Player JS family does not match signatureTimestamp (${stage} stsDigits=${String(sts).length})`);
    }
  }

  private static buildTvPlayerIasUrl(playerId: string): string {
    return `https://www.youtube.com/s/player/${playerId}/tv-player-ias.vflset/tv-player-ias.js`;
  }

  private static async fetchAndPrepareVariant(
    playerId: string,
    variantUrl: string,
    client: YouTubeHttpClient,
    startedAt: number,
    variantTag: string,
    expectedSts?: number
  ): Promise<void> {
    if (!YoutubeJavaScriptPlayerManager.isTrustedPlayerJsUrl(playerId, variantUrl)) {
      throw new Error('Rejected untrusted Player JS URL');
    }
    YoutubeJavaScriptPlayerManager.requireVariantFamily(variantUrl, variantTag, expectedSts);
    const response = await client.get(variantUrl, {
      'Accept': 'text/javascript,application/javascript;q=0.9,*/*;q=0.1',
      'Referer': 'https://www.youtube.com/'
    });
    if (response.responseCode !== 200 || typeof response.result !== 'string') {
      throw new Error(`Player JS HTTP ${response.responseCode}`);
    }
    const playerJs = response.result as string;
    if (playerJs.length < 1000 || playerJs.length > YoutubeJavaScriptPlayerManager.MAX_PLAYER_JS_BYTES) {
      throw new Error(`Invalid Player JS size=${playerJs.length}`);
    }
    const preprocessRaw: string = await cipher.preprocessPlayer(playerJs);
    const preprocessResult = JSON.parse(preprocessRaw) as EjsResult;
    if (preprocessResult.type !== 'result' || !preprocessResult.preprocessed_player) {
      throw new Error(`EJS preprocessing failed: ${preprocessResult.error || preprocessResult.type}`);
    }
    const prepared: NativePrepareResult = await cipher.preparePlayer(
      playerId, preprocessResult.preprocessed_player);
    YoutubeJavaScriptPlayerManager.requireSolvers(prepared, variantTag);
    YoutubeJavaScriptPlayerManager.prepared.add(playerId);
    YoutubeJavaScriptPlayerManager.setReady(playerId, 'network');
    YoutubeJavaScriptPlayerManager.writeDiskCache(
      playerId, variantUrl, preprocessResult.preprocessed_player, expectedSts);
    logger.info(`[CipherRoute] route=LOCAL_JSVM stage=prepare variant=${variantTag} player=${playerId} hasN=${prepared.hasN} hasSig=${prepared.hasSig} elapsed=${Date.now() - startedAt}ms`);
  }

  private static async prepareLocalPlayerInner(playerId: string, playerJsUrl: string,
    client: YouTubeHttpClient, expectedSts?: number): Promise<boolean> {
    const startedAt = Date.now();
    try {
      await YoutubeJavaScriptPlayerManager.fetchAndPrepareVariant(
        playerId, playerJsUrl, client, startedAt, 'primary', expectedSts);
      return true;
    } catch (primaryErr) {
      if (YoutubeJavaScriptPlayerManager.isValidPlayerId(playerId)
        && !playerJsUrl.endsWith('/tv-player-ias.js')) {
        const fallbackUrl = YoutubeJavaScriptPlayerManager.buildTvPlayerIasUrl(playerId);
        logger.warn(`[CipherRoute] route=LOCAL_JSVM stage=primary_failed player=${playerId} retry=tv_ias`, primaryErr);
        try {
          await YoutubeJavaScriptPlayerManager.fetchAndPrepareVariant(
            playerId, fallbackUrl, client, startedAt, 'tv_ias', expectedSts);
          return true;
        } catch (fallbackErr) {
          YoutubeJavaScriptPlayerManager.markFailure(playerId, 'prepare');
          logger.warn(`[CipherRoute] route=LOCAL_JSVM stage=prepare_failed player=${playerId} variant=tv_ias elapsed=${Date.now() - startedAt}ms`, fallbackErr);
          return false;
        }
      }
      YoutubeJavaScriptPlayerManager.markFailure(playerId, 'prepare');
      logger.warn(`[CipherRoute] route=LOCAL_JSVM stage=prepare_failed player=${playerId} elapsed=${Date.now() - startedAt}ms`, primaryErr);
      return false;
    }
  }

  static async deobfuscateBatch(sigs: string[], nParams: string[], playerId?: string): Promise<SolveResult> {
    const resolvedPlayerId = playerId
      || (PipePipeApiDecoder.peekCachedMetadata()?.playerId)
      || (await PipePipeApiDecoder.getLatestPlayer()).playerId;
    const localState = YoutubeJavaScriptPlayerManager.getLocalState(resolvedPlayerId);
    if (localState === LocalCipherState.READY
      && YoutubeJavaScriptPlayerManager.prepared.has(resolvedPlayerId)) {
      const startedAt = Date.now();
      try {
        const raw: string = await cipher.decodeBatch(resolvedPlayerId, sigs, nParams);
        const parsed = JSON.parse(raw) as EjsResult;
        if (parsed.type !== 'result' || !Array.isArray(parsed.responses)) {
          throw new Error(`EJS decode failed: ${parsed.error || parsed.type}`);
        }
        const result: SolveResult = { sig: {}, n: {} };
        let responseIndex = 0;
        const nResponse = nParams.length > 0 ? parsed.responses[responseIndex++] : undefined;
        const sigResponse = sigs.length > 0 ? parsed.responses[responseIndex] : undefined;
        const expectedResponses = (nParams.length > 0 ? 1 : 0) + (sigs.length > 0 ? 1 : 0);
        if (parsed.responses.length !== expectedResponses
          || (nResponse && nResponse.type !== 'result')
          || (sigResponse && sigResponse.type !== 'result')) {
          throw new Error('Local cipher response type/order mismatch');
        }
        for (const n of nParams) {
          const decoded = nResponse?.data[n];
          if (!decoded || decoded === n) throw new Error('Invalid local n result');
          result.n[n] = decoded;
        }
        for (const sig of sigs) {
          const decoded = sigResponse?.data[sig];
          if (!decoded) throw new Error('Invalid local sig result');
          result.sig[sig] = decoded;
        }
        YoutubeJavaScriptPlayerManager.failureCounts.delete(resolvedPlayerId);
        logger.info(`[CipherRoute] route=LOCAL_JSVM stage=decode player=${resolvedPlayerId} sig=${sigs.length} n=${nParams.length} elapsed=${Date.now() - startedAt}ms`);
        return result;
      } catch (e) {
        YoutubeJavaScriptPlayerManager.markFailure(resolvedPlayerId, 'decode');
        cipher.evictPlayer(resolvedPlayerId).catch(() => {});
        logger.warn(`[CipherRoute] route=LOCAL_JSVM stage=decode_failed player=${resolvedPlayerId} fallback=REMOTE`, e);
      }
    } else {
      logger.info(`[CipherRoute] route=REMOTE reason=local_not_ready player=${resolvedPlayerId} state=${localState}`);
    }
    return PipePipeApiDecoder.decodeBatch(resolvedPlayerId, sigs, nParams);
  }

  static async getLatestPlayer(): Promise<PlayerMetadata> {
    const cached = PipePipeApiDecoder.peekCachedMetadata();
    if (cached) return cached;
    return PipePipeApiDecoder.getLatestPlayer();
  }
}
