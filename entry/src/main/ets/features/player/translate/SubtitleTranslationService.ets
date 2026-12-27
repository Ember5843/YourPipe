import { http } from '@kit.NetworkKit';
import { util } from '@kit.ArkTS';
import { fileIo } from '@kit.CoreFileKit';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { common } from '@kit.AbilityKit';
import { AvPlayerController, parseVttSubtitles, SubtitleCue, SubtitleTrack } from 'mediaservice';
import { HttpDownloader } from 'youtube_core';
import { AppLog } from '../../../common/AppLog';
import { LlmTranslateConfig } from '../../../common/LlmTranslateConfig';
import { TranslationService } from '../../../common/TranslationService';

const logger = AppLog.getInstance('SubtitleTranslationService');

export interface SubtitleTranslateProgress {
  doneBatches: number;
  totalBatches: number;
  failedBatches: number;
}

export interface SubtitleTranslateResult {
  ok: boolean;
  partial: boolean;
  fromCache: boolean;
  cancelled: boolean;
  error?: string;
}

interface CueTranslation {
  s: number;
  e: number;
  o: string;
  t: string;
}

interface CachedTranslatedTrack {
  v: number;
  cues: CueTranslation[];
}

interface TranslateBatch {
  startIndex: number;
  texts: string[];
}

const MAX_BATCH_CUES: number = 50;
const GTX_BATCH_CHARS: number = 1200;
const LLM_BATCH_CHARS: number = 3000;
const MEM_CACHE_MAX: number = 8;

/**
 * AI 字幕翻译调度（P2）：已有字幕轨 → 目标语言 cue 列表 → 播放 overlay。
 * 引擎：gtx（Google 免费端点，零配置）/ llm（用户自带 key 的 OpenAI 兼容
 * 端点）。整轨批量非流式：源轨下载 → 分批翻译（并发 2、批级重试一次）→
 * 组装 VTT → AvPlayerController.switchSubtitleText 应用。
 * 缓存：内存 LRU + cacheDir/ai_subtitle/<sha256>.json（仅完整成功才落盘，
 * 进"清除全部数据"，不进"恢复默认设置"）。
 */
export class SubtitleTranslationService {
  private static instance: SubtitleTranslationService | null = null;

  static getInstance(): SubtitleTranslationService {
    if (!SubtitleTranslationService.instance) {
      SubtitleTranslationService.instance = new SubtitleTranslationService();
    }
    return SubtitleTranslationService.instance;
  }

  private applyGeneration: number = 0;
  private running: boolean = false;
  private cancelled: boolean = false;
  private progress: SubtitleTranslateProgress | null = null;
  private progressListeners: Array<(p: SubtitleTranslateProgress | null) => void> = [];
  private memCache: Map<string, CueTranslation[]> = new Map();

  isRunning(): boolean {
    return this.running;
  }

  getProgress(): SubtitleTranslateProgress | null {
    return this.progress;
  }

  addProgressListener(cb: (p: SubtitleTranslateProgress | null) => void): void {
    this.progressListeners.push(cb);
  }

  removeProgressListener(cb: (p: SubtitleTranslateProgress | null) => void): void {
    this.progressListeners = this.progressListeners.filter((l) => l !== cb);
  }

  /** 中止当前任务：不应用、不写缓存、不作废缓存中已有内容。 */
  cancel(): void {
    if (!this.running) {
      return;
    }
    this.cancelled = true;
    this.applyGeneration++;
    logger.info('translate task cancelled by user');
  }

  /** 菜单/自动选轨共用的 trackKey（占用 currentSubtitleUrl 参与选中态比较）。 */
  static trackKey(videoId: string, targetLang: string): string {
    return `ai://${videoId}/${encodeURIComponent(targetLang)}`;
  }

