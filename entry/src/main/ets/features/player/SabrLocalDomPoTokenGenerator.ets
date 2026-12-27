import { HttpDownloader, SessionIdentityManager, PlaybackAuthSnapshot } from 'youtube_core';
import web_webview from '@ohos.web.webview';
import { http } from '@kit.NetworkKit';
import { util } from '@kit.ArkTS';
import { resourceManager } from '@kit.LocalizationKit';
import { AppLog } from '../../common/AppLog';
import {
  parseYoutubePageAttestationBootstrap,
  SabrAttChallengeData,
  YoutubePageAttestationBootstrap
} from './YoutubePageAttestationBootstrap';

const logger = AppLog.getInstance('SabrLocalDomPoToken');
const API_KEY = 'AIzaSyDyT5W0Jh49F30Pqqtyfdf7pDLFKLJoAnw';
const REQUEST_KEY = 'O43z0dpjhgX20SCx4KAo';
// The WebView UA is mobile; app=desktop keeps the WEB home and its WEB attestation (PipePipe f67df3e58).
const YOUTUBE_HOME = 'https://www.youtube.com/?app=desktop&persist_app=1';
const ANONYMOUS_COOKIE = 'PREF=hl=en&gl=US&app=desktop';
/** Fallback only when WebView default UA cannot be queried cleanly. */
export const FALLBACK_SABR_POTOKEN_USER_AGENT: string = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) '
  + 'AppleWebKit/537.36 (KHTML, like Gecko) Chrome/154.0.0.0 Safari/537.36';
/** Backward-compatible alias for existing callers. */
export const SABR_POTOKEN_USER_AGENT: string = FALLBACK_SABR_POTOKEN_USER_AGENT;
/** PipePipe EXPIRY_MARGIN_MS: treat the minter as expired 60s before GenerateIT expiry. */
const EXPIRY_MARGIN_SECONDS = 60;
const MAX_TRACKED_TOKENS = 64;
/**
 * 播放优先：另一个鉴权上下文的非紧急 mint（预取 / 预热）在 minter 仍被活跃
 * 使用时不抢占它 —— 抢占会让正在播放的会话在下一次 mint 时付出 ~3s 的
 * BotGuard bootstrap 代价。
 */
const DEFER_WINDOW_MS = 120000;

/** 一个 token 是由哪个 minter generation、在哪个鉴权上下文下产出的。 */
export interface LocalDomTokenRecord {
  generation: number;
  ctxKey: string;
}

/**
 * Resolve the actual WebView engine UA with the `; wv` token removed
 * (PipePipe SharedWebViewRuntime.getUserAgent parity). BotGuard verifies that
 * home/WAA request headers match the underlying JS runtime engine.
 */
export function resolveSabrWebViewUserAgent(controller: web_webview.WebviewController): string {
  try {
    const raw = controller.getUserAgent();
    if (raw && raw.trim().length > 0) {
      const cleaned = raw.replace(/;\s*wv\b/g, '').trim();
      if (cleaned.length > 0) {
        return cleaned;
      }
    }
  } catch (e) {
    const msg = e instanceof Error ? e.message : String(e);
    logger.warn(`resolveSabrWebViewUserAgent fallback: ${msg}`);
  }
  return FALLBACK_SABR_POTOKEN_USER_AGENT;
}

/**
 * Local-DOM PoToken generator (PipePipe 5.3.0 LocalDomPoTokenProvider parity).
 *
 * The BotGuard attestation bootstrap is parsed from the YouTube home page
 * (ytcfg.set / window.ytAtN): the embedded challenge is bound to the page
 * session's EVENT_ID, which is injected into the WebView before BotGuard
 * runs. Tokens minted from an out-of-band /att/get challenge are rejected by
 * SABR at the ~60s boundary (PipePipe issue #2820 / BgUtils PR#44).
 *
 * The minted token binding follows the home page experiment flags:
 * content -> mint per identifier (videoId); session -> mint once against the
 * DataSync ID (signed-in) or the bootstrap visitorData (anonymous) and reuse.
 */
