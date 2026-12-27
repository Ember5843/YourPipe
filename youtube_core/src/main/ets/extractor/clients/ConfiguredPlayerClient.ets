import { ClientFetchContext, ClientFetchResult } from './ClientTypes';
import { PlayerResponse } from '../PlayerResponseTypes';
import { ClientsConstants } from '../../model/ClientsConstants';
import { YoutubePlayerClientKey } from '../../model/YoutubePlayerClientConfig';
import { WebClientVersionResolver } from '../../common/WebClientVersionResolver';
import { YTCoreLogger } from '../../common/YTCoreLogger';
import { generateContentPlaybackNonce, generateTParameter } from '../../common/YoutubeParsingHelper';
import { YouTubeHttpClient } from '../../network/YouTubeHttpClient';
import { SessionIdentityManager } from '../identity/SessionIdentityManager';
import { currentSabrAuthContextKey } from '../identity/SabrAuthContext';
import { AuthContextStaleError } from '../../auth/AuthExpiredError';
import { PoTokenUnavailableError } from '../YouTubeExceptions';

const logger = YTCoreLogger.getInstance('ConfiguredPlayerClient');

/**
 * Single bounded budget for one player-request PoToken wait. Warm runtime is
 * an instant cache hit; on timeout SABR-capable clients fail fast into the
 * orchestrator's one-shot token-free endpoint fallback instead of waiting
 * again on a second extraction/retry (the old 5s/15s double-wait path).
 */
const PLAYER_PO_TOKEN_TIMEOUT_MS = 5000;
const SABR_PLAYER_PO_TOKEN_TIMEOUT_MS = PLAYER_PO_TOKEN_TIMEOUT_MS;

interface PlayerIdentity {
  key: YoutubePlayerClientKey;
  clientName: string;
  clientVersion: string;
  clientId: string;
  userAgent: string;
  needsVrDeviceFields: boolean;
  /** tv_samsung (PipePipe PlayerClient.forName Samsung/Tizen device fields). */
  samsungDeviceFields?: boolean;
}

/**
 * PipePipe-style single configured stream player.
 * All clients POST www.youtube.com/youtubei/v1/player with signatureTimestamp.
 */
export class ConfiguredPlayerClient {
  /** mweb / web_safari feed the SABR/UMP rail, which refuses to start unattested. */
  static isSabrCapable(key: YoutubePlayerClientKey): boolean {
    return key === 'mweb' || key === 'web_safari';
  }

  static identity(key: YoutubePlayerClientKey): PlayerIdentity {
    switch (key) {
      case 'android_vr':
        return {
          key: key,
          clientName: ClientsConstants.ANDROID_VR_CLIENT_NAME,
          clientVersion: ClientsConstants.ANDROID_VR_CLIENT_VERSION,
          clientId: ClientsConstants.ANDROID_VR_CLIENT_ID,
          userAgent: ClientsConstants.ANDROID_VR_USER_AGENT,
          needsVrDeviceFields: true
        };
      case 'tv_downgraded':
        return {
          key: key,
          clientName: ClientsConstants.TVHTML5_DOWNGRADED_CLIENT_NAME,
          clientVersion: ClientsConstants.TVHTML5_DOWNGRADED_CLIENT_VERSION,
          clientId: ClientsConstants.TVHTML5_DOWNGRADED_CLIENT_ID,
          userAgent: ClientsConstants.TVHTML5_DOWNGRADED_USER_AGENT,
          needsVrDeviceFields: false
        };
      case 'tv_samsung':
        // PipePipe PlayerClient.forName('tv_samsung') (mirrors yt-dlp):
        // TVHTML5 5.20260707 + Samsung Tizen SMART-TV UA + device fields.
        return {
          key: key,
          clientName: ClientsConstants.TVHTML5_SAMSUNG_CLIENT_NAME,
          clientVersion: ClientsConstants.TVHTML5_SAMSUNG_CLIENT_VERSION,
          clientId: ClientsConstants.TVHTML5_SAMSUNG_CLIENT_ID,
          userAgent: ClientsConstants.TVHTML5_SAMSUNG_USER_AGENT,
          needsVrDeviceFields: false,
          samsungDeviceFields: true
        };
      case 'web_safari':
        return {
          key: key,
          clientName: ClientsConstants.SAFARI_CLIENT_NAME,
          clientVersion: ClientsConstants.SAFARI_CLIENT_VERSION,
          clientId: ClientsConstants.SAFARI_CLIENT_ID,
          userAgent: ClientsConstants.SAFARI_USER_AGENT,
          needsVrDeviceFields: false
        };
      case 'mweb':
      default:
        // PipePipe: mweb body/headers use getClientVersion() (WEB version family).
        // Prefer process cache from WebClientVersionResolver (sw.js / results / hardcoded).
        return {
          key: 'mweb',
          clientName: ClientsConstants.MWEB_CLIENT_NAME,
          clientVersion: WebClientVersionResolver.getCachedOrHardcoded(),
          clientId: ClientsConstants.MWEB_CLIENT_ID,
          userAgent: ClientsConstants.MWEB_USER_AGENT,
          needsVrDeviceFields: false
        };
    }
  }

