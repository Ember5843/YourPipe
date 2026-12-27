import { YoutubeSabrInfo } from './YoutubeSabrInfo';
import { YoutubeSabrStreamState } from './YoutubeSabrStreamState';

/**
 * PoToken source for the SABR/UMP rail, injected from entry.
 *
 * Every call is scoped to the session's own auth context: `info.authContextKey`
 * (see SabrAuthContext) decides WHICH minter / identity / token cache the
 * provider may use. A session must never receive a token minted under another
 * credential state — the server answers that with attestation required.
 *
 * PipePipe `fix/sabr-status-recovery` removed the force-refresh overload: the
 * session never re-mints on its own any more. Replacing a refused token is the
 * coordinator's decision (mediaservice), through {@link mintFreshPoToken}.
 */
export interface SabrPoTokenProvider {
  /** Cached/first token for this context + video (applied only when none is set). */
  getPoToken(
    info: YoutubeSabrInfo,
    streamState: YoutubeSabrStreamState
  ): Promise<Uint8Array | undefined>;

  /**
   * PipePipe `SabrAttestationRetryHandler.prepareRetry`: the server refused
   * `rejectedToken`. Tokens minted by the minter that produced it are refused
   * as well, so invalidate THAT generation (scoped to this session's auth
   * context, never another one) and mint a fresh token. The coordinator then
   * calls `session.resetProtocolState()` + `session.setPoToken(fresh)`.
   */
  mintFreshPoToken?(
    info: YoutubeSabrInfo,
    streamState: YoutubeSabrStreamState,
    rejectedToken: Uint8Array
  ): Promise<Uint8Array | undefined>;
}
