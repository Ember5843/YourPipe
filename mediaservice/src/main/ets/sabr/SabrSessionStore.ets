import {
  currentSabrAuthContextKey,
  SabrInfoReloader,
  SabrMediaSegment,
  SabrPoTokenProvider,
  SabrSegmentRequest,
  setSabrNetworkTrafficSink,
  YoutubeSabrFormatMeta,
  YoutubeSabrInfo,
  YoutubeSabrSession,
  YouTubeHttpClient
} from 'youtube_core';
import Logger from '../utils/Logger';
import { proxyTrafficMeter } from '../proxy/ProxyTrafficMeter';

const TAG = '[SabrSessionStore]';

/**
 * PipePipe SabrAttestationRetryHandler.MAX_RETRIES: how often one lease may
 * recover from "attestation required" with a token from a new minter before
 * the failure is surfaced. Reset whenever media arrives.
 */
const SABR_MAX_ATTESTATION_RETRIES = 3;

export interface SabrSessionKey {
  videoId: string;
  profile: string;
  audioItag: number;
  audioTrackId: string;
  videoItag: number;
}

export interface SabrLease {
  key: string;
  session: YoutubeSabrSession;
  audioFormat: YoutubeSabrFormatMeta;
  videoFormat: YoutubeSabrFormatMeta;
  info: YoutubeSabrInfo;
  refCount: number;
}

/**
 * Process-wide SABR session registry (PipePipe SabrSessionStore subset).
 * One session = one client profile + audio track + video format combination.
 * Multi-language audio reuses the same itag, so audioTrackId is part of the identity.
 */
class SabrSessionStoreImpl {
  private leases: Map<string, SabrLease> = new Map();
  private httpClient?: YouTubeHttpClient;
  private poTokenProvider?: SabrPoTokenProvider;
  private infoReloader?: SabrInfoReloader;
  /** PipePipe SabrAttestationRetryHandler budget, per lease. */
  private attestationRetries: Map<string, number> = new Map();
  /** Leases currently minting a replacement token (UI hint). */
  private attestationRecovering: Set<string> = new Set();

  setHttpClient(client: YouTubeHttpClient): void {
    this.httpClient = client;
    // UMP response bytes are the SABR path's true network ingress; meter them
    // for the stats panel's connection speed (segment-cache hits never reach this).
    setSabrNetworkTrafficSink((bytes: number) => proxyTrafficMeter.recordBytes(bytes));
  }

  setPoTokenProvider(provider?: SabrPoTokenProvider): void {
    this.poTokenProvider = provider;
  }

  setInfoReloader(reloader?: SabrInfoReloader): void {
    this.infoReloader = reloader;
  }

  makeKey(
    videoId: string,
    profile: string,
    audioItag: number,
    audioTrackId: string | undefined,
    videoItag: number,
    authContextKey?: string
  ): string {
    // The lease identity is the extraction's own auth context (guest/auth +
    // credential rail + account revision + playback endpoint), never the
    // current global state: a session created under one credential state must
    // never be reused by another. Falls back to the current context for
    // callers that have no bootstrap at hand.
    const ctx = authContextKey && authContextKey.length > 0
      ? authContextKey : currentSabrAuthContextKey();
    return `${videoId}|p${profile}|a${audioItag}|t${audioTrackId || '-'}|v${videoItag}|${ctx}`;
  }

