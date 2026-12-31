/*
 * AVSession Manager for YourPipe
 * Bridges the AvPlayerController to the HarmonyOS system media session (AVSession),
 * enabling lock-screen & notification media controls and background task protection.
 *
 * Architecture note:
 *   This manager solely owns the AVSession lifecycle and the background task.
 */

import { common, wantAgent } from '@kit.AbilityKit';
import { avSession } from '@kit.AVSessionKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { audio } from '@kit.AudioKit';
import Logger from '../utils/Logger';
import { http } from '@kit.NetworkKit';
import { image } from '@kit.ImageKit';
import { PlaybackEngineState } from '../engine/PlaybackEngine';
import { ContextProvider } from './ContextProvider';
import { HttpDownloader } from 'youtube_core';

const TAG = '[AvSessionManager]';
const MAX_ARTWORK_EDGE_PX: number = 512;
const YOUTUBE_VIDEO_ID_RE: RegExp = /^[A-Za-z0-9_-]{11}$/;
const YOUTUBE_THUMB_TIERS: string[] = [
  'hq720.jpg',
  'sddefault.jpg',
  'hqdefault.jpg',
  'mqdefault.jpg',
];

interface PendingMetadataParams {
  title: string;
  artist: string;
  duration: number;
  thumbnailUrl?: string;
  loadArtwork: boolean;
  videoId?: string;
}

export class AvSessionManager {
  private static instance: AvSessionManager | undefined = undefined;
  private context: common.UIAbilityContext | undefined = undefined;
  private session: avSession.AVSession | undefined = undefined;
  private currentMetadata: avSession.AVMetadata | undefined = undefined;
  private metadataGeneration: number = 0;
  private artworkGeneration: number = 0;
  private cachedArtworkKey: string = '';
  private cachedArtworkPixelMap: image.PixelMap | undefined = undefined;
  private inFlightArtworkKey: string = '';
  private lastMetadataTitle: string = '';
  private lastMetadataArtist: string = '';
  private lastMetadataDuration: number = 0;
  private lastMetadataAssetId: string = 'default';
  /** Dedupes identical AVMetadata pushes (including image presence). */
  private lastPushedMetaKey: string = '';
  private pendingMetadata: PendingMetadataParams | null = null;
  private audioSessionManager: audio.AudioSessionManager | undefined = undefined;
  private audioRoutingManager: audio.AudioRoutingManager | undefined = undefined;
  private deviceChangeHandler: ((action: audio.DeviceChangeAction) => void) | undefined = undefined;
  private audioSessionActivated: boolean = false;
  private audioActivationGeneration: number = 0;
  private pendingPlaybackState: avSession.AVPlaybackState | null = null;
  private playbackStateWriteInFlight: boolean = false;
  /** Serializes singleton AVSession destroy/init across controller replacement. */
  private lifecycleChain: Promise<void> = Promise.resolve();

  // Callbacks wired up by AvPlayerController
  public onPlayCommand: (() => void) | undefined = undefined;
  public onPauseCommand: (() => void) | undefined = undefined;
  public onSeekCommand: ((position: number) => void) | undefined = undefined;
  public onFastForwardCommand: ((skipIntervalSec?: number) => void) | undefined = undefined;
  public onRewindCommand: ((skipIntervalSec?: number) => void) | undefined = undefined;
  public onNextCommand: (() => void) | undefined = undefined;
  public onPreviousCommand: (() => void) | undefined = undefined;
  public onStopCommand: (() => void) | undefined = undefined;
  public onOutputDeviceDisconnected: ((deviceName: string, deviceType: audio.DeviceType) => void) | undefined = undefined;

  /**
   * 音频会话当前是否处于激活态。
   * 诊断用：会话已停用时若系统又发了焦点暂停/恢复，播放会静默卡住
   * （「暂停恢复后无声」的一类成因），需要和引擎状态放在一起看。
   */
  isSessionActive(): boolean {
    return this.audioSessionActivated;
  }

  /**
   * Unified audio-focus entry for the player controller (scheme A).
   * AvSessionManager only forwards system hints; policy lives in AvPlayerController.
   * Stable log tag for filtering: [AudioFocus]
   */
  public onAudioFocusHint: ((hint: audio.AudioSessionStateChangeHint) => void) | undefined = undefined;

  private constructor() {}

