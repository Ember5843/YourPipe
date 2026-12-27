import { StreamInfo, SelectOption, StreamCategories, PlayerModel, SubtitleTrack } from 'mediaservice';
import { UIConfig } from '../../../common/AppState';
import { ThemeColorUtil } from '../../../common/ThemeColorUtil';
import { formatBytes } from '../../../common/utils/FormatUtils';
import { DownloadTask } from '../../../common/DownloadManager';

export interface DownloadSelection {
  video?: StreamInfo;
  audio?: StreamInfo;
  progressive?: StreamInfo;
  hls?: StreamInfo;
  /** True when selected video/audio are SABR (UMP session download). */
  sabr?: boolean;
  /** Selected subtitle track (for standalone .srt or MKV soft-muxing). */
  subtitle?: SubtitleTrack;
  /** True to embed subtitle into a single .mkv file; false keeps .srt sidecar. */
  embedSubtitle?: boolean;
  /** True when downloading only a standalone .srt subtitle file. */
  subtitleOnly?: boolean;
}

/**
 * DownloadDialog 确认回调的建任务收口：播放页 VideoDetails 与卡片长按下载
 * 入口（Index.startCardDownload）共用。返回 null = 选择无效（调用方早退）。
 */
export function buildDownloadTaskFromSelection(videoId: string, title: string, author: string,
  thumbnailUrl: string, selection: DownloadSelection): DownloadTask | null {
  if (selection.subtitleOnly && selection.subtitle) {
    const subOnlyStream: StreamInfo = {
      url: selection.subtitle.url,
      kind: 'subtitle',
      deliveryMethod: 'LOCAL_FILE',
      hasVideo: false,
      hasAudio: false,
      quality: selection.subtitle.languageCode || 'srt'
    };
    return new DownloadTask(`dl_${Date.now()}_${videoId}`, videoId, title, author, thumbnailUrl,
      subOnlyStream, null, selection.subtitle, false, true);
  }
  let videoStream: StreamInfo;
  let audioStream: StreamInfo | null = null;
  if (selection.progressive) {
    videoStream = selection.progressive;
  } else if (selection.hls) {
    videoStream = selection.hls;
  } else if (selection.sabr && selection.video && selection.audio) {
    videoStream = selection.video;
    audioStream = selection.audio;
  } else if (selection.video) {
    videoStream = selection.video;
    audioStream = selection.audio || null;
  } else {
    return null;
  }
  return new DownloadTask(`dl_${Date.now()}_${videoId}`, videoId, title, author, thumbnailUrl,
    videoStream, audioStream, selection.subtitle || null, selection.embedSubtitle !== false, false);
}

enum DownloadMode {
  PROGRESSIVE = 'PROGRESSIVE',
  DASH_TRACKS = 'DASH_TRACKS',
  SABR_TRACKS = 'SABR_TRACKS',
  HLS = 'HLS',
  SUBTITLE_ONLY = 'SUBTITLE_ONLY'
}

@CustomDialog
export struct DownloadDialog {
  @StorageProp('themePrimaryColor') themePrimary: string = '#E53935';
  controller: CustomDialogController;
  @StorageLink('uiConfig') uiConfig: UIConfig = new UIConfig();

  streamCategories?: StreamCategories;
  subtitleTracks: SubtitleTrack[] = [];
  videoId: string = '';
  videoTitle: string = '';
  videoAuthor: string = '';
  thumbnailUrl: string = '';

  @State selectedMode: DownloadMode = DownloadMode.PROGRESSIVE;
  @State selectedProgressive: string = '';
  @State selectedDashVideo: string = '';
  @State selectedDashAudio: string = '';
  @State selectedHls: string = '';
  @State selectedAudioTrack: ResourceStr = '';
  @State selectedSubtitleLabel: string = '';
  @State embedSubtitle: boolean = true;
  @State estimatedSize: string = '';

  @State audioTrackOptions: SelectOption[] = [];
  @State filteredAudioStreams: StreamInfo[] = [];

  private videoStreams: StreamInfo[] = [];
  private subtitleLabelMap: Map<string, SubtitleTrack> = new Map<string, SubtitleTrack>();

  onConfirm: (selection: DownloadSelection) => void = () => {};
  onCancel: () => void = () => {};

