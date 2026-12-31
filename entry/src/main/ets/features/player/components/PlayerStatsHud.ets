import { AvPlayerController, CommonConstants, PlaybackStats, PlayerUiViewModel } from 'mediaservice';
import { PlaybackConfig } from '../../../common/PlaybackConfig';
import {
  StreamStatsLabels,
  resolveStreamStatsLabels,
  formatTransportSummary,
  formatHwdec,
  formatColorInfo,
  formatFrameRateSummary,
  formatAvSync,
  getAvSyncSeverity,
  formatDroppedFrames,
  formatBufferSummary,
  formatSpeedBps,
  formatBitrateBps,
  formatAudioChannelsShort,
  formatAudioFxSummary,
  buildDiagnosticReport,
  copyDiagnosticsToClipboard
} from '../StreamStatsFormatter';

/**
 * 播放器内 "Stats for Nerds" 悬浮统计面板（独立组件）：
 * 自身持有 500ms 轮询定时器与 @State overlayStats，
 * 避免每秒 2 次的统计刷新触发 5000 行 AVPlayer 根节点重绘。
 */
@Component
export struct PlayerStatsHud {
  @Link controller: AvPlayerController;
  @Link vm: PlayerUiViewModel;
  @Prop videoId: string = '';
  @Prop posLeftVp: number = 8;
  @Prop posTopVp: number = 8;
  @Prop cardWidthVp: number = 270;
  @StorageLink('playbackConfig') playbackConfig: PlaybackConfig = new PlaybackConfig();
  onClose: () => void = () => {};

  @State private overlayStats: PlaybackStats | null = null;
  private pollTimerId: number = -1;
  private observedController: AvPlayerController | null = null;

  aboutToAppear(): void {
    this.startPolling();
  }

  aboutToDisappear(): void {
    // The HUD is unmounted inside the parent's if-branch update. Releasing the
    // controller's stats lease synchronously would touch an observed object
    // during rendering (ArkUI throws for non-@Track fields); defer it one tick.
    this.stopPolling(true);
  }

  private startPolling(): void {
    this.stopPolling();
    if (this.controller) {
      this.controller.acquireStatsObservation();
      this.observedController = this.controller;
    }
    this.pollOnce();
    this.pollTimerId = setInterval(() => {
      this.pollOnce();
    }, 500);
  }

  private stopPolling(deferRelease: boolean = false): void {
    if (this.pollTimerId >= 0) {
      clearInterval(this.pollTimerId);
      this.pollTimerId = -1;
    }
    const observedController = this.observedController;
    this.observedController = null;
    if (observedController) {
      if (deferRelease) {
        setTimeout(() => {
          observedController.releaseStatsObservation();
        }, 0);
      } else {
        observedController.releaseStatsObservation();
      }
    }
  }

  private pollOnce(): void {
    if (!this.controller) {
      return;
    }
    this.overlayStats = this.controller.getPlaybackStats();
  }

  private getLabels(): StreamStatsLabels {
    return resolveStreamStatsLabels(this.getUIContext().getHostContext()?.resourceManager);
  }

  private hudIdTransportLine(): string {
    const parts: string[] = [];
    const vid: string = (this.videoId || '').trim();
    if (vid.length > 0) {
      parts.push(vid);
    }
    const transport: string = formatTransportSummary(
      this.overlayStats ? this.overlayStats.transportKind : '',
      this.vm.currentStreamEndpoint,
      this.vm.currentVideoItag,
      this.vm.currentAudioItag,
      this.getLabels()
    );
    if (transport.length > 0) {
      parts.push(transport);
    }
    return parts.length > 0 ? parts.join(' · ') : '--';
  }

  private hudResFpsLine(): string {
    const fpsStr: string = formatFrameRateSummary(
      this.vm.frameRate,
      this.overlayStats ? this.overlayStats.measuredFps : 0
    );
    if (this.vm.videoWidth > 0 && this.vm.videoHeight > 0) {
      return fpsStr.length > 0
        ? `${this.vm.videoWidth}×${this.vm.videoHeight} @ ${fpsStr}`
        : `${this.vm.videoWidth}×${this.vm.videoHeight}`;
    }
    return fpsStr.length > 0 ? fpsStr : '--';
  }