  /**
   * @param useWebAuth Cookie+SAPISIDHASH — attaches to ANY client when a cookie
   *   credential exists, including tv_downgraded (PipePipe addLoggedInHeaders:
   *   TVHTML5 /player is authed via Cookie+SAPISIDHASH, not OAuth).
   * @param useTvAuth  Bearer for tv_downgraded only (SmartTube OAuth-only fallback).
   */
  static async fetch(
    key: YoutubePlayerClientKey,
    ctx: ClientFetchContext,
    httpClient: YouTubeHttpClient,
    useWebAuth: boolean = false,
    useTvAuth: boolean = false
  ): Promise<ClientFetchResult | undefined> {
    if (key === 'visionos') {
      return ConfiguredPlayerClient.fetchVisionOs(ctx, httpClient, useWebAuth);
    }
    if (!ctx.signatureTimestamp || ctx.signatureTimestamp <= 0) {
      logger.warn(`[${key}] No signatureTimestamp, skipping stream player`);
      return undefined;
    }

    const id = ConfiguredPlayerClient.identity(key);
    const isTvClient = key === 'tv_downgraded' || key === 'tv_samsung';
    const cpn = generateContentPlaybackNonce();
    const client: Record<string, Object> = {
      'utcOffsetMinutes': 0,
      'timeZone': 'UTC',
      'hl': ctx.hl,
      'gl': ctx.gl,
      'userAgent': id.userAgent,
      'clientName': id.clientName,
      'clientVersion': id.clientVersion
    };
    if (isTvClient) {
      // SmartTube v32.83 QueryBuilder / AppClient.TV_DOWNGRADED parity
      client['clientScreen'] = ClientsConstants.WATCH_CLIENT_SCREEN;
      client['acceptLanguage'] = ctx.hl;
      client['acceptRegion'] = ctx.gl;
      if (key === 'tv_downgraded') {
        client['browserName'] = ClientsConstants.TVHTML5_DOWNGRADED_BROWSER_NAME;
        client['browserVersion'] = ClientsConstants.TVHTML5_DOWNGRADED_BROWSER_VERSION;
      }
    }
    if (id.needsVrDeviceFields) {
      client['deviceMake'] = ClientsConstants.ANDROID_VR_DEVICE_MAKE;
      client['deviceModel'] = ClientsConstants.ANDROID_VR_DEVICE_MODEL;
      client['androidSdkVersion'] = parseInt(ClientsConstants.ANDROID_VR_SDK_VERSION, 10);
      client['osName'] = 'Android';
      client['osVersion'] = ClientsConstants.ANDROID_VR_OS_VERSION;
    }
    if (id.samsungDeviceFields) {
      client['deviceMake'] = ClientsConstants.TVHTML5_SAMSUNG_DEVICE_MAKE;
      client['deviceModel'] = ClientsConstants.TVHTML5_SAMSUNG_DEVICE_MODEL;
      client['osName'] = ClientsConstants.TVHTML5_SAMSUNG_OS_NAME;
      client['osVersion'] = ClientsConstants.TVHTML5_SAMSUNG_OS_VERSION;
    }
    if (ctx.visitorData && ctx.visitorData.length > 0) {
      client['visitorData'] = ctx.visitorData;
    }

    const contentPlaybackContext: Record<string, Object> = {
      'html5Preference': 'HTML5_PREF_WANTS',
      'signatureTimestamp': ctx.signatureTimestamp
    };
    if (isTvClient) {
      contentPlaybackContext['lactMilliseconds'] = 60000;
      contentPlaybackContext['isInlinePlaybackNoAd'] = true;
    }
    const playbackContext: Record<string, Object> = {
      'contentPlaybackContext': contentPlaybackContext
    };
    if (isTvClient) {
      // SmartTube QueryBuilder: setting supportXhr=false ensures TV returns direct adaptiveFormats URLs.
      playbackContext['devicePlaybackCapabilities'] = {
        'supportsVp9Encoding': true,
        'supportXhr': false
      } as Record<string, Object>;
    }
    // RELOAD_PLAYER echo (PipePipe appendReloadPlaybackContext): the token of a
    // server-requested player reload goes back into the re-probe request so the
    // server can mint a fresh streaming URL / ustreamer config for this session.
    // Only the mid-playback re-probe (reprobeSabrInfo) sets it.
    if (ctx.reloadPlaybackToken && ctx.reloadPlaybackToken.length > 0) {
      playbackContext['reloadPlaybackContext'] = {
        'reloadPlaybackParams': {
          'token': ctx.reloadPlaybackToken
        } as Record<string, Object>
      } as Record<string, Object>;
      logger.info(`[${key}] reload playback token attached len=${ctx.reloadPlaybackToken.length}`);
    }

    const contextObj: Record<string, Object> = { 'client': client };
    if (isTvClient) {
      contextObj['user'] = {
        'enableSafetyMode': false,
        'lockedSafetyMode': false
      } as Record<string, Object>;
    }
    const payload: Record<string, Object> = {
      'context': contextObj,
      'playbackContext': playbackContext,
      'cpn': cpn,
      'videoId': ctx.videoId,
      'contentCheckOk': true,
      'racyCheckOk': true
    };

    // Stage 2 identity pass: non-TV clients carry the pinned session
    // visitorData and, when the injected hook can mint one fast enough, a
    // player PoToken bound per the home page experiment flags (PipePipe 5.3.0:
    // content binding mints per videoId, session binding reuses the session
    // token). TV clients stay token-free (PipePipe 7673caed for tv_downgraded;
    // tv_samsung follows the same rule — upstream never pots TVHTML5).
    // A missing/slow/failed hook never blocks extraction.
    const isTokenFreeTvClient = key === 'tv_downgraded' || key === 'tv_samsung';
    let playerPoToken: string | undefined = undefined;
    if (!isTokenFreeTvClient) {
      const ctxKey = ctx.authContextKey && ctx.authContextKey.length > 0
        ? ctx.authContextKey : currentSabrAuthContextKey();
      const identityVisitorData = SessionIdentityManager.current(ctxKey)?.visitorData || '';
      if (identityVisitorData) {
        client['visitorData'] = identityVisitorData;
      }
      try {
        playerPoToken = await withTimeoutMs(
          SessionIdentityManager.getPlayerPoToken(
            id.clientName, id.clientVersion, id.userAgent, ctx.videoId, ctxKey,
            ConfiguredPlayerClient.isSabrCapable(key)),
          ConfiguredPlayerClient.isSabrCapable(key)
            ? SABR_PLAYER_PO_TOKEN_TIMEOUT_MS : PLAYER_PO_TOKEN_TIMEOUT_MS);
      } catch (e) {
        if (e instanceof AuthContextStaleError) {
          throw e;
        }
        logger.warn(`[${key}] player PoToken hook failed: ${String(e)}`);
      }
      if (playerPoToken) {
        // The mint may have re-pinned the identity (BotGuard home bootstrap).
        // The body must carry the SAME visitorData the token was minted against.
        const mintedVisitorData = SessionIdentityManager.current(ctxKey)?.visitorData || '';
        if (mintedVisitorData) {
          client['visitorData'] = mintedVisitorData;
        }
        payload['serviceIntegrityDimensions'] = {
          'poToken': playerPoToken
        } as Record<string, Object>;
        logger.info(`[${key}] player PoToken applied len=${playerPoToken.length} `
          + `hasVisitorData=${mintedVisitorData.length > 0} ctx=${ctxKey}`);
      } else if (ConfiguredPlayerClient.isSabrCapable(key)) {
        // SABR/UMP refuses to start unattested (PipePipe SabrSessionHelper
        // parity). Fail during extraction so the caller can fall back once to
        // a token-free endpoint instead of building an unplayable SABR lease.
        logger.warn(`[${key}] player PoToken unavailable for SABR-capable client ctx=${ctxKey}`);
        throw new PoTokenUnavailableError(
          `player PoToken unavailable client=${key} ctx=${ctxKey}`, ctxKey);
      } else {
        logger.debug(`[${key}] player PoToken unavailable, sending without integrity dimensions`);
      }
    }

    const headers: Record<string, string> = {
      'Content-Type': 'application/json',
      'User-Agent': id.userAgent,
      'X-YouTube-Client-Name': id.clientId,
      'X-YouTube-Client-Version': id.clientVersion
    };
    if (isTvClient && ctx.visitorData && ctx.visitorData.length > 0) {
      headers['X-Goog-Visitor-Id'] = ctx.visitorData;
    }

    // PipePipe addLoggedInHeaders: Cookie+SAPISIDHASH attaches to any client
    // (TVHTML5 included) when a cookie credential exists. OAuth Bearer stays a
    // TV-only fallback for OAuth-only (cookie-less) sessions; Cookie wins when
    // both rails somehow apply.
    const webAuth = useWebAuth;
    const tvAuth = key === 'tv_downgraded' && !useWebAuth ? useTvAuth : false;

    const url = `${ClientsConstants.YOUTUBEI_V1_URL}player?prettyPrint=false`;
    try {
      const response = await httpClient.postJson(
        url, payload, headers, webAuth, tvAuth, ctx.authSnapshot);
      if (!response || response.responseCode !== 200 || !response.result) {
        logger.warn(`[${key}] stream player HTTP ${response?.responseCode} webAuth=${webAuth} tvAuth=${tvAuth}`);
        return undefined;
      }
      const pr = JSON.parse(response.result as string) as PlayerResponse;
      if (!pr) {
        return undefined;
      }
      // PipePipe accepts response even when streamingData is empty/SABR-shaped.
      const result: ClientFetchResult = {
        streamingData: pr.streamingData,
        cpn: cpn,
        sourceClient: key,
        playerResponse: pr,
        playerPoToken: playerPoToken,
        // Carry forward what this request actually used (PipePipe
        // YoutubePlayerRequest): the media token / SABR session must stay on
        // the same identity + client version, not on a later re-pin.
        playerVisitorData: (client['visitorData'] as string | undefined) ?? undefined,
        playerClientVersion: id.clientVersion
      };
      const sd = pr.streamingData;
      logger.info(`[${key}] status=${pr.playabilityStatus?.status || '(none)'} `
        + `adaptive=${sd?.adaptiveFormats?.length ?? 0} formats=${sd?.formats?.length ?? 0} `
        + `hasServerAbr=${!!sd?.serverAbrStreamingUrl} hasHls=${!!sd?.hlsManifestUrl}`);
      return result;
    } catch (e) {
      logger.warn(`[${key}] fetch failed:`, e);
      return undefined;
    }
  }