  aboutToAppear() {
    this.buildSubtitleLabelMap();
    const allVideo = this.streamCategories?.video || [];
    this.videoStreams = this.isSabrModePreferred(allVideo)
      ? allVideo.filter((s: StreamInfo) => PlayerModel.isSabrStream(s))
      : allVideo.filter((s: StreamInfo) => !PlayerModel.isSabrStream(s));
    // If only SABR or only DASH available, fall back to all video streams of that family.
    if (this.videoStreams.length === 0) {
      this.videoStreams = allVideo;
    }

    if (this.streamCategories?.progressive && this.streamCategories.progressive.length > 0) {
      this.selectedMode = DownloadMode.PROGRESSIVE;
      this.selectedProgressive = this.getStreamLabel(this.streamCategories.progressive[0]);
    } else if (this.hasSabrTracks()) {
      this.selectedMode = DownloadMode.SABR_TRACKS;
      this.videoStreams = allVideo.filter((s: StreamInfo) => PlayerModel.isSabrStream(s));
      if (this.videoStreams.length > 0) {
        this.selectedDashVideo = this.getStreamLabel(this.videoStreams[0]);
      }
    } else if (this.hasDashTracks()) {
      this.selectedMode = DownloadMode.DASH_TRACKS;
      this.videoStreams = allVideo.filter((s: StreamInfo) => !PlayerModel.isSabrStream(s));
      if (this.videoStreams.length > 0) {
        this.selectedDashVideo = this.getStreamLabel(this.videoStreams[0]);
      }
    } else if (this.streamCategories?.hlsManifest && this.streamCategories.hlsManifest.length > 0) {
      this.selectedMode = DownloadMode.HLS;
      this.selectedHls = this.getStreamLabel(this.streamCategories.hlsManifest[0]);
    } else if (this.subtitleTracks.length > 0) {
      this.selectedMode = DownloadMode.SUBTITLE_ONLY;
    }

    if (this.streamCategories?.audio && this.streamCategories.audio.length > 0) {
      const tracks = this.getAudioTrackLabels(this.getModeAudioPool());
      this.audioTrackOptions = tracks.map((track: ResourceStr) => ({ value: track } as SelectOption));
      if (tracks.length > 0) {
        this.selectedAudioTrack = tracks[0];
      }
      this.updateFilteredAudioStreams();
      if (this.filteredAudioStreams.length > 0) {
        this.selectedDashAudio = this.getStreamLabel(this.filteredAudioStreams[0]);
      }
    }

    this.selectedSubtitleLabel = this.selectedMode === DownloadMode.SUBTITLE_ONLY && this.subtitleTracks.length > 0
      ? this.getFirstSubtitleLabel()
      : this.getNoSubtitleLabel();

    this.updateEstimatedSize();
  }