export class SabrLocalDomPoTokenGenerator {
  private controller: web_webview.WebviewController;
  private resourceManager: resourceManager.ResourceManager;
  private readonly userAgent: string;
  private bootstrap?: YoutubePageAttestationBootstrap;
  private sessionPoToken?: Uint8Array;
  private expiresAtMs: number = 0;
  /** Serializes bootstraps: one BotGuard runtime, one minter at a time. */
  private initChain: Promise<void> = Promise.resolve();
  /** Auth/identity epoch. invalidateAll() bumps it; an initialize() that resolves
   *  across the bump must not pin the old identity or install its bootstrap. */
  private epoch: number = 0;
  /** Per-context invalidation epochs: invalidate(ctxKey) must abort queued /
   *  in-flight bootstraps of that context even before their first completion,
   *  without disturbing another context's already installed minter. */
  private ctxEpochs: Map<string, number> = new Map<string, number>();
  private generationCounter: number = 0;
  private currentGeneration: number = 0;
  /** Auth context the installed minter was bootstrapped under. */
  private currentCtxKey: string = '';
  private lastUseMs: number = 0;
  private mintedTokenRecords: Map<string, LocalDomTokenRecord> = new Map<string, LocalDomTokenRecord>();

  constructor(
    controller: web_webview.WebviewController,
    resourceManager: resourceManager.ResourceManager,
    userAgent: string = FALLBACK_SABR_POTOKEN_USER_AGENT
  ) {
    this.controller = controller;
    this.resourceManager = resourceManager;
    this.userAgent = userAgent || FALLBACK_SABR_POTOKEN_USER_AGENT;
  }

  /**
   * Mint a PoToken for `identifier` under the auth context `ctxKey`.
   *
   * `urgent` marks playback-critical mints (a live SABR session / the /player
   * request of the item being played). Non-urgent mints (queue prefetch, warm
   * ups) must not evict a minter another context used moments ago — evicting
   * costs a ~3s BotGuard bootstrap on the playing session's next mint, so they
   * are deferred (undefined) while the minter is in active use.
   */
  private ctxEpochOf(ctxKey: string): number {
    return this.ctxEpochs.get(ctxKey) ?? 0;
  }

  private bumpCtxEpoch(ctxKey: string): void {
    this.ctxEpochs.set(ctxKey, this.ctxEpochOf(ctxKey) + 1);
  }

  private isInitCurrent(ctxKey: string, globalEpoch: number, ctxEpoch: number): boolean {
    return globalEpoch === this.epoch && ctxEpoch === this.ctxEpochOf(ctxKey);
  }

  async mint(ctxKey: string, identifier: string, forceRefresh: boolean,
    urgent: boolean = true, authSnapshot?: PlaybackAuthSnapshot): Promise<Uint8Array | undefined> {
    const minterUsable = !!this.bootstrap && Date.now() < this.expiresAtMs;
    if (minterUsable && this.currentCtxKey !== ctxKey && !urgent && !forceRefresh
      && Date.now() - this.lastUseMs < DEFER_WINDOW_MS) {
      logger.info(`mint deferred ctx=${ctxKey} activeCtx=${this.currentCtxKey} id=${identifier}`);
      return undefined;
    }
    const epoch = this.epoch;
    const ctxEpoch = this.ctxEpochOf(ctxKey);
    await this.initialize(ctxKey, forceRefresh, authSnapshot);
    if (!this.isInitCurrent(ctxKey, epoch, ctxEpoch)) {
      throw new Error('attestation bootstrap invalidated during initialize');
    }
    this.lastUseMs = Date.now();
    const bootstrap = this.bootstrap!;
    if (bootstrap.binding === 'session') {
      if (this.sessionPoToken && this.currentGeneration > 0) {
        this.trackMintedToken(this.sessionPoToken, this.currentGeneration, ctxKey);
      }
      return this.sessionPoToken;
    }
    const token = await this.mintIdentifier(identifier);
    if (token && token.length > 0 && this.currentGeneration > 0) {
      this.trackMintedToken(token, this.currentGeneration, ctxKey);
    }
    return token;
  }