  /**
   * @param keySuffix Isolation suffix appended to the lease key. Offline
   *   downloads pass '|dl' so a download never shares a session (playhead,
   *   segment cache, forward-jump resets) with concurrent playback on the
   *   same video/formats. release/abort key off lease.key, so they stay
   *   balanced for suffixed keys without further changes.
   */
  acquire(
    info: YoutubeSabrInfo,
    audioFormat: YoutubeSabrFormatMeta,
    videoFormat: YoutubeSabrFormatMeta,
    useAuth: boolean = false,
    keySuffix: string = ''
  ): SabrLease {
    const key = this.makeKey(
      info.videoId, info.profile, audioFormat.itag, audioFormat.audioTrackId, videoFormat.itag,
      info.authContextKey)
      + keySuffix;
    const existing = this.leases.get(key);
    if (existing) {
      existing.refCount++;
      Logger.info(TAG, `acquire existing key=${key} refs=${existing.refCount}`);
      return existing;
    }
    if (!this.httpClient) {
      throw new Error('SabrSessionStore: YouTubeHttpClient not set');
    }
    // PipePipe SabrSessionHelper parity: the UMP rail is attested from its very
    // first POST. An unattested session only gets a short grace period and is
    // then refused forever (status 3 + backoff), so refuse to build one at all.
    if (!info.poToken || info.poToken.length === 0) {
      throw new Error(`SabrSessionStore: SABR PO token missing for video=${info.videoId} `
        + `ctx=${info.authContextKey || '(unset)'}`);
    }
    const session = new YoutubeSabrSession(
      info, audioFormat, videoFormat, this.httpClient, this.poTokenProvider, useAuth,
      this.infoReloader);
    // PipePipe PR #132/#137 parity: playback uses bufferByteBudget=1 for crisp,
    // small read-ahead batches; offline downloads ('|dl') keep 0 for full throughput.
    if (!keySuffix.endsWith('|dl')) {
      session.setBufferByteBudget(1);
    }
    const lease: SabrLease = {
      key: key,
      session: session,
      audioFormat: audioFormat,
      videoFormat: videoFormat,
      info: info,
      refCount: 1
    };
    this.leases.set(key, lease);
    Logger.info(TAG, `acquire new key=${key}`);
    return lease;
  }

  release(key: string): void {
    const lease = this.leases.get(key);
    if (!lease) {
      return;
    }
    lease.refCount--;
    Logger.info(TAG, `release key=${key} refs=${lease.refCount}`);
    if (lease.refCount <= 0) {
      lease.session.close();
      this.leases.delete(key);
      this.attestationRetries.delete(key);
      this.attestationRecovering.delete(key);
    }
  }

  /**
   * Abort-level teardown for a lease whose proxy session is being destroyed:
   * session.close() aborts the in-flight UMP POST, rejects queued pump waiters
   * and interrupts backoff sleeps. Only fires when this lease is the sole
   * holder — a shared lease (e.g. two proxy sessions on the same key) keeps
   * its session alive, and release() remains the sole refCount-driven closer
   * (close() itself is idempotent, so abort → release never double-closes).
   * Offline downloads never share a key with playback: they acquire with the
   * '|dl' suffix, so their abort/release lifecycle is fully independent.
   */
  abort(key: string): void {
    const lease = this.leases.get(key);
    if (!lease) {
      return;
    }
    if (lease.refCount <= 1) {
      Logger.info(TAG, `abort key=${key}`);
      lease.session.close();
    }
  }

  get(key: string): SabrLease | undefined {
    return this.leases.get(key);
  }

  /**
   * PipePipe `SabrRequestCoordinator` + `SabrAttestationRetryHandler`: the
   * session fails fast on "attestation required" (status==3) — replacing the
   * refused token is THIS layer's decision, with a bounded budget per lease.
   *
   * Tokens minted by the minter that produced the refused one are refused as
   * well, so the retry token must come from a new minter: the provider
   * invalidates that generation **for this lease's auth context only** and
   * mints again. Returns false when the budget is spent or no fresh token
   * could be minted — the caller then surfaces the terminal error.
   */
  async recoverAttestation(lease: SabrLease): Promise<boolean> {
    const key = lease.key;
    const used = this.attestationRetries.get(key) ?? 0;
    const rejected = lease.session.getPoToken();
    if (used >= SABR_MAX_ATTESTATION_RETRIES) {
      // Leave a fresh minter for the next playback instead of the refused one.
      if (rejected && rejected.length > 0) {
        this.poTokenProvider?.mintFreshPoToken?.(lease.info, lease.session.getStreamState(), rejected)
          .catch(() => undefined);
      }
      Logger.error(TAG, `attestation budget exhausted key=${key} retries=${used}`);
      return false;
    }
    const provider = this.poTokenProvider;
    if (!provider?.mintFreshPoToken) {
      Logger.warn(TAG, `attestation recovery unavailable (no provider) key=${key}`);
      return false;
    }
    this.attestationRetries.set(key, used + 1);
    this.attestationRecovering.add(key);
    Logger.warn(TAG, `attestation required → new minter retry `
      + `attempt=${used + 1}/${SABR_MAX_ATTESTATION_RETRIES} key=${key}`);
    try {
      const fresh = await provider.mintFreshPoToken(
        lease.info, lease.session.getStreamState(), rejected ?? new Uint8Array(0));
      if (!fresh || fresh.length === 0) {
        Logger.error(TAG, `attestation recovery failed: no fresh PO token key=${key}`);
        return false;
      }
      // The refused epoch's cookie / contexts must not survive.
      lease.session.resetProtocolState();
      lease.session.setPoToken(fresh);
      Logger.info(TAG, `attestation recovery: fresh token applied key=${key} bytes=${fresh.length}`);
      return true;
    } catch (e) {
      Logger.error(TAG, `attestation recovery threw key=${key}: ${String(e)}`);
      return false;
    } finally {
      this.attestationRecovering.delete(key);
    }
  }

