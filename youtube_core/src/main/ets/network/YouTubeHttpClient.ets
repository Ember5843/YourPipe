import { YTCoreLogger } from '../common/YTCoreLogger';
import { http } from '@kit.NetworkKit';
import { HttpDownloader, HttpAbortToken, HttpError } from './HttpDownloader';
import { CookieJar, Cookie } from './CookieJar';
import { Localization } from '../model/Localization';
import { ContentCountry } from '../model/ContentCountry';
import { ClientsConstants } from '../model/ClientsConstants';
import { AuthSessionManager } from '../auth/AuthSessionManager';
import { PlaybackAuthSnapshot } from '../auth/PlaybackAuthSnapshot';
import { buildWebRailHeaders, SOCS_CONSENT_COOKIE } from '../auth/WebRailHeaders';
import { ClientVersionGet } from '../common/WebClientVersionResolver';

const logger = YTCoreLogger.getInstance('YouTubeHttpClient');

/**
 * YouTube HTTP 客户端
 * 封装 HttpDownloader 和 CookieJar，提供自动 Cookie 管理和 YouTube 专用请求头
 */
export class YouTubeHttpClient implements ClientVersionGet {
  private static requestSequence: number = 0;
  private downloader: HttpDownloader = new HttpDownloader();
  private cookieJar: CookieJar;
  private localization: Localization;
  private contentCountry: ContentCountry;
  private context: Context;
  private authSession?: AuthSessionManager;

