import { SabrMediaHeader } from './SabrMediaHeader';
import { SabrMediaSegment } from './SabrMediaSegment';

export class SabrNextRequestPolicy {
  targetAudioReadaheadMs: number = -1;
  targetVideoReadaheadMs: number = -1;
  maxTimeSinceLastRequestMs: number = -1;
  backoffTimeMs: number = -1;
  minAudioReadaheadMs: number = -1;
  minVideoReadaheadMs: number = -1;
  playbackCookie?: Uint8Array;
  videoId?: string;

  summarize(): string {
    return `backoff=${this.backoffTimeMs} cookie=${this.playbackCookie?.length ?? 0}`;
  }
}

export class SabrRedirectInfo {
  url?: string;
}

export class SabrContextUpdate {
  type: number = -1;
  scope: number = -1;
  value: Uint8Array = new Uint8Array(0);
  sendByDefault: boolean = false;
  writePolicy: number = -1;

  toStreamerContextProtoBytes(writeMessage: (type: number, value: Uint8Array) => Uint8Array): Uint8Array {
    return writeMessage(this.type, this.value);
  }
}

export class SabrContextSendingPolicy {
  /** field 1: context types to add to the active set. */
  activateTypes: number[] = [];
  /** field 2: context types to remove from the active set. */
  deactivateTypes: number[] = [];
  /** field 3: context types to dispose (drop from active set and stored contexts). */
  disposeTypes: number[] = [];
}

export class SabrFormatInitMeta {
  videoId?: string;
  itag: number = -1;
  lastModified: number = -1;
  xtags?: string;
  endTimeMs: number = -1;
  endSegmentNumber: number = -1;
  mimeType?: string;
  initRangeStart: number = -1;
  initRangeEnd: number = -1;
  indexRangeStart: number = -1;
  indexRangeEnd: number = -1;
  field8: number = -1;
  durationUnits: number = -1;
  durationTimescale: number = -1;
}

export class SabrLiveMetadata {
  liveHeadSequenceNumber: number = -1;
  liveHeadTimeMs: number = -1;
  isPostLiveDvr: boolean = false;
  minSeekableTimeTicks: number = -1;
  minSeekableTimescale: number = -1;
  maxSeekableTimeTicks: number = -1;
  maxSeekableTimescale: number = -1;
}

export class SabrDecodedResponse {
  mediaHeaders: SabrMediaHeader[] = [];
  mediaEndHeaderIds: number[] = [];
  nextRequestPolicy?: SabrNextRequestPolicy;
  redirectUrl?: string;
  sabrError?: string;
  reloadRequested: boolean = false;
  /** True when the in-flight UMP POST was intentionally aborted to serve a seek jump immediately. */
  abortedForSeek: boolean = false;
  /**
   * RELOAD_PLAYER token
   * (`ReloadPlaybackContext.reload_playback_params.token`). Must be echoed in
   * the re-probe player request so the server hands out a fresh streaming URL
   * / ustreamer config for the same session (PipePipe decodeReloadToken).
   */
  reloadToken?: string;
  streamProtectionStatus: number = -1;
  streamProtectionMaxRetries: number = -1;
  /** SABR_SEEK part reason (-1 = no seek part). Decoded for diagnostics only. */
  sabrSeekReason: number = -1;
  sabrContextUpdates: SabrContextUpdate[] = [];
  sabrContextSendingPolicy?: SabrContextSendingPolicy;
  formatInitializationMetadata: SabrFormatInitMeta[] = [];
  liveMetadata: SabrLiveMetadata[] = [];
  backoffTimeMs: number = -1;
  unknownPartTypes: number[] = [];
  segments: SabrMediaSegment[] = [];
  /**
   * Number of media segments the response carried. In the streaming path the
   * segments are handed to the consumer as they complete and are NOT retained
   * in {@link segments}, so this counter is the authoritative "media arrived"
   * signal (PipePipe YoutubeSabrResponse.getSegmentCount).
   */
  segmentCount: number = 0;
  /** PipePipe YoutubeSabrResponse.getIntegrityIssues — empty means media-complete. */
  integrityIssues: string[] = [];

  hasMedia(): boolean {
    return this.mediaHeaders.length > 0 || this.segments.length > 0 || this.segmentCount > 0;
  }

  isNoMediaResponse(): boolean {
    return !this.hasMedia();
  }

  isPolicyOnlyResponse(): boolean {
    return this.isNoMediaResponse() && !!this.nextRequestPolicy;
  }

  /** Stream protection pending (status==2): server asks for attestation progress. */
  isAttestationPending(): boolean {
    return this.streamProtectionStatus === 2;
  }

  /**
   * Stream protection required (status==3): the server refused the session's
   * token. Terminal for the session (PipePipe BuiltinSabrSessionPolicy:
   * FAIL_SABR_ERROR) — the coordinator above decides whether a new minter is
   * worth another attempt. Never a retry loop inside the session.
   */
  isAttestationRequired(): boolean {
    return this.streamProtectionStatus === 3;
  }

  summarizeNoMediaResponse(): string {
    return `protection=${this.streamProtectionStatus}/${this.streamProtectionMaxRetries} `
      + `reload=${this.reloadRequested} tokenLen=${this.reloadToken?.length ?? 0} seek=${this.sabrSeekReason} redirect=${!!this.redirectUrl} `
      + `error=${this.sabrError || 'none'} policy=${this.nextRequestPolicy?.summarize() || 'none'}`;
  }
}