  public static getInstance(): AvSessionManager {
    if (!AvSessionManager.instance) {
      AvSessionManager.instance = new AvSessionManager();
    }
    return AvSessionManager.instance;
  }

  // ─────────────────────────────────────────────────────────────────────────
  // Lifecycle
  // ─────────────────────────────────────────────────────────────────────────

  /**
   * Create and activate the AVSession. Should be called once when the player
   * is first initialized (e.g. in AvPlayerController.initAVPlayer).
   */
  public async init(): Promise<void> {
    const task = this.lifecycleChain.then(() => this.initInternal());
    this.lifecycleChain = task.catch((e: Error) => {
      Logger.error(TAG, `lifecycle init failed: ${e.message}`);
    });
    await task;
  }

  private async initInternal(): Promise<void> {
    this.context = ContextProvider.get();
    if (!this.context) {
      Logger.error(TAG, 'init failed: context is undefined');
      return;
    }

    // AudioSession is NOT activated here. Activation follows playback state:
    // AvPlayerController.syncPlay() → activateForPlayback()
    // AvPlayerController.syncPause() / syncStop() → deactivateForPause()
    // Focus strategy (CONCURRENCY_MIX_WITH_OTHERS) applies only while playing;
    // pause/stop releases the session so background streams can resume.

    if (this.session) {
      // Already initialized — just reactivate
      await this.session.activate().catch((e: BusinessError) => {
        Logger.error(TAG, `re-activate failed: ${e.message}`);
      });
      return;
    }

    try {
      this.session = await avSession.createAVSession(this.context, 'YourPipe', 'video');
      this.lastPushedMetaKey = '';
      // 🔑 Pin session to AppStorage to prevent ArkTS GC from collecting the JS wrapper
      // (GC can destroy the NapiAVSession object even though the native side still holds it,
      //  causing the system to lose track of our session and apply background muting)
      AppStorage.setOrCreate('__avSession_pin', this.session);
      // Register launch intent so tapping the notification reopens the app
      this.setLaunchAbility();
      await this.session.activate();
      // 注：后台长时任务由 PlayerStateMachine 监听器统一管理（见 AvPlayerController），
      // 不再在此处启动，避免与状态机决策不同步。
      // Wire up control-center button callbacks and audio output route changes
      this.registerSessionListeners();
      this.registerAudioRoutingListener();
      Logger.info(TAG, 'AVSession initialized and activated');
      if (this.pendingMetadata) {
        const pending = this.pendingMetadata;
        this.pendingMetadata = null;
        this.setMetadata(
          pending.title,
          pending.artist,
          pending.duration,
          pending.thumbnailUrl,
          pending.loadArtwork,
          pending.videoId
        );
      }
    } catch (e) {
      const err = e as BusinessError;
      Logger.error(TAG, `createAVSession failed: code=${err.code}, message=${err.message}`);
    }
  }

  /**
   * Deactivate and destroy the session, and cancel the background task.
   * Call when the player is fully stopped/released.
   */
  public async destroy(): Promise<void> {
    const task = this.lifecycleChain.then(() => this.destroyInternal());
    this.lifecycleChain = task.catch((e: Error) => {
      Logger.error(TAG, `lifecycle destroy failed: ${e.message}`);
    });
    await task;
  }

  private async destroyInternal(): Promise<void> {
    this.metadataGeneration++;
    this.artworkGeneration++;
    this.inFlightArtworkKey = '';
    this.pendingMetadata = null;
    this.lastPushedMetaKey = '';
    this.releaseCachedArtwork();
    this.deactivateForPause();
    this.unregisterAudioRoutingListener();
    if (!this.session) {
      return;
    }
    try {
      this.session.off('play');
      this.session.off('pause');
      this.session.off('seek');
      this.session.off('fastForward');
      this.session.off('rewind');
      this.session.off('playNext');
      this.session.off('playPrevious');
      this.session.off('stop');
      // outputDeviceChange 未注册成功，无需 off
    } catch (e) {
      Logger.error(TAG, `unregister listeners failed: ${(e as BusinessError).message}`);
    }
    try {
      // 先显式推送 STOP 状态再销毁，避免锁屏卡片残留"播放中"
      if (this.session && this.currentMetadata) {
        const stopState: avSession.AVPlaybackState = {
          state: avSession.PlaybackState.PLAYBACK_STATE_STOP,
          position: { elapsedTime: 0, updateTime: Date.now() },
          speed: 1.0
        };
        this.session.setAVPlaybackState(stopState);
      }
      await this.session.deactivate();
      await this.session.destroy();
      this.session = undefined;
      this.currentMetadata = undefined;
      // Remove the GC pin now that we intentionally destroyed the session
      AppStorage.delete('__avSession_pin');
    } catch (e) {
      Logger.error(TAG, `session destroy failed: ${(e as BusinessError).message}`);
    }
    // 后台长时任务由 PlayerStateMachine 监听器统一停掉，这里不再做。
    Logger.info(TAG, 'AVSession destroyed');
  }