  private hudVideoLine(): string {
    const parts: string[] = [];
    if (this.vm.videoCodec.length > 0) {
      const br: string = formatBitrateBps(this.vm.videoBitRate);
      parts.push(br.length > 0 ? `${this.vm.videoCodec} (${br})` : this.vm.videoCodec);
    }
    const hw: string = formatHwdec(this.vm.hwdec, this.getLabels().softwareDecode);
    if (hw.length > 0) {
      parts.push(hw);
    }
    const color: string = formatColorInfo(
      this.vm.pixelFormat,
      this.vm.colorSpace,
      this.vm.colorPrimaries,
      this.vm.colorGamma
    );
    if (color.length > 0) {
      parts.push(color);
    }
    return parts.length > 0 ? parts.join(' · ') : '--';
  }

  private hudAudioLine(): string {
    const parts: string[] = [];
    if (this.vm.audioCodec.length > 0) {
      const br: string = formatBitrateBps(this.vm.audioBitRate);
      parts.push(br.length > 0 ? `${this.vm.audioCodec} (${br})` : this.vm.audioCodec);
    }
    if (this.vm.audioSampleRate > 0) {
      parts.push(`${(this.vm.audioSampleRate / 1000).toFixed(1)} kHz`);
    }
    const ch: string = formatAudioChannelsShort(this.vm.audioChannels, this.vm.audioChannelLayout);
    if (ch.length > 0) {
      parts.push(ch);
    }
    return parts.length > 0 ? parts.join(' · ') : '--';
  }

  private hudAvSyncText(): string {
    return formatAvSync(this.overlayStats ? this.overlayStats.avSyncMs : undefined);
  }

  private hudAvSyncColor(): ResourceColor {
    const severity = getAvSyncSeverity(this.overlayStats ? this.overlayStats.avSyncMs : undefined);
    if (severity === 'bad') {
      return '#FF5252';
    }
    if (severity === 'warn') {
      return '#FFA726';
    }
    return '#E6FFFFFF';
  }

  private hudDroppedText(): string {
    if (!this.overlayStats) {
      return '0';
    }
    return formatDroppedFrames(
      this.overlayStats.droppedFrames,
      this.overlayStats.decoderDroppedFrames,
      this.overlayStats.totalFrames
    );
  }

  private hudBufferSpeedLine(): string {
    const buf: string = this.overlayStats
      ? formatBufferSummary(this.overlayStats.demuxerCacheDurationSec, this.overlayStats.bufferedBytes)
      : '0.0 s';
    const spd: string = formatSpeedBps(this.overlayStats ? (this.overlayStats.networkSpeedBps ?? 0) : 0);
    return `${buf} · ${spd}`;
  }

  private hudAudioFxLine(): string {
    return formatAudioFxSummary(
      this.overlayStats ? this.overlayStats.activeAudioFilters : '',
      this.playbackConfig.audioDelayMs,
      this.getLabels()
    );
  }

  private copyDiagnostics(): void {
    const liveStats: PlaybackStats = this.controller ? this.controller.getPlaybackStats() : {
      cacheSpeedBps: 0,
      networkSpeedBps: 0,
      demuxerCacheDurationSec: 0,
      droppedFrames: 0,
      decoderDroppedFrames: 0,
      totalFrames: 0,
      avSyncMs: undefined,
      measuredFps: 0,
      bufferedBytes: 0,
      activeAudioFilters: '',
      transportKind: ''
    };
    const report: string = buildDiagnosticReport({
      videoId: (this.videoId || '').trim(),
      vm: this.vm,
      stats: liveStats,
      audioDelayMs: this.playbackConfig.audioDelayMs,
      labels: this.getLabels()
    });
    copyDiagnosticsToClipboard(this.getUIContext(), report, 'PlayerStatsHud');
  }

