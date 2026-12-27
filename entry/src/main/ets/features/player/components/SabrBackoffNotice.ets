import { sabrSessionStore } from 'mediaservice';
import { AuthAccountStatus, AuthStage } from 'youtube_core';

/**
 * PipePipe-style SABR server backoff live countdown ("YouTube forces us to wait N seconds..."),
 * rendered directly below the loading spinner while mounted. Polls at 250ms ONLY while the
 * parent loading/buffering spinner is mounted, so steady-state playback pays zero timer cost.
 *
 * Reads ONLY the cooldown the server demanded: the session also applies a local
 * anti-spin floor (up to 2s) while responses keep coming back empty, and
 * claiming "YouTube forces us to wait" for our own pacing was both wrong and
 * the source of a repeating banner during a stalled session.
 *
 * While the session is replacing a rejected PoToken (new minter + mint, a few
 * seconds) the banner says so instead: that wait is ours, and the server's
 * 2s cooldown is only a fraction of what the user actually waits.
 */
@Component
export struct SabrBackoffNotice {
  @Prop videoId: string = '';
  /** Auth context capsule key of the current source; filters out old-context leases. */
  @Prop authContextKey: string = '';
  /** True on initial playback start; false on mid-playback buffering / seek. */
  @Prop isStartup: boolean = true;
  @StorageLink('authStatus') authStatus: AuthAccountStatus = new AuthAccountStatus();
  onOpenPlaybackAuthSettings?: () => void;

  @State private remainingSeconds: number = 0;
  @State private reattesting: boolean = false;
  private tickerId: number = -1;

  aboutToAppear(): void {
    this.syncRemaining();
    this.tickerId = setInterval(() => {
      this.syncRemaining();
    }, 250);
  }

  aboutToDisappear(): void {
    if (this.tickerId >= 0) {
      clearInterval(this.tickerId);
      this.tickerId = -1;
    }
  }

  private syncRemaining(): void {
    const ctxKey = this.authContextKey.length > 0 ? this.authContextKey : undefined;
    const recovering = sabrSessionStore.getPlaybackAttestationRecovering(this.videoId, ctxKey);
    if (recovering !== this.reattesting) {
      this.reattesting = recovering;
    }
    const ms = sabrSessionStore.getPlaybackServerBackoffRemainingMs(this.videoId, ctxKey);
    const secs = ms > 0 ? Math.max(1, Math.ceil(ms / 1000)) : 0;
    if (secs !== this.remainingSeconds) {
      this.remainingSeconds = secs;
    }
  }

  private isPlaybackAuthActive(): boolean {
    if (this.authContextKey.length > 0) {
      return this.authContextKey.startsWith('auth|');
    }
    const hasCred = this.authStatus.hasCredential
      || this.authStatus.hasCookieCredential
      || this.authStatus.hasRefreshToken
      || this.authStatus.stage === AuthStage.SIGNED_IN;
    return hasCred && this.authStatus.authEnabled !== false && this.authStatus.useAuthForPlayback !== false;
  }

  build() {
    if (this.reattesting) {
      Column({ space: 6 }) {
        Text($r('app.string.yt_sabr_attestation_retry'))
          .fontSize(13)
          .fontWeight(FontWeight.Medium)
          .fontColor('#F2FFFFFF')
          .textAlign(TextAlign.Center)
          .padding({ left: 20, right: 20 })
      }
      .padding({ left: 16, right: 16, top: 8, bottom: 8 })
      .backgroundColor('#80000000')
      .borderRadius(14)
      .margin({ top: 12 })
    } else if (this.remainingSeconds > 0) {
      Column({ space: 6 }) {
        Text($r('app.string.yt_sabr_backoff_countdown', this.remainingSeconds))
          .fontSize(13)
          .fontWeight(FontWeight.Medium)
          .fontColor('#F2FFFFFF')
          .textAlign(TextAlign.Center)
          .padding({ left: 20, right: 20 })

        if (this.isStartup && this.isPlaybackAuthActive()) {
          Row({ space: 8 }) {
            Text($r('app.string.yt_sabr_backoff_non_premium_hint'))
              .fontSize(11)
              .fontColor('#B3FFFFFF')

            if (this.onOpenPlaybackAuthSettings) {
              Text($r('app.string.yt_sabr_backoff_switch_fast'))
                .fontSize(11)
                .fontWeight(FontWeight.Medium)
                .fontColor('#FFFFFFFF')
                .padding({ left: 8, right: 8, top: 3, bottom: 3 })
                .backgroundColor('#33FFFFFF')
                .borderRadius(10)
                .onClick(() => {
                  if (this.onOpenPlaybackAuthSettings) {
                    this.onOpenPlaybackAuthSettings();
                  }
                })
            }
          }
          .justifyContent(FlexAlign.Center)
        }
      }
      .padding({ left: 16, right: 16, top: 8, bottom: 8 })
      .backgroundColor('#80000000')
      .borderRadius(14)
      .margin({ top: 12 })
    }
  }
}