  // ─────────────────────────────────────────────────────────────────────────
  // Metadata & playback state — called by AvPlayerController
  // ─────────────────────────────────────────────────────────────────────────

  /**
   * Push video metadata (title, author, cover art, duration) to the system media panel.
   * Downloads the thumbnail as an aspect-ratio-preserving PixelMap (bounded to 512px max
   * edge so it never hits AVSession IPC size limits). Text/duration refreshes never wipe
   * already-loaded artwork or cancel an in-flight download for the same track.
   *
   * @param title       Video title string
   * @param artist      Channel / author name
   * @param duration    Total duration in seconds
   * @param thumbnailUrl  HTTP URL or local file path for thumbnail
   * @param loadArtwork Whether to kick off artwork download if not already cached
   * @param videoId     Optional YouTube video ID for stable assetId + thumbnail fallback chain
   */
  public setMetadata(title: string, artist: string, duration: number, thumbnailUrl?: string,
    loadArtwork: boolean = true, videoId?: string): void {
    const cleanUrl = (thumbnailUrl || '').trim();
    const cleanVideoId = (videoId || '').trim();
    const artworkKey = cleanUrl.length > 0
      ? cleanUrl
      : (YOUTUBE_VIDEO_ID_RE.test(cleanVideoId) ? `yt:${cleanVideoId}` : '');

    if (!this.session) {
      // Session init may still be queued behind a previous destroy(); keep the
      // latest metadata (preserving loadArtwork=true if already requested) and
      // replay as soon as initInternal() activates the session.
      const prevLoad = this.pendingMetadata !== null
        && this.pendingMetadata.videoId === cleanVideoId
        && this.pendingMetadata.loadArtwork;
      this.pendingMetadata = {
        title: title,
        artist: artist,
        duration: duration,
        thumbnailUrl: cleanUrl,
        loadArtwork: loadArtwork || prevLoad,
        videoId: cleanVideoId
      };
      return;
    }

    this.pendingMetadata = null;
    const assetId = cleanVideoId.length > 0 ? cleanVideoId : (title || 'default');
    const isSameArtwork = artworkKey.length > 0 && artworkKey === this.cachedArtworkKey;
    const isSameInFlight = artworkKey.length > 0 && artworkKey === this.inFlightArtworkKey;

    if (!isSameArtwork && !isSameInFlight) {
      // Switching to a different video/cover: cancel any previous artwork fetch
      // and drop stale cached artwork so the old cover never leaks onto the new track.
      if (this.inFlightArtworkKey.length > 0 && this.inFlightArtworkKey !== artworkKey) {
        this.artworkGeneration++;
        this.inFlightArtworkKey = '';
      }
      if (this.cachedArtworkKey !== artworkKey) {
        this.releaseCachedArtwork();
      }
    }

    this.lastMetadataTitle = title;
    this.lastMetadataArtist = artist;
    this.lastMetadataDuration = duration;
    this.lastMetadataAssetId = assetId;

    // 1. Push text/duration metadata, reusing cached PixelMap whenever available so
    //    a duration update never erases the system media card cover. When artwork is
    //    still coming, wait for it instead of pushing an image-less AVMetadata (the
    //    system logs `do metadata set with img uri empty` for those).
    const cachedPm = isSameArtwork ? this.cachedArtworkPixelMap : undefined;
    const candidates = artworkKey.length > 0
      ? this.buildThumbnailCandidates(cleanUrl, cleanVideoId)
      : [];
    const deferForArtwork = artworkKey.length > 0 && !cachedPm && candidates.length > 0;
    if (!deferForArtwork) {
      this.pushMetadataToSession(assetId, title, artist, duration, cachedPm, undefined);
    }

    // 2. Load artwork asynchronously when requested and not yet cached / in-flight.
    if (!loadArtwork || artworkKey.length === 0) {
      return;
    }
    if (cachedPm || isSameInFlight) {
      return;
    }

    if (candidates.length === 0) {
      return;
    }
    const artGen = ++this.artworkGeneration;
    this.inFlightArtworkKey = artworkKey;
    this.downloadArtworkWithFallback(candidates)
      .then((pixelMap: image.PixelMap | undefined) => {
        if (artGen !== this.artworkGeneration || !this.session) {
          pixelMap?.release().catch((e: BusinessError) => Logger.warn(TAG, `stale artwork release failed: ${e.message}`));
          return;
        }
        this.inFlightArtworkKey = '';
        if (pixelMap) {
          this.releaseCachedArtwork();
          this.cachedArtworkKey = artworkKey;
          this.cachedArtworkPixelMap = pixelMap;
          this.pushMetadataToSession(
            this.lastMetadataAssetId,
            this.lastMetadataTitle,
            this.lastMetadataArtist,
            this.lastMetadataDuration,
            pixelMap,
            undefined
          );
        } else {
          // Last-resort URL string fallback (works on non-proxy networks even if local decode failed)
          const fallbackHttp = candidates.find((u: string): boolean =>
            u.startsWith('http://') || u.startsWith('https://'));
          if (fallbackHttp) {
            this.pushMetadataToSession(
              this.lastMetadataAssetId,
              this.lastMetadataTitle,
              this.lastMetadataArtist,
              this.lastMetadataDuration,
              undefined,
              fallbackHttp
            );
          } else {
            // Artwork unavailable: publish the latest text metadata so title/artist
            // are not stuck behind a deferred initial push.
            this.pushMetadataToSession(
              this.lastMetadataAssetId,
              this.lastMetadataTitle,
              this.lastMetadataArtist,
              this.lastMetadataDuration,
              undefined,
              undefined
            );
          }
        }
      })
      .catch(() => {
        if (artGen === this.artworkGeneration) {
          this.inFlightArtworkKey = '';
          this.pushMetadataToSession(
            this.lastMetadataAssetId,
            this.lastMetadataTitle,
            this.lastMetadataArtist,
            this.lastMetadataDuration,
            undefined,
            undefined
          );
        }
      });
  }