  /**
   * 翻译并应用。切轨/切视频/取消都会作废旧任务的应用结果；完整跑完的任务
   * 无论是否仍被应用都会写入缓存。
   */
  async translateAndApply(
    videoId: string,
    tracks: SubtitleTrack[],
    currentSubtitleUrl: string,
    controller: AvPlayerController
  ): Promise<SubtitleTranslateResult> {
    const cfg = LlmTranslateConfig.get();
    const target = TranslationService.targetLanguage();
    const source = this.pickSourceTrack(tracks, currentSubtitleUrl);
    if (!source) {
      return { ok: false, partial: false, fromCache: false, cancelled: false, error: 'no translatable source track' };
    }
    if (cfg.engine === 'llm' && !cfg.isLlmReady()) {
      return { ok: false, partial: false, fromCache: false, cancelled: false, error: 'llm not configured' };
    }

    const myGen = ++this.applyGeneration;
    this.running = true;
    this.cancelled = false;
    const startedAt = Date.now();
    try {
      const cacheKey = await this.cacheKey(videoId, source.url, target, cfg);
      logger.info(`translate start video=${videoId} src=${source.languageCode} dst=${target} engine=${cfg.engine}`);

      // 1. 缓存命中：直接组装应用，不碰网络
      let cached = this.memCache.get(cacheKey) ?? await this.readDiskCache(cacheKey);
      if (cached) {
        if (this.isApplyValid(myGen)) {
          this.applyCues(controller, videoId, target, cached, cfg.bilingual);
        }
        logger.info(`translate done (cache) video=${videoId} cues=${cached.length}`);
        return { ok: true, partial: false, fromCache: true, cancelled: false };
      }

      // 2. 拉源轨 → 解析 cue
      const vttText = await this.fetchText(source.url);
      const cues = parseVttSubtitles(vttText);
      if (cues.length === 0) {
        throw new Error('source track has no cues');
      }

      // 3. 分批翻译
      const batches = this.splitBatches(cues, cfg.engine === 'llm' ? LLM_BATCH_CHARS : GTX_BATCH_CHARS);
      this.setProgress(myGen, { doneBatches: 0, totalBatches: batches.length, failedBatches: 0 });
      const translations: string[] = new Array<string>(cues.length).fill('');
      let failedBatches = 0;
      let nextBatch = 0;
      const worker = async (): Promise<void> => {
        while (nextBatch < batches.length) {
          if (this.cancelled) {
            return;
          }
          const batch = batches[nextBatch++];
          const out = await this.translateBatchWithRetry(batch.texts, target);
          if (out === null) {
            failedBatches++;
            batch.texts.forEach((t: string, i: number) => {
              translations[batch.startIndex + i] = t;
            });
          } else {
            out.forEach((t: string, i: number) => {
              translations[batch.startIndex + i] = t;
            });
          }
          const cur = this.progress;
          if (cur) {
            this.setProgress(myGen, {
              doneBatches: cur.doneBatches + 1,
              totalBatches: cur.totalBatches,
              failedBatches: failedBatches
            });
          }
        }
      };
      await Promise.all([worker(), worker()]);
      if (this.cancelled) {
        return { ok: false, partial: false, fromCache: false, cancelled: true };
      }

      // 4. 组装 + 缓存（仅完整成功落盘，部分失败的任务重试时可整体重做）
      const merged: CueTranslation[] = cues.map((cue: SubtitleCue, i: number): CueTranslation => ({
        s: cue.startMs,
        e: cue.endMs,
        o: cue.text,
        t: translations[i].length > 0 ? translations[i] : cue.text
      }));
      if (failedBatches === 0) {
        this.putMemCache(cacheKey, merged);
        this.writeDiskCache(cacheKey, merged);
      }

      // 5. 应用（任务期间发生切轨/切视频/取消则丢弃）
      if (this.isApplyValid(myGen)) {
        this.applyCues(controller, videoId, target, merged, cfg.bilingual);
      }
      logger.info(`translate done video=${videoId} cues=${merged.length} batches=${batches.length} failed=${failedBatches} elapsed=${Date.now() - startedAt}ms`);
      return { ok: true, partial: failedBatches > 0, fromCache: false, cancelled: false };
    } catch (e) {
      const err = e as Error;
      logger.warn(`translate failed video=${videoId}: ${err.message || String(e)}`);
      return { ok: false, partial: false, fromCache: false, cancelled: this.cancelled, error: err.message || String(e) };
    } finally {
      if (myGen === this.applyGeneration || this.cancelled) {
        this.running = false;
        this.setProgress(myGen, null);
      }
    }
  }