  build() {
    Column({ space: 2 }) {
      Row({ space: 4 }) {
        Text($r('app.string.yt_player_stats_for_nerds'))
          .fontSize(11)
          .fontWeight(FontWeight.Bold)
          .fontColor(Color.White)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
          .hitTestBehavior(HitTestMode.None)

        Stack({ alignContent: Alignment.Center }) {
          SymbolGlyph($r('sys.symbol.doc_plaintext'))
            .fontSize(13)
            .fontColor(['#E6FFFFFF'])
        }
          .width(24)
          .height(24)
          .borderRadius(12)
          .backgroundColor('#33FFFFFF')
          .accessibilityText($r('app.string.yt_action_copy'))
          .focusable(true)
          .hoverEffect(HoverEffect.Highlight)
          .onClick(() => {
            this.copyDiagnostics();
          })

        Stack({ alignContent: Alignment.Center }) {
          SymbolGlyph($r('sys.symbol.xmark'))
            .fontSize(13)
            .fontColor(['#E6FFFFFF'])
        }
          .width(24)
          .height(24)
          .borderRadius(12)
          .backgroundColor('#33FFFFFF')
          .accessibilityText($r('app.string.yt_action_close'))
          .focusable(true)
          .hoverEffect(HoverEffect.Highlight)
          .onClick(() => {
            this.onClose();
          })
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)
      .margin({ bottom: 2 })
      .hitTestBehavior(HitTestMode.None)

      Column({ space: 2 }) {
        Text(this.hudIdTransportLine())
          .fontSize(11)
          .lineHeight(14)
          .fontColor('#E6FFFFFF')
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })

        if (this.vm.videoWidth > 0 || (this.overlayStats !== null && this.overlayStats.measuredFps > 0.5)) {
          Text(`Res ${this.hudResFpsLine()}`)
            .fontSize(11)
            .lineHeight(14)
            .fontColor('#E6FFFFFF')
            .fontFeature('"tnum" 1')
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })

          Text(`Vid ${this.hudVideoLine()}`)
            .fontSize(11)
            .lineHeight(14)
            .fontColor('#E6FFFFFF')
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }

        if (this.vm.audioCodec.length > 0 || this.vm.audioSampleRate > 0) {
          Text(`Aud ${this.hudAudioLine()}`)
            .fontSize(11)
            .lineHeight(14)
            .fontColor('#E6FFFFFF')
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }

        Text() {
          Span('A/V ')
            .fontColor('#B3FFFFFF')
          Span(this.hudAvSyncText())
            .fontColor(this.hudAvSyncColor())
            .fontWeight(getAvSyncSeverity(this.overlayStats ? this.overlayStats.avSyncMs : undefined) !== 'normal'
              ? FontWeight.Bold : FontWeight.Normal)
          Span(` · Drop ${this.hudDroppedText()}`)
            .fontColor('#E6FFFFFF')
        }
          .fontSize(11)
          .lineHeight(14)
          .fontFeature('"tnum" 1')
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })

        Text(`Buf ${this.hudBufferSpeedLine()}`)
          .fontSize(11)
          .lineHeight(14)
          .fontColor('#E6FFFFFF')
          .fontFeature('"tnum" 1')
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })

        if (this.hudAudioFxLine().length > 0) {
          Text(`FX ${this.hudAudioFxLine()}`)
            .fontSize(11)
            .lineHeight(14)
            .fontColor('#CCFFFFFF')
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)
      .hitTestBehavior(HitTestMode.BLOCK_DESCENDANTS)
    }
    .alignItems(HorizontalAlign.Start)
    .width(this.cardWidthVp)
    .constraintSize({ maxWidth: 270 })
    .padding(10)
    .borderRadius(10)
    .backgroundColor('#B8000000')
    .border({ width: 0.5, color: '#2EFFFFFF' })
    .position({ x: this.posLeftVp, y: this.posTopVp })
    .hitTestBehavior(HitTestMode.None)
    .zIndex(CommonConstants.Z_INDEX_MAX + 0.2)
  }
}