  private pushMetadataToSession(
    assetId: string,
    title: string,
    artist: string,
    duration: number,
    pixelMap?: image.PixelMap,
    fallbackUrl?: string
  ): void {
    if (!this.session) {
      return;
    }
    const hasImage = Boolean(pixelMap) || Boolean(fallbackUrl);
    const imageKind = pixelMap ? 'pm' : (fallbackUrl ? 'url' : 'none');
    const metaKey = `${assetId}|${title}|${artist}|${Math.round(Math.max(0, duration) * 1000)}|${imageKind}`;
    if (metaKey === this.lastPushedMetaKey) {
      return;
    }
    this.lastPushedMetaKey = metaKey;
    const generation = ++this.metadataGeneration;
    const metadata: avSession.AVMetadata = {
      assetId: assetId,
      title: title,
      artist: artist,
      duration: Math.round(Math.max(0, duration) * 1000), // AVSession uses milliseconds
      filter: avSession.ProtocolType.TYPE_CAST_PLUS_STREAM
        | avSession.ProtocolType.TYPE_DLNA,
      skipIntervals: avSession.SkipIntervals.SECONDS_15,
    };
    if (pixelMap) {
      metadata.mediaImage = pixelMap;
    } else if (fallbackUrl) {
      metadata.mediaImage = fallbackUrl;
    }
    this.session.setAVMetadata(metadata).then(() => {
      if (generation !== this.metadataGeneration) return;
      this.currentMetadata = metadata;
      Logger.debug(TAG, `setAVMetadata: assetId=${assetId}, title=${title}, duration=${duration}s, hasImg=${hasImage}, imgKind=${imageKind}`);
    }).catch((e: BusinessError) => {
      if (this.lastPushedMetaKey === metaKey) {
        this.lastPushedMetaKey = '';
      }
      Logger.error(TAG, `setAVMetadata failed: code=${e.code}, message=${e.message}`);
    });
  }

  private releaseCachedArtwork(): void {
    const oldPm = this.cachedArtworkPixelMap;
    this.cachedArtworkPixelMap = undefined;
    this.cachedArtworkKey = '';
    if (oldPm) {
      oldPm.release().catch((e: BusinessError) => Logger.warn(TAG, `cached artwork release failed: ${e.message}`));
    }
  }

