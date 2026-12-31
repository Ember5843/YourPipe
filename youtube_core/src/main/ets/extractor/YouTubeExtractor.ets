import { YTCoreLogger } from '../common/YTCoreLogger';
import {
  fixThumbnailUrl,
  pickHighestThumbnailUrl,
  getTextFromObject,
  getNestedValue,
  parseSubscriberCount,
  parseDurationText,
  braceMatchJsonObject
} from '../common/YoutubeParsingHelper';
import { YouTubeHttpClient } from '../network/YouTubeHttpClient';
import { AuthSessionManager } from '../auth/AuthSessionManager';
import { PlaybackAuthSnapshot, getPlaybackAuthSnapshot } from '../auth/PlaybackAuthSnapshot';
import { AuthContextStaleError } from '../auth/AuthExpiredError';
import { http } from '@kit.NetworkKit';

import {
  VideoInfo,
  ThumbnailInfo,
  ChapterInfo,
  SubtitleTrack,
  RelatedVideoInfo,
  StoryboardInfo,
  HeatmapPoint,
  parseStoryboardSpec,
  downsampleHeatmap
} from './VideoInfo';
import {
  PlayerResponse,
  VideoDetails,
  PlayerMicroformatRenderer,
  ThumbnailItem,
  Chapter,
  TextRuns,
  StreamingData,
  Format,
  AudioTrackInfo,
  PlayabilityStatus,
  CaptionTrack,
  NextResponse,
  NextResponseThumbnailItem,
  EngagementPanel,
  PlayerOverlays,
  PlayerBarMarkerMapItem,
  CompactVideoRenderer,
  VideoSecondaryInfoRenderer,
  VideoPrimaryInfoRenderer,
  LockupViewModel,
  NextResponseText
} from './PlayerResponseTypes';
import { ClientsConstants } from '../model/ClientsConstants';
import { StreamInfo, containSimilarStream } from './StreamInfo';
import { DeliveryMethod } from '../model/DeliveryType';
import { common } from '@kit.AbilityKit';
import { ClientFetchContext, ClientFetchResult } from './clients/ClientTypes';
import { ConfiguredPlayerClient } from './clients/ConfiguredPlayerClient';
import { WebClientVersionResolver } from '../common/WebClientVersionResolver';
import { readProtoVarint, decodeBase64ToBytes } from '../common/ProtoUtil';
import {
  YoutubePlayerClientConfig,
  YoutubePlayerClientKey
} from '../model/YoutubePlayerClientConfig';
import { YoutubeSabrInfo, YoutubeSabrFormatMeta } from './sabr/YoutubeSabrInfo';
import { ItagItem, ItagType } from './itag/ItagItem';
import { MediaFormat, getMediaFormatMimeType, getMediaFormatSuffix } from './itag/MediaFormat';
import { ItagInfo } from './ItagInfo';
import { parseHlsMasterManifest } from './HlsManifestParser';
import { YoutubeJavaScriptPlayerManager } from './cipher/YoutubeJavaScriptPlayerManager';
import { PipePipeApiDecoder, PlayerMetadata } from './cipher/PipePipeApiDecoder';
import {
  ContentNotAvailableException,
  AgeRestrictedContentException,
  PrivateContentException,
  PaidContentException,
  YoutubeMusicPremiumContentException,
  GeographicRestrictionException,
  LoginRequiredException,
  AccountTerminatedException,
  LiveStreamOfflineException,
  AntiBotException,
  SignInConfirmNotBotException,
  ContentNotSupportedException,
  NoPlayableStreamsException,
  StreamDeobfuscationException,
  PoTokenUnavailableError,
  ExtractionException
} from './YouTubeExceptions';

import { CommentResponse } from './CommentItem';
import { CommentsExtractor, CommentsBackend } from './CommentsExtractor';
import { LiveChatExtractor, LiveChatBackend, LiveChatPage } from './LiveChatExtractor';
import { SessionIdentityManager } from './identity/SessionIdentityManager';
import { captureCurrentPlaybackAuthSnapshot, currentSabrAuthContextKey } from './identity/SabrAuthContext';
import { PlayabilityChecker } from './PlayabilityChecker';

const logger = YTCoreLogger.getInstance('YouTubeExtractor');

class XtagsKeyValue {
  key: string = '';
  value: string = '';

  constructor(key: string, value: string) {
    this.key = key;
    this.value = value;
  }
}

/**
 * Selected stream player result (PipePipe configuredStreamingData).
 */
export interface InnertubePlayerResult {
  /** Selected stream client player response */
  player: PlayerResponse | undefined;
  cpn: string | undefined;
  sourceClient: string | undefined;
  /** base64url PoToken attached to this /player request (SABR hands it to the UMP session). */
  playerPoToken?: string;
  /** visitorData actually written into that request (carried forward, never re-pinned). */
  playerVisitorData?: string;
  /** clientVersion actually written into that request. */
  playerClientVersion?: string;
}

/** One failed InnerTube client fetch (for aggregated error reporting). */
export class ExtractorStageError {
  source: string = '';
  error: Error = new Error('');

  constructor(source: string, error: Error) {
    this.source = source;
    this.error = error;
  }
}

/** Cached manifest n-decryption result */
interface ManifestNDecodeResult {
  original: string;
  decoded: string;
}

interface StoryboardExtractResult {
  spec?: string;
  info?: StoryboardInfo;
}

interface PlaybackEnrichmentTask {
  webMetaPromise: Promise<PlayerResponse | undefined>;
  nextPromise: Promise<NextResponse | null>;
  startedAt: number;
}

export interface PlaybackStreamingContext {
  videoId: string;
  visitorData: string;
  hasDirectDash: boolean;
  deliveryMethod: string;
  attemptId: string;
}

export interface PlaybackExtractionHooks {
  attemptId?: string;
  onStreamingContext?: (context: PlaybackStreamingContext) => void;
}

interface HdrResolution {
  isHdr: boolean;
  colorTransfer?: string;
}

/**
 * Android visitor ID request context
 */
export interface AndroidVisitorClientContext {
  clientName: string;
  clientVersion: string;
  clientScreen: string;
  androidSdkVersion: string;
  osName: string;
  osVersion: string;
  hl: string;
  gl: string;
  platform: string;
  utcOffsetMinutes: number;
}

/**
 * Android visitor ID internal context
 */
export interface AndroidVisitorContext {
  client: AndroidVisitorClientContext;
  request: InnerTubeRequest;
  user: InnerTubeUser;
}

/**
 * Android visitor ID request payload
 */
export interface AndroidVisitorPayload {
  context: AndroidVisitorContext;
}

/**
 * Android visitor ID response context
 */
export interface AndroidVisitorResponseContext {
  visitorData?: string;
}

/**
 * Android visitor ID response
 */
export interface AndroidVisitorResponse {
  responseContext?: AndroidVisitorResponseContext;
}

/**
 * Candidate playerResponse
 */
export interface PlayerCandidate {
  source: string;
  pr: PlayerResponse | undefined;
}

/**
 * InnerTube client context
 */
export interface InnerTubeClientContext {
  clientName: string;
  clientVersion: string;
  clientScreen?: string;
  androidSdkVersion?: string;
  deviceMake?: string;
  deviceModel?: string;
  osName?: string;
  osVersion?: string;
  hl: string;
  gl: string;
  platform: string;
  visitorData?: string;
  utcOffsetMinutes?: number;
  originalUrl?: string;
}

/**
 * InnerTube request context (contains client only)
 */
export interface InnerTubeContext {
  client: InnerTubeClientContext;
  request?: InnerTubeRequest;
  user?: InnerTubeUser;
}

/**
 * InnerTube request config
 */
export interface InnerTubeRequest {
  internalExperimentFlags: string[];
  useSsl: boolean;
}

/**
 * InnerTube user config
 */
export interface InnerTubeUser {
  lockedSafetyMode: boolean;
}

/**
 * InnerTube next request payload (for comments etc.)
 */
export interface InnerTubeNextPayload {
  context: InnerTubeContext;
  videoId?: string;
  continuation?: string;
}

/** live_chat/get_live_chat 请求体（实时直播不带 currentPlayerState）。 */
export interface LiveChatPlayerState {
  playerOffsetMs: string;
}

export interface LiveChatRequestPayload {
  context: InnerTubeContext;
  continuation: string;
  currentPlayerState?: LiveChatPlayerState;
}

/**
 * Extraction error class
 */
export class ExtractError extends Error {
  constructor(message: string) {
    super(message);
    this.name = 'ExtractError';
  }
}

/**
 * YouTube Video Extractor
 */
export class YouTubeExtractor implements CommentsBackend, LiveChatBackend {
  private client: YouTubeHttpClient;
  private context: common.UIAbilityContext;
  /** 评论区提取（拆分子模块）；fetchComments/fetchCommentReplies 委托给它 */
  private commentsExtractor: CommentsExtractor;
  /** 直播聊天/实时评论（只读）；首访 /next + live_chat 轮询委托给它 */
  private liveChatExtractor: LiveChatExtractor;

  // Process-level STS cache (watch HTML or remote latest-player).
  private static cachedSignatureTimestamp: number | undefined = undefined;
  private static cachedPlayerId: string | undefined = undefined;

  // Live HLS recovered via extra MWEB player (PipePipe mwebHlsManifestUrl).
  private mwebHlsManifestUrl: string = '';

  // Cached /next from extractVideoStreams (PipePipe onFetchPage await); reused by extras.
  private playbackEnrichmentTasks: Map<string, PlaybackEnrichmentTask> = new Map();

  // Localization settings (playback path overwrites via YouTubePlayService)
  public hl: string = 'en-GB';
  public gl: string = 'US';

  constructor(context: common.UIAbilityContext) {
    this.context = context;
    this.client = new YouTubeHttpClient(context);
    this.commentsExtractor = new CommentsExtractor(this);
    this.liveChatExtractor = new LiveChatExtractor(this);
    const authSession = AuthSessionManager.getInstance();
    if (authSession) {
      this.client.setAuthSession(authSession);
    }
  }

  /**
   * Initialize extractor
   */
  async initialize(): Promise<void> {
    const startedAt = Date.now();
    await this.client.initialize();
    logger.info(`[TIMING] http init elapsed=${Date.now() - startedAt}ms`);
    // Fire-and-forget: validate the current YouTube Player and warm the persistent
    // JSVM without extending application or player-service initialization.
    YoutubeJavaScriptPlayerManager.startPrewarm(this.client, this.context.cacheDir)
      .catch((e: Error) => logger.warn('[CipherWarmup] unhandled prewarm failure', e));
  }

  /**
   * Get HTTP client
   */
  getHttpClient(): YouTubeHttpClient {
    return this.client;
  }

  /**
   * Clear in-memory network state (cookie jar) and persist the empty jar.
   * Called by entry on "clear all app data" — the preferences store alone
   * does not reach this in-memory map.
   */
  resetNetworkState(): void {
    this.client.clearCookies();
    this.client.saveCookies().catch((e: Error) => {
      logger.warn(`resetNetworkState persist failed: ${e.message || e}`);
    });
    logger.info('Network state reset (cookie jar cleared)');
  }

  /**
   * Extract video info (metadata only — tests / non-playback callers).
   * Aligned with PipePipe WEB metadata player ($fields, no streamingData).
   */
  async extractVideoInfo(videoId: string): Promise<VideoInfo> {
    logger.info(`Extracting video info for: ${videoId}`);

    // Prefer PipePipe-style WEB metadata /player; fall back to watch HTML for STS/playerId.
    const metaPromise = this.fetchWebMetadataPlayerResponse(videoId);
    const watchPagePromise = this.fetchWatchPage(videoId);

    const metaPr = await metaPromise;
    if (metaPr) {
      PlayabilityChecker.checkWebMetadata(metaPr.playabilityStatus);
      this.assertPlayerResponseVideoId(metaPr, videoId);
    }

    const html = await watchPagePromise;
    this.extractPlayerMetadata(html);
    const watchPr = this.extractPlayerResponse(html);

    const playerResponse = this.mergeMetadataPlayerResponse(metaPr, watchPr);
    if (!metaPr) {
      // Watch HTML path: same login skip as stream extract when anonymous page says LOGIN_REQUIRED.
      const authManager = AuthSessionManager.getInstance();
      const hasPlaybackAuth = authManager?.hasAuthForPlayback() === true;
      const watchStatus = watchPr.playabilityStatus?.status?.toUpperCase();
      if (!hasPlaybackAuth || watchStatus !== 'LOGIN_REQUIRED') {
        PlayabilityChecker.check(watchPr.playabilityStatus);
      }
    }

    const videoInfo = this.extractMetadata(videoId, playerResponse);
    videoInfo.playerResponse = playerResponse;
    logger.info(`Successfully extracted: ${videoInfo.title}`);
    return videoInfo;
  }

  /**
   * Fetch watch page HTML
   * @param videoId video ID
   * @returns HTML string
   */
  async fetchWatchPage(videoId: string): Promise<string> {
    const watchUrl = `https://www.youtube.com/watch?v=${videoId}&bpctr=9999999999&has_verified=1&hl=en`;
    logger.debug(`Fetching watch page: ${watchUrl}`);

    const response = await this.client.get(watchUrl);

    if (response.responseCode !== 200) {
      throw new ExtractError(`Failed to fetch watch page: HTTP ${response.responseCode}`);
    }

    const html = response.result as string;
    if (!html || html.length === 0) {
      throw new ExtractError('Empty watch page response');
    }

    return html;
  }

  /**
   * Extract ytInitialPlayerResponse from HTML
   * @param html HTML string
   * @returns PlayerResponse
   */
  extractPlayerResponse(html: string): PlayerResponse {
    logger.debug('Extracting player response from HTML');

    const marker = 'ytInitialPlayerResponse';
    const idx = html.indexOf(marker);
    if (idx === -1) {
      throw new ExtractError('Could not find ytInitialPlayerResponse in watch page');
    }

    // Find the opening brace after the marker
    const braceStart = html.indexOf('{', idx + marker.length);
    if (braceStart === -1) {
      throw new ExtractError('Could not find opening brace for ytInitialPlayerResponse');
    }

    // Use brace-matching to extract the complete JSON object (shared with
    // WebClientVersionResolver via braceMatchJsonObject)
    const jsonStr = braceMatchJsonObject(html, braceStart);
    if (jsonStr.length === 0) {
      throw new ExtractError('Could not find matching brace for ytInitialPlayerResponse');
    }

    try {
      const playerResponse = JSON.parse(jsonStr) as PlayerResponse;
      logger.debug('Successfully parsed player response');
      return playerResponse;
    } catch (e) {
      throw new ExtractError(`Failed to parse player response: ${e}`);
    }
  }

  private assertPlayerResponseVideoId(playerResponse: PlayerResponse, videoId: string): void {
    const responseId = playerResponse.videoDetails?.videoId;
    if (responseId && responseId !== videoId) {
      throw new ExtractionException(
        `WEB metadata player response videoId mismatch: expected ${videoId}, got ${responseId}`
      );
    }
  }

  /**
   * Merge PipePipe-style WEB metadata fields onto watch HTML player response.
   * Watch HTML remains the STS/playerId source; metadata player owns microformat /
   * storyboards / higher-quality videoDetails when present.
   */
  private mergeMetadataPlayerResponse(
    metaPr: PlayerResponse | undefined,
    watchPr: PlayerResponse
  ): PlayerResponse {
    if (!metaPr) {
      return watchPr;
    }
    if (metaPr.microformat) {
      watchPr.microformat = metaPr.microformat;
    }
    if (metaPr.storyboards) {
      watchPr.storyboards = metaPr.storyboards;
    }
    if (metaPr.videoDetails) {
      // Prefer metadata videoDetails when present (PipePipe stores WEB microformat/videoDetails).
      watchPr.videoDetails = metaPr.videoDetails;
    }
    if (metaPr.playabilityStatus) {
      watchPr.playabilityStatus = metaPr.playabilityStatus;
    }
    return watchPr;
  }

  /**
   * Extract video metadata
   * @param videoId video ID
   * @param playerResponse
   * @returns VideoInfo
   */
  extractMetadata(videoId: string, playerResponse: PlayerResponse): VideoInfo {
    logger.debug('Extracting metadata');

    const videoInfo = new VideoInfo(videoId);

    const vd = playerResponse.videoDetails || {};
    const micro = (playerResponse.microformat?.playerMicroformatRenderer) || {};

    videoInfo.title = vd.title || this.extractTextFromRuns(micro.title) || '';
    videoInfo.author = vd.author || micro.ownerChannelName || '';
    videoInfo.channelId = vd.channelId || micro.externalChannelId || '';
    
    // Duration fallback (Fix #1464)
    let lengthSecs = this.parseIntSafe(vd.lengthSeconds) || this.parseIntSafe(micro.lengthSeconds);
    
    // Fallback to adaptiveFormats approxDurationMs if length is still unknown
    if (lengthSecs === undefined && playerResponse.streamingData?.adaptiveFormats?.length) {
      const approxMs = this.parseIntSafe(playerResponse.streamingData.adaptiveFormats[0].approxDurationMs);
      if (approxMs) {
        lengthSecs = Math.round(approxMs / 1000);
      }
    }
    
    videoInfo.lengthSeconds = lengthSecs;
    if (videoInfo.lengthSeconds) {
      videoInfo.durationMs = videoInfo.lengthSeconds * 1000;
    }
    
    videoInfo.viewCount = this.parseIntSafe(vd.viewCount) || this.parseIntSafe(micro.viewCount);
    // PipePipe setStreamType parity: vd.isLive / isPostLiveDvr / isLiveNow —
    // vd.isLiveContent alone is also true for replays of past lives.
    videoInfo.isLive = this.resolveIsLive(playerResponse); videoInfo.isLiveReplay = !videoInfo.isLive && vd.isLiveContent === true;
    videoInfo.description = vd.shortDescription || this.extractTextFromRuns(micro.description) || '';

    const thumbs = vd.thumbnail?.thumbnails || micro.thumbnail?.thumbnails || [];
    videoInfo.thumbnails = thumbs.map((t: ThumbnailItem) => new ThumbnailInfo(
      t.url || '',
      t.width,
      t.height
    ));

    videoInfo.publishDate = micro.publishDate || micro.uploadDate;
    videoInfo.uploadDate = micro.uploadDate;
    videoInfo.category = micro.category;

    const tags = micro.tags || vd.keywords || [];
    videoInfo.tags = Array.isArray(tags) ? tags : [];

    const sbResult = this.extractStoryboardFromPlayerResponse(playerResponse, videoInfo.lengthSeconds ?? 0);
    videoInfo.storyboardSpec = sbResult.spec;
    videoInfo.storyboard = sbResult.info;

    const chapters = playerResponse.chapters || [];
    videoInfo.chapters = chapters.map((c: Chapter): ChapterInfo => new ChapterInfo(
      this.extractTextFromRuns(c.title),
      (c.timeRangeStartMillis || 0) / 1000,
      this.pickChapterThumbnailUrl(c.thumbnail?.thumbnails)
    ));

    // 字幕轨道不在此处提取——watch HTML 的 ytInitialPlayerResponse.captions 经常被裁剪/baseUrl 为空。
    // 字幕统一在 extractVideoStreams 末尾基于 selectBestPlayerResponse 选出的 best PR 提取一次，避免重复解析。

    logger.debug(`Metadata extracted: ${videoInfo.title}`);

    return videoInfo;
  }