  private static safeRequestTarget(url: string): string {
    const match = /^(https?:\/\/[^/?#]+)([^?#]*)/.exec(url);
    return match ? `${match[1]}${match[2] || '/'}` : '(invalid-url)';
  }

  private static nextRequestId(): number {
    YouTubeHttpClient.requestSequence++;
    return YouTubeHttpClient.requestSequence;
  }

  // 默认 YouTube 请求头
  private static readonly DEFAULT_USER_AGENT: string =
    'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36';

  private static readonly DEFAULT_HEADERS: Record<string, string> = {
    'Accept': 'text/html,application/xhtml+xml,application/xml;q=0.9,image/webp,*/*;q=0.8',
    'Accept-Language': 'en-US,en;q=0.9',
    'Accept-Encoding': 'gzip, deflate, br',
    'DNT': '1',
    'Connection': 'keep-alive',
    'Upgrade-Insecure-Requests': '1',
    'Sec-Fetch-Dest': 'document',
    'Sec-Fetch-Mode': 'navigate',
    'Sec-Fetch-Site': 'none',
    'Sec-Fetch-User': '?1',
    'Cache-Control': 'max-age=0'
  };

  constructor(context: Context, localization?: Localization, contentCountry?: ContentCountry) {
    this.context = context;
    this.cookieJar = new CookieJar(context);
    this.localization = localization || Localization.DEFAULT;
    this.contentCountry = contentCountry || ContentCountry.DEFAULT;
    this.authSession = AuthSessionManager.getInstance() || undefined;
    logger.info('Context initialized');
  }

  setAuthSession(authSession?: AuthSessionManager): void {
    this.authSession = authSession;
  }

  /**
   * 初始化：从持久化存储加载 Cookie
   */
  async initialize(): Promise<void> {
    await this.cookieJar.load();
    logger.info('Initialized');
  }

  /**
   * 发送 GET 请求
   * 默认匿名。withAuth=true → 仅 Cookie+SAPISIDHASH（WEB）。
   * withTvAuth=true → 仅 Bearer（TV）。二者都 false 绝不附加登录头。
   */
  async get(
    url: string,
    customHeaders?: Record<string, string | string[]>,
    withAuth: boolean = false,
    withTvAuth: boolean = false,
    authSnapshot?: PlaybackAuthSnapshot
  ): Promise<http.HttpResponse> {
    const requestId = YouTubeHttpClient.nextRequestId();
    const target = YouTubeHttpClient.safeRequestTarget(url);
    const startedAt = Date.now();
    logger.info(`[NET] id=${requestId} phase=start method=GET target=${target} `
      + `webAuth=${withAuth} tvAuth=${withTvAuth}`
      + `${authSnapshot ? ' ctx=' + authSnapshot.contextKey : ''}`);
    const headers = await this.prepareHeaders(customHeaders, url, withAuth, withTvAuth, authSnapshot);
    try {
      const response: http.HttpResponse = await this.downloader.request('GET', url, headers, undefined, this.localization);
      this.saveCookiesFromResponse(response, url);
      logger.info(`[NET] id=${requestId} phase=complete method=GET target=${target} status=${response.responseCode} elapsed=${Date.now() - startedAt}ms`);
      return response;
    } catch (e) {
      logger.error(`[NET] id=${requestId} phase=failed method=GET target=${target} elapsed=${Date.now() - startedAt}ms error=${String(e)}`);
      if (e instanceof HttpError) {
        throw e;
      }
      throw new Error(String(e));
    }
  }

  /**
   * 发送 POST 请求
   * 默认匿名。withAuth=WEB Cookie；withTvAuth=Bearer；均 false 则无登录头。
   */
  async post(
    url: string,
    data?: string,
    customHeaders?: Record<string, string | string[]>,
    contentType?: string,
    withAuth: boolean = false,
    withTvAuth: boolean = false,
    authSnapshot?: PlaybackAuthSnapshot
  ): Promise<http.HttpResponse> {
    const requestId = YouTubeHttpClient.nextRequestId();
    const target = YouTubeHttpClient.safeRequestTarget(url);
    const startedAt = Date.now();
    logger.info(`[NET] id=${requestId} phase=start method=POST target=${target} `
      + `webAuth=${withAuth} tvAuth=${withTvAuth} bytes=${data?.length ?? 0}`
      + `${authSnapshot ? ' ctx=' + authSnapshot.contextKey : ''}`);
    const headers = await this.prepareHeaders(customHeaders, url, withAuth, withTvAuth, authSnapshot);

    const postHeaders: Record<string, string[]> = {};
    const headerKeys = Object.keys(headers);
    for (let i = 0; i < headerKeys.length; i++) {
      const key = headerKeys[i];
      const value = headers[key];
      if (Array.isArray(value)) {
        postHeaders[key] = value;
      } else {
        postHeaders[key] = [value];
      }
    }

    try {
      const response: http.HttpResponse = await this.downloader.post(url, data, postHeaders, this.localization, contentType);
      this.saveCookiesFromResponse(response, url);
      logger.info(`[NET] id=${requestId} phase=complete method=POST target=${target} status=${response.responseCode} elapsed=${Date.now() - startedAt}ms`);
      return response;
    } catch (e) {
      logger.error(`[NET] id=${requestId} phase=failed method=POST target=${target} elapsed=${Date.now() - startedAt}ms error=${String(e)}`);
      if (e instanceof HttpError) {
        throw e;
      }
      throw new Error(String(e));
    }
  }

  /**
   * 发送 POST JSON 请求。默认匿名。
   * withAuth = WEB Cookie+SAPISIDHASH only；withTvAuth = Bearer only.
   */
  async postJson(
    url: string,
    data?: object,
    customHeaders?: Record<string, string | string[]>,
    withAuth: boolean = false,
    withTvAuth: boolean = false,
    authSnapshot?: PlaybackAuthSnapshot
  ): Promise<http.HttpResponse> {
    const jsonData = data ? JSON.stringify(data) : undefined;
    return this.post(url, jsonData, customHeaders, 'application/json', withAuth, withTvAuth, authSnapshot);
  }

  /**
   * Binary POST for SABR (protobuf body, UMP ARRAY_BUFFER response).
   * Caller owns headers. Auth: WEB Cookie only when withAuth (never OAuth Bearer on SABR).
   * onData reports response body bytes as they arrive (connection-speed metering).
   */
  async postBinary(
    url: string,
    data: Uint8Array,
    customHeaders?: Record<string, string | string[]>,
    withAuth: boolean = false,
    onData?: (bytes: number) => void,
    abortToken?: HttpAbortToken,
    enableRetry: boolean = true
  ): Promise<http.HttpResponse> {
    return this.postBinaryInner(
      url, data, customHeaders, withAuth, onData, abortToken, enableRetry, undefined, false);
  }

  /**
   * Binary POST whose response body is delivered chunk-by-chunk to `onChunk`
   * and never buffered (PipePipe postStreaming parity). The returned response
   * carries status/headers only.
   */
  async postBinaryStreaming(
    url: string,
    data: Uint8Array,
    customHeaders?: Record<string, string | string[]>,
    withAuth: boolean = false,
    onChunk?: (chunk: Uint8Array) => void,
    onData?: (bytes: number) => void,
    abortToken?: HttpAbortToken,
    enableRetry: boolean = true
  ): Promise<http.HttpResponse> {
    return this.postBinaryInner(
      url, data, customHeaders, withAuth, onData, abortToken, enableRetry, onChunk, true);
  }

  private async postBinaryInner(
    url: string,
    data: Uint8Array,
    customHeaders?: Record<string, string | string[]>,
    withAuth: boolean = false,
    onData?: (bytes: number) => void,
    abortToken?: HttpAbortToken,
    enableRetry: boolean = true,
    onChunk?: (chunk: Uint8Array) => void,
    streaming: boolean = false
  ): Promise<http.HttpResponse> {
    const requestId = YouTubeHttpClient.nextRequestId();
    const target = YouTubeHttpClient.safeRequestTarget(url);
    const startedAt = Date.now();
    logger.info(`[NET] id=${requestId} phase=start method=POST_BINARY target=${target} `
      + `webAuth=${withAuth} bytes=${data.length} streaming=${streaming}`);
    // Minimal cookie/auth only — SABR googlevideo rejects wrong browser/API defaults.
    const headers: Record<string, string | string[]> = {};
    if (customHeaders) {
      const keys = Object.keys(customHeaders);
      for (let i = 0; i < keys.length; i++) {
        headers[keys[i]] = customHeaders[keys[i]];
      }
    }
    if (withAuth) {
      // SABR is mweb/WEB-shaped: Cookie only, never Bearer.
      await this.injectWebAuthHeaders(headers);
    }
    try {
      const response = streaming
        ? await this.downloader.postBinaryStreaming(url, data, headers, this.localization,
          enableRetry, onChunk, onData, abortToken)
        : await this.downloader.postBinary(url, data, headers, this.localization,
          enableRetry, onData, abortToken);
      this.saveCookiesFromResponse(response, url);
      logger.info(`[NET] id=${requestId} phase=complete method=POST_BINARY target=${target} status=${response.responseCode} elapsed=${Date.now() - startedAt}ms`);
      return response;
    } catch (e) {
      logger.error(`[NET] id=${requestId} phase=failed method=POST_BINARY target=${target} elapsed=${Date.now() - startedAt}ms error=${String(e)}`);
      if (e instanceof HttpError) {
        throw e;
      }
      throw new Error(String(e));
    }
  }

  /**
   * WEB rail only: Cookie + SAPISIDHASH. Never injects OAuth Bearer.
   * No-op when cookie playback auth is unavailable.
   * Header shape shared with the browse rail via buildWebRailHeaders;
   * playback overwrites the cookie header with the account cookie (no SOCS append).
   */
  private async injectWebAuthHeaders(
    headers: Record<string, string | string[]>,
    authSnapshot?: PlaybackAuthSnapshot
  ): Promise<void> {
    let cookieStr = '';
    let authorization = '';
    if (authSnapshot) {
      if (!authSnapshot.hasWebAuth) {
        return;
      }
      cookieStr = authSnapshot.webCookie;
      authorization = await authSnapshot.getWebAuthorizationHeader() || '';
      if (cookieStr.length === 0 && authorization.length === 0) {
        return;
      }
    } else {
      const activeAuthSession = this.authSession || AuthSessionManager.getInstance() || undefined;
      if (!activeAuthSession || !activeAuthSession.hasWebAuthForPlayback()) {
        return;
      }
      cookieStr = activeAuthSession.getCookieStringForPlayback() || '';
      authorization = await activeAuthSession.getWebAuthorizationHeader() || '';
    }
    const built = buildWebRailHeaders(cookieStr, authorization, false);
    const builtKeys = Object.keys(built);
    for (let i = 0; i < builtKeys.length; i++) {
      headers[builtKeys[i]] = built[builtKeys[i]];
    }
    logger.info(`[NET] authRail=web cookie inject${authSnapshot ? ' ctx=' + authSnapshot.contextKey : ''}`);
  }

  /**
   * TV rail only: Bearer access token (+ optional Brand Account X-Goog-Pageid).
   * Never injects Cookie/SAPISIDHASH — SmartTube-style for TVHTML5 player/browse only.
   */
  private async injectTvAuthHeaders(
    headers: Record<string, string | string[]>,
    authSnapshot?: PlaybackAuthSnapshot
  ): Promise<void> {
    let authorization: string | undefined = undefined;
    let pageId: string | undefined = undefined;
    let tvVisitor: string | undefined = undefined;
    let contextSuffix = '';
    if (authSnapshot) {
      if (!authSnapshot.hasTvAuth) {
        return;
      }
      const activeAuthSession = this.authSession || AuthSessionManager.getInstance() || undefined;
      if (!activeAuthSession) {
        return;
      }
      authorization = await activeAuthSession.getTvAuthorizationHeaderForRevision(
        authSnapshot.credentialRevision);
      pageId = authSnapshot.tvPageId || undefined;
      tvVisitor = authSnapshot.tvVisitorData || undefined;
      contextSuffix = ` ctx=${authSnapshot.contextKey}`;
    } else {
      const activeAuthSession = this.authSession || AuthSessionManager.getInstance() || undefined;
      if (!activeAuthSession || !activeAuthSession.hasTvAuthForPlayback()) {
        return;
      }
      authorization = await activeAuthSession.getTvAuthorizationHeader();
      pageId = activeAuthSession.getTvPageIdHeader();
      tvVisitor = activeAuthSession.getTvVisitorData();
    }
    if (authorization && authorization.length > 0) {
      headers['Authorization'] = authorization;
      if (pageId) {
        headers['X-Goog-Pageid'] = pageId;
      }
      if (tvVisitor && headers['X-Goog-Visitor-Id'] === undefined) {
        headers['X-Goog-Visitor-Id'] = tvVisitor;
      }
      headers['Referer'] = 'https://www.youtube.com/tv';
      logger.info(`[NET] authRail=tv Bearer inject hasPageId=${!!pageId}${contextSuffix}`);
    }
  }

  /**
   * 准备请求头（合并默认头、Cookie、自定义头）
   *
   * 对齐 PipePipe + SmartTube 分轨：
   *   - 默认匿名：仅 SOCS / cookieJar 非鉴权 cookie
   *   - withAuth=true → WEB Cookie+SAPISIDHASH only
   *   - withTvAuth=true → Bearer only
   *   - 绝不在匿名路径上附带登录信息
   */
  private async prepareHeaders(
    customHeaders?: Record<string, string | string[]>,
    targetUrl?: string,
    withAuth: boolean = false,
    withTvAuth: boolean = false,
    authSnapshot?: PlaybackAuthSnapshot
  ): Promise<Record<string, string | string[]>> {
    const headers: Record<string, string | string[]> = {};

    // 判断是否为 API 请求（InnerTube POST）— 不应注入浏览器页面头
    const isApiRequest = customHeaders !== undefined &&
      Object.keys(customHeaders).some(k => k.toLowerCase() === 'content-type');

    if (!isApiRequest) {
      // 页面请求：注入完整浏览器头
      const defaultHeaderKeys = Object.keys(YouTubeHttpClient.DEFAULT_HEADERS);
      for (let i = 0; i < defaultHeaderKeys.length; i++) {
        const key = defaultHeaderKeys[i];
        headers[key] = YouTubeHttpClient.DEFAULT_HEADERS[key];
      }
      headers['User-Agent'] = YouTubeHttpClient.DEFAULT_USER_AGENT;
    }

    // Cookie：cookieJar 中累积的非鉴权 cookie（TV OAuth 轨道禁止携带浏览器 cookie）
    if (targetUrl && !withTvAuth) {
      const cookieHeader = this.cookieJar.getCookieHeader(targetUrl);
      if (cookieHeader) {
        headers['Cookie'] = cookieHeader;
      }
    }

    // YouTube 特定处理（严格主机匹配，避免 notyoutube.com / 路径携带 youtube.com 的 URL 命中）
    if (targetUrl && AuthSessionManager.isYoutubeHost(targetUrl)) {
      // SOCS Cookie（隐私同意）— 仅非 TV 轨道的页面请求需要
      if (!isApiRequest && !withTvAuth) {
        if (!headers['Cookie'] || !(headers['Cookie'] as string).includes('SOCS=')) {
          const existingCookie = headers['Cookie'] ? headers['Cookie'] + '; ' : '';
          headers['Cookie'] = existingCookie + SOCS_CONSENT_COOKIE;
        }
      }

      // InnerTube 默认客户端头 — 仅当自定义头未提供时
      if (!isApiRequest && targetUrl.includes('/youtubei/v1/')) {
        headers['X-YouTube-Client-Name'] = ClientsConstants.WEB_CLIENT_ID;
        headers['X-YouTube-Client-Version'] = ClientsConstants.WEB_HARDCODED_CLIENT_VERSION;
        headers['Origin'] = 'https://www.youtube.com';
        headers['Referer'] = 'https://www.youtube.com/';
      }

      // 登录头必须调用方显式 opt-in；WEB 与 TV 互不串轨。
      if (withAuth) {
        await this.injectWebAuthHeaders(headers, authSnapshot);
      }
      if (withTvAuth) {
        await this.injectTvAuthHeaders(headers, authSnapshot);
      }
    }

    // 合并自定义头（最高优先级，覆盖所有默认值）
    if (customHeaders) {
      const customHeaderKeys = Object.keys(customHeaders);
      for (let i = 0; i < customHeaderKeys.length; i++) {
        const key = customHeaderKeys[i];
        const value = customHeaders[key];
        if (Array.isArray(value)) {
          headers[key] = value.join(', ');
        } else {
          headers[key] = value;
        }
      }
    }

    return headers;
  }

  /**
   * 从响应中保存 Cookie
   */
  private saveCookiesFromResponse(response: http.HttpResponse, requestUrl: string): void {
    // 从响应头中提取 Set-Cookie（netstack 可能归一化为小写，两种写法都查，
    // 与 HttpDownloader.notifySetCookie 保持一致）
    const header = response.header as Record<string, string | string[]>;
    const setCookieHeader = header?.['Set-Cookie'] || header?.['set-cookie'];
    if (setCookieHeader) {
      this.cookieJar.parseSetCookie(setCookieHeader, requestUrl);
      // 异步保存到持久化存储
      this.cookieJar.save().catch((err: Error) => {
        logger.error('Failed to save cookies:', err);
      });
    }
  }

  /**
   * 手动设置 Cookie
   */
  setCookie(name: string, value: string, domain?: string, path?: string): void {
    const cookie = new Cookie(
      name,
      value,
      domain || '.youtube.com',
      path || '/'
    );
    this.cookieJar.setCookie(cookie);
  }

  /**
   * 获取特定名称的 Cookie
   */
  getCookie(name: string): Cookie | undefined {
    return this.cookieJar.getCookie(name);
  }

  /**
   * 删除 Cookie
   */
  deleteCookie(name: string, domain?: string, path?: string): void {
    this.cookieJar.deleteCookie(name, domain, path);
  }

  /**
   * 清空所有 Cookie
   */
  clearCookies(): void {
    this.cookieJar.clearAll();
  }

  /**
   * 获取 Cookie 数量
   */
  getCookieCount(): number {
    return this.cookieJar.getCookieCount();
  }

  /**
   * 保存 Cookie 到持久化存储
   */
  async saveCookies(): Promise<void> {
    await this.cookieJar.save();
  }

  /**
   * 从持久化存储加载 Cookie
   */
  async loadCookies(): Promise<void> {
    await this.cookieJar.load();
  }

  /**
   * 获取当前本地化设置
   */
  getLocalization(): Localization {
    return this.localization;
  }

  /**
   * 设置本地化
   */
  setLocalization(localization: Localization): void {
    this.localization = localization;
  }

  /**
   * 获取当前内容国家
   */
  getContentCountry(): ContentCountry {
    return this.contentCountry;
  }

  /**
   * 设置内容国家
   */
  setContentCountry(contentCountry: ContentCountry): void {
    this.contentCountry = contentCountry;
  }
}