  generationOf(token: Uint8Array): LocalDomTokenRecord | undefined {
    if (!token || token.length === 0) {
      return undefined;
    }
    return this.mintedTokenRecords.get(poTokenBytesToString(token));
  }

  private trackMintedToken(token: Uint8Array, generation: number, ctxKey: string): void {
    const key = poTokenBytesToString(token);
    if (this.mintedTokenRecords.has(key)) {
      this.mintedTokenRecords.delete(key);
    }
    this.mintedTokenRecords.set(key, { generation: generation, ctxKey: ctxKey });
    while (this.mintedTokenRecords.size > MAX_TRACKED_TOKENS) {
      const oldest = this.mintedTokenRecords.keys().next();
      if (oldest.done) {
        break;
      }
      this.mintedTokenRecords.delete(oldest.value);
    }
  }

  /**
   * PipePipe LocalDomPoTokenProvider.invalidate(): drop the current bootstrap
   * and minter so the next mint re-fetches the home page and starts a fresh
   * attestation session. Scoped to `ctxKey`: a minter bootstrapped for another
   * auth context is left alone, and `expectedGeneration` additionally protects
   * a newer minter (PipePipe tokenGeneration isolation).
   */
  invalidate(ctxKey: string, expectedGeneration?: number): void {
    if (expectedGeneration !== undefined
      && (this.currentGeneration !== expectedGeneration || this.currentCtxKey !== ctxKey)) {
      logger.info(`invalidate skipped: expectedGen=${expectedGeneration} currentGen=${this.currentGeneration} `
        + `ctx=${ctxKey} activeCtx=${this.currentCtxKey || '(none)'}`);
      return;
    }
    // Bump the per-context epoch FIRST: any queued / in-flight initialize() of
    // this context (even before currentCtxKey was ever installed) will see the
    // mismatch and refuse to install its bootstrap / pin an old identity.
    this.bumpCtxEpoch(ctxKey);
    if (this.currentCtxKey === ctxKey) {
      this.bootstrap = undefined;
      this.sessionPoToken = undefined;
      this.expiresAtMs = 0;
      this.currentGeneration = 0;
      this.currentCtxKey = '';
    } else {
      logger.info(`invalidate ctx=${ctxKey} activeCtx=${this.currentCtxKey || '(none)'} `
        + '(only in-flight init of target ctx fenced)');
    }
  }

  /** Credential change: every context's minter is stale. */
  invalidateAll(): void {
    this.epoch++;
    this.ctxEpochs.clear();
    this.bootstrap = undefined;
    this.sessionPoToken = undefined;
    this.expiresAtMs = 0;
    this.currentGeneration = 0;
    this.currentCtxKey = '';
  }

  /**
   * Idempotent bootstrap, serialized through one chain: concurrent mints never
   * interleave runJavaScript on the singleton BotGuard state, and a bootstrap
   * another caller already installed for the SAME context is reused.
   */
  private initialize(ctxKey: string, force: boolean,
    authSnapshot?: PlaybackAuthSnapshot): Promise<void> {
    const globalEpoch = this.epoch;
    const ctxEpoch = this.ctxEpochOf(ctxKey);
    const run = this.initChain.then(async () => {
      if (!force && this.bootstrap && this.currentCtxKey === ctxKey && Date.now() < this.expiresAtMs) {
        return;
      }
      await this.doInitialize(ctxKey, authSnapshot, globalEpoch, ctxEpoch);
    });
    this.initChain = run.catch(() => {
    });
    return run;
  }