  /**
   * PipePipe fetchVisionOsJsonPlayer: token-free guest client.
   * POST youtubei.googleapis.com (GAPIS) — body has NO playbackContext /
   * signatureTimestamp and NO serviceIntegrityDimensions; pot is never minted
   * for this client. visitorData is the pinned session value when available
   * (PipePipe fetches one from innertube when absent; we skip that extra RTT
   * and omit the field instead).
   */
  static async fetchVisionOs(
    ctx: ClientFetchContext,
    httpClient: YouTubeHttpClient,
    useWebAuth: boolean = false
  ): Promise<ClientFetchResult | undefined> {
    const cpn = generateContentPlaybackNonce();
    const client: Record<string, Object> = {
      'clientName': ClientsConstants.VISIONOS_CLIENT_NAME,
      'clientVersion': ClientsConstants.VISIONOS_CLIENT_VERSION,
      'clientScreen': ClientsConstants.WATCH_CLIENT_SCREEN,
      'platform': ClientsConstants.MOBILE_CLIENT_PLATFORM,
      'deviceMake': ClientsConstants.VISIONOS_DEVICE_MAKE,
      'deviceModel': ClientsConstants.VISIONOS_DEVICE_MODEL,
      'osName': ClientsConstants.VISIONOS_OS_NAME,
      'osVersion': ClientsConstants.VISIONOS_OS_VERSION,
      'hl': ctx.hl,
      'gl': ctx.gl,
      'utcOffsetMinutes': 0
    };
    const visitorData = SessionIdentityManager.current(
      ctx.authContextKey && ctx.authContextKey.length > 0
        ? ctx.authContextKey : currentSabrAuthContextKey())?.visitorData
      || ctx.visitorData || '';
    if (visitorData.length > 0) {
      client['visitorData'] = visitorData;
    }

    const payload: Record<string, Object> = {
      'context': {
        'client': client,
        'request': {
          'internalExperimentFlags': [] as Object[],
          'useSsl': true
        } as Record<string, Object>,
        'user': {
          'lockedSafetyMode': false
        } as Record<string, Object>
      } as Record<string, Object>,
      'videoId': ctx.videoId,
      'cpn': cpn,
      'contentCheckOk': true,
      'racyCheckOk': true
    };

    const headers: Record<string, string> = {
      'Content-Type': 'application/json',
      'User-Agent': ClientsConstants.visionOsUserAgent(ctx.gl),
      'X-Goog-Api-Format-Version': '2'
    };

    const url = `${ClientsConstants.YOUTUBEI_V1_GAPIS_URL}player?prettyPrint=false`
      + `&t=${generateTParameter()}&id=${ctx.videoId}`;
    try {
      const response = await httpClient.postJson(
        url, payload, headers, useWebAuth, false, ctx.authSnapshot);
      if (!response || response.responseCode !== 200 || !response.result) {
        logger.warn(`[visionos] stream player HTTP ${response?.responseCode} webAuth=${useWebAuth}`);
        return undefined;
      }
      const pr = JSON.parse(response.result as string) as PlayerResponse;
      if (!pr) {
        return undefined;
      }
      const result: ClientFetchResult = {
        streamingData: pr.streamingData,
        cpn: cpn,
        sourceClient: 'visionos',
        playerResponse: pr
      };
      const sd = pr.streamingData;
      logger.info(`[visionos] status=${pr.playabilityStatus?.status || '(none)'} `
        + `adaptive=${sd?.adaptiveFormats?.length ?? 0} formats=${sd?.formats?.length ?? 0} `
        + `hasServerAbr=${!!sd?.serverAbrStreamingUrl} hasHls=${!!sd?.hlsManifestUrl}`);
      return result;
    } catch (e) {
      logger.warn('[visionos] fetch failed:', e);
      return undefined;
    }
  }