  /**
   * 从 playerCaptionsTracklistRenderer.audioTracks 解析默认字幕轨在 captionTracks 中的原始索引。
   */
  private resolveDefaultCaptionTrackRawIndex(playerResponse: PlayerResponse | undefined): number | undefined {
    const tracklist = playerResponse?.captions?.playerCaptionsTracklistRenderer;
    const audioTracks = tracklist?.audioTracks;
    if (!audioTracks || audioTracks.length === 0) {
      return undefined;
    }
    const defaultAudioIdx = tracklist?.defaultAudioTrackIndex ?? 0;
    if (defaultAudioIdx >= 0 && defaultAudioIdx < audioTracks.length) {
      const idx = audioTracks[defaultAudioIdx]?.defaultCaptionTrackIndex;
      if (typeof idx === 'number' && Number.isFinite(idx) && idx >= 0) {
        return idx;
      }
    }
    for (let i = 0; i < audioTracks.length; i++) {
      const audioTrack = audioTracks[i];
      if (audioTrack.hasDefaultTrack && typeof audioTrack.defaultCaptionTrackIndex === 'number'
        && Number.isFinite(audioTrack.defaultCaptionTrackIndex) && audioTrack.defaultCaptionTrackIndex >= 0) {
        return audioTrack.defaultCaptionTrackIndex;
      }
    }
    for (let i = 0; i < audioTracks.length; i++) {
      const idx = audioTracks[i]?.defaultCaptionTrackIndex;
      if (typeof idx === 'number' && Number.isFinite(idx) && idx >= 0) {
        return idx;
      }
    }
    return undefined;
  }

  /**
   * 从指定 PlayerResponse 提取字幕轨道列表。
   * 跳过无 baseUrl 的 track，去除已有 fmt/tlang/xosf（yt-dlp#13654: xosf=1 会污染定位与文本结构），
   * 再追加 &fmt=vtt（下游控制器可按需切换 fmt=json3 优先并回退 vtt）。
   */
  private extractSubtitleTracks(playerResponse: PlayerResponse | undefined): SubtitleTrack[] {
    const tracklist = playerResponse?.captions?.playerCaptionsTracklistRenderer;
    if (!tracklist?.captionTracks?.length) {
      return [];
    }
    const defaultRawIndex = this.resolveDefaultCaptionTrackRawIndex(playerResponse);
    const subtitleTracks: SubtitleTrack[] = [];
    for (let i = 0; i < tracklist.captionTracks.length; i++) {
      const track = tracklist.captionTracks[i];
      const baseUrl = track.baseUrl || '';
      if (!baseUrl) {
        continue;
      }
      // WEB/MWEB /player can return `/api/timedtext?...` while watch HTML usually returned
      // an absolute URL. MPV cannot resolve that path against youtube.com (the media source is
      // our loopback DASH proxy), so normalize it before handing the track to the player.
      const absoluteBaseUrl = baseUrl.startsWith('//')
        ? `https:${baseUrl}`
        : (baseUrl.startsWith('/') ? `https://www.youtube.com${baseUrl}` : baseUrl);
      const cleanUrl = absoluteBaseUrl
        .replace(/([?&])fmt=[^&]*/g, '$1')
        .replace(/([?&])tlang=[^&]*/g, '$1')
        .replace(/([?&])xosf=[^&]*/g, '$1')
        .replace(/&&+/g, '&')
        .replace(/\?&/, '?')
        .replace(/&$/, '')
        .replace(/\?$/, '');
      const vttUrl = cleanUrl.includes('?') ? `${cleanUrl}&fmt=vtt` : `${cleanUrl}?fmt=vtt`;
      const name = this.extractTextFromRuns(track.name);
      const isAutoGenerated = track.vssId?.startsWith('a.') ?? false;

      logger.debug(`[SUBTITLE_EXTRACT] lang=${track.languageCode} kind=${track.kind} autoGen=${isAutoGenerated} baseUrlLen=${baseUrl.length}`);
      // 帮助排查 lang 混淆问题：抽 baseUrl 中的语言相关参数
      const langMatch = baseUrl.match(/[?&]lang=([^&]+)/);
      const nameMatch = baseUrl.match(/[?&]name=([^&]+)/);
      const kindMatch = baseUrl.match(/[?&]kind=([^&]+)/);
      const tlangMatch = baseUrl.match(/[?&]tlang=([^&]+)/);
      logger.info(`[SUBTITLE_EXTRACT]   baseUrl lang=${langMatch?.[1] || '(none)'} tlang=${tlangMatch?.[1] || '(none)'} name=${nameMatch?.[1] || '(none)'} kind=${kindMatch?.[1] || '(none)'}`);
      logger.info(`[SUBTITLE_EXTRACT]   vttUrl=${vttUrl}`);

      const subTrack = new SubtitleTrack(vttUrl, track.languageCode || '', name, track.kind, isAutoGenerated, track.isTranslatable);
      subTrack.vssId = track.vssId;
      if (defaultRawIndex !== undefined && i === defaultRawIndex) {
        subTrack.isDefault = true;
      }
      subtitleTracks.push(subTrack);
    }
    return subtitleTracks;
  }

  /**
   * Extract text from TextRuns
   * @param textRuns
   * @returns string
   */
  private extractTextFromRuns(textRuns?: TextRuns): string {
    return getTextFromObject(textRuns as Record<string, Object>);
  }

  /**
   * Safe parse int
   * @param value
   * @returns number or undefined
   */
  private parseIntSafe(value: string | undefined): number | undefined {
    if (!value) {
      return undefined;
    }
    const parsed = parseInt(value, 10);
    return isNaN(parsed) ? undefined : parsed;
  }

  // ========================================================================
  // Stream extraction - Phase 2 will rewrite ensureStreamsAreCached() pattern
  // ========================================================================

  private cachedAudioStreams: StreamInfo[] = [];
  private cachedVideoStreams: StreamInfo[] = [];
  private cachedVideoOnlyStreams: StreamInfo[] = [];
  private cachedManifestNResult: ManifestNDecodeResult | null = null;
  private decoderPlayerId: string | null = null;
  private decoderPlayerJsUrl: string | null = null;
  private localCipherPreparePromise: Promise<boolean> | null = null;
  private unsupportedItagLogged: Set<number> = new Set<number>();

  // Selected stream client streaming data (PipePipe configuredStreamingData)
  private configuredStreamingData: StreamingData | undefined;
  private configuredCpn: string | undefined;
  private configuredSourceClient: string | undefined;
  private cachedInnertubePlayers: InnertubePlayerResult | undefined;
  /** Immutable credential/policy snapshot of the current extraction attempt. */
  private activeAuthSnapshot?: PlaybackAuthSnapshot;

  // Aggregated errors across fetch stages (对齐 PipePipe YoutubeStreamExtractor.errors[]).
  // In allow surfacing root cause when all clients fail; otherwise final exception loses details.
  private errors: ExtractorStageError[] = [];

  /**
   * PipePipe ensureStreamsAreCached:
   *   mweb/web + VOD + serverAbrStreamingUrl → SABR bootstrap streams
   *   else adaptiveFormats (not formats[]) except tv client+LIVE
   *   (tv = tv_downgraded|tv_samsung — PipePipe isTvClient)
   *   + HLS for post-live / live+tv / web_safari
   */
  /**
   * True only for a base ContentNotAvailableException (not any unrecoverable
   * subclass such as age-restricted, private, paid, geo-blocked, login, anti-bot,
   * terminated account, or offline live). Used to allow visionos reel fallback.
   */
  private static isPureContentNotAvailableException(e: Error): boolean {
    if (!(e instanceof ContentNotAvailableException)) {
      return false;
    }
    if (e instanceof AgeRestrictedContentException
      || e instanceof PrivateContentException
      || e instanceof PaidContentException
      || e instanceof YoutubeMusicPremiumContentException
      || e instanceof GeographicRestrictionException
      || e instanceof LoginRequiredException
      || e instanceof AccountTerminatedException
      || e instanceof LiveStreamOfflineException
      || e instanceof AntiBotException) {
      return false;
    }
    return e.name === 'ContentNotAvailableException';
  }

  private async buildAndCacheStreams(videoId: string, innertubePlayers: InnertubePlayerResult,
    metaPlayerResponse: PlayerResponse): Promise<void> {
    this.cachedManifestNResult = null;
    this.cachedInnertubePlayers = innertubePlayers;
    this.cachedAudioStreams = [];
    this.cachedVideoStreams = [];
    this.cachedVideoOnlyStreams = [];

    const primaryPr = innertubePlayers.player;
    const selectedClient = YoutubePlayerClientConfig.getYoutubePlayerClient();
    let primaryPlayabilityError: Error | undefined = undefined;
    if (primaryPr?.playabilityStatus) {
      if (selectedClient === 'visionos') {
        try {
          PlayabilityChecker.check(primaryPr.playabilityStatus);
        } catch (e) {
          const err = e as Error;
          if (YouTubeExtractor.isPureContentNotAvailableException(err)) {
            primaryPlayabilityError = err;
            logger.warn(`[STREAM] visionos playability soft-deferred for reel fallback: ${err.message}`);
          } else {
            throw err;
          }
        }
      } else {
        PlayabilityChecker.check(primaryPr.playabilityStatus);
      }
    }

    this.configuredStreamingData = primaryPr?.streamingData;
    this.configuredCpn = innertubePlayers.cpn ?? '';
    this.configuredSourceClient = innertubePlayers.sourceClient
      ?? selectedClient;

    const isLive = this.resolveIsLive(metaPlayerResponse, primaryPr);
    const isPostLive = this.resolveIsPostLive(metaPlayerResponse, primaryPr);
    const hasSabrUrl = !!(this.configuredStreamingData?.serverAbrStreamingUrl
      && this.configuredStreamingData.serverAbrStreamingUrl.length > 0);

    logger.info(`[STREAM] ensureStreams client=${selectedClient} isLive=${isLive} postLive=${isPostLive} `
      + `hasSabrUrl=${hasSabrUrl} adaptive=${this.configuredStreamingData?.adaptiveFormats?.length ?? 0}`);

    // SABR path (PipePipe): mweb + VOD/PostLive + serverAbrStreamingUrl
    if ((selectedClient === 'mweb')
      && !isLive
      && hasSabrUrl) {
      const sabrBuilt = await this.buildSabrStreams(
        videoId, primaryPr, this.configuredCpn || '', selectedClient, isPostLive,
        innertubePlayers.playerPoToken, innertubePlayers.playerVisitorData,
        innertubePlayers.playerClientVersion);
      if (sabrBuilt) {
        return;
      }
      logger.warn('[SABR] bootstrap build failed; falling through to adaptive/HLS');
    }

    // Adaptive progressive URLs (PipePipe skips for TV client + LIVE)
    if (!primaryPlayabilityError
      && !((selectedClient === 'tv_downgraded' || selectedClient === 'tv_samsung') && isLive)) {
      await this.extractAdaptiveFormats(videoId, this.configuredStreamingData, this.configuredCpn || '',
        this.configuredSourceClient || selectedClient);
    }

    // HLS: PipePipe ensureStreamsAreCached conditions only
    // (post-live | live+tv client | web_safari). No empty-stream extra GET.
    if (!primaryPlayabilityError
      && (isPostLive
        || (isLive && (selectedClient === 'tv_downgraded' || selectedClient === 'tv_samsung'))
        || selectedClient === 'web_safari')) {
      await this.tryExtractHlsStreams(videoId);
    }

    // visionos muxed fallback (PipePipe androidReelMuxedFormats): PipePipe
    // fetches ANDROID reel/reel_item_watch eagerly but only consumes it when
    // the primary extraction failed; we defer the request itself to that case.
    const noStreamsYet = this.cachedAudioStreams.length === 0
      && this.cachedVideoOnlyStreams.length === 0
      && this.cachedVideoStreams.length === 0;
    if (selectedClient === 'visionos' && noStreamsYet
      && (primaryPlayabilityError !== undefined || !this.getHlsManifestUrlFromStreamingData())) {
      await this.extractAndroidReelMuxedFormats(videoId);
    }

    this.checkAggregatedErrors(innertubePlayers);

    const hasAnyStream = this.cachedAudioStreams.length > 0
      || this.cachedVideoOnlyStreams.length > 0
      || this.cachedVideoStreams.length > 0;
    if (!hasAnyStream) {
      if (primaryPlayabilityError) {
        throw primaryPlayabilityError;
      }
      if (!this.getHlsManifestUrlFromStreamingData()) {
        throw new NoPlayableStreamsException(
          `No playable streams from client=${selectedClient} `
          + `(adaptive=${this.configuredStreamingData?.adaptiveFormats?.length ?? 0}, `
          + `serverAbr=${hasSabrUrl})`
        );
      }
    }
  }

  /**
   * PipePipe setStreamType parity: videoDetails.isLive is the primary signal
   * (visionos GAPIS responses carry no microformat block, so isLiveNow-only
   * detection misclassified a running live as post-live); microformat
   * isLiveNow and the liveStreamability+HLS branch are fallbacks.
   */
  private resolveIsLive(meta: PlayerResponse, player?: PlayerResponse): boolean {
    if (meta.videoDetails?.isLive === true || player?.videoDetails?.isLive === true) {
      return true;
    }
    if (meta.microformat?.playerMicroformatRenderer?.liveBroadcastDetails?.isLiveNow === true) {
      return true;
    }
    if (player?.microformat?.playerMicroformatRenderer?.liveBroadcastDetails?.isLiveNow === true) {
      return true;
    }
    const pr = player ?? meta;
    const hasStreamability = !!pr.playabilityStatus?.liveStreamability
      || !!meta.playabilityStatus?.liveStreamability;
    return hasStreamability && !!(pr.streamingData?.hlsManifestUrl || this.mwebHlsManifestUrl);
  }

  private resolveIsPostLive(meta: PlayerResponse, player?: PlayerResponse): boolean {
    const pr = player ?? meta;
    // PipePipe setStreamType: explicit isPostLiveDvr flag wins when present.
    if (pr.videoDetails?.isPostLiveDvr === true || meta.videoDetails?.isPostLiveDvr === true) {
      return true;
    }
    // Heuristic fallback: was live content, is NOT live now, has HLS.
    const isLiveContent = pr.videoDetails?.isLiveContent === true
      || meta.videoDetails?.isLiveContent === true;
    return isLiveContent && !this.resolveIsLive(meta, pr)
      && !!(pr.streamingData?.hlsManifestUrl || this.mwebHlsManifestUrl);
  }

  /**
   * PipePipe extractAndroidReelMuxedFormats: muxed `formats[]` from the ANDROID
   * reel/reel_item_watch endpoint, parsed into progressive video streams.
   * Fallback only — fires when the visionos primary path yielded no streams.
   * Errors are swallowed (logged) so the reel never breaks the primary result.
   */
  private async extractAndroidReelMuxedFormats(videoId: string): Promise<void> {
    try {
      logger.info(`[STREAM] visionos primary empty; trying android reel muxed fallback video=${videoId}`);
      const snapshot = this.activeAuthSnapshot;
      const ctxKey = snapshot?.contextKey;
      const ctx: ClientFetchContext = {
        videoId: videoId,
        hl: this.hl,
        gl: this.gl,
        visitorData: YoutubeJavaScriptPlayerManager.getSessionVisitorData(undefined, ctxKey) || undefined,
        signatureTimestamp: undefined,
        authContextKey: ctxKey,
        authSnapshot: snapshot
      };
      const fetched = await ConfiguredPlayerClient.fetchAndroidReelMuxedFormats(ctx, this.client);
      if (!fetched?.streamingData) {
        return;
      }
      const itagInfos = this.getStreamsFromStreamingDataKey(
        videoId, fetched.streamingData, 'formats', ItagType.VIDEO, fetched.cpn);
      await this.batchDeobfuscateItagUrls(videoId, itagInfos);
      for (const itagInfo of itagInfos) {
        const stream = this.buildVideoStreamInfo(itagInfo, false, 'android_reel');
        if (!containSimilarStream(stream, this.cachedVideoStreams)) {
          this.cachedVideoStreams.push(stream);
        }
      }
      logger.info(`[STREAM] android reel fallback muxed=${this.cachedVideoStreams.length} video=${videoId}`);
    } catch (e) {
      logger.warn('[STREAM] android reel fallback failed:', e);
    }
  }

  /**
   * PipePipe extractAdaptiveFormats: adaptiveFormats only (not formats[]).
   */
  private async extractAdaptiveFormats(
    videoId: string,
    streamingData: StreamingData | undefined,
    cpn: string,
    sourceClient: string
  ): Promise<void> {
    if (!streamingData) {
      return;
    }
    const allItagInfos: ItagInfo[] = [];
    const audioStreams = this.getStreamsFromStreamingDataKey(
      videoId, streamingData, 'adaptiveFormats', ItagType.AUDIO, cpn);
    allItagInfos.push(...audioStreams);
    const videoOnlyStart = allItagInfos.length;
    const videoOnlyStreams = this.getStreamsFromStreamingDataKey(
      videoId, streamingData, 'adaptiveFormats', ItagType.VIDEO_ONLY, cpn);
    allItagInfos.push(...videoOnlyStreams);

    await this.batchDeobfuscateItagUrls(videoId, allItagInfos);

    for (let i = 0; i < videoOnlyStart; i++) {
      const stream = this.buildAudioStreamInfo(allItagInfos[i], sourceClient);
      if (!containSimilarStream(stream, this.cachedAudioStreams)) {
        this.cachedAudioStreams.push(stream);
      }
    }
    this.cachedAudioStreams.sort((a, b) => (b.bitrate ?? 0) - (a.bitrate ?? 0));

    for (let i = videoOnlyStart; i < allItagInfos.length; i++) {
      const stream = this.buildVideoStreamInfo(allItagInfos[i], true, sourceClient);
      if (!containSimilarStream(stream, this.cachedVideoOnlyStreams)) {
        this.cachedVideoOnlyStreams.push(stream);
      }
    }
  }

  /**
   * PipePipe buildSabrStreams.
   * Produces StreamInfo with DeliveryMethod.SABR + sabrInfo bootstrap; the UMP
   * session itself runs in mediaservice (YoutubeSabrSession lease + loopback
   * DASH/range serve to MPV). Reached only when the selected client is mweb —
   * an opt-in/debug selection (see YoutubePlayerClientConfig).
   */
  private async buildSabrStreams(
    videoId: string,
    playerResponse: PlayerResponse | undefined,
    cpn: string,
    sourceClient: string,
    isPostLive: boolean = false,
    playerPoToken?: string,
    playerVisitorData?: string,
    playerClientVersion?: string
  ): Promise<boolean> {
    const sabrInfo = await this.buildSabrInfo(
      videoId, playerResponse, cpn, sourceClient, isPostLive, playerPoToken, undefined,
      playerVisitorData, playerClientVersion);
    if (!sabrInfo) {
      return false;
    }
    const serverAbr = sabrInfo.serverAbrStreamingUrl || '';
    const formats = sabrInfo.formats;

    for (const fmt of formats) {
      if (fmt.isAudio) {
        const stream: StreamInfo = {
          url: serverAbr,
          isUrl: false,
          itag: fmt.itag,
          mimeType: fmt.mimeType,
          qualityLabel: undefined,
          audioQuality: undefined,
          bitrate: fmt.bitrate,
          contentLength: fmt.contentLength,
          hasVideo: false,
          hasAudio: true,
          deliveryMethod: DeliveryMethod.SABR,
          kind: 'sabr',
          sourceClient: sourceClient,
          container: undefined,
          codecs: fmt.codecs,
          initRange: undefined,
          indexRange: undefined,
          approxDurationMs: fmt.approxDurationMs,
          durationMs: fmt.approxDurationMs,
          isLive: false,
          isOtf: false,
          // Locale from track id (e.g. "en.0" / "zh-Hans.4") — required for language ranking.
          audioLanguage: (() => {
            const id = fmt.audioTrackId || '';
            if (!id) {
              return undefined;
            }
            return id.split('.')[0].split('-')[0] || undefined;
          })(),
          audioTrackId: fmt.audioTrackId,
          audioTrackName: fmt.audioTrackName,
          audioTrackType: fmt.audioTrackType
            || (fmt.isAutoDubbed ? 'dubbed-auto' : (fmt.isOriginalAudio ? 'original' : undefined)),
          isDrc: fmt.drc === true,
          isAutoDubbed: fmt.isAutoDubbed === true,
          audioChannels: undefined,
          audioSampleRate: undefined,
          videoFps: undefined,
          codec: fmt.codecs,
          width: undefined,
          height: undefined,
          isHdr: false,
          sabrInfo: sabrInfo
        };
        if (!containSimilarStream(stream, this.cachedAudioStreams)) {
          this.cachedAudioStreams.push(stream);
        }
      } else if (fmt.isVideo) {
        const stream: StreamInfo = {
          url: serverAbr,
          isUrl: false,
          itag: fmt.itag,
          mimeType: fmt.mimeType,
          qualityLabel: fmt.qualityLabel,
          audioQuality: undefined,
          bitrate: fmt.bitrate,
          contentLength: fmt.contentLength,
          hasVideo: true,
          hasAudio: false,
          deliveryMethod: DeliveryMethod.SABR,
          kind: 'sabr',
          sourceClient: sourceClient,
          container: undefined,
          codecs: fmt.codecs,
          initRange: undefined,
          indexRange: undefined,
          approxDurationMs: fmt.approxDurationMs,
          durationMs: fmt.approxDurationMs,
          isLive: false,
          isOtf: false,
          audioLanguage: undefined,
          audioTrackId: undefined,
          audioTrackName: undefined,
          audioTrackType: undefined,
          audioChannels: undefined,
          audioSampleRate: undefined,
          videoFps: undefined,
          codec: fmt.codecs,
          width: fmt.width,
          height: fmt.height,
          isHdr: fmt.isHdr === true,
          colorTransfer: fmt.colorTransfer,
          sabrInfo: sabrInfo
        };
        if (!containSimilarStream(stream, this.cachedVideoOnlyStreams)) {
          this.cachedVideoOnlyStreams.push(stream);
        }
      }
    }

    logger.info(`[SABR] reserved bootstrap streams audio=${this.cachedAudioStreams.length} `
      + `videoOnly=${this.cachedVideoOnlyStreams.length} serverAbrLen=${serverAbr.length}`);
    return this.cachedAudioStreams.length > 0 || this.cachedVideoOnlyStreams.length > 0;
  }

