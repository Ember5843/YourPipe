import { SapisidHashUtil } from './SapisidHashUtil';

/**
 * Immutable credential / policy snapshot captured for ONE playback operation.
 *
 * Every request belonging to that operation must read its auth headers and
 * identity from this snapshot, never from the live AuthSessionManager state:
 * toggling playback auth, logging in/out or changing the endpoint while a
 * request is awaiting a PoToken must not mix the old body/token with the new
 * credentials (or vice versa).
 *
 * Never log or serialize the credential material stored here.
 */
export class PlaybackAuthSnapshot {
  /** Stable context key (also the isolation key for identity/PoToken/lease). */
  readonly contextKey: string;
  /** Non-transient effective client for this context (no extraction fallback override). */
  readonly client: string;
  /** Explicit account revision at capture time. */
  readonly credentialRevision: number;
  /** Whether playback auth is effectively enabled (master && playback toggle && credential). */
  readonly playbackAuth: boolean;
  readonly rail: 'none' | 'web' | 'tv';
  readonly hasWebAuth: boolean;
  readonly hasTvAuth: boolean;
  /** Frozen account cookie header (web rail only). */
  readonly webCookie: string;
  /** Frozen SAPISID secret used to generate SAPISIDHASH per request. */
  readonly webSapiSid: string;
  /** TV OAuth page id snapshot (brand account). */
  readonly tvPageId: string;
  /** TV visitor data snapshot. */
  readonly tvVisitorData: string;
  readonly capturedAtMs: number;

  constructor(
    contextKey: string,
    client: string,
    credentialRevision: number,
    playbackAuth: boolean,
    rail: 'none' | 'web' | 'tv',
    hasWebAuth: boolean,
    hasTvAuth: boolean,
    webCookie: string,
    webSapiSid: string,
    tvPageId: string,
    tvVisitorData: string
  ) {
    this.contextKey = contextKey;
    this.client = client;
    this.credentialRevision = credentialRevision;
    this.playbackAuth = playbackAuth;
    this.rail = rail;
    this.hasWebAuth = hasWebAuth;
    this.hasTvAuth = hasTvAuth;
    this.webCookie = webCookie;
    this.webSapiSid = webSapiSid;
    this.tvPageId = tvPageId;
    this.tvVisitorData = tvVisitorData;
    this.capturedAtMs = Date.now();
  }

  static guest(contextKey: string, client: string): PlaybackAuthSnapshot {
    return new PlaybackAuthSnapshot(
      contextKey, client, 0, false, 'none', false, false, '', '', '', ''
    );
  }

  /** SAPISIDHASH generated against the captured web rail secret. */
  async getWebAuthorizationHeader(): Promise<string | undefined> {
    if (!this.hasWebAuth || this.webSapiSid.length === 0) {
      return undefined;
    }
    const header = await SapisidHashUtil.generate(this.webSapiSid);
    return header.length > 0 ? header : undefined;
  }
}

class PlaybackAuthSnapshotRegistry {
  private static snapshots: Map<string, PlaybackAuthSnapshot> = new Map<string, PlaybackAuthSnapshot>();

  static register(snapshot: PlaybackAuthSnapshot): void {
    PlaybackAuthSnapshotRegistry.snapshots.set(snapshot.contextKey, snapshot);
  }

  static get(contextKey: string): PlaybackAuthSnapshot | undefined {
    if (!contextKey) {
      return undefined;
    }
    return PlaybackAuthSnapshotRegistry.snapshots.get(contextKey);
  }

  static clear(): void {
    PlaybackAuthSnapshotRegistry.snapshots.clear();
  }
}

export function registerPlaybackAuthSnapshot(snapshot: PlaybackAuthSnapshot): void {
  PlaybackAuthSnapshotRegistry.register(snapshot);
}

export function getPlaybackAuthSnapshot(contextKey: string): PlaybackAuthSnapshot | undefined {
  return PlaybackAuthSnapshotRegistry.get(contextKey);
}

/** Credential replacement/login/logout: every old snapshot is retired. */
export function clearPlaybackAuthSnapshots(): void {
  PlaybackAuthSnapshotRegistry.clear();
}