  /**
   * tlang 服务端机翻触发 429 或冷却时的自动降级：
   * 1. 复用 AvPlayerController 完整管线拉取原生源轨（无 tlang=，限流极宽松且共享 LRU + PoToken）；
   * 2. 命中本地缓存直接注入；未命中则优先翻译当前播放时间点所在批次，每批完成后增量回填，
   *    1 秒内即可看到译文，后台翻完后落盘缓存；
   * 3. 即使翻译服务全部失败，仍平滑回退显示原生原文字幕，绝不白屏或反复弹 429 提示。
   */
  async translateFallbackForTlang(
    controller: AvPlayerController,
    videoId: string,
    failedTlangUrl: string,
    tracks: SubtitleTrack[],
    isSecondary: boolean
  ): Promise<boolean> {
    const source = this.pickNativeSourceForTlang(tracks);
    if (!source) {
      logger.warn(`tlang fallback: no native source track video=${videoId}`);
      return false;
    }
    const isSlotActive = (): boolean => isSecondary
      ? controller.vm.secondarySubtitleUrl === failedTlangUrl
      : controller.vm.currentSubtitleUrl === failedTlangUrl;

    if (!isSlotActive()) {
      return false;
    }
    const sourceCues = await controller.fetchSubtitleTrackCues(source.url);
    if (sourceCues.length === 0) {
      logger.warn(`tlang fallback: native source yielded 0 cues video=${videoId} lang=${source.languageCode}`);
      return false;
    }
    if (!isSlotActive()) {
      return false;
    }

    const target = this.resolveTargetLangFromTlangUrl(failedTlangUrl);
    const cfg = LlmTranslateConfig.get().snapshot();
    const canTranslate = !(cfg.engine === 'llm' && !cfg.isLlmReady())
      && !(cfg.engine === 'custom' && !cfg.isCustomReady());
    if (!canTranslate) {
      logger.info(`tlang fallback: engine=${cfg.engine} unconfigured; showing native cues video=${videoId}`);
      return controller.applyExternalSubtitleCues(failedTlangUrl, sourceCues, isSecondary, false);
    }

    const cacheKey = await this.cacheKey(videoId, source.url, target, cfg);
    const cached = this.memCache.get(cacheKey) ?? await this.readDiskCache(cacheKey);
    if (cached && cached.length > 0) {
      const cues: SubtitleCue[] = cached.map((item: CueTranslation): SubtitleCue => ({
        startMs: item.s,
        endMs: item.e,
        text: item.t.length > 0 ? item.t : item.o
      }));
      logger.info(`tlang fallback cache hit video=${videoId} cues=${cues.length} target=${target}`);
      return controller.applyExternalSubtitleCues(failedTlangUrl, cues, isSecondary, true);
    }

    // 先不阻塞等待全部批次：立刻按当前播放进度优先排序分批翻译，首批完成后立刻上屏。
    const charBudget = cfg.engine === 'llm' ? LLM_BATCH_CHARS : GTX_BATCH_CHARS;
    const rawBatches = this.splitBatches(sourceCues, charBudget);
    const orderedBatches = this.orderBatchesAroundTime(rawBatches, sourceCues, Math.round(controller.vm.currentTime * 1000));
    const translations: string[] = sourceCues.map((c: SubtitleCue): string => c.text);
    let failedBatches = 0;
    let firstApplied = false;

    const buildCurrentCues = (): SubtitleCue[] => sourceCues.map((c: SubtitleCue, i: number): SubtitleCue => ({
      startMs: c.startMs,
      endMs: c.endMs,
      text: translations[i].length > 0 ? translations[i] : c.text
    }));

    // 先显示原生字幕避免翻译首批期间完全空白（不写缓存，首批译完立即无感替换）
    controller.applyExternalSubtitleCues(failedTlangUrl, sourceCues, isSecondary, false);

    // 后台并发 2 批执行翻译（不阻塞调用方返回 true）
    const runBackground = async (): Promise<void> => {
      let nextIdx = 0;
      const startedAt = Date.now();
      const worker = async (): Promise<void> => {
        while (nextIdx < orderedBatches.length) {
          if (!isSlotActive()) {
            return;
          }
          const batch = orderedBatches[nextIdx++];
          const out = await this.translateBatchWithRetry(batch.texts, target);
          if (!isSlotActive()) {
            return;
          }
          if (out === null) {
            failedBatches++;
          } else {
            for (let i = 0; i < out.length; i++) {
              const translated = out[i];
              if (translated && translated.length > 0) {
                translations[batch.startIndex + i] = translated;
              }
            }
            if (!firstApplied) {
              firstApplied = true;
              logger.info(`tlang fallback first batch applied video=${videoId} elapsed=${Date.now() - startedAt}ms`);
            }
            controller.applyExternalSubtitleCues(failedTlangUrl, buildCurrentCues(), isSecondary, false);
          }
        }
      };
      await Promise.all([worker(), worker()]);
      if (!isSlotActive()) {
        return;
      }
      const finalCues = buildCurrentCues();
      if (failedBatches === 0) {
        const merged: CueTranslation[] = sourceCues.map((c: SubtitleCue, i: number): CueTranslation => ({
          s: c.startMs,
          e: c.endMs,
          o: c.text,
          t: translations[i].length > 0 ? translations[i] : c.text
        }));
        this.putMemCache(cacheKey, merged);
        this.writeDiskCache(cacheKey, merged);
        controller.applyExternalSubtitleCues(failedTlangUrl, finalCues, isSecondary, true);
      } else {
        controller.applyExternalSubtitleCues(failedTlangUrl, finalCues, isSecondary, false);
      }
      logger.info(`tlang fallback completed video=${videoId} cues=${finalCues.length} batches=${orderedBatches.length} failed=${failedBatches} elapsed=${Date.now() - startedAt}ms`);
    };
    runBackground().catch((e: Error) => {
      logger.warn(`tlang fallback background translation failed video=${videoId}: ${e.message || e}`);
    });
    return true;
  }