  /**
   * SABR bootstrap builder shared by buildSabrStreams and reprobeSabrInfo:
   * n-deobfuscate the serverAbr URL, parse formats, attach the ustreamer
   * config. undefined = no usable bootstrap.
   *
   * PipePipe `fix/sabr-status-recovery` ("align SABR attestation requests"):
   * the identity and client version of the /player request are CARRIED FORWARD
   * (`playerVisitorData` / `playerClientVersion`) instead of being re-resolved
   * or re-pinned — the media token and the UMP session must stay in the same
   * client context the request used.
   */
  private async buildSabrInfo(
    videoId: string,
    playerResponse: PlayerResponse | undefined,
    cpn: string,
    sourceClient: string,
    isPostLive: boolean = false,
    playerPoToken?: string,
    ctxKey?: string,
    playerVisitorData?: string,
    playerClientVersion?: string
  ): Promise<YoutubeSabrInfo | undefined> {
    if (!playerResponse?.streamingData) {
      return undefined;
    }
    const sd = playerResponse.streamingData;
    let serverAbr = sd.serverAbrStreamingUrl || '';
    if (!serverAbr) {
      return undefined;
    }
    const serverAbrBefore = serverAbr;
    try {
      serverAbr = await this.deobfuscateManifestUrl(serverAbr);
      if (serverAbr !== serverAbrBefore) {
        logger.info(`[SABR] serverAbr n-deobfuscated len ${serverAbrBefore.length}->${serverAbr.length}`);
      } else if (/[?&]n=/.test(serverAbrBefore) || /\/n\//.test(serverAbrBefore)) {
        logger.warn('[SABR] serverAbr still has encrypted n (decode may have failed)');
      }
    } catch (e) {
      logger.warn('[SABR] n-deobfuscate serverAbr failed:', e);
    }

    const formats = this.parseSabrFormats(sd);
    if (formats.length === 0) {
      return undefined;
    }

    const profile = sourceClient === 'web_safari' ? 'web' : 'mweb';
    const clientVersion = playerClientVersion && playerClientVersion.length > 0
      ? playerClientVersion
      : (sourceClient === 'web_safari'
        ? ClientsConstants.SAFARI_CLIENT_VERSION
        : WebClientVersionResolver.getCachedOrHardcoded());
    const sabrInfo = new YoutubeSabrInfo(profile, videoId, cpn, clientVersion, formats);
    sabrInfo.isPostLive = isPostLive;
    sabrInfo.hl = this.hl;
    sabrInfo.gl = this.gl;
    sabrInfo.serverAbrStreamingUrl = serverAbr;
    const resolvedCtxKey = ctxKey && ctxKey.length > 0
      ? ctxKey : (this.activeAuthSnapshot?.contextKey || currentSabrAuthContextKey());
    sabrInfo.authContextKey = resolvedCtxKey;
    // Identity of the request that produced this bootstrap — never "whatever is
    // pinned right now" (a later minter bootstrap may have re-pinned it).
    sabrInfo.visitorData = playerVisitorData && playerVisitorData.length > 0
      ? playerVisitorData
      : YoutubeJavaScriptPlayerManager.getSessionVisitorData(
        playerResponse.responseContext?.visitorData, resolvedCtxKey);
    // PipePipe playerResponsePoToken parity: the UMP rail is attested from its
    // first POST with the very token the /player request carried. A SABR
    // bootstrap without a token is unplayable — fail here, before the player
    // creates an unattested lease, so the orchestrator can fall back once.
    if (playerPoToken && playerPoToken.length > 0) {
      sabrInfo.poToken = decodeBase64ToBytes(playerPoToken);
    } else {
      logger.warn(`[SABR] bootstrap carries no player PoToken ctx=${resolvedCtxKey}`);
      throw new PoTokenUnavailableError(
        `SABR bootstrap carries no player PoToken video=${videoId}`, resolvedCtxKey);
    }
    sabrInfo.videoPlaybackUstreamerConfig =
      playerResponse.playerConfig?.mediaCommonConfig
        ?.mediaUstreamerRequestConfig?.videoPlaybackUstreamerConfig;
    return sabrInfo;
  }

  /**
   * Re-probe the SABR bootstrap mid-playback (RELOAD_PLAYER / ROTATE_IDENTITY).
   * Callers MUST serialize this against extractVideoStreams (entry extractChain)
   * — the extractor is a stateful singleton. STS reuses the normal cache path;
   * the stream /player call mirrors the mweb playback request (Cookie only when
   * present). `reloadToken` echoes a server RELOAD_PLAYER request into the body
   * (`playbackContext.reloadPlaybackContext.reloadPlaybackParams.token`), so
   * the server can hand out a fresh streaming URL / ustreamer config for the
   * same session (PipePipe fetchSabrInfoForReload). Returns undefined on any
   * failure; the session falls through to the next policy action instead of
   * hard-failing here.
   */
  async reprobeSabrInfo(videoId: string, reloadToken?: string,
    ctxKey?: string): Promise<YoutubeSabrInfo | undefined> {
    const startedAt = Date.now();
    logger.info(`[SABR] reprobe start video=${videoId} `
      + `reloadToken=${reloadToken && reloadToken.length > 0 ? 'present' : 'absent'} ctx=${ctxKey || '(current)'}`);
    try {
      // Reload/reprobe must stay on the session's own captured credential
      // snapshot. After a credential change (logout/account switch) the old
      // snapshot is retired and the reprobe fails instead of mixing new creds
      // into the old session.
      const snapshot = ctxKey && ctxKey.length > 0
        ? getPlaybackAuthSnapshot(ctxKey)
        : (this.activeAuthSnapshot || captureCurrentPlaybackAuthSnapshot());
      if (!snapshot) {
        logger.warn(`[SABR] reprobe rejected video=${videoId} reason=auth_context_retired ctx=${ctxKey || ''}`);
        return undefined;
      }
      const effectiveCtxKey = snapshot.contextKey;
      const sts = await this.resolveSignatureTimestamp(videoId, undefined, `sabr-reprobe-${videoId}`);
      if (sts === undefined || sts <= 0) {
        logger.warn(`[SABR] reprobe failed video=${videoId} reason=sts_unavailable`);
        return undefined;
      }
      const webCookieAuth = snapshot.hasWebAuth;
      const players = await this.fetchSelectedStreamPlayer(
        videoId, sts, 'mweb', webCookieAuth, false, reloadToken, effectiveCtxKey, snapshot);
      if (!players.player?.streamingData) {
        logger.warn(`[SABR] reprobe failed video=${videoId} reason=no_streaming_data`);
        return undefined;
      }
      const info = await this.buildSabrInfo(
        videoId, players.player, players.cpn || '', 'mweb', false, players.playerPoToken, effectiveCtxKey,
        players.playerVisitorData, players.playerClientVersion);
      logger.info(`[SABR] reprobe done video=${videoId} ok=${!!info} `
        + `elapsed=${Date.now() - startedAt}ms`);
      return info;
    } catch (e) {
      logger.warn(`[SABR] reprobe exception video=${videoId}: ${(e as Error).message || e}`);
      return undefined;
    }
  }