  private buildThumbnailCandidates(url: string, videoId: string): string[] {
    const list: string[] = [];
    const pushUnique = (candidate: string): void => {
      const trimmed = candidate.trim();
      if (trimmed.length > 0 && list.indexOf(trimmed) < 0) {
        list.push(trimmed);
      }
    };
    if (url.length > 0) {
      pushUnique(url);
    }
    let ytId = YOUTUBE_VIDEO_ID_RE.test(videoId) ? videoId : '';
    if (ytId.length === 0 && url.length > 0) {
      const m = /(?:^https?:\/\/)?(?:i\d*\.)?ytimg\.com\/vi(?:_webp)?\/([A-Za-z0-9_-]{11})\//i.exec(url);
      if (m && m[1]) {
        ytId = m[1];
      }
    }
    if (ytId.length > 0) {
      for (let i = 0; i < YOUTUBE_THUMB_TIERS.length; i++) {
        pushUnique(`https://i.ytimg.com/vi/${ytId}/${YOUTUBE_THUMB_TIERS[i]}`);
      }
    }
    return list;
  }

  private async downloadArtworkWithFallback(candidates: string[]): Promise<image.PixelMap | undefined> {
    for (let i = 0; i < candidates.length; i++) {
      const candidate = candidates[i];
      const pm = (candidate.startsWith('http://') || candidate.startsWith('https://'))
        ? await this.downloadThumbnailPixelMap(candidate)
        : await this.decodeLocalThumbnailPixelMap(candidate);
      if (pm) {
        return pm;
      }
    }
    return undefined;
  }

  private async decodeBoundedPixelMap(src: image.ImageSource): Promise<image.PixelMap> {
    const decodeOpts: image.DecodingOptions = {
      desiredPixelFormat: image.PixelMapFormat.RGBA_8888
    };
    try {
      const info = await src.getImageInfo();
      const origW = info?.size?.width ?? 0;
      const origH = info?.size?.height ?? 0;
      if (origW > 0 && origH > 0) {
        const maxEdge = Math.max(origW, origH);
        if (maxEdge > MAX_ARTWORK_EDGE_PX) {
          const scale = MAX_ARTWORK_EDGE_PX / maxEdge;
          decodeOpts.desiredSize = {
            width: Math.max(1, Math.round(origW * scale)),
            height: Math.max(1, Math.round(origH * scale))
          };
        }
      }
    } catch (_e) {
      // Fall back to native decode if getImageInfo fails on an unusual container.
    }
    return src.createPixelMap(decodeOpts);
  }

  private async decodeLocalThumbnailPixelMap(rawPath: string): Promise<image.PixelMap | undefined> {
    let source: image.ImageSource | undefined;
    try {
      const path = rawPath.startsWith('file://') ? rawPath.substring('file://'.length) : rawPath;
      if (!path) {
        return undefined;
      }
      source = image.createImageSource(path);
      return await this.decodeBoundedPixelMap(source);
    } catch (e) {
      Logger.warn(TAG, `decodeLocalThumbnailPixelMap failed: ${(e as BusinessError).message}`);
      return undefined;
    } finally {
      if (source) {
        await source.release().catch(() => {});
      }
    }
  }

  /**
   * Download an image from a URL and decode it to an aspect-ratio-preserving PixelMap
   * bounded to MAX_ARTWORK_EDGE_PX so it stays crisp and within AVSession IPC limits.
   */
  private async downloadThumbnailPixelMap(url: string): Promise<image.PixelMap | undefined> {
    const req = http.createHttp();
    let source: image.ImageSource | undefined;
    try {
      const options: http.HttpRequestOptions = {
        method: http.RequestMethod.GET,
        expectDataType: http.HttpDataType.ARRAY_BUFFER,
        connectTimeout: 8000,
        readTimeout: 10000,
      };
      HttpDownloader.applyProxyToOptions(options, url);
      const resp = await req.request(url, options);
      if (resp.responseCode !== 200 || !resp.result) {
        Logger.warn(TAG, `downloadThumbnailPixelMap: HTTP ${resp.responseCode} url=${url}`);
        return undefined;
      }
      const buffer = resp.result as ArrayBuffer;
      const src = image.createImageSource(buffer);
      source = src;
      return await this.decodeBoundedPixelMap(src);
    } catch (e) {
      Logger.warn(TAG, `downloadThumbnailPixelMap failed: ${(e as BusinessError).message}`);
      return undefined;
    } finally {
      req.destroy();
      if (source) {
        await source.release().catch(() => {});
      }
    }
  }