  private pickNativeSourceForTlang(tracks: SubtitleTrack[]): SubtitleTrack | null {
    const nativeTracks = tracks.filter((t: SubtitleTrack): boolean => !t.isAutoTranslated && t.url.length > 0);
    if (nativeTracks.length === 0) {
      return null;
    }
    const translatableManual = nativeTracks.find((t: SubtitleTrack): boolean => t.isTranslatable && !t.isAutoGenerated);
    if (translatableManual) {
      return translatableManual;
    }
    const translatableAny = nativeTracks.find((t: SubtitleTrack): boolean => t.isTranslatable);
    if (translatableAny) {
      return translatableAny;
    }
    return nativeTracks[0];
  }

  private resolveTargetLangFromTlangUrl(url: string): string {
    const m = /[?&]tlang=([^&]+)/i.exec(url);
    if (m && m[1]) {
      const raw = decodeURIComponent(m[1]).trim().toLowerCase();
      if (raw === 'zh-hans' || raw === 'zh-cn') {
        return 'zh-CN';
      }
      if (raw === 'zh-hant' || raw === 'zh-tw') {
        return 'zh-TW';
      }
      if (raw === 'zh-hk') {
        return 'zh-HK';
      }
      if (raw.length > 0) {
        return raw;
      }
    }
    return TranslationService.subtitleTargetLanguage();
  }

