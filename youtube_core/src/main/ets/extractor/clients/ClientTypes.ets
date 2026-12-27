import { PlayerResponse, StreamingData } from '../PlayerResponseTypes';
import { PlaybackAuthSnapshot } from '../../auth/PlaybackAuthSnapshot';

export interface ClientFetchResult {
  streamingData: StreamingData | undefined;
  cpn: string;
  sourceClient: string;
  playerResponse: PlayerResponse | undefined;
  /**
   * base64url PoToken that was attached to this /player request
   * (`serviceIntegrityDimensions.poToken`). SABR hands the SAME token to the
   * UMP session (`YoutubeSabrInfo.poToken`, PipePipe playerResponsePoToken
   * parity) — the UMP rail must be attested from its very first POST.
   */
  playerPoToken?: string;
  /**
   * Exact visitorData written into this request body (PipePipe
   * `YoutubePlayerRequest.getVisitorData()`): SABR callers carry it forward
   * instead of asking for a potentially different current identity.
   */
  playerVisitorData?: string;
  /** Exact clientVersion written into this request body. */
  playerClientVersion?: string;
}

export interface ClientFetchContext {
  videoId: string;
  hl: string;
  gl: string;
  visitorData: string | undefined;
  signatureTimestamp: number | undefined;
  /**
   * RELOAD_PLAYER echo: token from the SABR reload part, sent back in
   * `playbackContext.reloadPlaybackContext.reloadPlaybackParams.token`.
   * Only set by the mid-playback re-probe (`reprobeSabrInfo`).
   */
  reloadPlaybackToken?: string;
  /**
   * SabrAuthContext isolation key this request runs under. Omitted = the
   * current context; the mid-playback re-probe passes the session's own key so
   * identity / PoToken never cross credential states.
   */
  authContextKey?: string;
  /** Immutable credential/policy snapshot captured for this extraction/reprobe. */
  authSnapshot?: PlaybackAuthSnapshot;
}
