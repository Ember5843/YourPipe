import { SabrDecodedResponse } from '../SabrDecodedResponse';
import {
  SABR_MAX_RELOADS_PER_SESSION,
  SabrControlAction,
  SabrPolicyContext,
  SabrSessionPolicy
} from './SabrSessionPolicy';

const MAX_REDIRECTS = 3;
/** Shared budget for policy-only responses and consecutive empty responses. */
const MAX_POLICY_ONLY_RESPONSES = 3;

/**
 * Default decision set — PipePipe `BuiltinSabrSessionPolicy` on
 * `fix/sabr-status-recovery` ("stop SABR protection retry loops"):
 *
 *   sabrError            → FAIL(protocol)
 *   redirect             → APPLY_REDIRECT (budget 3)
 *   status==3 (required) → FAIL(attestation_required) immediately — the server
 *                          refused the token; the session must NOT loop on it
 *   reloadRequested      → RELOAD_PLAYER → FAIL(reload_exhausted)
 *   otherwise            → CONTINUE (+ honor the server backoff)
 *
 * There is deliberately NO token-refresh / identity-rotation action any more:
 * protection responses used to drive an in-session re-mint loop that kept the
 * server's 2s backoff alive forever. The only protection state left in the
 * session is the pending counter (status==2 + no media, 3 consecutive → fail);
 * replacing the token is the coordinator's decision (mediaservice, PipePipe
 * SabrRequestCoordinator + SabrAttestationRetryHandler parity).
 */
export class BuiltinSabrSessionPolicy implements SabrSessionPolicy {
  evaluate(decoded: SabrDecodedResponse, ctx: SabrPolicyContext): SabrControlAction[] {
    return ctx.phase === 'pump' ? this.evaluatePump(decoded, ctx) : this.evaluateFetch(decoded, ctx);
  }

  /** Decisions for one POST response inside pumpOnceLocked. */
  private evaluatePump(decoded: SabrDecodedResponse, ctx: SabrPolicyContext): SabrControlAction[] {
    // PipePipe handleControlResponse throws on SABR_ERROR unconditionally —
    // a background free-pump must not swallow it into silent backoff.
    if (decoded.sabrError) {
      return [SabrControlAction.fail('protocol', `SABR error: ${decoded.sabrError}`)];
    }
    const actions: SabrControlAction[] = [];
    if (decoded.redirectUrl && decoded.redirectUrl.length > 0) {
      if (ctx.redirectCount >= MAX_REDIRECTS) {
        return [SabrControlAction.fail('redirect',
          `SABR too many redirects: ${decoded.redirectUrl}`)];
      }
      actions.push(SabrControlAction.applyRedirect(decoded.redirectUrl));
    }
    // Terminal for the session: never retry a refused token inside the pump.
    if (decoded.isAttestationRequired()) {
      return [SabrControlAction.fail('attestation_required',
        `SABR attestation required: ${decoded.summarizeNoMediaResponse()}`)];
    }
    // RELOAD_PLAYER is decided in the pump phase, not the fetch phase: every
    // response — background read-ahead included — must honor it, and the fetch
    // cache-hit early return used to skip the fetch-phase decision.
    if (decoded.reloadRequested) {
      const reloadActions: SabrControlAction[] = [];
      if (ctx.hasInfoReloader && ctx.reloads < SABR_MAX_RELOADS_PER_SESSION) {
        reloadActions.push(SabrControlAction.reloadPlayer(
          'reload_requested', decoded.reloadToken || ''));
      }
      reloadActions.push(SabrControlAction.fail('reload_exhausted',
        `SABR reload requested, reload budget exhausted: ${decoded.summarizeNoMediaResponse()}`));
      return reloadActions;
    }
    if (decoded.segmentCount > 0) {
      actions.push(SabrControlAction.continue());
      return actions;
    }
    // Empty response: honor the server's cooldown (or the local anti-spin
    // floor). No token action — an unattested session is refused up-front.
    actions.push(SabrControlAction.sleepBackoff(decoded.backoffTimeMs));
    return actions;
  }

  /** Decisions for one pumped response while fetching a demanded segment. */
  private evaluateFetch(decoded: SabrDecodedResponse, ctx: SabrPolicyContext): SabrControlAction[] {
    if (decoded.sabrError) {
      return [SabrControlAction.fail('protocol',
        `SABR error while fetching ${ctx.requestKey}: ${decoded.sabrError}`)];
    }
    // Safety net: the pump already fails on status==3, so this only fires for a
    // response that reached the fetch loop through another path.
    if (decoded.isAttestationRequired()) {
      return [SabrControlAction.fail('attestation_required',
        `SABR attestation required: ${decoded.summarizeNoMediaResponse()}`)];
    }
    // reloadRequested is handled by the pump phase (evaluatePump) for every
    // response — by the time the fetch phase runs, the reload has already been
    // executed (or failed into 'reload_exhausted').
    if (ctx.holeRecoveryAvailable) {
      return [SabrControlAction.recoverHole()];
    }
    if (decoded.isPolicyOnlyResponse()) {
      if (ctx.policyOnly + 1 >= MAX_POLICY_ONLY_RESPONSES) {
        if (ctx.policyRecoveryAvailable) {
          return [SabrControlAction.recoverPolicy()];
        }
        return [SabrControlAction.fail('no_media',
          `SABR repeated policy-only responses: ${decoded.summarizeNoMediaResponse()}`)];
      }
      return [SabrControlAction.countPolicyOnly()];
    }
    if (ctx.consecutiveNoMedia >= MAX_POLICY_ONLY_RESPONSES && decoded.isNoMediaResponse()) {
      return [SabrControlAction.fail('no_media',
        `SABR repeated no-media: ${decoded.summarizeNoMediaResponse()}`)];
    }
    return [SabrControlAction.continue()];
  }
}