  /** Media arrived: the current token works — fresh attestation budget. */
  noteMediaDelivered(lease: SabrLease): void {
    if (this.attestationRetries.delete(lease.key)) {
      Logger.info(TAG, `attestation budget reset key=${lease.key}`);
    }
  }

  /**
   * True while a playback lease is replacing a refused PoToken (new minter +
   * mint). That wait is ours, not a server cooldown, so the countdown UI must
   * not present it as "YouTube forces us to wait N seconds".
   */
  getPlaybackAttestationRecovering(videoId?: string, ctxKey?: string): boolean {
    let recovering = false;
    this.leases.forEach((lease: SabrLease, key: string) => {
      if (key.endsWith('|dl')) {
        return;
      }
      if (videoId && videoId.length > 0 && lease.info.videoId !== videoId) {
        return;
      }
      if (ctxKey && ctxKey.length > 0 && lease.info.authContextKey !== ctxKey) {
        return;
      }
      if (this.attestationRecovering.has(key)) {
        recovering = true;
      }
    });
    return recovering;
  }

  /**
   * Max remaining UMP server backoff (ms) across active playback leases
   * (excludes '|dl' offline downloads). Drives the PipePipe-style player
   * countdown ("YouTube forces us to wait N seconds...").
   *
   * Includes the session's local anti-spin floor, so it is the right input for
   * pacing decisions (stall watchdog). For anything that must only reflect what
   * YouTube actually demanded, use
   * {@link getPlaybackServerBackoffRemainingMs}.
   */
  getPlaybackBackoffRemainingMs(videoId?: string, ctxKey?: string): number {
    let maxMs = 0;
    this.leases.forEach((lease: SabrLease, key: string) => {
      if (key.endsWith('|dl')) {
        return;
      }
      if (videoId && videoId.length > 0 && lease.info.videoId !== videoId) {
        return;
      }
      if (ctxKey && ctxKey.length > 0 && lease.info.authContextKey !== ctxKey) {
        return;
      }
      const rem = lease.session.getBackoffRemainingMs();
      if (rem > maxMs) {
        maxMs = rem;
      }
    });
    return maxMs;
  }

  /**
   * Same as {@link getPlaybackBackoffRemainingMs} but restricted to cooldowns
   * the SERVER demanded — the local anti-spin floor is excluded, so a caller
   * never reports our own pacing as "YouTube forces us to wait".
   */
  getPlaybackServerBackoffRemainingMs(videoId?: string, ctxKey?: string): number {
    let maxMs = 0;
    this.leases.forEach((lease: SabrLease, key: string) => {
      if (key.endsWith('|dl')) {
        return;
      }
      if (videoId && videoId.length > 0 && lease.info.videoId !== videoId) {
        return;
      }
      if (ctxKey && ctxKey.length > 0 && lease.info.authContextKey !== ctxKey) {
        return;
      }
      const rem = lease.session.getServerBackoffRemainingMs();
      if (rem > maxMs) {
        maxMs = rem;
      }
    });
    return maxMs;
  }