  private async doInitialize(ctxKey: string, authSnapshot: PlaybackAuthSnapshot | undefined,
    globalEpoch: number, ctxEpoch: number): Promise<void> {
    if (!this.isInitCurrent(ctxKey, globalEpoch, ctxEpoch)) {
      throw new Error('attestation bootstrap invalidated before initialize');
    }
    logger.info(`initialization start ctx=${ctxKey}`);
    const helperBytes: Uint8Array = this.resourceManager.getRawFileContentSync('sabr_po_token.js');
    const helper = new util.TextDecoder('utf-8').decodeWithStream(helperBytes);
    await this.runJs(helper);
    if (!this.isInitCurrent(ctxKey, globalEpoch, ctxEpoch)) {
      throw new Error('attestation bootstrap invalidated during helper setup');
    }

    // 播放鉴权上下文决定 bootstrap 身份 —— 只使用捕获的不可变凭据快照，
    // 绝不读实时 AuthSessionManager：已登录但关闭播放鉴权时必须按匿名 bootstrap；
    // 且排队/执行期间切换开关不能把新凭据 mint 结果装进旧上下文的 key。
    const loggedIn = authSnapshot?.hasWebAuth === true;
    const loginCookie = loggedIn ? (authSnapshot?.webCookie || '') : '';
    const pageHtml = await requestText(
      YOUTUBE_HOME,
      http.RequestMethod.GET,
      this.userAgent,
      undefined,
      undefined,
      {
        'Accept-Language': 'en-US',
        'Cookie': loginCookie.length > 0 ? loginCookie : ANONYMOUS_COOKIE
      });
    if (!this.isInitCurrent(ctxKey, globalEpoch, ctxEpoch)) {
      throw new Error('attestation bootstrap invalidated during home fetch');
    }
    const bootstrap = parseYoutubePageAttestationBootstrap(pageHtml);
    if (bootstrap.binding === 'none') {
      throw new Error('YouTube home does not enable a supported PO token binding');
    }
    logger.info(`bootstrap parsed client=${bootstrap.clientName} version=${bootstrap.clientVersion} `
      + `binding=${bootstrap.binding} loggedIn=${loggedIn} ctx=${ctxKey}`);

    let interpreter = bootstrap.challenge.interpreterJavascript;
    if (!interpreter) {
      interpreter = await requestText(
        bootstrap.challenge.interpreterUrl!, http.RequestMethod.GET, this.userAgent, undefined, undefined);
      if (!this.isInitCurrent(ctxKey, globalEpoch, ctxEpoch)) {
        throw new Error('attestation bootstrap invalidated during interpreter fetch');
      }
    }

    const runScript = `yourpipeRunBotGuard(${JSON.stringify(bootstrap.eventId)},`
      + `${JSON.stringify(buildChallengePayload(bootstrap.challenge, interpreter))});true`;
    await this.runJs(runScript);
    await this.waitForStatus('botguard-ready', 15000);
    const botguardResult = await this.runJs('window.__yourpipeSabr.botguardResponse');
    const botguardResponse = decodeJsString(botguardResult);
    if (!this.isInitCurrent(ctxKey, globalEpoch, ctxEpoch)) {
      throw new Error('attestation bootstrap invalidated during BotGuard');
    }

    const integrityBody = await requestText(
      'https://jnn-pa.googleapis.com/$rpc/google.internal.waa.v1.Waa/GenerateIT',
      http.RequestMethod.POST,
      this.userAgent,
      JSON.stringify([REQUEST_KEY, botguardResponse]),
      'application/json+protobuf');
    if (!this.isInitCurrent(ctxKey, globalEpoch, ctxEpoch)) {
      throw new Error('attestation bootstrap invalidated during GenerateIT');
    }
    const integrity = JSON.parse(integrityBody) as Object[];
    const integrityBase64 = String(integrity[0]);
    const expirationSeconds = Number(integrity[1]);
    const integrityBytes = decodeBase64Url(integrityBase64);
    const createResult = await this.runJs(
      `yourpipeCreateMinter(new Uint8Array([${bytesToCsv(integrityBytes)}]))`);
    const createStatus = decodeJsString(createResult);
    if (createStatus !== 'minter-ready') {
      const jsError = decodeJsString(
        await this.runJs('window.__yourpipeSabr.error'));
      throw new Error(`Local DOM minter creation failed: ${jsError || createStatus}`);
    }
    if (!this.isInitCurrent(ctxKey, globalEpoch, ctxEpoch)) {
      throw new Error('attestation bootstrap invalidated during minter creation');
    }

    let sessionPoToken: Uint8Array | undefined = undefined;
    if (bootstrap.binding === 'session') {
      let sessionBinding: string;
      if (loggedIn) {
        if (!bootstrap.dataSyncId) {
          throw new Error('Authenticated YouTube home has no Data Sync ID');
        }
        sessionBinding = bootstrap.dataSyncId;
      } else {
        sessionBinding = bootstrap.visitorData;
      }
      sessionPoToken = await this.mintIdentifier(sessionBinding);
    }

    if (!this.isInitCurrent(ctxKey, globalEpoch, ctxEpoch)) {
      throw new Error('attestation bootstrap invalidated during minter setup');
    }
    this.bootstrap = bootstrap;
    this.sessionPoToken = sessionPoToken;
    this.expiresAtMs = Date.now()
      + Math.max(EXPIRY_MARGIN_SECONDS, expirationSeconds - EXPIRY_MARGIN_SECONDS) * 1000;
    this.currentGeneration = ++this.generationCounter;
    this.currentCtxKey = ctxKey;
    if (sessionPoToken && sessionPoToken.length > 0) {
      this.trackMintedToken(sessionPoToken, this.currentGeneration, ctxKey);
    }

    // PipePipe parity: the mweb PoToken path runs on the bootstrap identity —
    // the home page visitorData drives /player, the UMP session and (for
    // anonymous session binding) the session token itself. Pinned per auth
    // context, never process-wide.
    SessionIdentityManager.pin(bootstrap.visitorData, ctxKey);
    logger.info(`initialization complete gen=${this.currentGeneration} ctx=${ctxKey} `
      + `expiresIn=${expirationSeconds}s binding=${bootstrap.binding}`);
  }