  private orderBatchesAroundTime(
    batches: TranslateBatch[],
    cues: SubtitleCue[],
    currentMs: number
  ): TranslateBatch[] {
    if (batches.length <= 1 || currentMs <= 0) {
      return batches;
    }
    let anchorBatch = 0;
    for (let i = 0; i < batches.length; i++) {
      const b = batches[i];
      const firstCue = cues[b.startIndex];
      const lastCue = cues[Math.min(cues.length - 1, b.startIndex + b.texts.length - 1)];
      if (currentMs >= firstCue.startMs && currentMs <= lastCue.endMs) {
        anchorBatch = i;
        break;
      }
      if (firstCue.startMs > currentMs) {
        anchorBatch = Math.max(0, i - 1);
        break;
      }
      anchorBatch = i;
    }
    const ordered: TranslateBatch[] = [];
    for (let i = anchorBatch; i < batches.length; i++) {
      ordered.push(batches[i]);
    }
    for (let i = 0; i < anchorBatch; i++) {
      ordered.push(batches[i]);
    }
    return ordered;
  }

  /** 清数据接线：删除磁盘缓存目录 + 内存缓存。 */
  static clearPersistentCache(): void {
    SubtitleTranslationService.getInstance().memCache.clear();
    try {
      const ctx = AppStorage.get<common.UIAbilityContext>('context');
      if (!ctx) {
        return;
      }
      const dir = `${ctx.cacheDir}/ai_subtitle`;
      if (fileIo.accessSync(dir)) {
        fileIo.rmdirSync(dir);
      }
    } catch (e) {
      logger.warn(`clearPersistentCache failed: ${(e as Error).message || e}`);
    }
  }

  private isApplyValid(myGen: number): boolean {
    return myGen === this.applyGeneration && !this.cancelled;
  }

  private applyCues(
    controller: AvPlayerController,
    videoId: string,
    target: string,
    cues: CueTranslation[],
    bilingual: boolean
  ): void {
    controller.switchSubtitleText(
      SubtitleTranslationService.trackKey(videoId, target),
      this.buildVtt(cues, bilingual)
    );
  }

  private pickSourceTrack(tracks: SubtitleTrack[], currentSubtitleUrl: string): SubtitleTrack | null {
    const real = tracks.filter((t: SubtitleTrack) => !t.isAutoTranslated);
    if (real.length === 0) {
      return null;
    }
    return real.find((t: SubtitleTrack) => t.url === currentSubtitleUrl) ?? real[0];
  }

  private splitBatches(cues: SubtitleCue[], charBudget: number): TranslateBatch[] {
    const batches: TranslateBatch[] = [];
    let cur: string[] = [];
    let curChars = 0;
    let start = 0;
    cues.forEach((cue: SubtitleCue, i: number) => {
      if (cur.length > 0 && (curChars + cue.text.length > charBudget || cur.length >= MAX_BATCH_CUES)) {
        batches.push({ startIndex: start, texts: cur });
        start = i;
        cur = [];
        curChars = 0;
      }
      cur.push(cue.text);
      curChars += cue.text.length + 8;
    });
    if (cur.length > 0) {
      batches.push({ startIndex: start, texts: cur });
    }
    return batches;
  }

  /** 批级重试一次；两次都失败返回 null（调用方回填原文并记失败）。 */
  private async translateBatchWithRetry(
    texts: string[],
    target: string
  ): Promise<string[] | null> {
    for (let attempt = 0; attempt < 2; attempt++) {
      if (this.cancelled) {
        return null;
      }
      try {
        return await TranslationService.translateBatch(texts, target);
      } catch (e) {
        logger.warn(`batch translate attempt ${attempt + 1} failed: ${(e as Error).message || e}`);
      }
    }
    return null;
  }

  private buildVtt(cues: CueTranslation[], bilingual: boolean): string {
    const parts: string[] = ['WEBVTT'];
    for (const cue of cues) {
      const text = bilingual && cue.t !== cue.o ? `${cue.o}\n${cue.t}` : cue.t;
      parts.push(`${this.formatTs(cue.s)} --> ${this.formatTs(cue.e)}\n${text}`);
    }
    return parts.join('\n\n') + '\n';
  }