  /**
   * 鉴权态切换后的"旧状态"清理（播放租约）。
   *
   * `abortLeasesOfContext` only aborts the in-flight UMP POST of every lease of
   * that context — the sessions stay open, so a playback that is still running
   * under the old state recovers by re-POSTing (used on a playback-auth /
   * endpoint switch, where killing the playing session would be a UX break).
   *
   * `closeLeasesOfContext` hard-closes them (used on a credential change, where
   * playback is expected to restart anyway). Offline downloads (`|dl`) are
   * never touched: a playback-state switch must not kill a download.
   */
  abortLeasesOfContext(ctxKey: string): number {
    let count = 0;
    this.leases.forEach((lease: SabrLease, key: string) => {
      if (key.endsWith('|dl') || lease.info.authContextKey !== ctxKey) {
        return;
      }
      if (lease.session.abortInFlightPost('auth-context-changed')) {
        count++;
      }
    });
    Logger.info(TAG, `abortLeasesOfContext ctx=${ctxKey} aborted=${count}`);
    return count;
  }

  closeLeasesOfContext(ctxKey: string): number {
    const doomed: string[] = [];
    this.leases.forEach((lease: SabrLease, key: string) => {
      if (key.endsWith('|dl') || lease.info.authContextKey !== ctxKey) {
        return;
      }
      doomed.push(key);
    });
    for (const key of doomed) {
      const lease = this.leases.get(key);
      if (!lease) {
        continue;
      }
      lease.session.close();
      this.leases.delete(key);
      this.attestationRetries.delete(key);
      this.attestationRecovering.delete(key);
    }
    Logger.info(TAG, `closeLeasesOfContext ctx=${ctxKey} closed=${doomed.length}`);
    return doomed.length;
  }

  /**
   * Credential identity changed (login/logout/account replacement): every
   * playback lease belongs to a retired credential snapshot and must be closed.
   * Offline downloads (`|dl`) keep their own dedicated leases and are untouched.
   */
  closeAllPlaybackLeases(reason: string): number {
    const doomed: string[] = [];
    this.leases.forEach((_lease: SabrLease, key: string) => {
      if (!key.endsWith('|dl')) {
        doomed.push(key);
      }
    });
    for (const key of doomed) {
      const lease = this.leases.get(key);
      if (!lease) {
        continue;
      }
      lease.session.close();
      this.leases.delete(key);
      this.attestationRetries.delete(key);
      this.attestationRecovering.delete(key);
    }
    Logger.info(TAG, `closeAllPlaybackLeases reason=${reason} closed=${doomed.length}`);
    return doomed.length;
  }

  /**
   * Network-handover lever (wired by entry NetworkHandoverService): abort the
   * in-flight UMP POST of every active session so a stale connection errors
   * out immediately. Unlike abort(key), sessions stay open — each session's
   * existing catch/retry paths re-POST on the new network. Returns the number
   * of sessions whose POST was aborted.
   */
  abortAllInFlightPosts(reason: string): number {
    let count = 0;
    for (const lease of this.leases.values()) {
      if (lease.session.abortInFlightPost(reason)) {
        count++;
      }
    }
    Logger.info(TAG, `abortAllInFlightPosts: reason=${reason} sessions=${this.leases.size} aborted=${count}`);
    return count;
  }

  async ensureInit(lease: SabrLease, isAudio: boolean): Promise<SabrMediaSegment> {
    const itag = isAudio ? lease.audioFormat.itag : lease.videoFormat.itag;
    return await lease.session.fetchSegment(SabrSegmentRequest.init(itag));
  }

  async ensureMedia(lease: SabrLease, isAudio: boolean, sequence: number): Promise<SabrMediaSegment> {
    const itag = isAudio ? lease.audioFormat.itag : lease.videoFormat.itag;
    return await lease.session.fetchSegment(SabrSegmentRequest.media(itag, sequence));
  }

  setPlayHeadMs(key: string, ms: number): void {
    const lease = this.leases.get(key);
    if (lease) {
      lease.session.setPlayHeadMs(ms);
    }
  }

  prepareSeek(key: string, targetMs: number): void {
    const lease = this.leases.get(key);
    if (!lease) {
      return;
    }
    lease.session.prepareForForwardJump(targetMs);
  }
}

export const sabrSessionStore = new SabrSessionStoreImpl();