  private async mintIdentifier(identifier: string): Promise<Uint8Array | undefined> {
    const result = await this.runJs(
      `yourpipeMintPoToken(${JSON.stringify(identifier)})`);
    const csv = decodeJsString(result);
    if (!csv) {
      return undefined;
    }
    const parts = csv.split(',');
    const bytes = new Uint8Array(parts.length);
    for (let i = 0; i < parts.length; i++) {
      bytes[i] = parseInt(parts[i], 10) & 0xff;
    }
    return bytes;
  }

  /**
   * runJavaScript with a hard cap: a wedged ArkWeb bridge must fail fast so the
   * mint layer above can drop the poisoned promise instead of hanging playback.
   */
  private runJs(script: string, timeoutMs: number = 6000): Promise<string> {
    return Promise.race([
      this.controller.runJavaScript(script),
      new Promise<never>((_resolve, reject) => {
        setTimeout(() => reject(new Error(`runJavaScript timeout ${timeoutMs}ms`)), timeoutMs);
      })
    ]);
  }

  private async waitForStatus(expected: string, timeoutMs: number): Promise<void> {
    const deadline = Date.now() + timeoutMs;
    while (Date.now() < deadline) {
      const raw = await this.runJs('window.__yourpipeSabr.status', 3000);
      const status = decodeJsString(raw);
      if (status === expected) {
        return;
      }
      if (status === 'error') {
        const error = decodeJsString(await this.runJs('window.__yourpipeSabr.error', 3000));
        throw new Error(error || 'Local DOM BotGuard failed');
      }
      await sleep(50);
    }
    throw new Error(`Local DOM status timeout: ${expected}`);
  }
}