  /**
   * Extra MWEB player used only to recover hlsManifestUrl for live (PipePipe fetchMwebHlsManifest).
   */
  static async fetchMwebHlsOnly(
    ctx: ClientFetchContext,
    httpClient: YouTubeHttpClient,
    useWebAuth: boolean = false
  ): Promise<string | undefined> {
    // Live HLS helper stays anonymous by default (PipePipe); Cookie only if caller opts in.
    const result = await ConfiguredPlayerClient.fetch('mweb', ctx, httpClient, useWebAuth, false);
    return result?.streamingData?.hlsManifestUrl;
  }

  /**
   * PipePipe fetchAndroidReelMuxedFormats (ANDROID reel/reel_item_watch on the
   * GAPIS endpoint) — muxed `formats[]` fallback for the visionos path.
   * PipePipe fires this eagerly on every visionos extraction but only consumes
   * it when the primary result has no streams; we defer the request itself
   * until that fallback is actually needed (one less RTT per extraction).
   * Never authed, never throws into the caller's primary path.
   */
  static async fetchAndroidReelMuxedFormats(
    ctx: ClientFetchContext,
    httpClient: YouTubeHttpClient
  ): Promise<ClientFetchResult | undefined> {
    const cpn = generateContentPlaybackNonce();
    const client: Record<string, Object> = {
      'clientName': ClientsConstants.ANDROID_CLIENT_NAME,
      'clientVersion': ClientsConstants.ANDROID_CLIENT_VERSION,
      'clientScreen': ClientsConstants.WATCH_CLIENT_SCREEN,
      'platform': ClientsConstants.MOBILE_CLIENT_PLATFORM,
      'osName': 'Android',
      'osVersion': ClientsConstants.ANDROID_OS_VERSION,
      'androidSdkVersion': parseInt(ClientsConstants.ANDROID_SDK_VERSION, 10),
      'hl': ctx.hl,
      'gl': ctx.gl,
      'utcOffsetMinutes': 0
    };
    // Same pinned-identity policy as fetchVisionOs: reuse the session value
    // when present, omit the field otherwise (no visitor_id RTT).
    const visitorData = SessionIdentityManager.current(
      ctx.authContextKey && ctx.authContextKey.length > 0
        ? ctx.authContextKey : currentSabrAuthContextKey())?.visitorData
      || ctx.visitorData || '';
    if (visitorData.length > 0) {
      client['visitorData'] = visitorData;
    }

    const payload: Record<string, Object> = {
      'context': {
        'client': client,
        'request': {
          'internalExperimentFlags': [] as Object[],
          'useSsl': true
        } as Record<string, Object>,
        'user': {
          'lockedSafetyMode': false
        } as Record<string, Object>
      } as Record<string, Object>,
      'playerRequest': {
        'videoId': ctx.videoId,
        'cpn': cpn,
        'contentCheckOk': true,
        'racyCheckOk': true
      } as Record<string, Object>,
      'disablePlayerResponse': false
    };

    const headers: Record<string, string> = {
      'Content-Type': 'application/json',
      'User-Agent': ClientsConstants.androidUserAgent(ctx.gl),
      'X-Goog-Api-Format-Version': '2'
    };

    const url = `${ClientsConstants.YOUTUBEI_V1_GAPIS_URL}reel/reel_item_watch?prettyPrint=false`
      + `&t=${generateTParameter()}&id=${ctx.videoId}&$fields=playerResponse`;
    try {
      const response = await httpClient.postJson(url, payload, headers, false, false);
      if (!response || response.responseCode !== 200 || !response.result) {
        logger.warn(`[android_reel] HTTP ${response?.responseCode} video=${ctx.videoId}`);
        return undefined;
      }
      const parsed = JSON.parse(response.result as string) as Record<string, Object>;
      const pr = parsed?.['playerResponse'] as PlayerResponse | undefined;
      const sd = pr?.streamingData;
      if (!sd || !sd.formats || sd.formats.length === 0) {
        logger.info(`[android_reel] no muxed formats video=${ctx.videoId}`);
        return undefined;
      }
      logger.info(`[android_reel] muxed formats=${sd.formats.length} video=${ctx.videoId}`);
      const result: ClientFetchResult = {
        streamingData: sd,
        cpn: cpn,
        sourceClient: 'android_reel',
        playerResponse: pr
      };
      return result;
    } catch (e) {
      // Reel errors must not affect the primary player result.
      logger.warn('[android_reel] fetch failed:', e);
      return undefined;
    }
  }
}

/** Rejects with 'player PoToken timeout' after ms so extraction never stalls. */
function withTimeoutMs<T>(promise: Promise<T>, ms: number): Promise<T> {
  let timerId: number = -1;
  const timeout = new Promise<never>((_resolve, reject) => {
    timerId = setTimeout(() => reject(new Error('player PoToken timeout')), ms);
  });
  return Promise.race([promise, timeout]).finally(() => {
    clearTimeout(timerId);
  });
}