  build() {
    Column() {
      Row() {
        Text($r('app.string.yt_download_title'))
          .fontSize(18)
          .fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.yourtube_text_primary'))
          .layoutWeight(1)

        Button({ type: ButtonType.Circle, stateEffect: true }) {
          SymbolGlyph($r('sys.symbol.xmark'))
            .fontSize(16)
            .fontColor([$r('app.color.yourtube_text_quaternary')])
        }
        .width(32)
        .height(32)
        .backgroundColor($r('app.color.yourtube_bg_surface_muted'))
        .onClick(() => {
          this.onCancel();
          this.controller.close();
        })
      }
      .width('100%')
      .padding({ left: 20, right: 16, top: 18, bottom: 10 })
      .alignItems(VerticalAlign.Center)

      Scroll() {
        Column() {
          Column() {
            this.SectionHeader($r('app.string.yt_download_step1_mode'))
            Select(this.getModeOptions())
              .value(this.getModeLabel(this.selectedMode))
              .font({ size: 16 })
              .selectedOptionFontColor(this.themePrimary)
              .selectedOptionBgColor(ThemeColorUtil.selectedBackground(this.themePrimary))
              .optionBgColor(Color.Transparent)
              .width('100%')
              .height(44)
              .backgroundColor($r('app.color.yourtube_bg_page'))
              .borderRadius(8)
              .onSelect((index: number) => {
                let pos = 0;
                if (this.streamCategories?.progressive?.length) {
                  if (index === pos) {
                    this.applyMode(DownloadMode.PROGRESSIVE);
                    return;
                  }
                  pos++;
                }
                if (this.hasDashTracks()) {
                  if (index === pos) {
                    this.applyMode(DownloadMode.DASH_TRACKS);
                    return;
                  }
                  pos++;
                }
                if (this.hasSabrTracks()) {
                  if (index === pos) {
                    this.applyMode(DownloadMode.SABR_TRACKS);
                    return;
                  }
                  pos++;
                }
                if (this.streamCategories?.hlsManifest?.length) {
                  if (index === pos) {
                    this.applyMode(DownloadMode.HLS);
                    return;
                  }
                  pos++;
                }
                if (this.subtitleTracks.length > 0) {
                  if (index === pos) {
                    this.applyMode(DownloadMode.SUBTITLE_ONLY);
                  }
                }
              })
          }
          .width('100%')

          Divider().margin({ top: 20, bottom: 10 }).color($r('sys.color.comp_divider'))

          if (this.selectedMode === DownloadMode.SUBTITLE_ONLY && this.subtitleTracks.length > 0) {
            Column() {
              this.SectionHeader($r('app.string.yt_download_subtitle_track'))
              Select(this.getSubtitleTrackOnlyOptions())
                .value(this.selectedSubtitleLabel)
                .font({ size: 15 })
                .selectedOptionFontColor(this.themePrimary)
                .selectedOptionBgColor(ThemeColorUtil.selectedBackground(this.themePrimary))
                .optionBgColor(Color.Transparent)
                .width('100%')
                .height(40)
                .backgroundColor($r('app.color.yourtube_bg_page'))
                .borderRadius(8)
                .onSelect((_index: number, value: string) => {
                  this.selectedSubtitleLabel = value;
                  this.updateEstimatedSize();
                })
              Text($r('app.string.yt_download_subtitle_only_hint'))
                .fontSize($r('sys.float.Body_S'))
                .fontColor($r('sys.color.font_secondary'))
                .width('100%')
                .margin({ top: 4 })
            }
            .width('100%')
          }

          if (this.selectedMode === DownloadMode.PROGRESSIVE && this.streamCategories?.progressive?.length) {
            Column() {
              this.SectionHeader($r('app.string.yt_download_step2_quality'))
              this.StreamSelector(
                $r('app.string.yt_label_progressive'),
                this.streamCategories.progressive,
                this.selectedProgressive,
                (value: string) => {
                  this.selectedProgressive = value;
                  this.updateEstimatedSize();
                }
              )
              Text($r('app.string.yt_download_progressive_hint'))
                .fontSize($r('sys.float.Body_S'))
                .fontColor($r('sys.color.font_secondary'))
                .width('100%')
                .margin({ top: 4 })
            }
            .width('100%')
          }

          if (this.selectedMode === DownloadMode.HLS && this.streamCategories?.hlsManifest?.length) {
            Column() {
              this.SectionHeader($r('app.string.yt_download_step2_quality'))
              this.StreamSelector(
                'HLS',
                this.streamCategories.hlsManifest,
                this.selectedHls,
                (value: string) => {
                  this.selectedHls = value;
                  this.updateEstimatedSize();
                }
              )
              Text($r('app.string.yt_download_hls_hint'))
                .fontSize($r('sys.float.Body_S'))
                .fontColor($r('sys.color.font_secondary'))
                .width('100%')
                .margin({ top: 4 })
            }
            .width('100%')
          }

          if (this.selectedMode === DownloadMode.DASH_TRACKS
            || this.selectedMode === DownloadMode.SABR_TRACKS) {
            this.SectionHeader($r('app.string.yt_download_step2_tracks'))

            if (this.videoStreams.length > 0) {
              Column() {
                Text($r('app.string.yt_label_video_track'))
                  .fontSize(12)
                  .fontColor($r('app.color.yourtube_text_secondary'))
                  .width('100%')
                  .margin({ bottom: 4, top: 4 })
                Select(this.getVideoOptions())
                  .value(this.selectedDashVideo)
                  .font({ size: 15 })
                  .selectedOptionFontColor(this.themePrimary)
                  .selectedOptionBgColor(ThemeColorUtil.selectedBackground(this.themePrimary))
                  .optionBgColor(Color.Transparent)
                  .width('100%')
                  .height(40)
                  .backgroundColor($r('app.color.yourtube_bg_page'))
                  .borderRadius(8)
                  .onSelect((_index: number, value: string) => {
                    this.selectedDashVideo = value;
                    this.updateEstimatedSize();
                  })
              }
              .width('100%')
            }

            if (this.getModeAudioPool().length > 0) {
              if (this.audioTrackOptions.length > 1) {
                Column() {
                  Text($r('app.string.yt_player_audio_language_type'))
                    .fontSize(12)
                    .fontColor($r('app.color.yourtube_text_secondary'))
                    .width('100%')
                    .margin({ bottom: 4, top: 8 })
                  Select(this.audioTrackOptions)
                    .value(this.selectedAudioTrack)
                    .font({ size: 15 })
                    .selectedOptionFontColor(this.themePrimary)
                    .selectedOptionBgColor(ThemeColorUtil.selectedBackground(this.themePrimary))
                    .optionBgColor(Color.Transparent)
                    .width('100%')
                    .height(40)
                    .backgroundColor($r('app.color.yourtube_bg_page'))
                    .borderRadius(8)
                    .onSelect((_index: number, value: string) => {
                      this.selectedAudioTrack = value;
                      this.filteredAudioStreams =
                        this.getFilteredAudioStreams(this.getModeAudioPool(), value);
                      if (this.filteredAudioStreams.length > 0) {
                        this.selectedDashAudio = this.getStreamLabel(this.filteredAudioStreams[0]);
                      }
                      this.updateEstimatedSize();
                    })
                }
                .width('100%')
              }

              Column() {
                Text($r('app.string.yt_label_audio_quality'))
                  .fontSize(12)
                  .fontColor($r('app.color.yourtube_text_secondary'))
                  .width('100%')
                  .margin({ bottom: 4, top: 4 })
                Select(this.getAudioOptions())
                  .value(this.selectedDashAudio)
                  .font({ size: 15 })
                  .selectedOptionFontColor(this.themePrimary)
                  .selectedOptionBgColor(ThemeColorUtil.selectedBackground(this.themePrimary))
                  .optionBgColor(Color.Transparent)
                  .width('100%')
                  .height(40)
                  .backgroundColor($r('app.color.yourtube_bg_page'))
                  .borderRadius(8)
                  .onSelect((_index: number, value: string) => {
                    this.selectedDashAudio = value;
                    this.updateEstimatedSize();
                  })
              }
              .width('100%')
            }

            Text(this.selectedMode === DownloadMode.SABR_TRACKS
              ? $r('app.string.yt_download_sabr_hint')
              : $r('app.string.yt_download_dash_hint'))
              .fontSize($r('sys.float.Body_S'))
              .fontColor($r('sys.color.font_secondary'))
              .width('100%')
              .margin({ top: 4 })
          }

          if (this.subtitleTracks.length > 0 && (this.selectedMode === DownloadMode.PROGRESSIVE
            || this.selectedMode === DownloadMode.DASH_TRACKS || this.selectedMode === DownloadMode.SABR_TRACKS)) {
            Column() {
              Divider().margin({ top: 16, bottom: 8 }).color($r('sys.color.comp_divider'))
              this.SectionHeader($r('app.string.yt_download_step3_subtitles'))
              Select(this.getSubtitleOptionsWithNone())
                .value(this.selectedSubtitleLabel)
                .font({ size: 15 })
                .selectedOptionFontColor(this.themePrimary)
                .selectedOptionBgColor(ThemeColorUtil.selectedBackground(this.themePrimary))
                .optionBgColor(Color.Transparent)
                .width('100%')
                .height(40)
                .backgroundColor($r('app.color.yourtube_bg_page'))
                .borderRadius(8)
                .onSelect((_index: number, value: string) => {
                  this.selectedSubtitleLabel = value;
                  this.updateEstimatedSize();
                })

              if (this.getSelectedSubtitleTrack() !== undefined) {
                Row() {
                  Text($r('app.string.yt_download_subtitle_embed'))
                    .fontSize(13)
                    .fontColor($r('app.color.yourtube_text_primary'))
                    .layoutWeight(1)
                  Toggle({ type: ToggleType.Switch, isOn: this.embedSubtitle })
                    .selectedColor(this.themePrimary)
                    .onChange((isOn: boolean) => {
                      this.embedSubtitle = isOn;
                    })
                }
                .width('100%')
                .margin({ top: 10 })
                .alignItems(VerticalAlign.Center)

                Text(this.embedSubtitle
                  ? $r('app.string.yt_download_subtitle_embed_hint')
                  : $r('app.string.yt_download_subtitle_sidecar_hint'))
                  .fontSize($r('sys.float.Body_S'))
                  .fontColor($r('sys.color.font_secondary'))
                  .width('100%')
                  .margin({ top: 4 })
              }
            }
            .width('100%')
          }

          if (this.estimatedSize) {
            Row({ space: 8 }) {
              SymbolGlyph($r('sys.symbol.doc'))
                .fontSize(14)
                .fontColor([$r('app.color.yourtube_text_secondary')])
              Text(`${getContext().resourceManager.getStringSync($r('app.string.yt_download_estimated_size').id)}: ${this.estimatedSize}`)
                .fontSize(13)
                .fontColor($r('app.color.yourtube_text_secondary'))
            }
            .width('100%')
            .padding({ top: 12 })
          }

        }
        .width('100%')
      }
      .constraintSize({ maxHeight: '60%' })
      .padding({ left: 24, right: 24, bottom: 24 })

      Row() {
        Text($r('app.string.yt_action_cancel'))
          .fontSize(16)
          .fontColor($r('app.color.yourtube_text_secondary'))
          .textAlign(TextAlign.Center)
          .layoutWeight(1)
          .height(56)
          .onClick(() => {
            this.onCancel();
            this.controller.close();
          })
        Divider().vertical(true).height(24).color($r('sys.color.comp_divider'))
        Text($r('app.string.yt_action_download'))
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.themePrimary)
          .textAlign(TextAlign.Center)
          .layoutWeight(1)
          .height(56)
          .onClick(() => {
            const selection = this.getCurrentSelection();
            if (selection) {
              this.onConfirm(selection);
            }
            this.controller.close();
          })
      }
      .width('100%')
    }
    .width('85%')
    .constraintSize({ maxWidth: 460 })
    .backgroundColor($r('app.color.yourtube_bg_surface'))
    .borderRadius(20)
    .shadow(ShadowStyle.OUTER_DEFAULT_MD)
  }

  @Builder
  SectionHeader(title: ResourceStr) {
    Text(title)
      .fontSize($r('sys.float.Subtitle_S'))
      .fontWeight(FontWeight.Medium)
      .fontColor($r('sys.color.font_secondary'))
      .width('100%')
      .margin({ top: 12, bottom: 8 })
  }

  @Builder
  StreamSelector(
    label: ResourceStr,
    streams: StreamInfo[],
    selectedValue: string,
    onSelect: (value: string) => void
  ) {
    Column() {
      Text(label)
        .fontSize(12)
        .fontColor($r('app.color.yourtube_text_secondary'))
        .width('100%')
        .margin({ bottom: 4, top: 4 })
      Select(streams.map((stream: StreamInfo) => ({ value: this.getStreamLabel(stream) } as SelectOption)))
        .value(selectedValue)
        .font({ size: 15 })
        .selectedOptionFontColor(this.themePrimary)
        .selectedOptionBgColor(ThemeColorUtil.selectedBackground(this.themePrimary))
        .optionBgColor(Color.Transparent)
        .width('100%')
        .height(40)
        .backgroundColor($r('app.color.yourtube_bg_page'))
        .borderRadius(8)
        .onSelect((_index: number, value: string) => {
          onSelect(value);
        })
    }
    .width('100%')
  }

  private hasSabrTracks(): boolean {
    const videos = this.streamCategories?.video || [];
    const audios = this.streamCategories?.audio || [];
    return videos.some((s: StreamInfo) => PlayerModel.isSabrStream(s))
      && audios.some((s: StreamInfo) => PlayerModel.isSabrStream(s));
  }

  private hasDashTracks(): boolean {
    const videos = this.streamCategories?.video || [];
    const audios = this.streamCategories?.audio || [];
    return videos.some((s: StreamInfo) => !PlayerModel.isSabrStream(s) && !!s.url)
      && audios.some((s: StreamInfo) => !PlayerModel.isSabrStream(s) && !!s.url);
  }

  private isSabrModePreferred(videos: StreamInfo[]): boolean {
    const sabrCount = videos.filter((s: StreamInfo) => PlayerModel.isSabrStream(s)).length;
    return sabrCount > 0 && sabrCount >= videos.length / 2;
  }

  private getModeAudioPool(): StreamInfo[] {
    const all = this.streamCategories?.audio || [];
    if (this.selectedMode === DownloadMode.SABR_TRACKS) {
      return all.filter((s: StreamInfo) => PlayerModel.isSabrStream(s));
    }
    if (this.selectedMode === DownloadMode.DASH_TRACKS) {
      return all.filter((s: StreamInfo) => !PlayerModel.isSabrStream(s));
    }
    return all;
  }

  private applyMode(mode: DownloadMode): void {
    this.selectedMode = mode;
    const allVideo = this.streamCategories?.video || [];
    if (mode === DownloadMode.PROGRESSIVE && this.streamCategories?.progressive?.length) {
      this.selectedProgressive = this.getStreamLabel(this.streamCategories.progressive[0]);
    } else if (mode === DownloadMode.HLS && this.streamCategories?.hlsManifest?.length) {
      this.selectedHls = this.getStreamLabel(this.streamCategories.hlsManifest[0]);
    } else if (mode === DownloadMode.SUBTITLE_ONLY && this.subtitleTracks.length > 0) {
      if (!this.getSelectedSubtitleTrack()) {
        this.selectedSubtitleLabel = this.getFirstSubtitleLabel();
      }
    } else if (mode === DownloadMode.SABR_TRACKS) {
      this.videoStreams = allVideo.filter((s: StreamInfo) => PlayerModel.isSabrStream(s));
      if (this.videoStreams.length > 0) {
        this.selectedDashVideo = this.getStreamLabel(this.videoStreams[0]);
      }
      const tracks = this.getAudioTrackLabels(this.getModeAudioPool());
      this.audioTrackOptions = tracks.map((track: ResourceStr) => ({ value: track } as SelectOption));
      if (tracks.length > 0) {
        this.selectedAudioTrack = tracks[0];
      }
      this.updateFilteredAudioStreams();
      if (this.filteredAudioStreams.length > 0) {
        this.selectedDashAudio = this.getStreamLabel(this.filteredAudioStreams[0]);
      }
    } else if (mode === DownloadMode.DASH_TRACKS) {
      this.videoStreams = allVideo.filter((s: StreamInfo) => !PlayerModel.isSabrStream(s));
      if (this.videoStreams.length === 0) {
        this.videoStreams = allVideo;
      }
      if (this.videoStreams.length > 0) {
        this.selectedDashVideo = this.getStreamLabel(this.videoStreams[0]);
      }
      const tracks = this.getAudioTrackLabels(this.getModeAudioPool());
      this.audioTrackOptions = tracks.map((track: ResourceStr) => ({ value: track } as SelectOption));
      if (tracks.length > 0) {
        this.selectedAudioTrack = tracks[0];
      }
      this.updateFilteredAudioStreams();
      if (this.filteredAudioStreams.length > 0) {
        this.selectedDashAudio = this.getStreamLabel(this.filteredAudioStreams[0]);
      }
    }
    this.updateEstimatedSize();
  }

  private getModeOptions(): SelectOption[] {
    const options: SelectOption[] = [];
    if (this.streamCategories?.progressive?.length) {
      options.push({ value: $r('app.string.yt_download_mode_progressive') } as SelectOption);
    }
    if (this.hasDashTracks()) {
      options.push({ value: $r('app.string.yt_download_mode_dash') } as SelectOption);
    }
    if (this.hasSabrTracks()) {
      options.push({ value: $r('app.string.yt_download_mode_sabr') } as SelectOption);
    }
    if (this.streamCategories?.hlsManifest?.length) {
      options.push({ value: $r('app.string.yt_download_mode_hls') } as SelectOption);
    }
    if (this.subtitleTracks.length > 0) {
      options.push({ value: $r('app.string.yt_download_mode_subtitle_only') } as SelectOption);
    }
    return options;
  }

  private getModeLabel(mode: DownloadMode): ResourceStr {
    if (mode === DownloadMode.PROGRESSIVE) {
      return $r('app.string.yt_download_mode_progressive');
    }
    if (mode === DownloadMode.HLS) {
      return $r('app.string.yt_download_mode_hls');
    }
    if (mode === DownloadMode.SABR_TRACKS) {
      return $r('app.string.yt_download_mode_sabr');
    }
    if (mode === DownloadMode.SUBTITLE_ONLY) {
      return $r('app.string.yt_download_mode_subtitle_only');
    }
    return $r('app.string.yt_download_mode_dash');
  }

  private buildSubtitleLabelMap(): void {
    this.subtitleLabelMap.clear();
    for (let i = 0; i < this.subtitleTracks.length; i++) {
      const track = this.subtitleTracks[i];
      let label = this.getSubtitleBaseLabel(track);
      if (this.subtitleLabelMap.has(label)) {
        label = `${label} (${i + 1})`;
      }
      this.subtitleLabelMap.set(label, track);
    }
  }

  private getSubtitleBaseLabel(track: SubtitleTrack): string {
    const display = (track.name || track.languageCode || 'Unknown').trim();
    const tags: string[] = [];
    if (track.languageCode && !display.toLowerCase().includes(track.languageCode.toLowerCase())) {
      tags.push(track.languageCode);
    }
    if (track.isAutoTranslated) {
      const tr = this.resourceToString($r('app.string.yt_download_subtitle_translated'));
      if (tr) tags.push(tr);
    } else if (track.isAutoGenerated) {
      const auto = this.resourceToString($r('app.string.yt_download_subtitle_auto'));
      if (auto) tags.push(auto);
    }
    return tags.length > 0 ? `${display} [${tags.join(' · ')}]` : display;
  }

  private getNoSubtitleLabel(): string {
    return this.resourceToString($r('app.string.yt_download_subtitle_none')) || 'No subtitles';
  }

  private getFirstSubtitleLabel(): string {
    const iter = this.subtitleLabelMap.keys().next();
    return iter.done ? this.getNoSubtitleLabel() : iter.value;
  }

  private getSubtitleOptionsWithNone(): SelectOption[] {
    const opts: SelectOption[] = [{ value: this.getNoSubtitleLabel() } as SelectOption];
    this.subtitleLabelMap.forEach((_track: SubtitleTrack, label: string) => {
      opts.push({ value: label } as SelectOption);
    });
    return opts;
  }

  private getSubtitleTrackOnlyOptions(): SelectOption[] {
    const opts: SelectOption[] = [];
    this.subtitleLabelMap.forEach((_track: SubtitleTrack, label: string) => {
      opts.push({ value: label } as SelectOption);
    });
    return opts;
  }

  private getSelectedSubtitleTrack(): SubtitleTrack | undefined {
    return this.subtitleLabelMap.get(this.selectedSubtitleLabel);
  }

  private getVideoOptions(): SelectOption[] {
    return this.videoStreams.map((stream: StreamInfo) => ({ value: this.getStreamLabel(stream) } as SelectOption));
  }

  private getAudioOptions(): SelectOption[] {
    return this.filteredAudioStreams.map((stream: StreamInfo) => ({ value: this.getStreamLabel(stream) } as SelectOption));
  }

  private getStreamByLabel(streams: StreamInfo[], label: string): StreamInfo | undefined {
    return streams.find((stream: StreamInfo) => this.getStreamLabel(stream) === label);
  }

  private getStreamLabel(stream: StreamInfo): string {
    const quality = stream.quality || stream.videoQuality || stream.audioQuality || PlayerModel.getFriendlyQuality(stream);
    const parts: string[] = [];
    if (quality) {
      parts.push(quality);
    }
    const codec = this.getCodecShortName(stream.codecs);
    if (codec) {
      parts.push(codec);
    }
    if (stream.fps) {
      parts.push(`${stream.fps}fps`);
    }
    if (stream.itag) {
      parts.push(`itag ${stream.itag}`);
    }
    if (stream.bitrate) {
      parts.push(`${Math.round(stream.bitrate / 1000)}kbps`);
    }
    if (stream.contentLength) {
      parts.push(this.formatSize(stream.contentLength));
    }
    return parts.length > 0 ? parts.join(' / ') : 'Unknown stream';
  }

  private getCodecShortName(codecs?: string): string {
    if (!codecs) return '';
    const codec = codecs.toLowerCase();
    if (codec.startsWith('av01')) return 'AV1';
    if (codec.startsWith('vp9') || codec.startsWith('vp09')) return 'VP9';
    if (codec.startsWith('hvc1') || codec.startsWith('hev1')) return 'H.265';
    if (codec.startsWith('avc1') || codec.startsWith('avc3')) return 'H.264';
    if (codec.startsWith('mp4a')) return 'AAC';
    if (codec.startsWith('opus')) return 'Opus';
    return codecs.split('.')[0].toUpperCase();
  }

  private getAudioTrackLabel(stream: StreamInfo): string {
    return stream.audioTrackName || stream.audioLanguage || 'Default';
  }

  private getAudioTrackLabels(streams: StreamInfo[]): ResourceStr[] {
    const tracks = new Set<string>();
    streams.forEach((stream: StreamInfo) => tracks.add(this.getAudioTrackLabel(stream)));
    return Array.from(tracks);
  }

  private getFilteredAudioStreams(streams: StreamInfo[], trackLabel?: ResourceStr): StreamInfo[] {
    const label = this.resourceToString(trackLabel || this.selectedAudioTrack) || 'Default';
    return streams.filter((stream: StreamInfo) => this.getAudioTrackLabel(stream) === label);
  }

  private updateFilteredAudioStreams(): void {
    this.filteredAudioStreams = this.getFilteredAudioStreams(this.getModeAudioPool());
  }

  private resourceToString(res: ResourceStr | null | undefined): string {
    if (res === null || res === undefined) return '';
    if (typeof res === 'string') return res;
    try {
      return getContext().resourceManager.getStringSync((res as Resource).id);
    } catch (_error) {
      return '';
    }
  }

  private updateEstimatedSize(): void {
    const selection = this.getCurrentSelection();
    if (!selection) {
      this.estimatedSize = '';
      return;
    }
    if (selection.subtitleOnly) {
      this.estimatedSize = '< 1 MB (.srt)';
      return;
    }
    let totalBytes = 0;
    if (selection.progressive) {
      totalBytes = selection.progressive.contentLength || 0;
    } else {
      totalBytes += selection.video?.contentLength || 0;
      totalBytes += selection.audio?.contentLength || 0;
    }
    this.estimatedSize = totalBytes > 0 ? this.formatSize(totalBytes) : 'Unknown';
  }

  private formatSize(bytes: number): string {
    return formatBytes(bytes);
  }

  private getCurrentSelection(): DownloadSelection | null {
    const selection: DownloadSelection = {};
    const subTrack = this.getSelectedSubtitleTrack();
    if (this.selectedMode === DownloadMode.SUBTITLE_ONLY) {
      if (!subTrack) {
        return null;
      }
      selection.subtitle = subTrack;
      selection.subtitleOnly = true;
      selection.embedSubtitle = false;
      return selection;
    }

    if (subTrack) {
      selection.subtitle = subTrack;
      selection.embedSubtitle = this.embedSubtitle;
    }

    if (this.selectedMode === DownloadMode.PROGRESSIVE) {
      selection.progressive = this.getStreamByLabel(this.streamCategories?.progressive || [], this.selectedProgressive);
      return selection.progressive ? selection : null;
    }

    if (this.selectedMode === DownloadMode.HLS) {
      selection.hls = this.getStreamByLabel(this.streamCategories?.hlsManifest || [], this.selectedHls);
      return selection.hls ? selection : null;
    }

    selection.video = this.getStreamByLabel(this.videoStreams, this.selectedDashVideo);
    selection.audio = this.getStreamByLabel(this.filteredAudioStreams, this.selectedDashAudio)
      || this.getStreamByLabel(this.getModeAudioPool(), this.selectedDashAudio);
    if (this.selectedMode === DownloadMode.SABR_TRACKS) {
      selection.sabr = true;
      if (!selection.video || !selection.audio) {
        return null;
      }
    }
    return selection.video ? selection : null;
  }
}
