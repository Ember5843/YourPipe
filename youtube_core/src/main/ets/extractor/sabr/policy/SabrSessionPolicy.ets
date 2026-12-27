import { SabrDecodedResponse } from '../SabrDecodedResponse';
import { SabrErrorKind } from '../SabrProtocolException';

/**
 * RELOAD_PLAYER budget per session (in-place resume, requestNumber kept).
 */
export const SABR_MAX_RELOADS_PER_SESSION = 2;
/**
 * Consecutive "attestation pending" (status==2) no-media responses before the
 * session gives up (PipePipe MAX_CONSECUTIVE_ATTESTATION_PENDING_RESPONSES).
 */
export const SABR_MAX_CONSECUTIVE_ATTESTATION_PENDING = 3;

export type SabrControlActionType = 'apply_redirect' | 'sleep_backoff'
  | 'recover_hole' | 'recover_policy' | 'count_policy_only' | 'retry' | 'continue' | 'fail'
  | 'reload_player';

/**
 * One control decision produced by the policy layer and executed by
 * `YoutubeSabrSession`. The session owns all side effects (URL swap, backoff
 * scheduling, hole/policy recovery, throws); the policy only decides. Actions
 * are an ordered fallback chain: execute in order until one handles the
 * response.
 *
 * There is deliberately no token-refresh / identity-rotation action (PipePipe
 * `fix/sabr-status-recovery`): protection responses are terminal for the
 * session and replacing the token is the coordinator's decision.
 */
export class SabrControlAction {
  readonly type: SabrControlActionType;
  readonly url: string;
  readonly ms: number;
  readonly kind: SabrErrorKind;
  readonly message: string;
  /** RELOAD_PLAYER echo token ('' for every other action). */
  readonly token: string;

  private constructor(type: SabrControlActionType, url: string, ms: number,
    kind: SabrErrorKind, message: string, token: string = '') {
    this.type = type;
    this.url = url;
    this.ms = ms;
    this.kind = kind;
    this.message = message;
    this.token = token;
  }

  static applyRedirect(url: string): SabrControlAction {
    return new SabrControlAction('apply_redirect', url, 0, 'protocol', '');
  }

  static sleepBackoff(ms: number): SabrControlAction {
    return new SabrControlAction('sleep_backoff', '', ms, 'protocol', '');
  }

  static recoverHole(): SabrControlAction {
    return new SabrControlAction('recover_hole', '', 0, 'protocol', '');
  }

  static recoverPolicy(): SabrControlAction {
    return new SabrControlAction('recover_policy', '', 0, 'protocol', '');
  }

  static countPolicyOnly(): SabrControlAction {
    return new SabrControlAction('count_policy_only', '', 0, 'protocol', '');
  }

  static retry(): SabrControlAction {
    return new SabrControlAction('retry', '', 0, 'protocol', '');
  }

  static continue(): SabrControlAction {
    return new SabrControlAction('continue', '', 0, 'protocol', '');
  }

  /**
   * reason is carried in `message` for diagnostics; `token` is the
   * RELOAD_PLAYER_RESPONSE echo token handed to the info reloader ('' when the
   * server did not provide one).
   */
  static reloadPlayer(reason: string, token: string = ''): SabrControlAction {
    return new SabrControlAction('reload_player', '', 0, 'protocol', reason, token);
  }

  static fail(kind: SabrErrorKind, message: string): SabrControlAction {
    return new SabrControlAction('fail', '', 0, kind, message);
  }
}

export type SabrPolicyPhase = 'pump' | 'fetch';

/**
 * Budget counters and per-request facts the policy may consult. The session
 * snapshots these right before evaluate(); the policy never mutates them.
 */
export interface SabrPolicyContext {
  phase: SabrPolicyPhase;
  redirectCount: number;
  consecutiveNoMedia: number;
  policyOnly: number;
  /** fetch phase only: cache key of the demanded segment, for error messages. */
  requestKey: string;
  /** fetch phase only: a hole re-advertise is possible for this request. */
  holeRecoveryAvailable: boolean;
  /** fetch phase only: a policy-only re-advertise is possible for this request. */
  policyRecoveryAvailable: boolean;
  /** RELOAD_PLAYER attempts already spent (epoch counter). */
  reloads: number;
  /** Consecutive attestation-pending no-media responses seen so far. */
  consecutiveAttestationPending: number;
  /** An info reloader is wired (RELOAD_PLAYER can re-probe). */
  hasInfoReloader: boolean;
}

/**
 * Pure decision layer over a decoded UMP response (PipePipe SabrSessionPolicy
 * subset). Implementations must stay side-effect free.
 */
export interface SabrSessionPolicy {
  evaluate(decoded: SabrDecodedResponse, ctx: SabrPolicyContext): SabrControlAction[];
}