  private formatTs(ms: number): string {
    const h = Math.floor(ms / 3600000);
    const m = Math.floor((ms % 3600000) / 60000);
    const s = Math.floor((ms % 60000) / 1000);
    const milli = ms % 1000;
    return `${h.toString().padStart(2, '0')}:${m.toString().padStart(2, '0')}:${s.toString().padStart(2, '0')}.${milli.toString().padStart(3, '0')}`;
  }

  private setProgress(myGen: number, p: SubtitleTranslateProgress | null): void {
    if (p !== null && myGen !== this.applyGeneration) {
      return;
    }
    this.progress = p;
    for (const cb of this.progressListeners) {
      try {
        cb(p);
      } catch (_e) {
        // 监听器异常不影响任务
      }
    }
  }

  private async cacheKey(
    videoId: string,
    srcUrl: string,
    target: string,
    cfg: LlmTranslateConfig
  ): Promise<string> {
    const raw = [videoId, srcUrl, target, cfg.engine, cfg.engine === 'llm' ? cfg.model : ''].join('|');
    const md = cryptoFramework.createMd('SHA256');
    await md.update({ data: new util.TextEncoder().encodeInto(raw) });
    const out = await md.digest();
    let hex = '';
    for (const b of out.data) {
      hex += b.toString(16).padStart(2, '0');
    }
    return hex;
  }

  private putMemCache(key: string, cues: CueTranslation[]): void {
    if (this.memCache.size >= MEM_CACHE_MAX) {
      const oldest = this.memCache.keys().next();
      if (!oldest.done) {
        this.memCache.delete(oldest.value);
      }
    }
    this.memCache.set(key, cues);
  }

  private cacheFilePath(key: string): string | null {
    const ctx = AppStorage.get<common.UIAbilityContext>('context');
    if (!ctx) {
      return null;
    }
    return `${ctx.cacheDir}/ai_subtitle/${key}.json`;
  }

  private async readDiskCache(key: string): Promise<CueTranslation[] | null> {
    const path = this.cacheFilePath(key);
    if (!path) {
      return null;
    }
    try {
      if (!fileIo.accessSync(path)) {
        return null;
      }
      const content = fileIo.readTextSync(path);
      const parsed = JSON.parse(content) as CachedTranslatedTrack;
      if (parsed.v === 1 && Array.isArray(parsed.cues) && parsed.cues.length > 0) {
        this.putMemCache(key, parsed.cues);
        return parsed.cues;
      }
    } catch (e) {
      logger.warn(`readDiskCache failed: ${(e as Error).message || e}`);
    }
    return null;
  }

  private writeDiskCache(key: string, cues: CueTranslation[]): void {
    const path = this.cacheFilePath(key);
    if (!path) {
      return;
    }
    try {
      const dir = path.substring(0, path.lastIndexOf('/'));
      if (!fileIo.accessSync(dir)) {
        fileIo.mkdirSync(dir, true);
      }
      const payload: CachedTranslatedTrack = { v: 1, cues: cues };
      const file = fileIo.openSync(path, fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
      fileIo.writeSync(file.fd, JSON.stringify(payload));
      fileIo.closeSync(file);
    } catch (e) {
      logger.warn(`writeDiskCache failed: ${(e as Error).message || e}`);
    }
  }

  private async fetchText(url: string): Promise<string> {
    const request = http.createHttp();
    try {
      const options: http.HttpRequestOptions = {
        method: http.RequestMethod.GET,
        expectDataType: http.HttpDataType.STRING,
        header: {
          'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/136.0.0.0 Safari/537.36',
          'Accept': 'application/json, text/vtt, text/plain, */*',
          'Accept-Language': 'en-US,en;q=0.9',
          'Origin': 'https://www.youtube.com',
          'Referer': 'https://www.youtube.com/'
        },
        connectTimeout: 8000,
        readTimeout: 15000
      };
      HttpDownloader.applyProxyToOptions(options, url);
      const response = await request.request(url, options);
      if (response.responseCode !== 200 || typeof response.result !== 'string' || response.result.length === 0) {
        throw new Error(`subtitle fetch failed (HTTP ${response.responseCode})`);
      }
      return response.result;
    } finally {
      request.destroy();
    }
  }
}