/** PipePipe buildSabrAttChallengeData: the JS helper reads the wrapped shape. */
function buildChallengePayload(
  challenge: SabrAttChallengeData,
  interpreterJavascript: string
): Record<string, Object> {
  return {
    'interpreterJavascript': {
      'privateDoNotAccessOrElseSafeScriptWrappedValue': interpreterJavascript
    } as Record<string, Object>,
    'program': challenge.program,
    'globalName': challenge.globalName
  };
}

async function requestText(
  url: string,
  method: http.RequestMethod,
  userAgent: string,
  body?: string,
  contentType?: string,
  extraHeaders?: Record<string, string>
): Promise<string> {
  const request = http.createHttp();
  try {
    const headers: Record<string, string> = {
      'User-Agent': userAgent || FALLBACK_SABR_POTOKEN_USER_AGENT,
      'Accept': contentType ? 'application/json' : '*/*'
    };
    if (contentType) {
      headers['Content-Type'] = contentType;
      headers['x-goog-api-key'] = API_KEY;
      headers['x-user-agent'] = 'grpc-web-javascript/0.1';
    }
    if (extraHeaders) {
      Object.keys(extraHeaders).forEach((key: string) => {
        headers[key] = extraHeaders[key];
      });
    }
    const options: http.HttpRequestOptions = {
      method: method,
      header: headers,
      extraData: body,
      connectTimeout: 15000,
      readTimeout: 30000
    };
    HttpDownloader.applyProxyToOptions(options, url);
    const response = await request.request(url, options);
    if (response.responseCode !== 200) {
      throw new Error(`HTTP ${response.responseCode} for ${url}`);
    }
    return typeof response.result === 'string' ? response.result : String(response.result);
  } finally {
    request.destroy();
  }
}

function decodeJsString(value: string): string {
  if (value.length >= 2 && value.startsWith('"') && value.endsWith('"')) {
    return JSON.parse(value) as string;
  }
  return value;
}

function decodeBase64Url(value: string): Uint8Array {
  // Normalize base64url (RFC 4648 §5, '.' as padding) to standard base64 and
  // decode via the platform API. The previous hand-rolled decoder stopped at
  // the first non-alphabet character and never required '=' padding; keep that
  // tolerance by decoding only the valid alphabet prefix, padded to a full
  // quantum (a lone leftover char carries 6 bits and decodes to nothing).
  const normalized = value.replace(/-/g, '+').replace(/_/g, '/').replace(/\./g, '=');
  const match = normalized.match(/^[A-Za-z0-9+/]*/);
  let prefix = match ? match[0] : '';
  if (prefix.length % 4 === 1) {
    prefix = prefix.substring(0, prefix.length - 1);
  }
  while (prefix.length % 4 !== 0) {
    prefix += '=';
  }
  return new util.Base64Helper().decodeSync(prefix);
}

function bytesToCsv(bytes: Uint8Array): string {
  let result = '';
  for (let i = 0; i < bytes.length; i++) {
    if (i > 0) result += ',';
    result += bytes[i].toString();
  }
  return result;
}

function bytesToBase64Url(bytes: Uint8Array): string {
  // Standard base64 from platform API, then make it URL-safe (RFC 4648 §5):
  //   '+' -> '-', '/' -> '_', strip '=' padding.
  const helper = new util.Base64Helper();
  const standard = helper.encodeToStringSync(bytes);
  let out = '';
  for (let i = 0; i < standard.length; i++) {
    const c = standard.charAt(i);
    if (c === '+') {
      out += '-';
    } else if (c === '/') {
      out += '_';
    } else if (c === '=') {
      break;
    } else {
      out += c;
    }
  }
  return out;
}

export function poTokenBytesToString(token: Uint8Array): string {
  return bytesToBase64Url(token);
}

function sleep(ms: number): Promise<void> {
  return new Promise<void>((resolve) => setTimeout(resolve, ms));
}