  /**
   * Push current playback state (play/pause/buffering/completed, position, speed) to the system.
   *
   * State priority (highest to lowest):
   *   1. BUFFERING  – player stalled or seek in flight
   *   2. COMPLETED  – reached natural EOF
   *   3. PLAY       – active playback
   *   4. PAUSE      – user-paused or stopped
   *
   * @param isPlaying   Whether the player is actively playing
   * @param positionSec Current playback position in seconds
   * @param speed       Current playback speed multiplier
   * @param isBuffering Whether the player is currently buffering / seeking
   * @param isCompleted Whether playback reached natural EOF
   */
  public setPlaybackState(
    engineState: PlaybackEngineState,
    isPlaying: boolean,
    positionSec: number,
    speed: number,
    isBuffering: boolean = false,
    isCompleted: boolean = false
  ): void {
    if (!this.session) {
      return;
    }
    let playbackState: avSession.PlaybackState;
    if (isCompleted) {
      // Natural EOF — system card may show replay button
      playbackState = avSession.PlaybackState.PLAYBACK_STATE_COMPLETED;
    } else if (engineState === 'buffering' || isBuffering) {
      playbackState = avSession.PlaybackState.PLAYBACK_STATE_BUFFERING;
    } else if (engineState === 'playing' || isPlaying) {
      playbackState = avSession.PlaybackState.PLAYBACK_STATE_PLAY;
    } else if (engineState === 'stopped') {
      playbackState = avSession.PlaybackState.PLAYBACK_STATE_STOP;
    } else {
      playbackState = avSession.PlaybackState.PLAYBACK_STATE_PAUSE;
    }
    const state: avSession.AVPlaybackState = {
      state: playbackState,
      position: {
        elapsedTime: Math.round(positionSec * 1000), // milliseconds
        updateTime: Date.now()
      },
      speed: speed
    };
    this.pendingPlaybackState = state;
    this.flushPlaybackState();
  }

  private flushPlaybackState(): void {
    if (this.playbackStateWriteInFlight || !this.session || !this.pendingPlaybackState) return;
    const state: avSession.AVPlaybackState = this.pendingPlaybackState;
    this.pendingPlaybackState = null;
    this.playbackStateWriteInFlight = true;
    this.session.setAVPlaybackState(state, (err: BusinessError) => {
      this.playbackStateWriteInFlight = false;
      if (err) {
        Logger.error(TAG, `setAVPlaybackState failed: code=${err.code}, message=${err.message}`);
      }
      this.flushPlaybackState();
    });
  }

  // ─────────────────────────────────────────────────────────────────────────
  // Internal helpers
  // ─────────────────────────────────────────────────────────────────────────