  private parseSabrFormats(sd: StreamingData): YoutubeSabrFormatMeta[] {
    const out: YoutubeSabrFormatMeta[] = [];
    const adaptive = sd.adaptiveFormats || [];
    for (const fmt of adaptive) {
      if (!fmt.itag) {
        continue;
      }
      if (fmt.drmFamilies && fmt.drmFamilies.length > 0) {
        continue;
      }
      const mime = fmt.mimeType || '';
      const isAudio = mime.startsWith('audio/');
      const isVideo = mime.startsWith('video/');
      if (!isAudio && !isVideo) {
        continue;
      }
      let codecs: string | undefined = undefined;
      const codecMatch = mime.match(/codecs="([^"]+)"/);
      if (codecMatch) {
        codecs = codecMatch[1];
      }
      const track = fmt.audioTrack;
      const displayName = (track?.displayName || '').trim();
      const trackId = track?.id || '';
      const langPart = trackId.length > 0 ? trackId.split('.')[0] : '';
      const audioLocale = langPart.length > 0 ? langPart.split('-')[0] : undefined;
      // Prefer xtags acont (NewPipe), then isAutoDubbed / displayName; never let
      // audioIsDefault flip a dubbed/auto-dubbed track into original.
      const acont = this.resolveAudioTrackType(fmt, fmt.url || '');
      const isAutoDubbed = track?.isAutoDubbed === true || acont === 'dubbed-auto';
      let isOriginal = false;
      if (isAutoDubbed) {
        isOriginal = false;
      } else if (acont !== undefined) {
        isOriginal = acont === 'original';
      } else if (displayName.length > 0) {
        const lowerName = displayName.toLowerCase();
        isOriginal = lowerName.includes('original')
          || lowerName.includes('default')
          || displayName.includes('yokuqala');
      }
      let initStart: number | undefined = undefined;
      let initEnd: number | undefined = undefined;
      if (fmt.initRange?.start !== undefined) {
        initStart = this.parseIntSafe(fmt.initRange.start);
      }
      if (fmt.initRange?.end !== undefined) {
        initEnd = this.parseIntSafe(fmt.initRange.end);
      }
      if (fmt.indexRange?.end !== undefined) {
        const indexEnd = this.parseIntSafe(fmt.indexRange.end);
        if (indexEnd !== undefined && (initEnd === undefined || indexEnd > initEnd)) {
          initEnd = indexEnd;
        }
      }
      const contentLength = fmt.contentLength
        ? this.parseIntSafe(fmt.contentLength)
        : undefined;
      const approxDurationMs = fmt.approxDurationMs
        ? this.parseIntSafe(fmt.approxDurationMs)
        : undefined;
      const targetDurationSec = fmt.targetDurationSec !== undefined
        ? this.parseIntSafe(String(fmt.targetDurationSec))
        : undefined;
      const itagItem = ItagItem.isSupported(fmt.itag) ? ItagItem.getItag(fmt.itag) : undefined;
      const hdr = this.resolveHdrInfo(fmt, codecs || '', itagItem);
      const meta: YoutubeSabrFormatMeta = {
        itag: fmt.itag,
        mimeType: mime,
        bitrate: fmt.bitrate ?? fmt.averageBitrate,
        width: fmt.width,
        height: fmt.height,
        lastModified: fmt.lastModified,
        xtags: fmt.xtags,
        isAudio: isAudio,
        isVideo: isVideo && !isAudio,
        qualityLabel: this.resolveQualityLabel(fmt, itagItem, hdr.isHdr),
        codecs: codecs,
        audioTrackId: trackId || undefined,
        // Prefer raw YouTube displayName; else raw track id — no synthesized labels.
        audioTrackName: displayName.length > 0 ? displayName : (trackId || undefined),
        audioTrackType: acont,
        isOriginalAudio: isOriginal,
        isAutoDubbed: isAutoDubbed,
        initializationUrl: fmt.url,
        initRangeStart: initStart,
        initRangeEnd: initEnd,
        contentLength: contentLength,
        approxDurationMs: approxDurationMs,
        targetDurationSec: targetDurationSec,
        // PipePipe parseSabrFormats: formatData.getBoolean("isDrc", false).
        drc: fmt.isDrc === true,
        isHdr: hdr.isHdr,
        colorTransfer: hdr.colorTransfer
      };
      out.push(meta);
    }
    return out;
  }

  private checkAggregatedErrors(players: InnertubePlayerResult): void {
    const hasAnyPlayer = !!players.player;
    const hasAnyStream = this.cachedAudioStreams.length > 0
      || this.cachedVideoOnlyStreams.length > 0
      || this.cachedVideoStreams.length > 0;
    if (hasAnyPlayer || hasAnyStream || this.errors.length === 0) {
      return;
    }
    const parts: string[] = [];
    for (const item of this.errors) {
      const msg = item.error?.message || String(item.error);
      parts.push(`${item.source}: ${msg}`);
    }
    throw new ContentNotSupportedException(
      `Stream player failed to return streams. ${parts.join(' | ')}`
    );
  }

  /**
   * Extract video streams — PipePipe onFetchPage shape:
   * STS (latest-player primary) → parallel meta + next + stream player → ensureStreams.
   * No watch HTML on critical path; no stream-player pre-fire/retry.
   */
  async extractVideoStreams(videoId: string, hooks?: PlaybackExtractionHooks): Promise<VideoInfo> {
    return this.extractVideoStreamsAttempt(videoId, hooks, false);
  }

  private async extractVideoStreamsAttempt(
    videoId: string,
    hooks: PlaybackExtractionHooks | undefined,
    forceFreshPlayerMetadata: boolean
  ): Promise<VideoInfo> {
    const criticalStartedAt = Date.now();
    const attemptId = hooks?.attemptId || videoId;
    logger.info(`Extracting video streams for: ${videoId}`);
    this.errors = [];
    this.mwebHlsManifestUrl = '';

    // Capture ONE immutable auth/credential snapshot for this extraction
    // (also applies the per-state default client). Everything below — /player
    // headers, visitorData, PoToken and SABR bootstrap — stays on this snapshot
    // even if the user toggles auth/endpoint while the request is in flight.
    const authSnapshot = captureCurrentPlaybackAuthSnapshot();
    this.activeAuthSnapshot = authSnapshot;
    const authContextKey = authSnapshot.contextKey;
    const webCookieAuth = authSnapshot.hasWebAuth;
    const hasOauth = authSnapshot.hasTvAuth && !authSnapshot.hasWebAuth;
    const selectedClient = YoutubePlayerClientConfig.getYoutubePlayerClient();
    logger.info(`[STREAM] selectedClient=${selectedClient} webCookieAuth=${webCookieAuth} `
      + `oauthOnly=${hasOauth} ctx=${authContextKey}`);

    // Stream process cache disabled: always re-hit stream /player (align with fresh extract).
    this.cachedAudioStreams = [];
    this.cachedVideoStreams = [];
    this.cachedVideoOnlyStreams = [];

    if (forceFreshPlayerMetadata) {
      YouTubeExtractor.cachedSignatureTimestamp = undefined;
      YouTubeExtractor.cachedPlayerId = undefined;
      this.decoderPlayerId = null;
      this.decoderPlayerJsUrl = null;
      PipePipeApiDecoder.invalidatePlayerMetadata();
      logger.warn(`[STARTUP] attempt=${attemptId} stage=player_metadata_refresh mode=forced_watch`);
    }

    // The app-level cipher prewarm populates PipePipeApiDecoder. Do not compete
    // with the stream request using another watch HTML fetch when that cache is usable.
    const prewarmedMetadata = PipePipeApiDecoder.peekCachedMetadata();
    const hasCachedSts = !forceFreshPlayerMetadata && (
      this.isUsableStsForCurrentCipher(
        YouTubeExtractor.cachedSignatureTimestamp, YouTubeExtractor.cachedPlayerId)
      || this.isUsableStsForCurrentCipher(
        prewarmedMetadata?.signatureTimestamp, prewarmedMetadata?.playerId));
    const watchPagePromise: Promise<string> | undefined = hasCachedSts
      ? undefined : this.fetchWatchPage(videoId);
    const localCipherPromise: Promise<boolean> = watchPagePromise
      ? watchPagePromise.then((html: string) => {
        this.extractPlayerMetadata(html);
        return this.localCipherPreparePromise ?? Promise.resolve(false);
      }).then((prepared: boolean) => prepared).catch((e: Error) => {
        logger.warn(`[CipherRoute] route=LOCAL_JSVM stage=watch_prepare_failed video=${videoId}`, e);
        return false;
      })
      : Promise.resolve(true);

    // STS (latest-player) + WEB clientVersion (sw.js) before parallel trio — independent.
    const stsStartedAt = Date.now();
    const stsPromise = this.resolveSignatureTimestamp(videoId, watchPagePromise, attemptId).then((value: number | undefined) => {
      logger.info(`[TIMING] video=${videoId} stage=STS elapsed=${Date.now() - stsStartedAt}ms`);
      return value;
    });
    const versionStartedAt = Date.now();
    const versionPromise = this.ensureWebClientVersion().then((value: string) => {
      logger.info(`[TIMING] video=${videoId} stage=clientVersion elapsed=${Date.now() - versionStartedAt}ms`);
      return value;
    });
    const enrichmentStartedAt = Date.now();
    const webMetaPromise = versionPromise.then(() => {
      const startedAt = Date.now();
      return this.fetchWebMetadataPlayerResponse(videoId, authSnapshot).then((value: PlayerResponse | undefined) => {
        logger.info(`[TIMING] video=${videoId} stage=metadata elapsed=${Date.now() - startedAt}ms`);
        return value;
      });
    }).catch((e: Error) => {
      logger.warn(`[META] background fetch failed video=${videoId}: ${e.message || e}`);
      return undefined;
    });
    const nextPromise = versionPromise.then(() => {
      const startedAt = Date.now();
      return this.fetchNextResponse(videoId).then((value: NextResponse | null) => {
        logger.info(`[TIMING] video=${videoId} stage=next elapsed=${Date.now() - startedAt}ms`);
        return value;
      });
    }).catch((e: Error) => {
      logger.warn(`[NEXT] background fetch failed video=${videoId}: ${e.message || e}`);
      return null;
    });
    const enrichmentTask: PlaybackEnrichmentTask = {
      webMetaPromise: webMetaPromise,
      nextPromise: nextPromise,
      startedAt: enrichmentStartedAt
    };
    const enrichmentKey = `${authContextKey}|${videoId}`;
    this.playbackEnrichmentTasks.set(enrichmentKey, enrichmentTask);
    setTimeout(() => {
      if (this.playbackEnrichmentTasks.get(enrichmentKey) === enrichmentTask) {
        this.playbackEnrichmentTasks.delete(enrichmentKey);
      }
    }, 120000);

    const sts = await stsPromise;
    if (sts === undefined || sts <= 0) {
      throw new ExtractionException('signatureTimestamp unavailable (latest-player / cache failed)');
    }

    // Start mweb immediately with the cached/hardcoded version. Dynamic version
    // resolution continues beside it and is used only for a bounded recovery retry.
    const initialMwebVersion = WebClientVersionResolver.getCachedOrHardcoded();
    logger.info(`[STARTUP] attempt=${attemptId} stage=client_version source=`
      + `${WebClientVersionResolver.getCachedOrHardcodedSource()} version=${initialMwebVersion}`);
    const streamStartedAt = Date.now();
    // Dual auth rails: Cookie+SAPISIDHASH on any client (PipePipe); OAuth-only
    // sessions get Bearer on tv_downgraded directly (SmartTube). If TV Bearer
    // wasn't used on the primary request (e.g. dual-rail Web cookies failed or
    // a non-TV client hit an auth/age gate), retry tv_downgraded with Bearer.
    // webCookieAuth/hasOauth/hasTvPlaybackAuth honor useAuthForPlayback.
    const hasTvPlaybackAuth = authSnapshot.hasTvAuth;
    const tvBearerAuth = selectedClient === 'tv_downgraded' && (hasOauth || (hasTvPlaybackAuth && !webCookieAuth));
    let innertubePlayers = await this.fetchSelectedStreamPlayer(
      videoId, sts, selectedClient, webCookieAuth, tvBearerAuth, undefined, authContextKey, authSnapshot);
    if (selectedClient === 'mweb' && !innertubePlayers.player?.streamingData) {
      const resolvedVersion = await versionPromise;
      if (resolvedVersion !== initialMwebVersion) {
        logger.warn(`[STREAM] retry mweb with resolved clientVersion=${resolvedVersion}`);
        innertubePlayers = await this.fetchSelectedStreamPlayer(
          videoId, sts, selectedClient, webCookieAuth, tvBearerAuth, undefined, authContextKey, authSnapshot);
      }
    }
    // Restricted / LOGIN_REQUIRED / AGE_VERIFICATION_REQUIRED: retry TVHTML5 + Bearer
    // whenever TV OAuth is enabled for playback and Bearer wasn't already attempted.
    const playStatus = innertubePlayers.player?.playabilityStatus?.status?.toUpperCase() || '';
    if (hasTvPlaybackAuth && !tvBearerAuth && (playStatus === 'LOGIN_REQUIRED' || playStatus === 'UNPLAYABLE'
      || playStatus === 'AGE_VERIFICATION_REQUIRED' || playStatus === 'AGE_CHECK_REQUIRED'
      || !innertubePlayers.player?.streamingData)) {
      logger.warn(`[STREAM] tv oauth fallback status=${playStatus || 'empty'} (client=${selectedClient}) → tv_downgraded+Bearer`);
      const tvPlayers = await this.fetchSelectedStreamPlayer(
        videoId, sts, 'tv_downgraded', false, true, undefined, authContextKey, authSnapshot);
      if (tvPlayers.player?.streamingData) {
        innertubePlayers = tvPlayers;
      }
    }
    if (!innertubePlayers.player) {
      if (!forceFreshPlayerMetadata) {
        logger.warn(`[STARTUP] attempt=${attemptId} stage=stream_player_retry reason=empty_response`);
        this.playbackEnrichmentTasks.delete(enrichmentKey);
        return this.extractVideoStreamsAttempt(videoId, hooks, true);
      }
      throw new ExtractionException('stream player returned no playerResponse after metadata refresh');
    }
    const usedClient = innertubePlayers.sourceClient || selectedClient;
    logger.info(`[TIMING] video=${videoId} stage=streamPlayer client=${usedClient} `
      + `webCookieAuth=${webCookieAuth} elapsed=${Date.now() - streamStartedAt}ms`);
    logger.info(`[STARTUP] attempt=${attemptId} stage=stream_player client=${usedClient} `
      + `elapsed=${Date.now() - streamStartedAt}ms`);

    // Stream-player metadata is sufficient for ordinary startup. TV downgraded
    // responses can expose only videoDetails.isLiveContent, while the definitive
    // isLiveNow flag remains in the WEB metadata response. Resolve that ambiguity
    // here so a current live is not accidentally sent through the DASH/SIDX path.
    let metaBase: PlayerResponse = innertubePlayers.player
      ?? ({ videoDetails: { videoId: videoId } } as PlayerResponse);
    const streamPr = innertubePlayers.player;
    // usedClient reflects oauth TV fallback when it won.
    let isLive = this.resolveIsLive(metaBase, streamPr);
    const isPossibleTvLive = (usedClient === 'tv_downgraded' || usedClient === 'tv_samsung')
      && streamPr?.videoDetails?.isLiveContent === true;
    // PipePipe: the anonymous MWEB HLS helper only fires when the selected
    // client's response has no hlsManifestUrl of its own (visionos live
    // responses already carry one — an extra /player RTT would be wasted).
    const hlsRecoveryPromise = (isLive || isPossibleTvLive)
      && !innertubePlayers.player?.streamingData?.hlsManifestUrl
      ? ConfiguredPlayerClient.fetchMwebHlsOnly({
        videoId: videoId,
        hl: this.hl,
        gl: this.gl,
        visitorData: YoutubeJavaScriptPlayerManager.getSessionVisitorData(
          undefined, authContextKey) || undefined,
        signatureTimestamp: sts,
        authContextKey: authContextKey,
        authSnapshot: authSnapshot
      }, this.client, false).catch((e: Error) => {
        logger.warn(`[STREAM] MWEB HLS helper failed: ${e.message || e}`);
        return undefined;
      })
      : Promise.resolve(undefined);

    if (!isLive && isPossibleTvLive) {
      const liveMetaStartedAt = Date.now();
      const webMeta = await webMetaPromise;
      if (webMeta) {
        metaBase = webMeta;
        isLive = this.resolveIsLive(webMeta, streamPr);
      }
      logger.info(`[TIMING] video=${videoId} stage=liveClassification isLive=${isLive} `
        + `elapsed=${Date.now() - liveMetaStartedAt}ms`);
    }

    const streamingData = streamPr?.streamingData;
    const willUseSabr = usedClient === 'mweb' && !isLive
      && !!streamingData?.serverAbrStreamingUrl;
    const hasDirectDash = !willUseSabr && !!streamingData?.adaptiveFormats?.some(
      (format: Format) => !!(format.url || format.signatureCipher || format.cipher));
    if (hooks?.onStreamingContext) {
      hooks.onStreamingContext({
        videoId: videoId,
        visitorData: YoutubeJavaScriptPlayerManager.getSessionVisitorData(
          streamPr?.responseContext?.visitorData, authContextKey) || '',
        hasDirectDash: hasDirectDash,
        deliveryMethod: willUseSabr ? 'SABR' : (isLive ? 'HLS' : 'DASH'),
        attemptId: hooks.attemptId || ''
      });
    }

    const videoInfo = this.extractMetadata(videoId, metaBase);
    this.fillMissingIdentityFromPlayer(videoInfo, innertubePlayers.player);
    videoInfo.playerResponse = metaBase;
    videoInfo.authContextKey = authContextKey;

    const hasConfiguredHls = !!(streamPr?.streamingData?.hlsManifestUrl);
    if ((isLive && (usedClient === 'tv_downgraded' || usedClient === 'tv_samsung'
      || (usedClient === 'web_safari' && !hasConfiguredHls))) || isPossibleTvLive) {
      const hls = await hlsRecoveryPromise;
      if (hls) {
        this.mwebHlsManifestUrl = hls;
        logger.info(`[STREAM] recovered anonymous MWEB hlsManifestUrl len=${hls.length}`);
      }
    }
    // Deliberately do not await Player JS preparation here. deobfuscateBatch only invokes
    // JSVM in READY state and otherwise routes this batch through PipePipe.
    localCipherPromise.then((ready: boolean) => {
      logger.info(`[CipherRoute] stage=background_validation video=${videoId} ready=${ready}`);
    }).catch((e: Error) => {
      logger.warn(`[CipherRoute] stage=background_validation_failed video=${videoId}`, e);
    });
    const streamBuildStartedAt = Date.now();
    try {
      await this.buildAndCacheStreams(videoId, innertubePlayers, metaBase);
    } catch (e) {
      if (!forceFreshPlayerMetadata && this.shouldRetryWithFreshPlayerMetadata(e as Error)) {
        logger.warn(`[STARTUP] attempt=${attemptId} stage=url_decode_retry reason=stale_player_metadata`);
        this.playbackEnrichmentTasks.delete(enrichmentKey);
        return this.extractVideoStreamsAttempt(videoId, hooks, true);
      }
      throw e as Error;
    }
    logger.info(`[TIMING] video=${videoId} stage=urlDecodeBuild elapsed=${Date.now() - streamBuildStartedAt}ms`);
    logger.info(`[STARTUP] attempt=${attemptId} stage=url_decode `
      + `elapsed=${Date.now() - streamBuildStartedAt}ms`);

    videoInfo.streams = [
      ...this.cachedAudioStreams,
      ...this.cachedVideoStreams,
      ...this.cachedVideoOnlyStreams,
    ];

    let captionsSource: PlayerResponse = metaBase;
    if (this.cachedInnertubePlayers) {
      const bestPr = this.selectBestPlayerResponse(videoId, metaBase, this.cachedInnertubePlayers);
      const bestTracks = this.extractSubtitleTracks(bestPr);
      if (bestTracks.length > 0) {
        videoInfo.subtitleTracks = bestTracks;
        captionsSource = bestPr;
      } else {
        videoInfo.subtitleTracks = this.extractSubtitleTracks(metaBase);
      }
    } else {
      videoInfo.subtitleTracks = this.extractSubtitleTracks(metaBase);
    }
    videoInfo.playerResponse = captionsSource;
    if (!videoInfo.storyboard && captionsSource !== metaBase) {
      const sbFromBest = this.extractStoryboardFromPlayerResponse(captionsSource, videoInfo.lengthSeconds ?? 0);
      if (sbFromBest.spec && !videoInfo.storyboardSpec) {
        videoInfo.storyboardSpec = sbFromBest.spec;
      }
      if (sbFromBest.info) {
        videoInfo.storyboard = sbFromBest.info;
      }
    }
    const defaultIdx = videoInfo.subtitleTracks.findIndex((t: SubtitleTrack): boolean => t.isDefault);
    videoInfo.defaultCaptionTrackIndex = defaultIdx >= 0 ? defaultIdx : undefined;
    logger.info(`[SUBTITLE_EXTRACT] final tracks=${videoInfo.subtitleTracks.length} defaultIdx=${videoInfo.defaultCaptionTrackIndex ?? -1}`);

    const hlsRaw = this.getHlsManifestUrlFromStreamingData();
    if (hlsRaw) {
      videoInfo.hlsUrl = await this.deobfuscateManifestUrl(hlsRaw);
    }
    videoInfo.dashMpdUrl = undefined;

    logger.info(`[TIMING] video=${videoId} stage=criticalExtractComplete client=${usedClient} `
      + `webCookieAuth=${webCookieAuth} elapsed=${Date.now() - criticalStartedAt}ms streams=${videoInfo.streams.length}`);

    return videoInfo;
  }

  /**
   * Standard 5-digit STS works with both local JSVM and the remote PipePipe API.
   * An 8-digit `tcl` STS ONLY matches the local `_tcl.vflset` JSVM — pairing it
   * with the remote 5-digit PipePipe decoder produces a syntactically valid but
   * wrong `n` that googlevideo rejects with HTTP 403.
   */
  private isUsableStsForCurrentCipher(sts?: number, playerId?: string): boolean {
    if (!sts || sts <= 0) {
      return false;
    }
    if (!YoutubeJavaScriptPlayerManager.isExtendedStsFamily(sts)) {
      return true;
    }
    return !!playerId && YoutubeJavaScriptPlayerManager.isLocalReady(playerId);
  }

  /**
   * STS: process cache → watch HTML (fast, ~700ms) → remote latest-player (15s timeout fallback).
   */
  private async resolveSignatureTimestamp(
    videoId: string,
    watchPagePromise?: Promise<string>,
    attemptId: string = videoId
  ): Promise<number | undefined> {
    if (YouTubeExtractor.cachedSignatureTimestamp
      && YouTubeExtractor.cachedSignatureTimestamp > 0) {
      if (this.isUsableStsForCurrentCipher(
        YouTubeExtractor.cachedSignatureTimestamp, YouTubeExtractor.cachedPlayerId)) {
        if (YouTubeExtractor.cachedPlayerId) {
          this.decoderPlayerId = YouTubeExtractor.cachedPlayerId;
        }
        logger.info(`[STARTUP] attempt=${attemptId} stage=sts source=extractor_cache`);
        return YouTubeExtractor.cachedSignatureTimestamp;
      }
      logger.warn(`[STREAM] dropping 8-digit tcl STS=${YouTubeExtractor.cachedSignatureTimestamp} `
        + `player=${YouTubeExtractor.cachedPlayerId || '(none)'} `
        + `localState=${YouTubeExtractor.cachedPlayerId
          ? YoutubeJavaScriptPlayerManager.getLocalState(YouTubeExtractor.cachedPlayerId) : 'NONE'} `
        + '— incompatible with 5-digit remote decoder');
      if (PipePipeApiDecoder.peekCachedMetadata()?.signatureTimestamp === YouTubeExtractor.cachedSignatureTimestamp) {
        PipePipeApiDecoder.invalidatePlayerMetadata();
      }
      YouTubeExtractor.cachedSignatureTimestamp = undefined;
      YouTubeExtractor.cachedPlayerId = undefined;
      this.decoderPlayerId = null;
    }
    const prewarmed = PipePipeApiDecoder.peekCachedMetadata();
    if (prewarmed && prewarmed.signatureTimestamp > 0) {
      if (this.isUsableStsForCurrentCipher(prewarmed.signatureTimestamp, prewarmed.playerId)) {
        YouTubeExtractor.cachedSignatureTimestamp = prewarmed.signatureTimestamp;
        YouTubeExtractor.cachedPlayerId = prewarmed.playerId;
        this.decoderPlayerId = prewarmed.playerId;
        logger.info(`[STREAM] STS from prewarm cache: ${prewarmed.signatureTimestamp}`);
        logger.info(`[STARTUP] attempt=${attemptId} stage=sts source=decoder_cache`);
        return prewarmed.signatureTimestamp;
      }
      logger.warn(`[STREAM] dropping prewarm 8-digit tcl STS=${prewarmed.signatureTimestamp} `
        + `player=${prewarmed.playerId || '(none)'} `
        + `localState=${prewarmed.playerId
          ? YoutubeJavaScriptPlayerManager.getLocalState(prewarmed.playerId) : 'NONE'}`);
      PipePipeApiDecoder.invalidatePlayerMetadata();
    }
    // 1. Local watch HTML is the fast happy-path (already fetched in parallel).
    try {
      const html = await (watchPagePromise ?? this.fetchWatchPage(videoId));
      const localMeta = this.extractPlayerMetadata(html);
      if (localMeta !== undefined && localMeta > 0) {
        if (!YoutubeJavaScriptPlayerManager.isExtendedStsFamily(localMeta)) {
          YouTubeExtractor.cachedSignatureTimestamp = localMeta;
          logger.info(`[STREAM] STS from watch HTML: ${localMeta}`);
          logger.info(`[STARTUP] attempt=${attemptId} stage=sts source=watch_html`);
          return localMeta;
        }
        // 8-digit `tcl` STS: confirm local JSVM actually prepared before sending
        // it on /player; otherwise fall through to remote 5-digit latest-player.
        const pid = this.decoderPlayerId || '';
        const localOk = YoutubeJavaScriptPlayerManager.isLocalReady(pid)
          || (this.localCipherPreparePromise ? await this.localCipherPreparePromise : false);
        if (localOk && YoutubeJavaScriptPlayerManager.isLocalReady(pid)) {
          YouTubeExtractor.cachedSignatureTimestamp = localMeta;
          YouTubeExtractor.cachedPlayerId = pid;
          PipePipeApiDecoder.setLocalMetadata({ playerId: pid, signatureTimestamp: localMeta });
          logger.info(`[STREAM] STS from watch HTML (tcl local ready): ${localMeta} player=${pid}`);
          logger.info(`[STARTUP] attempt=${attemptId} stage=sts source=watch_html_tcl`);
          return localMeta;
        }
        logger.warn(`[STREAM] watch HTML returned 8-digit tcl STS=${localMeta} player=${pid || '(none)'} `
          + `but local JSVM is ${pid ? YoutubeJavaScriptPlayerManager.getLocalState(pid) : 'NONE'} `
          + '— falling back to remote 5-digit latest-player');
        this.decoderPlayerId = null;
      }
    } catch (e) {
      logger.warn('[STREAM] watch HTML STS failed:', e);
    }
    // 2. Remote latest-player fallback (slow / flaky API).
    try {
      const remote = await PipePipeApiDecoder.getLatestPlayer();
      if (remote.signatureTimestamp > 0) {
        YouTubeExtractor.cachedSignatureTimestamp = remote.signatureTimestamp;
        YouTubeExtractor.cachedPlayerId = remote.playerId;
        this.decoderPlayerId = remote.playerId;
        logger.info(`[STREAM] STS from latest-player: ${remote.signatureTimestamp} player=${remote.playerId}`);
        logger.info(`[STARTUP] attempt=${attemptId} stage=sts source=latest_player`);
        return remote.signatureTimestamp;
      }
    } catch (e) {
      logger.warn('[STREAM] latest-player STS failed:', e);
    }
    return YouTubeExtractor.cachedSignatureTimestamp;
  }

  private shouldRetryWithFreshPlayerMetadata(error: Error): boolean {
    return error instanceof StreamDeobfuscationException
      || error instanceof NoPlayableStreamsException;
  }

  async fetchPlaybackExtras(videoId: string, playerResponse?: PlayerResponse,
    authSnapshot?: PlaybackAuthSnapshot): Promise<VideoInfo> {
    logger.info(`Fetching playback extras for: ${videoId}`);
    const startedAt = Date.now();
    const snapshot = authSnapshot || this.activeAuthSnapshot;
    const taskKey = `${snapshot?.contextKey || ''}|${videoId}`;
    const task = this.playbackEnrichmentTasks.get(taskKey);
    const webMetaPromise = task?.webMetaPromise
      ?? this.fetchWebMetadataPlayerResponse(videoId, snapshot).catch(() => undefined);
    const nextPromise = task?.nextPromise
      ?? this.fetchNextResponse(videoId).catch(() => null);
    const settled = await Promise.allSettled([
      webMetaPromise,
      nextPromise,
      this.fetchDislikeCount(videoId)
    ]);
    this.playbackEnrichmentTasks.delete(taskKey);

    const webMeta = settled[0].status === 'fulfilled'
      ? settled[0].value as PlayerResponse | undefined : undefined;
    const nextResponse = settled[1].status === 'fulfilled'
      ? settled[1].value as NextResponse | null : null;
    const dislikeCount = settled[2].status === 'fulfilled'
      ? settled[2].value as number : -1;
    const baseInfo = webMeta ? this.extractMetadata(videoId, webMeta) : new VideoInfo(videoId);
    baseInfo.playerResponse = webMeta ?? playerResponse;
    const fallbackDurationSec = baseInfo.lengthSeconds
      ?? this.parseIntSafe(playerResponse?.videoDetails?.lengthSeconds)
      ?? this.parseIntSafe(playerResponse?.microformat?.playerMicroformatRenderer?.lengthSeconds)
      ?? 0;
    if (!baseInfo.storyboard) {
      if (baseInfo.storyboardSpec && fallbackDurationSec > 0) {
        const isLiveSb = !webMeta?.storyboards?.playerStoryboardSpecRenderer?.spec
          && !!webMeta?.storyboards?.playerLiveStoryboardSpecRenderer?.spec;
        baseInfo.storyboard = parseStoryboardSpec(baseInfo.storyboardSpec, fallbackDurationSec, isLiveSb);
      } else if (playerResponse?.storyboards) {
        const sbFromFallback = this.extractStoryboardFromPlayerResponse(playerResponse, fallbackDurationSec);
        if (sbFromFallback.spec && !baseInfo.storyboardSpec) {
          baseInfo.storyboardSpec = sbFromFallback.spec;
        }
        baseInfo.storyboard = sbFromFallback.info;
      }
    }
    if (dislikeCount >= 0) {
      baseInfo.dislikeCount = dislikeCount;
    }

    if (nextResponse) {
      this.enrichFromNextResponse(baseInfo, nextResponse, webMeta ?? playerResponse);
    }

    logger.info(`[TIMING] video=${videoId} stage=backgroundEnrichment elapsed=${Date.now() - startedAt}ms totalSinceStart=${task ? Date.now() - task.startedAt : -1}ms`);

    return baseInfo;
  }

  /**
   * Resolve audio track type (acont) for DASH adaptive formats.
   * Priority matches NewPipeExtractor: format.xtags protobuf → URL xtags →
   * audioTrack.isAutoDubbed / displayName heuristics.
   * Values: original | dubbed | dubbed-auto | descriptive | secondary.
   */
  private resolveAudioTrackType(formatData: Format, streamUrl: string): string | undefined {
    const fromXtags = this.extractAudioTrackTypeFromXtags(formatData.xtags);
    if (fromXtags) {
      return fromXtags;
    }
    const fromUrl = this.extractAudioTrackTypeFromUrl(streamUrl);
    if (fromUrl) {
      return fromUrl;
    }
    const track = formatData.audioTrack;
    if (!track) {
      return undefined;
    }
    if (track.isAutoDubbed === true) {
      return 'dubbed-auto';
    }
    const displayName = (track.displayName || '').toLowerCase();
    if (displayName.indexOf('original') >= 0
      || displayName.indexOf('default') >= 0
      || displayName.indexOf('yokuqala') >= 0) {
      return 'original';
    }
    return undefined;
  }

  /**
   * NewPipe-compatible xtags parse: base64url protobuf XTags { repeated { key, value } }.
   * Example payload: acont=original, lang=en-US.
   */
  private extractAudioTrackTypeFromXtags(xtags: string | undefined): string | undefined {
    if (!xtags || xtags.length === 0) {
      return undefined;
    }
    try {
      const bytes = decodeBase64ToBytes(xtags);
      if (!bytes || bytes.length === 0) {
        return undefined;
      }
      const acont = this.readXtagsAcont(bytes);
      return this.normalizeAudioTrackType(acont);
    } catch (_e) {
      return undefined;
    }
  }

  private extractAudioTrackTypeFromUrl(url: string): string | undefined {
    if (!url || url.length === 0) {
      return undefined;
    }
    // Query form used by some clients: xtags=...audio_track_type%3Doriginal...
    const encoded = url.match(/[?&]xtags=[^&]*audio_track_type%3D([^%&]+)/i);
    if (encoded) {
      try {
        return this.normalizeAudioTrackType(decodeURIComponent(encoded[1]));
      } catch (_e) {
        return this.normalizeAudioTrackType(encoded[1]);
      }
    }
    // Path/query form similar to HLS: xtags=acont=original:lang=en
    try {
      const decoded = decodeURIComponent(url);
      const matcher = /[?&/]xtags=([^&]+)/i.exec(decoded);
      if (matcher) {
        const payload = matcher[1];
        // Base64 protobuf blob in the URL.
        if (payload.indexOf('=') < 0 || payload.indexOf('acont') < 0) {
          const fromB64 = this.extractAudioTrackTypeFromXtags(payload.split('/')[0]);
          if (fromB64) {
            return fromB64;
          }
        }
        for (const part of payload.split(/[:&,]/)) {
          const eq = part.indexOf('=');
          if (eq <= 0) {
            continue;
          }
          const key = part.substring(0, eq).toLowerCase();
          const value = part.substring(eq + 1);
          if (key === 'acont' || key === 'audio_track_type') {
            return this.normalizeAudioTrackType(value);
          }
        }
      }
    } catch (_e) {
      // ignore malformed URLs
    }
    return undefined;
  }

  private normalizeAudioTrackType(raw: string | undefined): string | undefined {
    if (!raw) {
      return undefined;
    }
    const value = raw.trim().toLowerCase();
    return value.length > 0 ? value : undefined;
  }

  /** Walk XTags protobuf bytes and return value for key "acont". */
  private readXtagsAcont(bytes: Uint8Array): string | undefined {
    let offset = 0;
    while (offset < bytes.length) {
      const tag = bytes[offset++];
      const fieldNumber = tag >> 3;
      const wireType = tag & 0x7;
      if (wireType === 2) {
        const lenResult = readProtoVarint(bytes, offset);
        if (!lenResult) {
          return undefined;
        }
        offset = lenResult.next;
        const len = lenResult.value;
        if (offset + len > bytes.length) {
          return undefined;
        }
        if (fieldNumber === 1) {
          // Nested KeyValuePair
          const pair = this.readXtagsKeyValuePair(bytes.subarray(offset, offset + len));
          if (pair && pair.key === 'acont' && pair.value) {
            return pair.value;
          }
        }
        offset += len;
      } else if (wireType === 0) {
        const skip = readProtoVarint(bytes, offset);
        if (!skip) {
          return undefined;
        }
        offset = skip.next;
      } else {
        return undefined;
      }
    }
    return undefined;
  }

  private readXtagsKeyValuePair(bytes: Uint8Array): XtagsKeyValue | undefined {
    let key = '';
    let value = '';
    let offset = 0;
    while (offset < bytes.length) {
      const tag = bytes[offset++];
      const fieldNumber = tag >> 3;
      const wireType = tag & 0x7;
      if (wireType !== 2) {
        // Only string fields expected.
        if (wireType === 0) {
          const skip = readProtoVarint(bytes, offset);
          if (!skip) {
            return undefined;
          }
          offset = skip.next;
          continue;
        }
        return undefined;
      }
      const lenResult = readProtoVarint(bytes, offset);
      if (!lenResult) {
        return undefined;
      }
      offset = lenResult.next;
      const len = lenResult.value;
      if (offset + len > bytes.length) {
        return undefined;
      }
      let text = '';
      for (let i = 0; i < len; i++) {
        text += String.fromCharCode(bytes[offset + i]);
      }
      offset += len;
      if (fieldNumber === 1) {
        key = text;
      } else if (fieldNumber === 2) {
        value = text;
      }
    }
    if (key.length === 0) {
      return undefined;
    }
    return new XtagsKeyValue(key, value);
  }

  private parseCipherParams(cipherText: string): Map<string, string> {
    const normalized = cipherText.replace(/\\u0026/g, '&');
    const params = new Map<string, string>();
    for (const pair of normalized.split('&')) {
      const eqIdx = pair.indexOf('=');
      if (eqIdx > 0) {
        params.set(decodeURIComponent(pair.substring(0, eqIdx)),
          decodeURIComponent(pair.substring(eqIdx + 1)));
      }
    }
    return params;
  }

  private extractSigFromCipher(cipherText: string): string | null {
    return this.parseCipherParams(cipherText).get('s') || null;
  }

  private extractUrlFromCipher(cipherText: string): string | null {
    return this.parseCipherParams(cipherText).get('url') || null;
  }

  private extractSpFromCipher(cipherText: string): string {
    return this.parseCipherParams(cipherText).get('sp') || 'signature';
  }

  clearCache(): void {
    this.cachedAudioStreams = [];
    this.cachedVideoStreams = [];
    this.cachedVideoOnlyStreams = [];
    this.cachedManifestNResult = null;
    this.decoderPlayerId = null;
    this.decoderPlayerJsUrl = null;
    this.localCipherPreparePromise = null;
    this.cachedInnertubePlayers = undefined;
    this.configuredStreamingData = undefined;
    this.configuredCpn = undefined;
    this.configuredSourceClient = undefined;
    this.mwebHlsManifestUrl = '';
    this.playbackEnrichmentTasks.clear();
    // 注意：cachedSignatureTimestamp 是进程级 STS 缓存，不在此清空，复用提速
    logger.debug('Cache cleared');
  }

  private hasDirectUrl(streamingData: StreamingData | undefined): boolean {
    if (!streamingData) return false;
    const formats = streamingData.formats || [];
    const adaptive = streamingData.adaptiveFormats || [];
    for (const fmt of [...formats, ...adaptive]) if (fmt.url) return true;
    return false;
  }

  private hasStreamUrls(streamingData: StreamingData | undefined): boolean {
    if (!streamingData) return false;
    const formats = streamingData.formats || [];
    const adaptive = streamingData.adaptiveFormats || [];
    for (const fmt of [...formats, ...adaptive]) if (fmt.url || fmt.signatureCipher || fmt.cipher) return true;
    return false;
  }

  private usableCount(streamingData: StreamingData | undefined): number {
    if (!streamingData) return 0;
    const formats = streamingData.formats || [];
    const adaptive = streamingData.adaptiveFormats || [];
    let count = 0;
    for (const fmt of [...formats, ...adaptive]) if (fmt.url || fmt.signatureCipher || fmt.cipher) count++;
    return count;
  }

  private isTrustworthyPlayerResponse(playerResponse: PlayerResponse | undefined, videoId: string): boolean {
    if (!playerResponse) return false;
    const respVideoId = playerResponse.videoDetails?.videoId;
    return respVideoId === videoId;
  }

  private parseYtcfgValue(html: string, key: string): string | undefined {
    const pattern = new RegExp(`"${key}"\\s*:\\s*"([^"]+)"`);
    const match = html.match(pattern);
    return match ? match[1] : undefined;
  }

  /**
   * Extract ytcfg JSON from HTML — mirrors yt-dlp's extract_ytcfg:
   *   r'ytcfg\.set\s*\(\s*({.+?})\s*\)\s*;'
   * Uses [\s\S] instead of . to match across newlines.
   */
  private parseYtcfgSet(html: string): Record<string, Object> | null {
    const ytcfgRegex = /ytcfg\.set\s*\(\s*(\{[\s\S]+?\})\s*\)\s*;/;
    const match = ytcfgRegex.exec(html);
    if (!match || !match[1]) {
      logger.debug('parseYtcfgSet: no ytcfg.set({...}) match found in HTML');
      return null;
    }
    try {
      const parsed = JSON.parse(match[1]) as Record<string, Object>;
      const keys = Object.keys(parsed);
      logger.debug(`parseYtcfgSet: parsed ${keys.length} ytcfg keys, has STS=${parsed['STS'] !== undefined ? 'Y' : 'N'}, has PLAYER_JS_URL=${parsed['PLAYER_JS_URL'] !== undefined ? 'Y' : 'N'}`);
      return parsed;
    } catch (e) {
      logger.warn('parseYtcfgSet: JSON.parse failed:', e);
      return null;
    }
  }

  /**
   * Extract 8-char hex player ID from a player JS URL.
   * Mirrors yt-dlp's _extract_player_info.
   * Input:  /s/player/abc12345/player_ias.vflset/en_US/base.js
   * Output: "abc12345"
   */
  private extractPlayerIdFromUrl(playerJsUrl: string): string | null {
    const idRegex = /\/s\/player\/([a-fA-F0-9]{8,})\//;
    const match = idRegex.exec(playerJsUrl);
    return match ? match[1] : null;
  }

  private normalizePlayerJsUrl(playerJsUrl: string): string | null {
    let normalized = playerJsUrl.replace(/\\\//g, '/');
    if (normalized.startsWith('//')) normalized = 'https:' + normalized;
    else if (normalized.startsWith('/')) normalized = 'https://www.youtube.com' + normalized;
    if (!normalized.startsWith('https://www.youtube.com/s/player/')) return null;
    return normalized;
  }

  /**
   * Extract player metadata (STS / playerId) from the watch HTML ytcfg, update the
   * process-level cache, and feed the decoder. Synchronous — no network.
   * Split out of fetchInnertubePlayer so the /player call can be fired in parallel
   * with the watch-page fetch when a cached STS is already available.
   * Returns the freshly extracted STS (or undefined if ytcfg lacked it).
   */
  private extractPlayerMetadata(html: string): number | undefined {
    const ytcfg = this.parseYtcfgSet(html);
    let localSts: number | undefined;
    let playerId: string | null = null;

    if (ytcfg) {
      const stsValue = ytcfg['STS'];
      if (typeof stsValue === 'number') {
        localSts = stsValue;
      }
      const playerJsUrl = ytcfg['PLAYER_JS_URL'];
      if (typeof playerJsUrl === 'string') {
        const normalizedUrl = this.normalizePlayerJsUrl(playerJsUrl);
        if (normalizedUrl) {
          playerId = this.extractPlayerIdFromUrl(normalizedUrl);
          this.decoderPlayerJsUrl = normalizedUrl;
        }
      }
    }

    const isExtendedSts = localSts !== undefined
      && YoutubeJavaScriptPlayerManager.isExtendedStsFamily(localSts);

    // 5-digit STS is safe for both local JSVM and remote PipePipe API, so publish
    // immediately for parallel /player calls. 8-digit `tcl` STS must ONLY be cached
    // after local JSVM is confirmed READY (checked by resolveSignatureTimestamp).
    if (localSts !== undefined && !isExtendedSts) {
      YouTubeExtractor.cachedSignatureTimestamp = localSts;
    }

    if (localSts !== undefined || playerId) {
      const meta: PlayerMetadata = {
        playerId: playerId ?? '',
        signatureTimestamp: localSts ?? 0,
      };
      if (!isExtendedSts) {
        PipePipeApiDecoder.setLocalMetadata(meta);
        if (meta.playerId && meta.signatureTimestamp > 0) {
          this.decoderPlayerId = meta.playerId;
          YouTubeExtractor.cachedPlayerId = meta.playerId;
        }
      } else if (meta.playerId) {
        this.decoderPlayerId = meta.playerId;
      }
      if (meta.playerId && this.decoderPlayerJsUrl) {
        this.localCipherPreparePromise = YoutubeJavaScriptPlayerManager.prepareLocalPlayer(
          meta.playerId, this.decoderPlayerJsUrl, this.client, meta.signatureTimestamp);
      }
      logger.info(`[METADATA] local extraction OK: playerId=${meta.playerId || '(missing)'} `
        + `sts=${meta.signatureTimestamp || '(missing)'} extended=${isExtendedSts}`);
    } else {
      logger.warn('[METADATA] ytcfg did not contain STS or PLAYER_JS_URL — decode will use API fallback');
    }

    return localSts;
  }

  /**
   * PipePipe single configured stream /player (www + STS + selected client).
   * @param useWebAuth Cookie+SAPISIDHASH on any client incl. tv_downgraded
   *   (PipePipe addLoggedInHeaders)
   * @param useTvAuth  Bearer on tv_downgraded only (OAuth-only fallback)
   * @param reloadPlaybackToken RELOAD_PLAYER echo token for the mid-playback
   *   re-probe (PipePipe appendReloadPlaybackContext); undefined for every
   *   normal extraction request.
   */
  private async fetchSelectedStreamPlayer(
    videoId: string,
    sts: number | undefined,
    selectedClient: YoutubePlayerClientKey,
    useWebAuth: boolean = false,
    useTvAuth: boolean = false,
    reloadPlaybackToken?: string,
    ctxKey?: string,
    authSnapshot?: PlaybackAuthSnapshot
  ): Promise<InnertubePlayerResult> {
    const empty: InnertubePlayerResult = {
      player: undefined,
      cpn: undefined,
      sourceClient: selectedClient
    };
    const resolvedCtxKey = ctxKey && ctxKey.length > 0
      ? ctxKey : (authSnapshot?.contextKey || currentSabrAuthContextKey());
    logger.info(`[STREAM] fetchSelectedStreamPlayer client=${selectedClient} sts=${sts ?? '(none)'} `
      + `webAuth=${useWebAuth} tvAuth=${useTvAuth} reloadToken=${reloadPlaybackToken ? 'present' : 'absent'} `
      + `ctx=${resolvedCtxKey}`);
    const ctx: ClientFetchContext = {
      videoId: videoId,
      hl: this.hl,
      gl: this.gl,
      // Stage 2: web-like clients carry the pinned session identity; TV stays
      // token-free unless using TV OAuth Bearer (SmartTube carries TV visitorData).
      visitorData: (selectedClient === 'tv_downgraded' || selectedClient === 'tv_samsung')
        ? (useTvAuth
          ? ((authSnapshot?.tvVisitorData || AuthSessionManager.getInstance()?.getTvVisitorData()) || undefined)
          : undefined)
        : YoutubeJavaScriptPlayerManager.getSessionVisitorData(undefined, resolvedCtxKey) || undefined,
      signatureTimestamp: sts,
      reloadPlaybackToken: reloadPlaybackToken,
      authContextKey: resolvedCtxKey,
      authSnapshot: authSnapshot
    };
    try {
      const fetched = await ConfiguredPlayerClient.fetch(
        selectedClient, ctx, this.client, useWebAuth, useTvAuth);
      if (!fetched?.playerResponse) {
        this.errors.push(new ExtractorStageError(selectedClient,
          new Error('stream player returned no playerResponse')));
        return empty;
      }
      return {
        player: fetched.playerResponse,
        cpn: fetched.cpn,
        sourceClient: selectedClient,
        playerPoToken: fetched.playerPoToken,
        playerVisitorData: fetched.playerVisitorData,
        playerClientVersion: fetched.playerClientVersion
      };
    } catch (e) {
      // Typed auth-preparation failures must reach the play orchestrator so it
      // can fall back once to a token-free endpoint instead of being flattened
      // into "no streams".
      if (e instanceof PoTokenUnavailableError) {
        throw new PoTokenUnavailableError(e.message, e.contextKey);
      }
      if (e instanceof AuthContextStaleError) {
        throw new AuthContextStaleError(e.message, e.contextKey);
      }
      this.errors.push(new ExtractorStageError(selectedClient, e as Error));
      logger.warn(`[STREAM] ${selectedClient} fetch error:`, e);
      return empty;
    }
  }

  /**
   * WEB desktop / mweb client version (PipePipe getClientVersion).
   * Process cache via WebClientVersionResolver; sync fallback is hardcoded only.
   */
  private getWebClientVersion(): string {
    return WebClientVersionResolver.getCachedOrHardcoded();
  }

  /** Resolve dynamic WEB version once per process (sw.js → results → hardcoded). */
  private async ensureWebClientVersion(): Promise<string> {
    return await WebClientVersionResolver.getClientVersion(this.client);
  }

  /**
   * PipePipe prepareDesktopJsonBuilder + videoId / contentCheckOk / racyCheckOk.
   * Used by WEB metadata /player and /next.
   */
  private buildDesktopWebPayload(videoId: string): Record<string, Object> {
    const client: Record<string, Object> = {
      'hl': this.hl,
      'gl': this.gl,
      'clientName': ClientsConstants.WEB_CLIENT_NAME,
      'clientVersion': this.getWebClientVersion(),
      'originalUrl': 'https://www.youtube.com',
      'platform': ClientsConstants.DESKTOP_CLIENT_PLATFORM,
      'utcOffsetMinutes': 0
    };
    const request: Record<string, Object> = {
      'internalExperimentFlags': [] as string[],
      'useSsl': true
    };
    const user: Record<string, Object> = {
      'lockedSafetyMode': false
    };
    const context: Record<string, Object> = {
      'client': client,
      'request': request,
      'user': user
    };
    const payload: Record<string, Object> = {
      'context': context,
      'videoId': videoId,
      'contentCheckOk': true,
      'racyCheckOk': true
    };
    return payload;
  }

  /**
   * Headers for WEB desktop Innertube posts (metadata player + next).
   * Aligns with PipePipe addYoutubeHeaders client name/version + Content-Type.
   * Auth is applied separately via postJson(..., withAuth=true) when signed in.
   */
  private webDesktopApiHeaders(): Record<string, string> {
    return {
      'Content-Type': 'application/json',
      'X-YouTube-Client-Name': ClientsConstants.WEB_CLIENT_ID,
      'X-YouTube-Client-Version': this.getWebClientVersion(),
      'Origin': 'https://www.youtube.com',
      'Referer': 'https://www.youtube.com/'
    };
  }

  /** Any playback rail (Cookie/WEB or OAuth/TV) with toggles on. */
  private hasAuthForPlaybackRequests(): boolean {
    const authManager = AuthSessionManager.getInstance();
    return authManager?.hasAuthForPlayback() === true;
  }

  /**
   * WEB-shaped endpoints (/player metadata fields, /next, comments) must only
   * attach Cookie+SAPISIDHASH. OAuth Bearer on WEB clients breaks meta/comments.
   * Public content works anonymously; cookie login can still personalize.
   */
  private shouldAttachWebCookieAuth(): boolean {
    const authManager = AuthSessionManager.getInstance();
    return authManager?.hasWebAuthForPlayback() === true;
  }

  /** OAuth without Cookie → must use TV client + Bearer. */
  private isOauthOnlyPlaybackAuth(): boolean {
    const authManager = AuthSessionManager.getInstance();
    if (!authManager) {
      return false;
    }
    return authManager.hasTvAuthForPlayback() && !authManager.hasWebAuthForPlayback();
  }

  /**
   * PipePipe getWebPlayerResponse:
   * POST youtubei/v1/player?prettyPrint=false
   *   &$fields=microformat,playabilityStatus,storyboards,videoDetails
   * Desktop WEB body; Cookie/SAPISID when logged in.
   * Does NOT return streamingData (fields projection).
   */
  private async fetchWebMetadataPlayerResponse(videoId: string,
    authSnapshot?: PlaybackAuthSnapshot): Promise<PlayerResponse | undefined> {
    const url = `${ClientsConstants.YOUTUBEI_V1_URL}player`
      + `?prettyPrint=false`
      + `&$fields=microformat,playabilityStatus,storyboards,videoDetails`;
    const payload = this.buildDesktopWebPayload(videoId);
    // Never send OAuth Bearer to WEB metadata player (breaks OAuth-only sessions).
    const withAuth = authSnapshot ? authSnapshot.hasWebAuth : this.shouldAttachWebCookieAuth();
    try {
      const resp = await this.client.postJson(
        url,
        payload,
        this.webDesktopApiHeaders(),
        withAuth,
        false,
        authSnapshot
      );
      if (resp.responseCode !== 200 || !resp.result) {
        logger.warn(`[META] WEB metadata player HTTP ${resp.responseCode} webAuth=${withAuth}`);
        return undefined;
      }
      const pr = JSON.parse(resp.result as string) as PlayerResponse;
      logger.info(`[META] WEB metadata player ok status=${pr.playabilityStatus?.status || '(none)'} `
        + `hasMicro=${!!pr.microformat} hasDetails=${!!pr.videoDetails}`);
      return pr;
    } catch (e) {
      if (e instanceof AgeRestrictedContentException) {
        throw e as AgeRestrictedContentException;
      }
      if (e instanceof SignInConfirmNotBotException) {
        throw e as SignInConfirmNotBotException;
      }
      if (e instanceof ExtractionException) {
        throw e as ExtractionException;
      }
      logger.warn('[META] fetchWebMetadataPlayerResponse failed:', e);
      return undefined;
    }
  }

  /**
   * 获取 next 端点响应（对标 PipePipe nextDataCall / prepareDesktopJsonBuilder）。
   * Keep this request anonymous: PipePipe uses the non-logged JSON helper here, and the
   * related-items parser targets that stable anonymous response shape.
   */
  private async fetchNextResponse(videoId: string): Promise<NextResponse | null> {
    const url = `${ClientsConstants.YOUTUBEI_V1_URL}next?prettyPrint=false`;
    const payload = this.buildDesktopWebPayload(videoId);
    try {
      const resp = await this.client.postJson(
        url,
        payload,
        this.webDesktopApiHeaders(),
        false
      );
      if (resp.responseCode === 200 && resp.result) {
        return JSON.parse(resp.result as string) as NextResponse;
      }
      logger.warn(`fetchNextResponse HTTP ${resp.responseCode}`);
    } catch (e) {
      logger.warn('fetchNextResponse failed:', e);
    }
    return null;
  }

  /** 从 RYD API 获取点踩数（对标 PipePipe dislikeCall） */
  private async fetchDislikeCount(videoId: string): Promise<number> {
    const url = `https://returnyoutubedislikeapi.com/votes?videoId=${videoId}`;
    try {
      const resp = await this.client.get(url);
      if (resp.responseCode === 200) {
        const body = resp.result as string;
        interface DislikeData {
          dislikes?: number;
        }
        const data = JSON.parse(body) as DislikeData;
        return data.dislikes ?? -1;
      }
    } catch (e) {
      logger.warn('fetchDislikeCount failed:', e);
    }
    return -1;
  }

  /** 从 nextResponse 提取补充元数据（对标 PipePipe getRelatedItems/getUploaderXxx/getLikeCount） */
  private enrichFromNextResponse(
    videoInfo: VideoInfo,
    nextResponse: NextResponse,
    playerResponse?: PlayerResponse
  ): void {
    const chapters = this.extractChaptersFromNextResponse(nextResponse, videoInfo.lengthSeconds);
    if (chapters.length > 0) {
      // /next macro markers are the canonical chapter source. Keep the
      // player-response chapters already extracted when /next has none.
      videoInfo.chapters = chapters;
    }

    const heatmap = this.extractHeatmapFromNextResponse(nextResponse);
    if (heatmap.length > 0) {
      videoInfo.heatmap = heatmap;
    }

    const twoCol = nextResponse.contents?.twoColumnWatchNextResults;
    const contents = twoCol?.results?.results?.contents || [];

    // videoPrimaryInfoRenderer → likeCount (PipePipe/NewPipe multi-path)
    const primaryInfo = contents.find(c => c.videoPrimaryInfoRenderer)?.videoPrimaryInfoRenderer;
    if (primaryInfo) {
      const likeCount = this.extractLikeCount(primaryInfo, playerResponse ?? videoInfo.playerResponse);
      if (likeCount >= 0) {
        videoInfo.likeCount = likeCount;
      }
    }

    // videoSecondaryInfoRenderer → uploaderUrl / uploaderAvatarUrl / uploaderSubscriberCount
    const secondaryInfo = contents.find(c => c.videoSecondaryInfoRenderer)?.videoSecondaryInfoRenderer;
    if (secondaryInfo) {
      this.extractUploaderInfo(videoInfo, secondaryInfo);
    }

    // secondaryResults → relatedItems
    const secondaryResults = twoCol?.secondaryResults?.secondaryResults?.results || [];
    const related: RelatedVideoInfo[] = [];
    for (const item of secondaryResults) {
      if (item.compactVideoRenderer) {
        const r = this.parseCompactVideoRenderer(item.compactVideoRenderer);
        if (r) {
          related.push(r);
        }
      } else if (item.lockupViewModel?.contentType === 'LOCKUP_CONTENT_TYPE_VIDEO') {
        const r = this.parseLockupViewModel(item.lockupViewModel);
        if (r) {
          related.push(r);
        }
      }
    }
    videoInfo.relatedItems = related;
    logger.info(`enrichFromNextResponse: likeCount=${videoInfo.likeCount}, uploaderUrl=${videoInfo.uploaderUrl}, related=${related.length}, chapters=${videoInfo.chapters.length}, heatmap=${videoInfo.heatmap?.length ?? 0}`);
  }

  private extractStoryboardFromPlayerResponse(
    playerResponse: PlayerResponse | undefined,
    durationSec: number
  ): StoryboardExtractResult {
    const vodSpec = playerResponse?.storyboards?.playerStoryboardSpecRenderer?.spec;
    const liveSpec = playerResponse?.storyboards?.playerLiveStoryboardSpecRenderer?.spec;
    const spec = vodSpec && vodSpec.length > 0 ? vodSpec : (liveSpec && liveSpec.length > 0 ? liveSpec : undefined);
    if (!spec) {
      return {};
    }
    const isLiveStoryboard = !(vodSpec && vodSpec.length > 0) && !!(liveSpec && liveSpec.length > 0);
    return {
      spec: spec,
      info: parseStoryboardSpec(spec, durationSec, isLiveStoryboard)
    };
  }

  private parseNumberSafe(value: string | number | undefined): number | undefined {
    if (typeof value === 'number') {
      return Number.isFinite(value) ? value : undefined;
    }
    if (typeof value === 'string') {
      const trimmed = value.trim();
      if (trimmed.length === 0) {
        return undefined;
      }
      const parsed = parseFloat(trimmed);
      return Number.isFinite(parsed) ? parsed : undefined;
    }
    return undefined;
  }

  /**
   * 选取最适合章节列表/预览的缩略图（目标宽度 ~160-320px）。
   * 不改写 URL 路径（与 pickHighestThumbnailUrl 区分，避免把章节帧缩略图误替换为视频主封面）。
   */
  private pickChapterThumbnailUrl(
    thumbnails?: Array<ThumbnailItem | NextResponseThumbnailItem>
  ): string | undefined {
    if (!thumbnails || thumbnails.length === 0) {
      return undefined;
    }
    let inRangeUrl = '';
    let inRangeDist = Number.MAX_SAFE_INTEGER;
    let fallbackUrl = '';
    let fallbackDist = Number.MAX_SAFE_INTEGER;
    let firstValidUrl = '';

    for (let i = 0; i < thumbnails.length; i++) {
      const item = thumbnails[i];
      const url = fixThumbnailUrl(item?.url);
      if (url.length === 0) {
        continue;
      }
      if (firstValidUrl.length === 0) {
        firstValidUrl = url;
      }
      const width = item?.width ?? 0;
      if (width <= 0) {
        continue;
      }
      const dist = Math.abs(width - 240);
      if (width >= 160 && width <= 320) {
        if (dist < inRangeDist) {
          inRangeDist = dist;
          inRangeUrl = url;
        }
      } else if (dist < fallbackDist) {
        fallbackDist = dist;
        fallbackUrl = url;
      }
    }

    if (inRangeUrl.length > 0) {
      return inRangeUrl;
    }
    if (fallbackUrl.length > 0) {
      return fallbackUrl;
    }
    return firstValidUrl.length > 0 ? firstValidUrl : undefined;
  }

  private getPlayerBarMarkersMap(playerOverlays?: PlayerOverlays): PlayerBarMarkerMapItem[] {
    const decorated = playerOverlays?.playerOverlayRenderer?.decoratedPlayerBarRenderer;
    if (!decorated) {
      return [];
    }
    const bar = decorated.playerBar ?? decorated.decoratedPlayerBarRenderer?.playerBar;
    return bar?.multiMarkersPlayerBarRenderer?.markersMap ?? [];
  }

  /**
   * 从 /next 响应解析 Most Replayed 热力图：
   * 1) 主路径：frameworkUpdates.entityBatchUpdate.mutations[*].payload.macroMarkersListEntity (MARKER_TYPE_HEATMAP)
   * 2) 回退路径：playerOverlays.playerOverlayRenderer.decoratedPlayerBarRenderer...markersMap (heatmapRenderer.heatMarkers)
   * 强度归一化并夹紧在 0..1，超出 100 点时按桶保留峰值降采样。
   */
  private extractHeatmapFromNextResponse(nextResponse: NextResponse): HeatmapPoint[] {
    const rawPoints: HeatmapPoint[] = [];

    // Path 1: frameworkUpdates.entityBatchUpdate.mutations
    const mutations = nextResponse.frameworkUpdates?.entityBatchUpdate?.mutations || [];
    for (let i = 0; i < mutations.length; i++) {
      const markersList = mutations[i]?.payload?.macroMarkersListEntity?.markersList;
      if (markersList?.markerType !== 'MARKER_TYPE_HEATMAP') {
        continue;
      }
      const markers = markersList.markers || [];
      for (let j = 0; j < markers.length; j++) {
        const marker = markers[j];
        const durationMs = this.parseNumberSafe(marker?.durationMillis) ?? 0;
        const parsedStartMs = this.parseNumberSafe(marker?.startMillis);
        const startMs = parsedStartMs !== undefined ? parsedStartMs : (j === 0 && durationMs > 0 ? 0 : undefined);
        const intensity = this.parseNumberSafe(marker?.intensityScoreNormalized) ?? 0;
        if (startMs === undefined) {
          continue;
        }
        rawPoints.push({
          startSec: Math.max(0, startMs / 1000),
          durationSec: durationMs > 0 ? durationMs / 1000 : 0,
          intensity: Math.max(0, Math.min(1, intensity))
        });
      }
      if (rawPoints.length > 0) {
        break;
      }
    }

    // Path 2: fallback playerOverlays -> multiMarkersPlayerBarRenderer.markersMap
    if (rawPoints.length === 0) {
      const markersMap = this.getPlayerBarMarkersMap(nextResponse.playerOverlays);
      for (let i = 0; i < markersMap.length; i++) {
        const heatMarkers = markersMap[i]?.value?.heatmap?.heatmapRenderer?.heatMarkers;
        if (!heatMarkers || heatMarkers.length === 0) {
          continue;
        }
        for (let j = 0; j < heatMarkers.length; j++) {
          const renderer = heatMarkers[j]?.heatMarkerRenderer;
          const durationMs = this.parseNumberSafe(renderer?.markerDurationMillis) ?? 0;
          const parsedStartMs = this.parseNumberSafe(renderer?.timeRangeStartMillis);
          const startMs = parsedStartMs !== undefined ? parsedStartMs : (j === 0 && durationMs > 0 ? 0 : undefined);
          const intensity = this.parseNumberSafe(renderer?.heatMarkerIntensityScoreNormalized) ?? 0;
          if (startMs === undefined) {
            continue;
          }
          rawPoints.push({
            startSec: Math.max(0, startMs / 1000),
            durationSec: durationMs > 0 ? durationMs / 1000 : 0,
            intensity: Math.max(0, Math.min(1, intensity))
          });
        }
        if (rawPoints.length > 0) {
          break;
        }
      }
    }

    if (rawPoints.length === 0) {
      return [];
    }

    rawPoints.sort((a: HeatmapPoint, b: HeatmapPoint): number => a.startSec - b.startSec);
    const result = downsampleHeatmap(rawPoints, 100);
    logger.info(`[HEATMAP] raw=${rawPoints.length} final=${result.length}`);
    return result;
  }

  private extractChaptersFromNextResponse(
    nextResponse: NextResponse,
    durationSeconds?: number
  ): ChapterInfo[] {
    const panels = nextResponse.engagementPanels || [];
    const chapterPanel = panels.find((panel: EngagementPanel): boolean =>
      panel.engagementPanelSectionListRenderer?.panelIdentifier
        === 'engagement-panel-macro-markers-description-chapters')
      ?? panels.find((panel: EngagementPanel): boolean =>
        panel.engagementPanelSectionListRenderer?.panelIdentifier
          === 'engagement-panel-macro-markers-auto-chapters');
    const contents = chapterPanel?.engagementPanelSectionListRenderer
      ?.content?.macroMarkersListRenderer?.contents || [];
    const unique: Map<number, ChapterInfo> = new Map<number, ChapterInfo>();
    let invalidCount = 0;

    for (const item of contents) {
      const renderer = item.macroMarkersListItemRenderer;
      const rawStart = renderer?.onTap?.watchEndpoint?.startTimeSeconds
        ?? renderer?.onTap?.innertubeCommand?.watchEndpoint?.startTimeSeconds;
      const title = this.extractNextText(renderer?.title).trim();
      if (rawStart === undefined || !Number.isFinite(rawStart) || rawStart < 0 || title.length === 0) {
        invalidCount++;
        continue;
      }
      const startTimeSeconds = Math.floor(rawStart);
      if (durationSeconds !== undefined && durationSeconds > 0
        && startTimeSeconds > durationSeconds) {
        invalidCount++;
        continue;
      }
      if (!unique.has(startTimeSeconds)) {
        const thumbUrl = this.pickChapterThumbnailUrl(renderer?.thumbnail?.thumbnails);
        unique.set(startTimeSeconds, new ChapterInfo(title, startTimeSeconds, thumbUrl));
      }
    }

    // Fallback / thumbnail backfill from playerOverlays multiMarkersPlayerBarRenderer.
    // Only add new chapters when engagementPanels yielded none; otherwise only backfill
    // missing thumbnailUrls for matching timestamps so auto-chapters never mix with creator chapters.
    const hadPanelChapters = unique.size > 0;
    const markersMap = this.getPlayerBarMarkersMap(nextResponse.playerOverlays);
    for (let i = 0; i < markersMap.length; i++) {
      const chapterItems = markersMap[i]?.value?.chapters;
      if (!chapterItems || chapterItems.length === 0) {
        continue;
      }
      for (let j = 0; j < chapterItems.length; j++) {
        const cr = chapterItems[j]?.chapterRenderer;
        const startMs = this.parseNumberSafe(cr?.timeRangeStartMillis);
        const title = this.extractNextText(cr?.title).trim();
        if (startMs === undefined || startMs < 0 || title.length === 0) {
          continue;
        }
        const startTimeSeconds = Math.floor(startMs / 1000);
        if (durationSeconds !== undefined && durationSeconds > 0
          && startTimeSeconds > durationSeconds) {
          continue;
        }
        const thumbUrl = this.pickChapterThumbnailUrl(cr?.thumbnail?.thumbnails);
        const existing = unique.get(startTimeSeconds);
        if (existing) {
          if (!existing.thumbnailUrl && thumbUrl) {
            existing.thumbnailUrl = thumbUrl;
          }
        } else if (!hadPanelChapters) {
          unique.set(startTimeSeconds, new ChapterInfo(title, startTimeSeconds, thumbUrl));
        }
      }
      if (!hadPanelChapters && unique.size > 0) {
        break;
      }
    }

    const chapters = Array.from(unique.values()).sort(
      (a: ChapterInfo, b: ChapterInfo): number => a.startTimeSeconds - b.startTimeSeconds);
    logger.info(`[CHAPTERS] source=next count=${chapters.length} invalid=${invalidCount}`);
    return chapters;
  }

  /**
   * Align with NewPipe/PipePipe getLikeCount:
   * 1) segmentedLikeDislikeButtonViewModel → accessibilityText
   * 2) segmentedLikeDislikeButtonRenderer → accessibility label(s)
   * 3) loose walk of topLevelButtons for any accessibilityText / label with digits
   */
  private extractLikeCount(
    primary: VideoPrimaryInfoRenderer,
    playerResponse?: PlayerResponse
  ): number {
    if (playerResponse?.videoDetails?.allowRatings === false) {
      return -1;
    }
    try {
      const buttons = primary.videoActions?.menuRenderer?.topLevelButtons || [];
      if (!buttons || buttons.length === 0) {
        return -1;
      }

      // Path A — current ViewModel tree (PipePipe / NewPipe primary)
      for (const btn of buttons) {
        const raw = btn as Record<string, Object>;
        const fromVm = this.parseLikeDigits(
          this.readDeepString(raw, [
            'segmentedLikeDislikeButtonViewModel',
            'likeButtonViewModel',
            'likeButtonViewModel',
            'toggleButtonViewModel',
            'toggleButtonViewModel',
            'defaultButtonViewModel',
            'buttonViewModel',
            'accessibilityText'
          ])
        );
        if (fromVm >= 0) {
          return fromVm;
        }
      }

      // Path B — pre-Dec-2023 segmentedLikeDislikeButtonRenderer
      for (const btn of buttons) {
        const raw = btn as Record<string, Object>;
        const candidates: Array<string | undefined> = [
          this.readDeepString(raw, [
            'segmentedLikeDislikeButtonRenderer', 'likeButton', 'toggleButtonRenderer',
            'accessibilityData', 'accessibilityData', 'label'
          ]),
          this.readDeepString(raw, [
            'segmentedLikeDislikeButtonRenderer', 'likeButton', 'toggleButtonRenderer',
            'accessibility', 'label'
          ]),
          this.readDeepString(raw, [
            'segmentedLikeDislikeButtonRenderer', 'likeButton', 'toggleButtonRenderer',
            'defaultText', 'accessibility', 'accessibilityData', 'label'
          ]),
          this.readDeepString(raw, [
            'toggleButtonRenderer', 'accessibilityData', 'accessibilityData', 'label'
          ]),
          this.readDeepString(raw, [
            'toggleButtonRenderer', 'accessibility', 'label'
          ])
        ];
        for (const text of candidates) {
          const n = this.parseLikeDigits(text);
          if (n >= 0) {
            return n;
          }
        }
      }

      // Path C — last resort: any nested accessibility-like string under topLevelButtons
      for (const btn of buttons) {
        const found = this.findLikeAccessibilityText(btn as Object);
        const n = this.parseLikeDigits(found);
        if (n >= 0) {
          return n;
        }
      }
    } catch (e) {
      logger.warn('extractLikeCount failed:', e);
    }
    return -1;
  }

  private parseLikeDigits(text: string | undefined): number {
    if (!text || text.length === 0) {
      return -1;
    }
    const lower = text.toLowerCase();
    // English + common CJK “no likes” localizations
    if (lower.indexOf('no likes') >= 0
      || text.indexOf('没有人赞过') >= 0
      || text.indexOf('尚无人赞') >= 0
      || text.indexOf('還沒有人喜歡') >= 0
      || text.indexOf('還沒人說讚') >= 0) {
      return 0;
    }
    const digits = text.replace(/[^\d]/g, '');
    if (!digits) {
      return -1;
    }
    const n = parseInt(digits, 10);
    return Number.isFinite(n) ? n : -1;
  }

  private readDeepString(root: Record<string, Object> | undefined, path: string[]): string | undefined {
    let cur: Object | undefined = root;
    for (let i = 0; i < path.length; i++) {
      if (!cur || typeof cur !== 'object') {
        return undefined;
      }
      const map = cur as Record<string, Object>;
      cur = map[path[i]];
    }
    return typeof cur === 'string' ? cur as string : undefined;
  }

  private findLikeAccessibilityText(node: Object, depth: number = 0): string | undefined {
    if (!node || depth > 10) {
      return undefined;
    }
    if (typeof node === 'string') {
      return undefined;
    }
    const map = node as Record<string, Object>;
    const directKeys = ['accessibilityText', 'label'];
    for (const key of directKeys) {
      const v = map[key];
      if (typeof v === 'string' && this.parseLikeDigits(v as string) >= 0) {
        // Prefer strings that look like like/赞 labels when present.
        const s = v as string;
        const lower = s.toLowerCase();
        if (lower.indexOf('like') >= 0 || s.indexOf('赞') >= 0 || s.indexOf('讚') >= 0
          || s.indexOf('いいね') >= 0 || /\d/.test(s)) {
          return s;
        }
      }
    }
    const keys = Object.keys(map);
    for (const key of keys) {
      // Skip huge unrelated blobs
      if (key === 'trackingParams' || key === 'command' || key === 'onTap') {
        continue;
      }
      const child = map[key];
      if (child && typeof child === 'object') {
        const found = this.findLikeAccessibilityText(child, depth + 1);
        if (found) {
          return found;
        }
      }
    }
    return undefined;
  }

  private extractUploaderInfo(videoInfo: VideoInfo, secondary: VideoSecondaryInfoRenderer): void {
    const owner = secondary.owner?.videoOwnerRenderer;
    if (!owner) {
      return;
    }
    // Prefer channel id from owner browseEndpoint when metadata path left it empty.
    if (!videoInfo.channelId) {
      const browseId = this.getNestedValue(
        owner as Object,
        'navigationEndpoint.browseEndpoint.browseId'
      ) as string;
      if (browseId && browseId.startsWith('UC')) {
        videoInfo.channelId = browseId;
      }
    }
    if (videoInfo.channelId) {
      videoInfo.uploaderUrl = `https://www.youtube.com/channel/${videoInfo.channelId}`;
    }
    const thumbs = owner.thumbnail?.thumbnails || [];
    if (thumbs.length > 0) {
      videoInfo.uploaderAvatarUrl = pickHighestThumbnailUrl(thumbs as Array<Record<string, Object>>);
    }
    const subText = this.extractNextText(owner.subscriberCountText);
    if (subText) {
      videoInfo.uploaderSubscriberCount = parseSubscriberCount(subText);
    }
  }

  /** When WEB metadata is UNPLAYABLE / partial, recover channelId/author from stream player. */
  private fillMissingIdentityFromPlayer(videoInfo: VideoInfo, streamPr?: PlayerResponse): void {
    if (!streamPr) {
      return;
    }
    const vd = streamPr.videoDetails;
    const micro = streamPr.microformat?.playerMicroformatRenderer;
    if (!videoInfo.channelId) {
      videoInfo.channelId = vd?.channelId || micro?.externalChannelId || '';
    }
    if (!videoInfo.author) {
      videoInfo.author = vd?.author || micro?.ownerChannelName || '';
    }
    if (videoInfo.channelId && !videoInfo.uploaderUrl) {
      videoInfo.uploaderUrl = `https://www.youtube.com/channel/${videoInfo.channelId}`;
    }
  }

  private parseCompactVideoRenderer(r: CompactVideoRenderer): RelatedVideoInfo | null {
    const videoId = r.videoId;
    if (!videoId) {
      return null;
    }
    const title = this.extractNextText(r.title) || '';
    const author = this.extractNextText(r.longBylineText || r.shortBylineText) || '';
    const item = new RelatedVideoInfo(videoId, title, author);
    item.channelId = r.channelId;
    const thumbs = r.thumbnail?.thumbnails || [];
    if (thumbs.length > 0) {
      item.thumbnailUrl = pickHighestThumbnailUrl(thumbs as Array<Record<string, Object>>);
    }
    const lenText = this.extractNextText(r.lengthText);
    if (lenText) {
      item.lengthSeconds = parseDurationText(lenText);
    }
    const viewText = this.extractNextText(r.viewCountText) || this.extractNextText(r.shortViewCountText);
    if (viewText) {
      item.viewCountText = viewText;
      // 精确文本（含千分位）直接取数字；缩写（1.2M / 1049万）只作近似，不强转
      if (!/[kmbKMB万亿億]/.test(viewText)) {
        const digits = viewText.replace(/[^\d]/g, '');
        if (digits) {
          item.viewCount = Number(digits);
        }
      }
    }
    const published = this.extractNextText(r.publishedTimeText);
    if (published) {
      item.publishedTimeText = published;
    }
    const badges = r.badges || [];
    item.isLive = badges.some(b => b.metadataBadgeRenderer?.label?.toLowerCase() === 'live');
    return item;
  }

  private parseLockupViewModel(lv: LockupViewModel): RelatedVideoInfo | null {
    const videoId = lv.rendererContext?.commandContext?.onTap?.innertubeCommand?.watchEndpoint?.videoId
      || lv.contentId;
    if (!videoId) {
      return null;
    }
    const meta = lv.metadata?.lockupMetadataViewModel;
    const title = meta?.title?.content || '';
    const rows = meta?.metadata?.contentMetadataViewModel?.metadataRows || [];
    const author = rows[0]?.metadataParts?.[0]?.text?.content || '';
    const item = new RelatedVideoInfo(videoId, title, author);
    const src = lv.thumbnail?.thumbnailViewModel?.image?.sources || [];
    if (src.length > 0) {
      item.thumbnailUrl = pickHighestThumbnailUrl(src as Array<Record<string, Object>>);
    }
    return item;
  }

  private extractNextText(t?: NextResponseText): string {
    if (!t) {
      return '';
    }
    if (t.simpleText) {
      return t.simpleText;
    }
    return (t.runs || []).map(r => r.text || '').join('');
  }

  private selectBestPlayerResponse(videoId: string, watchPlayerResponse: PlayerResponse, innertubePlayers: InnertubePlayerResult): PlayerResponse {
    const candidates: PlayerCandidate[] = [];
    if (innertubePlayers.player) {
      candidates.push({
        source: innertubePlayers.sourceClient || 'stream',
        pr: innertubePlayers.player
      });
    }
    candidates.push({ source: 'watch', pr: watchPlayerResponse });

    const sourceWeight: Record<string, number> = {
      'stream': 6,
      'mweb': 6,
      'web_safari': 6,
      'visionos': 6,
      'android_vr': 6,
      'tv_downgraded': 6,
      'tv_samsung': 6,
      'watch': 1
    };

    const score = (entry: PlayerCandidate): number[] => {
      const pr = entry.pr;
      const sd = pr?.streamingData;
      // hasCaptions 必须看 baseUrl 是否真实有效——否则 captionTracks 数组虽在但全部 baseUrl 为空时仍误判为可用
      const tracks = pr?.captions?.playerCaptionsTracklistRenderer?.captionTracks;
      const hasCaptions = !!(tracks && tracks.length && tracks.some(t => !!t.baseUrl));
      const adaptiveCount = sd?.adaptiveFormats?.length || 0;
      const hasAdaptive = adaptiveCount > 0 ? 1 : 0;
      return [
        this.isTrustworthyPlayerResponse(pr, videoId) ? 1 : 0,
        this.hasStreamUrls(sd) ? 1 : 0,
        hasAdaptive,
        this.usableCount(sd),
        this.hasDirectUrl(sd) ? 1 : 0,
        hasCaptions ? 1 : 0,
        sourceWeight[entry.source] || 0
      ];
    };

    const compareScores = (a: number[], b: number[]): number => {
      for (let i = 0; i < a.length; i++) if (a[i] !== b[i]) return b[i] - a[i];
      return 0;
    };

    let best = candidates[0].pr!;
    let bestSource = candidates[0].source;
    let bestScore = score(candidates[0]);

    for (let i = 1; i < candidates.length; i++) {
      const s = score(candidates[i]);
      logger.info(`[STREAM_DEBUG] selectBest: ${candidates[i].source} score=[${s.join(',')}]`);
      if (compareScores(bestScore, s) > 0) {
        best = candidates[i].pr!;
        bestSource = candidates[i].source;
        bestScore = s;
      }
    }

    logger.info(`[STREAM_DEBUG] selectBest winner=${bestSource} score=[${bestScore.join(',')}]`);
    return best;
  }

  // ── 评论区（实现 CommentsBackend；解析逻辑在 CommentsExtractor） ──

  async fetchComments(videoId: string, nextPageToken: string | null = null): Promise<CommentResponse> {
    return this.commentsExtractor.fetchComments(videoId, nextPageToken);
  }

  async fetchCommentReplies(replyContinuation: string): Promise<CommentResponse> {
    return this.commentsExtractor.fetchCommentReplies(replyContinuation);
  }

  /** 直播聊天首访：/next 的 conversationBar → live_chat continuation。 */
  async fetchLiveChatInitial(videoId: string, playerOffsetMs: number = -1): Promise<LiveChatPage> {
    return this.liveChatExtractor.fetchInitial(videoId, playerOffsetMs);
  }

  /** 直播聊天轮询；playerOffsetMs < 0 表示实时直播。 */
  async fetchLiveChatPage(continuation: string, playerOffsetMs: number = -1): Promise<LiveChatPage> {
    return this.liveChatExtractor.fetchPage(continuation, playerOffsetMs);
  }

  /**
   * LiveChatBackend：POST youtubei/v1/live_chat/get_live_chat。
   * WEB desktop body（与 /next 一致）；登录时带 Cookie + SAPISIDHASH。
   * visitorData 走 context.client（读取直播聊天不要求 PoToken）。
   */
  async postLiveChatContinuation(continuation: string, playerOffsetMs: number): Promise<http.HttpResponse> {
    const context = this.prepareInnerTubeContext('WEB');
    const identity = SessionIdentityManager.current();
    if (identity && identity.visitorData) {
      context.client.visitorData = identity.visitorData;
    }
    const body: LiveChatRequestPayload = {
      context,
      continuation
    };
    if (playerOffsetMs >= 0) {
      const state: LiveChatPlayerState = {
        playerOffsetMs: `${Math.floor(playerOffsetMs)}`
      };
      body.currentPlayerState = state;
    }
    const endpoint = playerOffsetMs >= 0 ? 'get_live_chat_replay' : 'get_live_chat';
    return this.client.postJson(
      `https://www.youtube.com/youtubei/v1/live_chat/${endpoint}?prettyPrint=false`,
      body,
      this.webApiHeaders(),
      this.shouldAttachWebCookieAuth()
    );
  }

  /** CommentsBackend：带 continuation 的 WEB /next 翻页请求 */
  async postNextContinuation(continuation: string): Promise<http.HttpResponse> {
    const body: InnerTubeNextPayload = {
      context: this.prepareInnerTubeContext('WEB'),
      continuation: continuation || undefined
    };
    return this.client.postJson(
      `https://www.youtube.com/youtubei/v1/next?prettyPrint=false`,
      body,
      this.webApiHeaders(),
      this.shouldAttachWebCookieAuth()
    );
  }

  /** CommentsBackend：WEB /next 首访（桌面 WEB payload 形态，PipePipe next 对齐） */
  async getInnerTubeNextResponse(videoId: string): Promise<Record<string, Object>> {
    logger.debug(`[Comments] Fetching watch next metadata for videoId: ${videoId}`);
    // Prefer desktop WEB payload shape used by PipePipe next (request/user + originalUrl).
    const body = this.buildDesktopWebPayload(videoId);

    const response: http.HttpResponse = await this.client.postJson(
      `https://www.youtube.com/youtubei/v1/next?prettyPrint=false`,
      body,
      this.webApiHeaders(),
      this.shouldAttachWebCookieAuth()
    );

    if (response.responseCode !== 200) {
      throw new ExtractionException(`Fetch next response failed: ${response.responseCode}`);
    }

    const result = response.result as string;
    return JSON.parse(result) as Record<string, Object>;
  }

  private getNestedValue(obj: Object, path: string): Object | null {
    return getNestedValue(obj, path);
  }

  // ========================================================================
  // Stream extraction helpers (ported from YoutubeStreamExtractor)
  // ========================================================================

  /**
   * Resolve authoritative HDR metadata: colorInfo transfer first, then the
   * YouTube qualityLabel, then the itag table / codec profile as a fallback.
   */
  private resolveHdrInfo(formatData: Format, codec: string, itagItem?: ItagItem): HdrResolution {
    const transferRaw = (formatData.colorInfo?.transferCharacteristics || '').trim();
    const transferUpper = transferRaw.toUpperCase();
    if (transferUpper.includes('SMPTEST2084') || transferUpper.includes('ARIB_STD_B67')
      || transferUpper.includes('PQ') || transferUpper.includes('HLG')) {
      return { isHdr: true, colorTransfer: transferRaw };
    }
    const label = (formatData.qualityLabel || '').trim();
    if (/\bhdr\b/i.test(label)) {
      return { isHdr: true, colorTransfer: transferRaw.length > 0 ? transferRaw : undefined };
    }
    if (itagItem?.isHdr() === true) {
      return { isHdr: true, colorTransfer: transferRaw.length > 0 ? transferRaw : undefined };
    }
    if (/^(?:vp09\.02|av01\.\d+\.\d+M?\.10)/i.test(codec)) {
      return { isHdr: true, colorTransfer: transferRaw.length > 0 ? transferRaw : undefined };
    }
    return { isHdr: false };
  }

  /** Prefer YouTube's authoritative qualityLabel; append HDR when missing. */
  private resolveQualityLabel(formatData: Format, itagItem: ItagItem | undefined, isHdr: boolean): string {
    let label = (formatData.qualityLabel || '').trim();
    if (label.length === 0) {
      label = (itagItem?.getResolutionString() || '').trim();
    }
    if (isHdr && !/\bhdr\b/i.test(label)) {
      label = label.length > 0 ? `${label} HDR` : 'HDR';
    }
    return label;
  }

  private getStreamsFromStreamingDataKey(
    videoId: string,
    streamingData: StreamingData | undefined,
    streamingDataKey: 'formats' | 'adaptiveFormats',
    itagTypeWanted: ItagType,
    contentPlaybackNonce: string
  ): ItagInfo[] {
    const formatsList = streamingDataKey === 'formats' ? streamingData?.formats : streamingData?.adaptiveFormats;
    if (!streamingData || !formatsList) {
      return [];
    }

    const result: ItagInfo[] = [];
    const formats = formatsList || [];
    for (const formatData of formats) {
      try {
        if (!formatData.itag) continue;
        if (formatData.drmFamilies && formatData.drmFamilies.length > 0) continue;
        const itagId = formatData.itag;
        if (!ItagItem.isSupported(itagId)) {
          if (!this.unsupportedItagLogged.has(itagId)) {
            this.unsupportedItagLogged.add(itagId);
            logger.debug(`[STREAM] unsupported itag=${itagId} ignored=${ItagItem.isIgnoredItag(itagId)} `
              + `mime=${formatData.mimeType || ''} label=${formatData.qualityLabel || ''}`);
          }
          continue;
        }
        const itagItem = ItagItem.getItag(itagId);
        if (itagItem.itagType === itagTypeWanted) {
          const itagInfo = this.buildAndAddItagInfoToList(videoId, formatData, itagItem, itagItem.itagType, contentPlaybackNonce);
          if (itagInfo && itagItem.itagType === ItagType.AUDIO) {
            this.extractAndSetAudioTrackInfo(formatData, itagInfo);
          }
          if (itagInfo) {
            result.push(itagInfo);
          }
        }
      } catch (e) {
        logger.warn('Failed to process format:', e);
      }
    }
    return result;
  }

  private buildAndAddItagInfoToList(
    videoId: string,
    formatData: Format,
    itagItem: ItagItem,
    itagType: ItagType,
    contentPlaybackNonce: string
  ): ItagInfo | null {
    let streamUrl: string;
    let obfuscatedSignature: string | null = null;

    if (formatData.url) {
      streamUrl = formatData.url;
    } else if (formatData.signatureCipher || formatData.cipher) {
      const cipherString = formatData.cipher || formatData.signatureCipher || '';
      const cipher = this.parseCipherParams(cipherString);
      obfuscatedSignature = cipher.get('s') || '';
      const sp = cipher.get('sp') || 'signature';
      const url = cipher.get('url');
      if (!url) return null;
      streamUrl = url + '&' + sp + '=SIGNATURE_PLACEHOLDER';
    } else {
      return null;
    }

    streamUrl += '&cpn=' + contentPlaybackNonce;

    const initRange = formatData.initRange;
    const indexRange = formatData.indexRange;
    const mimeType = formatData.mimeType || '';
    const codec = mimeType.includes('codecs') ? mimeType.split('"')[1] : '';
    const fps = formatData.fps ?? -1;
    const hdr = this.resolveHdrInfo(formatData, codec, itagItem);

    itagItem.setBitrate(formatData.bitrate ?? 0);
    itagItem.setWidth(formatData.width ?? 0);
    itagItem.setHeight(formatData.height ?? 0);
    itagItem.setInitStart(initRange?.start ? parseInt(initRange.start, 10) : -1);
    itagItem.setInitEnd(initRange?.end ? parseInt(initRange.end, 10) : -1);
    itagItem.setIndexStart(indexRange?.start ? parseInt(indexRange.start, 10) : -1);
    itagItem.setIndexEnd(indexRange?.end ? parseInt(indexRange.end, 10) : -1);
    itagItem.setQuality(formatData.quality || '');
    itagItem.setCodec(codec);
    if (fps !== -1) {
      itagItem.setFps(fps);
    }

    if (itagType === ItagType.VIDEO || itagType === ItagType.VIDEO_ONLY) {
      itagItem.setFps(formatData.fps ?? itagItem.getFps());
    } else if (itagType === ItagType.AUDIO) {
      itagItem.setSampleRate(formatData.audioSampleRate ? parseInt(formatData.audioSampleRate, 10) : -1);
      itagItem.setAudioChannels(formatData.audioChannels ?? -1);
      if (formatData.audioQuality) {
        itagItem.setAudioQuality(formatData.audioQuality);
      }
    }

    itagItem.setContentLength(formatData.contentLength ? parseInt(formatData.contentLength, 10) : -1);
    itagItem.setApproxDurationMs(formatData.approxDurationMs ? parseInt(formatData.approxDurationMs, 10) : -1);

    const itagInfo = new ItagInfo(streamUrl, itagItem);
    if (obfuscatedSignature !== null) {
      itagInfo.setObfuscatedSignature(obfuscatedSignature);
    }
    itagInfo.setQualityLabel(this.resolveQualityLabel(formatData, itagItem, hdr.isHdr));
    itagInfo.setHdrInfo(hdr.isHdr, hdr.colorTransfer);

    const isOtf = formatData.type === 'FORMAT_STREAM_TYPE_OTF';
    itagInfo.setIsUrl(!isOtf);
    itagInfo.setIsDrc(formatData.isDrc === true);

    return itagInfo;
  }

  private extractAndSetAudioTrackInfo(formatData: Format, itagInfo: ItagInfo): void {
    const streamUrl = itagInfo.getContent() || '';
    const audioTrackType = this.resolveAudioTrackType(formatData, streamUrl);
    if (audioTrackType) {
      itagInfo.setAudioTrackType(audioTrackType);
    }
    const audioTrack = formatData.audioTrack;
    itagInfo.setIsAutoDubbed(audioTrack?.isAutoDubbed === true || audioTrackType === 'dubbed-auto');
    if (!audioTrack) {
      return;
    }
    if (audioTrack.id) {
      const audioTrackId = audioTrack.id;
      const displayName = (audioTrack.displayName || '').trim();
      const langPart = audioTrackId.split('.')[0];
      const audioLocale = langPart.split('-')[0];
      // Raw API text only: displayName, else track id (no synthesized "(original)").
      const audioTrackName = displayName.length > 0 ? displayName : audioTrackId;
      itagInfo.setAudioTrackInfo(audioTrackId, audioTrackName, audioLocale, audioTrackType);
    }
  }

  private async batchDeobfuscateItagUrls(videoId: string, itagInfoList: ItagInfo[]): Promise<void> {
    if (itagInfoList.length === 0) return;

    const uniqueSigs = new Set<string>();
    const uniqueNs = new Set<string>();

    interface StreamDeobfuscationInfo {
      streamIndex: number;
      obfuscatedSignature: string | undefined;
      throttlingParam: string | undefined;
    }

    const streamInfos: StreamDeobfuscationInfo[] = [];

    for (let i = 0; i < itagInfoList.length; i++) {
      const itagInfo = itagInfoList[i];
      const url = itagInfo.getContent();
      const obfuscatedSig = itagInfo.getObfuscatedSignature();
      const throttlingParam = this.getThrottlingParamFromUrl(url);

      logger.debug(`[DEOBF] #${i} itag=${itagInfo.getItagItem().id} hasSig=${!!obfuscatedSig} hasN=${!!throttlingParam} rawUrl=${url.substring(0, 120)}`);

      streamInfos.push({ streamIndex: i, obfuscatedSignature: obfuscatedSig, throttlingParam });

      if (obfuscatedSig && obfuscatedSig.length > 0) {
        uniqueSigs.add(obfuscatedSig);
      }
      if (throttlingParam && throttlingParam.length > 0) {
        uniqueNs.add(throttlingParam);
      }
    }

    // 同时收集 manifest URL 的 n 参数，避免后续单独调用 decodeBatch
    const manifestN = this.collectManifestNParams();
    if (manifestN) {
      uniqueNs.add(manifestN);
    }

    logger.info(`[DEOBF] total=${itagInfoList.length} uniqueSigs=${uniqueSigs.size} uniqueNs=${uniqueNs.size} manifestN=${manifestN ? 'present' : 'none'}`);

    if (uniqueSigs.size === 0 && uniqueNs.size === 0) {
      logger.info('[DEOBF] no sig/n to deobfuscate, all URLs are direct');
      return;
    }

    try {
      const result = await YoutubeJavaScriptPlayerManager.deobfuscateBatch(
        Array.from(uniqueSigs), Array.from(uniqueNs), this.decoderPlayerId ?? undefined
      );

      logger.info(`[DEOBF] API returned sig=${Object.keys(result.sig).length} n=${Object.keys(result.n).length}`);

      // Log sig results
      Object.entries(result.sig).forEach((entry) => {
        const orig = entry[0];
        const decoded = entry[1];
        logger.debug(`[DEOBF] sig: ${orig.substring(0, 20)}... → ${decoded ? decoded.substring(0, 20) + '...' : 'NULL'}`);
      });
      // Log n results
      Object.entries(result.n).forEach((entry) => {
        const orig = entry[0];
        const decoded = entry[1];
        logger.debug(`[DEOBF] n: ${orig} → ${decoded ?? 'NULL'}`);
      });

      for (const info of streamInfos) {
        const itagInfo = itagInfoList[info.streamIndex];
        let updatedUrl = itagInfo.getContent();
        let sigApplied = false;
        let nApplied = false;

        if (info.obfuscatedSignature && result.sig[info.obfuscatedSignature]) {
          const deobfuscatedSig = result.sig[info.obfuscatedSignature];
          if (deobfuscatedSig) {
            updatedUrl = updatedUrl.replace('SIGNATURE_PLACEHOLDER', deobfuscatedSig);
            sigApplied = true;
          }
        }

        if (info.throttlingParam && result.n[info.throttlingParam]) {
          const deobfuscatedParam = result.n[info.throttlingParam];
          if (deobfuscatedParam) {
            // Replace the n query value even when the URL form is percent-encoded.
            // Plain string replace(decoded) fails if the URL still has %XX sequences.
            const nRe = /([?&]n=)([^&]*)/;
            if (nRe.test(updatedUrl)) {
              updatedUrl = updatedUrl.replace(nRe, `$1${encodeURIComponent(deobfuscatedParam)}`);
              nApplied = true;
            } else if (updatedUrl.includes(info.throttlingParam)) {
              updatedUrl = updatedUrl.replace(info.throttlingParam, deobfuscatedParam);
              nApplied = true;
            }
          }
        }

        logger.info(`[DEOBF] #${info.streamIndex} itag=${itagInfo.getItagItem().id} sigApplied=${sigApplied} nApplied=${nApplied} nLen=${info.throttlingParam?.length ?? 0}`);
        itagInfo.setContent(updatedUrl);
      }

      // 保存 manifest n 解密结果，供 deobfuscateManifestUrl 复用
      if (manifestN && result.n[manifestN]) {
        const decoded: string = result.n[manifestN]!;
        this.cachedManifestNResult = { original: manifestN, decoded: decoded } as ManifestNDecodeResult;
      }
    } catch (e) {
      logger.warn('batchDeobfuscateItagUrls failed:', e);
      throw new StreamDeobfuscationException('Stream URL deobfuscation failed');
    }
  }

  /** 收集 streaming data 中 manifest URL 的 n 参数（路径格式 /n/XXXXX），统一到批量解密 */
  private collectManifestNParams(): string | undefined {
    const hlsUrl = this.getHlsManifestUrlFromStreamingData();
    const dashUrl = this.getDashManifestUrlFromStreamingData();
    const url = hlsUrl || dashUrl;
    if (!url) return undefined;
    // manifest URL 的 n 参数在路径中：/n/XXXXX，与 itag URL 的 n=XXXXX 格式不同
    const matcher = /\/n\/([^/]+)/.exec(url);
    return matcher ? matcher[1] : undefined;
  }

  private getThrottlingParamFromUrl(url: string): string | undefined {
    const match = url.match(/[&?]n=([^&]+)/);
    if (!match) return undefined;
    try {
      return decodeURIComponent(match[1]);
    } catch (_) {
      return match[1];
    }
  }

  private buildAudioStreamInfo(itagInfo: ItagInfo, sourceClient: string = 'android_vr'): StreamInfo {
    const itagItem = itagInfo.getItagItem();
    const mimeType = getMediaFormatMimeType(itagItem.getMediaFormat());
    const container = getMediaFormatSuffix(itagItem.getMediaFormat());

    const stream: StreamInfo = {
      url: itagInfo.getContent(),
      itag: itagItem.id,
      mimeType: mimeType,
      qualityLabel: undefined,
      audioQuality: itagItem.getAudioQuality() || undefined,
      bitrate: itagItem.getBitrate() || itagItem.getAverageBitrate(),
      contentLength: itagItem.getContentLength() > 0 ? itagItem.getContentLength() : undefined,
      hasVideo: false,
      hasAudio: true,
      deliveryMethod: DeliveryMethod.DASH,
      kind: 'audio_only',
      sourceClient: sourceClient,
      container: container,
      codecs: itagItem.getCodec(),
      initRange: itagItem.getInitStart() >= 0 ? { start: itagItem.getInitStart(), end: itagItem.getInitEnd() } : undefined,
      indexRange: itagItem.getIndexStart() >= 0 ? { start: itagItem.getIndexStart(), end: itagItem.getIndexEnd() } : undefined,
      approxDurationMs: itagItem.getApproxDurationMs() > 0 ? itagItem.getApproxDurationMs() : undefined,
      durationMs: undefined,
      isLive: undefined,
      isOtf: !itagInfo.getIsUrl(),
      audioLanguage: itagInfo.getAudioLocale(),
      audioTrackId: itagInfo.getAudioTrackId(),
      audioTrackName: itagInfo.getAudioTrackName(),
      audioTrackType: itagInfo.getAudioTrackType(),
      isDrc: itagInfo.getIsDrc(),
      isAutoDubbed: itagInfo.getIsAutoDubbed(),
      audioChannels: itagItem.getAudioChannels() > 0 ? itagItem.getAudioChannels() : undefined,
      audioSampleRate: itagItem.getSampleRate() > 0 ? itagItem.getSampleRate() : undefined,
      videoFps: undefined,
      codec: itagItem.getCodec(),
      width: itagItem.getWidth() > 0 ? itagItem.getWidth() : undefined,
      height: itagItem.getHeight() > 0 ? itagItem.getHeight() : undefined,
    };

    return stream;
  }

  private buildVideoStreamInfo(itagInfo: ItagInfo, areStreamsVideoOnly: boolean, sourceClient: string = 'android_vr'): StreamInfo {
    const itagItem = itagInfo.getItagItem();
    const mimeType = getMediaFormatMimeType(itagItem.getMediaFormat());
    const container = getMediaFormatSuffix(itagItem.getMediaFormat());
    const resolutionString = itagInfo.getQualityLabel() || itagItem.getResolutionString() || '';

    const stream: StreamInfo = {
      url: itagInfo.getContent(),
      itag: itagItem.id,
      mimeType: mimeType,
      qualityLabel: resolutionString,
      audioQuality: undefined,
      bitrate: itagItem.getBitrate() || 0,
      contentLength: itagItem.getContentLength() > 0 ? itagItem.getContentLength() : undefined,
      hasVideo: true,
      hasAudio: !areStreamsVideoOnly,
      deliveryMethod: areStreamsVideoOnly ? DeliveryMethod.DASH : (itagInfo.getIsUrl() ? DeliveryMethod.PROGRESSIVE_HTTP : DeliveryMethod.DASH),
      kind: areStreamsVideoOnly ? 'video_only' : 'progressive',
      sourceClient: sourceClient,
      container: container,
      codecs: itagItem.getCodec(),
      initRange: itagItem.getInitStart() >= 0 ? { start: itagItem.getInitStart(), end: itagItem.getInitEnd() } : undefined,
      indexRange: itagItem.getIndexStart() >= 0 ? { start: itagItem.getIndexStart(), end: itagItem.getIndexEnd() } : undefined,
      approxDurationMs: itagItem.getApproxDurationMs() > 0 ? itagItem.getApproxDurationMs() : undefined,
      durationMs: undefined,
      isLive: undefined,
      isOtf: !itagInfo.getIsUrl(),
      audioLanguage: itagInfo.getAudioLocale(),
      audioTrackId: itagInfo.getAudioTrackId(),
      audioTrackName: itagInfo.getAudioTrackName(),
      audioTrackType: undefined,
      audioChannels: undefined,
      audioSampleRate: undefined,
      videoFps: itagItem.getFps() > 0 ? itagItem.getFps() : undefined,
      codec: itagItem.getCodec(),
      width: itagItem.getWidth() > 0 ? itagItem.getWidth() : undefined,
      height: itagItem.getHeight() > 0 ? itagItem.getHeight() : undefined,
      isHdr: itagInfo.getIsHdr(),
      colorTransfer: itagInfo.getColorTransfer(),
    };

    return stream;
  }

  private async tryExtractHlsStreams(videoId: string): Promise<void> {
    const hlsManifestUrl = this.getHlsManifestUrlFromStreamingData();
    if (!hlsManifestUrl || hlsManifestUrl.length === 0) return;

    try {
      const deobfuscatedUrl = await this.deobfuscateManifestUrl(hlsManifestUrl);
      const response = await this.client.get(deobfuscatedUrl);
      if (response.responseCode === 200) {
        const manifestContent = response.result as string;
        const hlsResult = parseHlsMasterManifest(manifestContent, videoId);
        const videoStreams = hlsResult.videoStreams;
        const audioStreams = hlsResult.audioStreams;
        this.cachedVideoStreams.push(...videoStreams);
        this.cachedAudioStreams.push(...audioStreams);
      }
    } catch (e) {
      logger.warn('tryExtractHlsStreams failed:', e);
    }
  }

  /**
   * Live quality management: fetch + parse an HLS master playlist into
   * per-variant streams. Background use only — never call this from the stream
   * extraction critical path; the extra manifest GET + parse must not inflate
   * TTFF. The caller passes the already-deobfuscated manifest URL
   * (videoInfo.hlsUrl), so no cipher work happens here.
   */
  async fetchHlsVariantStreams(manifestUrl: string, videoId: string): Promise<StreamInfo[]> {
    if (!manifestUrl || manifestUrl.length === 0) return [];
    try {
      const response = await this.client.get(manifestUrl);
      if (response.responseCode !== 200) {
        logger.warn(`[HLS-VARIANT] master fetch failed code=${response.responseCode} video=${videoId}`);
        return [];
      }
      const manifestContent = response.result as string;
      if (!manifestContent.includes('#EXT-X-STREAM-INF')) {
        logger.info(`[HLS-VARIANT] not a master playlist video=${videoId}`);
        return [];
      }
      const hlsResult = parseHlsMasterManifest(manifestContent, videoId);
      logger.info(`[HLS-VARIANT] parsed video=${videoId} variants=${hlsResult.videoStreams.length} `
        + `audioTracks=${hlsResult.audioStreams.length}`);
      return hlsResult.videoStreams;
    } catch (e) {
      logger.warn(`[HLS-VARIANT] parse failed video=${videoId}: ${(e as Error).message || e}`);
      return [];
    }
  }

  private getHlsManifestUrlFromStreamingData(): string {
    const sd = this.configuredStreamingData;
    if (sd && sd.hlsManifestUrl) {
      return sd.hlsManifestUrl.includes('?')
        ? sd.hlsManifestUrl + '&mpd_version=7'
        : sd.hlsManifestUrl + '?mpd_version=7';
    }
    if (this.mwebHlsManifestUrl && this.mwebHlsManifestUrl.length > 0) {
      return this.mwebHlsManifestUrl.includes('?')
        ? this.mwebHlsManifestUrl + '&mpd_version=7'
        : this.mwebHlsManifestUrl + '?mpd_version=7';
    }
    return '';
  }

  /** PipePipe getDashMpdUrl — always empty for YouTube stream path. */
  private getDashManifestUrlFromStreamingData(): string {
    return '';
  }

  /**
   * Deobfuscate n-param on manifest / serverAbr URLs.
   * PipePipe maybeDeobfuscateNParameter: query n= first, then path /n/.
   * SABR serverAbrStreamingUrl uses query form (…&n=XXXX&…).
   */
  private async deobfuscateManifestUrl(manifestUrl: string): Promise<string> {
    // 1) Query form: [?&]n=VALUE (SABR / googlevideo progressive)
    const queryMatch = /([?&])n=([^&]+)/.exec(manifestUrl);
    if (queryMatch) {
      const encryptedN = decodeURIComponent(queryMatch[2]);
      const decryptedN = await this.resolveDecryptedN(encryptedN);
      if (decryptedN) {
        const start = queryMatch.index + queryMatch[1].length + 2; // past "n="
        const end = start + queryMatch[2].length;
        const encoded = encodeURIComponent(decryptedN);
        logger.info(`[N-DEOBF] query n applied len ${encryptedN.length}->${decryptedN.length}`);
        return manifestUrl.substring(0, start) + encoded + manifestUrl.substring(end);
      }
      logger.warn(`[N-DEOBF] query n decrypt failed for len=${encryptedN.length}`);
    }

    // 2) Path form: /n/VALUE (HLS/DASH manifests)
    const pathMatch = /\/n\/([^/]+)/.exec(manifestUrl);
    if (pathMatch) {
      const encryptedN = pathMatch[1];
      const decryptedN = await this.resolveDecryptedN(encryptedN);
      if (decryptedN) {
        logger.info(`[N-DEOBF] path n applied len ${encryptedN.length}->${decryptedN.length}`);
        return manifestUrl.replace('/n/' + encryptedN, '/n/' + decryptedN);
      }
      logger.warn(`[N-DEOBF] path n decrypt failed for len=${encryptedN.length}`);
    }
    return manifestUrl;
  }

  private async resolveDecryptedN(encryptedN: string): Promise<string | undefined> {
    if (this.cachedManifestNResult && this.cachedManifestNResult.original === encryptedN) {
      return this.cachedManifestNResult.decoded;
    }
    try {
      const result = await YoutubeJavaScriptPlayerManager.deobfuscateBatch(
        [], [encryptedN], this.decoderPlayerId ?? undefined);
      const decryptedN = result.n[encryptedN];
      if (decryptedN) {
        this.cachedManifestNResult = { original: encryptedN, decoded: decryptedN } as ManifestNDecodeResult;
        return decryptedN;
      }
    } catch (e) {
      logger.warn('resolveDecryptedN failed:', e);
    }
    return undefined;
  }

  private prepareInnerTubeContext(clientType: 'WEB' | 'ANDROID' = 'ANDROID'): InnerTubeContext {
    if (clientType === 'ANDROID') {
      return {
        client: {
          clientName: ClientsConstants.ANDROID_CLIENT_NAME,
          clientVersion: ClientsConstants.ANDROID_CLIENT_VERSION,
          hl: this.client.getLocalization().getLanguageCode(),
          gl: this.client.getContentCountry().getCountryCode(),
          platform: 'MOBILE',
          utcOffsetMinutes: 0
        },
        request: { internalExperimentFlags: [] as string[], useSsl: true },
        user: { lockedSafetyMode: false }
      } as InnerTubeContext;
    }
    return {
      client: {
        clientName: 'WEB',
        clientVersion: this.getWebClientVersion(),
        hl: this.client.getLocalization().getLanguageCode(),
        gl: this.client.getContentCountry().getCountryCode(),
        platform: ClientsConstants.DESKTOP_CLIENT_PLATFORM,
        utcOffsetMinutes: 0,
        originalUrl: 'https://www.youtube.com'
      },
      request: { internalExperimentFlags: [] as string[], useSsl: true },
      user: { lockedSafetyMode: false }
    } as InnerTubeContext;
  }

  private webApiHeaders(): Record<string, string> {
    return this.webDesktopApiHeaders();
  }
}
