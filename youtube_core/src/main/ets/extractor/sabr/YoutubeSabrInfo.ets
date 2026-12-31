/**
 * SABR session bootstrap (PipePipe YoutubeSabrInfo).
 * Session/UMP playback lives in YoutubeSabrSession.
 */
export type SabrClientProfileKey = 'mweb' | 'web';

export interface YoutubeSabrFormatMeta {
  itag: number;
  mimeType?: string;
  bitrate?: number;
  width?: number;
  height?: number;
  lastModified?: string;
  xtags?: string;
  isAudio: boolean;
  isVideo: boolean;
  qualityLabel?: string;
  codecs?: string;
  audioTrackId?: string;
  audioTrackName?: string;
  /** acont from xtags when present: original | dubbed | descriptive | … */
  audioTrackType?: string;
  isOriginalAudio?: boolean;
  isAutoDubbed?: boolean;
  /** Optional progressive init URL (rare on pure SABR). */
  initializationUrl?: string;
  initRangeStart?: number;
  initRangeEnd?: number;
  contentLength?: number;
  approxDurationMs?: number;
  targetDurationSec?: number;
  drc?: boolean;
  isHdr?: boolean;
  colorTransfer?: string;
}

export class YoutubeSabrInfo {
  profile: SabrClientProfileKey;
  videoId: string;
  cpn: string;
  clientVersion: string;
  visitorData?: string;
  serverAbrStreamingUrl?: string;
  videoPlaybackUstreamerConfig?: string;
  formats: YoutubeSabrFormatMeta[];
  /** True when the video is an ended live stream (DVR segments start at 0, self-init MP4). */
  isPostLive: boolean = false;
  /** SABR clientInfo locale (PipePipe uses the app localization, not a fixed en-US). */
  hl: string = 'en-US';
  gl: string = 'US';
  /**
   * PoToken the /player request of this bootstrap carried (PipePipe
   * `YoutubeSabrInfo.poToken` / `playerResponsePoToken`). The UMP session sends
   * it from its very first POST — an unattested session is refused by the
   * server at the protection boundary (status 3 + backoff, forever).
   */
  poToken?: Uint8Array;
  /**
   * SabrAuthContext isolation key this bootstrap was extracted under. Identity
   * pin, PoToken caches and minter are all scoped to it; a session must never
   * mint against another credential state.
   */
  authContextKey: string = '';

  constructor(
    profile: SabrClientProfileKey,
    videoId: string,
    cpn: string,
    clientVersion: string,
    formats: YoutubeSabrFormatMeta[]
  ) {
    this.profile = profile;
    this.videoId = videoId;
    this.cpn = cpn;
    this.clientVersion = clientVersion;
    this.formats = formats;
  }

  findBestAudioFormat(): YoutubeSabrFormatMeta | undefined {
    let best: YoutubeSabrFormatMeta | undefined = undefined;
    for (const format of this.formats) {
      if (!format.isAudio) {
        continue;
      }
      if (!best) {
        best = format;
        continue;
      }
      const preferTrack = !!format.isOriginalAudio && !best.isOriginalAudio;
      const preferBitrate = format.isOriginalAudio === best.isOriginalAudio
        && (format.bitrate ?? 0) > (best.bitrate ?? 0);
      if (preferTrack || preferBitrate) {
        best = format;
      }
    }
    return best;
  }

  findPreferredVideoFormat(maxHeight?: number): YoutubeSabrFormatMeta | undefined {
    let best: YoutubeSabrFormatMeta | undefined = undefined;
    for (const format of this.formats) {
      if (!format.isVideo) {
        continue;
      }
      if (maxHeight !== undefined && (format.height ?? 0) > maxHeight) {
        continue;
      }
      if (!best || (format.height ?? 0) > (best.height ?? 0)
        || ((format.height ?? 0) === (best.height ?? 0)
          && (format.bitrate ?? 0) > (best.bitrate ?? 0))) {
        best = format;
      }
    }
    return best;
  }

  findFormatByItag(itag: number): YoutubeSabrFormatMeta | undefined {
    for (const format of this.formats) {
      if (format.itag === itag) {
        return format;
      }
    }
    return undefined;
  }

  /**
   * Multi-language audio reuses the same itag (e.g. 140) with different audioTrackId,
   * and DRC renditions share both itag and audioTrackId with normal tracks.
   * Prefer exact itag+track+drc match (preferring non-DRC when drc is unspecified);
   * fall back to first matching track/itag when no exact match exists.
   */
  findFormatByItagAndTrack(
    itag: number,
    audioTrackId?: string,
    drc?: boolean
  ): YoutubeSabrFormatMeta | undefined {
    const track = (audioTrackId || '').trim();
    const matchesDrc = (format: YoutubeSabrFormatMeta): boolean => {
      if (drc !== undefined) {
        return (format.drc === true) === drc;
      }
      return format.drc !== true;
    };
    if (track.length > 0) {
      let trackFallback: YoutubeSabrFormatMeta | undefined = undefined;
      for (const format of this.formats) {
        if (format.itag === itag && (format.audioTrackId || '') === track) {
          if (matchesDrc(format)) {
            return format;
          }
          if (!trackFallback) {
            trackFallback = format;
          }
        }
      }
      if (trackFallback) {
        return trackFallback;
      }
    }
    let itagFallback: YoutubeSabrFormatMeta | undefined = undefined;
    for (const format of this.formats) {
      if (format.itag === itag) {
        if (matchesDrc(format)) {
          return format;
        }
        if (!itagFallback) {
          itagFallback = format;
        }
      }
    }
    return itagFallback;
  }
}