  /**
   * Set the WantAgent so that tapping the notification card opens our app.
   */
  private setLaunchAbility(): void {
    if (!this.context || !this.session) {
      return;
    }
    const wantAgentInfo: wantAgent.WantAgentInfo = {
      wants: [
        {
          bundleName: this.context.abilityInfo.bundleName,
          abilityName: this.context.abilityInfo.name
        }
      ],
      operationType: wantAgent.OperationType.START_ABILITIES,
      requestCode: 0,
      wantAgentFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG]
    };
    wantAgent.getWantAgent(wantAgentInfo).then((agent) => {
      this.session?.setLaunchAbility(agent).catch((e: BusinessError) => {
        Logger.error(TAG, `setLaunchAbility failed: ${e.message}`);
      });
    }).catch((e: BusinessError) => {
      Logger.error(TAG, `getWantAgent failed: ${e.message}`);
    });
  }

  /**
   * Register reverse-control callbacks from control center (play, pause, seek).
   */
  private registerSessionListeners(): void {
    if (!this.session) {
      return;
    }
    this.session.on('play', () => {
      Logger.debug(TAG, 'Control center → play');
      this.onPlayCommand?.();
    });
    this.session.on('pause', () => {
      Logger.debug(TAG, 'Control center → pause');
      this.onPauseCommand?.();
    });
    this.session.on('seek', (position: number) => {
      // AVSession delivers seek in milliseconds; convert to seconds for MPV
      Logger.debug(TAG, `Control center → seek to ${position}ms`);
      this.onSeekCommand?.(position / 1000);
    });
    this.session.on('fastForward', (skipIntervalSec?: number) => {
      Logger.debug(TAG, `Control center → fastForward ${skipIntervalSec}s`);
      this.onFastForwardCommand?.(skipIntervalSec);
    });
    this.session.on('rewind', (skipIntervalSec?: number) => {
      Logger.debug(TAG, `Control center → rewind ${skipIntervalSec}s`);
      this.onRewindCommand?.(skipIntervalSec);
    });
    this.session.on('playNext', () => {
      Logger.debug(TAG, 'Control center -> playNext');
      this.onNextCommand?.();
    });
    this.session.on('playPrevious', () => {
      Logger.debug(TAG, 'Control center -> playPrevious');
      this.onPreviousCommand?.();
    });
    this.session.on('stop', () => {
      Logger.debug(TAG, 'Control center → stop');
      this.onStopCommand?.();
    });
  }

  private registerAudioRoutingListener(): void {
    try {
      if (!this.audioRoutingManager) {
        this.audioRoutingManager = audio.getAudioManager().getRoutingManager();
      }
      if (this.deviceChangeHandler) {
        this.audioRoutingManager.off('deviceChange', this.deviceChangeHandler);
      }
      this.deviceChangeHandler = (action: audio.DeviceChangeAction): void => {
        if (action.type !== audio.DeviceChangeType.DISCONNECT || !action.deviceDescriptors) {
          return;
        }
        for (const desc of action.deviceDescriptors) {
          if (desc.deviceType === audio.DeviceType.WIRED_HEADSET
            || desc.deviceType === audio.DeviceType.WIRED_HEADPHONES
            || desc.deviceType === audio.DeviceType.BLUETOOTH_A2DP
            || desc.deviceType === audio.DeviceType.BLUETOOTH_SCO
            || desc.deviceType === audio.DeviceType.USB_HEADSET) {
            const devName = desc.name || '';
            Logger.info(TAG, `[AudioRoute] output disconnected type=${desc.deviceType} name=${devName || '-'}`);
            this.onOutputDeviceDisconnected?.(devName, desc.deviceType);
            break;
          }
        }
      };
      this.audioRoutingManager.on('deviceChange', audio.DeviceFlag.OUTPUT_DEVICES_FLAG, this.deviceChangeHandler);
    } catch (e) {
      Logger.warn(TAG, `[AudioRoute] registerAudioRoutingListener failed: ${(e as BusinessError).message || e}`);
    }
  }

  private unregisterAudioRoutingListener(): void {
    try {
      if (this.audioRoutingManager && this.deviceChangeHandler) {
        this.audioRoutingManager.off('deviceChange', this.deviceChangeHandler);
      }
    } catch (e) {
      Logger.warn(TAG, `[AudioRoute] unregisterAudioRoutingListener failed: ${(e as BusinessError).message || e}`);
    } finally {
      this.deviceChangeHandler = undefined;
    }
  }

  // ─────────────────────────────────────────────────────────────────────────
  // AudioSession — focus concurrency + interrupt forwarding
  //
  // HarmonyOS AudioSession (mediaservice owns policy, not native MPV):
  //   1. Activate with the default MEDIA concurrency policy before play so an
  //      existing media player yields audio focus instead of mixing with us.
  //   2. Deactivate on user pause/stop → release focus for background music.
  //   3. Re-activate on next play() / system RESUME after temporary PAUSE.
  //
  // Hints (PAUSE/RESUME/STOP/DUCK/UNDUCK/…) arrive via audioSessionStateChanged
  // and are forwarded to AvPlayerController.onAudioFocusHint (scheme A).
  //
  // Debug logs: filter with [AudioFocus]
  // ─────────────────────────────────────────────────────────────────────────

  public activateForPlayback(): void {
    const activationGeneration = ++this.audioActivationGeneration;
    try {
      if (!this.audioSessionManager) {
        const audioManager: audio.AudioManager = audio.getAudioManager();
        this.audioSessionManager = audioManager.getSessionManager();
      }

      // Always re-bind listeners; activation is idempotent when already active.
      try {
        this.audioSessionManager.off('audioSessionDeactivated');
        this.audioSessionManager.off('audioSessionStateChanged');
      } catch (_) {}

      this.audioSessionManager.setAudioSessionScene(
        audio.AudioSessionScene.AUDIO_SESSION_SCENE_MEDIA);
      const strategy: audio.AudioSessionStrategy = {
        concurrencyMode: audio.AudioConcurrencyMode.CONCURRENCY_DEFAULT
      };

      this.audioSessionManager.on('audioSessionDeactivated',
        (event: audio.AudioSessionDeactivatedEvent) => {
          Logger.info(TAG, `[StateTrace] [AudioFocus] sessionDeactivated reason=${event.reason} gen=${activationGeneration}`);
          this.audioSessionActivated = false;
        });

      this.audioSessionManager.on('audioSessionStateChanged',
        (event: audio.AudioSessionStateChangedEvent) => {
          this.forwardFocusHint(event.stateChangeHint);
        });

      if (this.audioSessionActivated) {
        Logger.info(TAG, `[StateTrace] [AudioFocus] session already active (DEFAULT) gen=${activationGeneration}`);
        return;
      }

      this.audioSessionManager.activateAudioSession(strategy).then(() => {
        if (activationGeneration !== this.audioActivationGeneration) {
          Logger.info(TAG, `[StateTrace] [AudioFocus] stale activation completed gen=${activationGeneration} current=${this.audioActivationGeneration}`);
          this.audioSessionManager?.deactivateAudioSession().catch(() => {});
          return;
        }
        this.audioSessionActivated = true;
        Logger.info(TAG, `[StateTrace] [AudioFocus] sessionActivated strategy=DEFAULT scene=MEDIA gen=${activationGeneration}`);
      }).catch((e: BusinessError) => {
        Logger.error(TAG, `[AudioFocus] activate failed code=${e.code} message=${e.message}`);
      });
    } catch (e) {
      Logger.error(TAG, `[AudioFocus] activate exception: ${(e as BusinessError).message}`);
    }
  }

  public deactivateForPause(): void {
    const gen = ++this.audioActivationGeneration;
    if (!this.audioSessionManager) {
      return;
    }
    try {
      this.audioSessionManager.off('audioSessionDeactivated');
      this.audioSessionManager.off('audioSessionStateChanged');
    } catch (e) {
      Logger.warn(TAG, `off audioSession listeners failed: ${(e as BusinessError).message}`);
    }
    if (this.audioSessionActivated) {
      this.audioSessionManager.deactivateAudioSession().then(() => {
        Logger.info(TAG, `[StateTrace] [AudioFocus] sessionDeactivated reason=user_or_controller gen=${gen}`);
      }).catch((e: BusinessError) => {
        // 收到系统 STOP 时系统**已经**停用了音频会话，这时再调 deactivate
        // 会报 6800301（Deactivate audio session fail）——不是我们的错误，
        // 降级为 WARN：本地状态照样按「已停用」处理。
        Logger.warn(TAG, `[StateTrace] [AudioFocus] deactivate skipped code=${e.code} gen=${gen} message=${e.message}`);
      });
      this.audioSessionActivated = false;
    }
  }

  /** Named hint for hilog filtering (keep stable for regex). */
  public static focusHintName(hint: audio.AudioSessionStateChangeHint): string {
    switch (hint) {
      case audio.AudioSessionStateChangeHint.AUDIO_SESSION_STATE_CHANGE_HINT_PAUSE:
        return 'PAUSE';
      case audio.AudioSessionStateChangeHint.AUDIO_SESSION_STATE_CHANGE_HINT_RESUME:
        return 'RESUME';
      case audio.AudioSessionStateChangeHint.AUDIO_SESSION_STATE_CHANGE_HINT_STOP:
        return 'STOP';
      case audio.AudioSessionStateChangeHint.AUDIO_SESSION_STATE_CHANGE_HINT_DUCK:
        return 'DUCK';
      case audio.AudioSessionStateChangeHint.AUDIO_SESSION_STATE_CHANGE_HINT_UNDUCK:
        return 'UNDUCK';
      default:
        return `UNKNOWN_${hint}`;
    }
  }

  private forwardFocusHint(hint: audio.AudioSessionStateChangeHint): void {
    const name = AvSessionManager.focusHintName(hint);
    Logger.info(TAG, `[StateTrace] [AudioFocus] hint=${name} raw=${hint} active=${this.audioSessionActivated}`);
    if (this.onAudioFocusHint) {
      this.onAudioFocusHint(hint);
    } else {
      Logger.warn(TAG, `[AudioFocus] hint=${name} dropped (no onAudioFocusHint handler)`);
    }
  }
}
