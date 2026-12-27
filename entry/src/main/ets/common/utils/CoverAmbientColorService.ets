import { http } from '@kit.NetworkKit';
import { image } from '@kit.ImageKit';
import { effectKit } from '@kit.ArkGraphics2D';
import { BusinessError, deviceInfo } from '@kit.BasicServicesKit';
import { HttpDownloader } from 'youtube_core';
import { AppLog } from '../AppLog';
import { ThemeColorUtil } from '../ThemeColorUtil';

const logger = AppLog.getInstance('CoverAmbientColorService');

export interface CoverAmbientPalette {
  /** 主氛围光色（#RRGGBB，已做饱和度/亮度舒适区整形，避免纯黑浑浊或惨白刺眼） */
  primaryHex: string;
  /** 次氛围光色（#RRGGBB，用于双色层次漫射） */
  secondaryHex: string;
}

const MAX_CACHE_ENTRIES = 80;
const DECODE_WIDTH = 64;
const DECODE_HEIGHT = 36;
const REQUEST_TIMEOUT_MS = 6000;

function toHexByte(v: number): string {
  const clamped = Math.max(0, Math.min(255, Math.round(v)));
  return clamped.toString(16).toUpperCase().padStart(2, '0');
}

function effectColorToHex(color: effectKit.Color | null | undefined): string | null {
  if (!color) {
    return null;
  }
  const r = Number(color.red);
  const g = Number(color.green);
  const b = Number(color.blue);
  if (!Number.isFinite(r) || !Number.isFinite(g) || !Number.isFinite(b)) {
    return null;
  }
  return `#${toHexByte(r)}${toHexByte(g)}${toHexByte(b)}`;
}

/**
 * 将原始提取色整形为适合漏光/氛围漫射的色值：
 * - 极低饱和度（纯黑/纯灰/纯白封面）保留微弱冷暖倾向，不过度强行上色；
 * - 有彩度封面适度收束亮度到 [0.32, 0.86]、饱和度下限 0.36，让漏光通透柔和且不浑浊。
 */
function tuneAmbientColor(rawHex: string, boostSaturation: boolean): string {
  const hsv = ThemeColorUtil.hexToHsv(rawHex);
  const h = hsv[0];
  let s = hsv[1];
  let v = hsv[2];
  if (s < 0.08) {
    // 近灰/黑白画面：柔和中性冷灰微光
    v = Math.max(0.32, Math.min(0.68, v));
    return ThemeColorUtil.hsvToHex(h, s, v);
  }
  if (boostSaturation) {
    s = Math.max(0.38, Math.min(0.82, s * 1.12));
  } else {
    s = Math.max(0.24, Math.min(0.74, s));
  }
  v = Math.max(0.34, Math.min(0.86, v));
  return ThemeColorUtil.hsvToHex(h, s, v);
}

/**
 * 对 YouTube 缩略图优先使用轻量的 mqdefault.jpg（320x180 JPEG，约 10KB），
 * 减少带宽并规避部分 webp/maxres 404，加速封面漏光首帧出光。
 */
function resolveFastFetchUrl(rawUrl: string): string {
  const trimmed = (rawUrl || '').trim();
  if (!trimmed.startsWith('http://') && !trimmed.startsWith('https://')) {
    return '';
  }
  const ytMatch = /ytimg\.com\/vi(?:_webp)?\/([A-Za-z0-9_-]{6,})\//i.exec(trimmed);
  if (ytMatch && ytMatch[1]) {
    return `https://i.ytimg.com/vi/${ytMatch[1]}/mqdefault.jpg`;
  }
  return trimmed;
}

/**
 * 封面主色静态环境光提取服务（进程内单例 + LRU 缓存 + 在飞去重）：
 * 仅对静态封面图低分辨率（64x36）一次性解码取色并立即 release PixelMap，
 * 绝不逐帧采样视频、绝不叠加在 XComponent 动态画面上。
 */
export class CoverAmbientColorService {
  private static instance: CoverAmbientColorService | null = null;
  private cache: Map<string, CoverAmbientPalette> = new Map<string, CoverAmbientPalette>();
  private inFlight: Map<string, Promise<CoverAmbientPalette | null>> =
    new Map<string, Promise<CoverAmbientPalette | null>>();

  static getInstance(): CoverAmbientColorService {
    if (!CoverAmbientColorService.instance) {
      CoverAmbientColorService.instance = new CoverAmbientColorService();
    }
    return CoverAmbientColorService.instance;
  }

  private isSupportedDevice(): boolean {
    try {
      return deviceInfo.deviceType !== deviceInfo.DeviceTypes.TYPE_CAR;
    } catch (_e) {
      return true;
    }
  }

  public getCached(cacheKey: string): CoverAmbientPalette | null {
    const key = (cacheKey || '').trim();
    if (!key) {
      return null;
    }
    const hit = this.cache.get(key);
    if (!hit) {
      return null;
    }
    // LRU touch
    this.cache.delete(key);
    this.cache.set(key, hit);
    return hit;
  }

  private putCache(cacheKey: string, palette: CoverAmbientPalette): void {
    if (this.cache.has(cacheKey)) {
      this.cache.delete(cacheKey);
    } else if (this.cache.size >= MAX_CACHE_ENTRIES) {
      const oldestKey = this.cache.keys().next().value as string | undefined;
      if (oldestKey !== undefined) {
        this.cache.delete(oldestKey);
      }
    }
    this.cache.set(cacheKey, palette);
  }

  public async extract(cacheKey: string, imageUrl: string): Promise<CoverAmbientPalette | null> {
    if (!this.isSupportedDevice()) {
      return null;
    }
    const rawUrl = (imageUrl || '').trim();
    const key = (cacheKey || rawUrl).trim();
    if (!key || (!rawUrl.startsWith('http://') && !rawUrl.startsWith('https://'))) {
      return null;
    }
    const cached = this.getCached(key);
    if (cached) {
      return cached;
    }
    const existing = this.inFlight.get(key);
    if (existing) {
      return existing;
    }
    const task: Promise<CoverAmbientPalette | null> = this.doExtract(key, rawUrl)
      .finally(() => {
        this.inFlight.delete(key);
      });
    this.inFlight.set(key, task);
    return task;
  }

  private async doExtract(cacheKey: string, rawUrl: string): Promise<CoverAmbientPalette | null> {
    const primaryUrl = resolveFastFetchUrl(rawUrl);
    let buffer = await this.fetchImageBytes(primaryUrl);
    if (!buffer && primaryUrl !== rawUrl) {
      buffer = await this.fetchImageBytes(rawUrl);
    }
    if (!buffer || buffer.byteLength === 0) {
      return null;
    }

    let imageSource: image.ImageSource | null = null;
    let pixelMap: image.PixelMap | null = null;
    try {
      imageSource = image.createImageSource(buffer);
      if (!imageSource) {
        return null;
      }
      const decodeOpts: image.DecodingOptions = {
        desiredSize: { width: DECODE_WIDTH, height: DECODE_HEIGHT },
        desiredPixelFormat: image.PixelMapFormat.RGBA_8888,
        editable: false
      };
      pixelMap = await imageSource.createPixelMap(decodeOpts);
      if (!pixelMap) {
        return null;
      }
      const picker = await effectKit.createColorPicker(pixelMap);
      const palette = this.pickPalette(picker);
      if (palette) {
        this.putCache(cacheKey, palette);
      }
      return palette;
    } catch (e) {
      const err = e as BusinessError;
      logger.debug(`extract ambient color failed key=${cacheKey} code=${err.code} msg=${err.message}`);
      return null;
    } finally {
      if (pixelMap) {
        try {
          await pixelMap.release();
        } catch (_e) {
          // ignore release error
        }
      }
      if (imageSource) {
        try {
          await imageSource.release();
        } catch (_e) {
          // ignore release error
        }
      }
    }
  }

  private pickPalette(picker: effectKit.ColorPicker): CoverAmbientPalette | null {
    const candidates: string[] = [];
    try {
      const highSatHex = effectColorToHex(picker.getHighestSaturationColor());
      if (highSatHex) {
        candidates.push(highSatHex);
      }
    } catch (_e) {
      // ignore optional color pick
    }
    try {
      const topColors = picker.getTopProportionColors(4);
      for (let i = 0; i < topColors.length; i++) {
        const hex = effectColorToHex(topColors[i]);
        if (hex && candidates.indexOf(hex) < 0) {
          candidates.push(hex);
        }
      }
    } catch (_e) {
      // ignore optional top colors
    }
    try {
      const mainHex = effectColorToHex(picker.getMainColorSync());
      if (mainHex && candidates.indexOf(mainHex) < 0) {
        candidates.push(mainHex);
      }
    } catch (_e) {
      // ignore
    }

    if (candidates.length === 0) {
      return null;
    }

    // 优先挑选彩度健康、明度不过暗的主氛围色
    let chosenPrimary: string = candidates[0];
    for (let i = 0; i < candidates.length; i++) {
      const hsv = ThemeColorUtil.hexToHsv(candidates[i]);
      if (hsv[1] >= 0.22 && hsv[2] >= 0.20 && hsv[2] <= 0.94) {
        chosenPrimary = candidates[i];
        break;
      }
    }

    // 次氛围色：尽量挑一个色相略有差异或占比靠前的颜色，构造柔和层次
    let chosenSecondary: string = chosenPrimary;
    const primaryHsv = ThemeColorUtil.hexToHsv(chosenPrimary);
    for (let i = 0; i < candidates.length; i++) {
      if (candidates[i] === chosenPrimary) {
        continue;
      }
      const hsv = ThemeColorUtil.hexToHsv(candidates[i]);
      const hueDiff = Math.abs(hsv[0] - primaryHsv[0]);
      const wrappedDiff = Math.min(hueDiff, 360 - hueDiff);
      if (hsv[1] >= 0.14 && hsv[2] >= 0.18 && (wrappedDiff >= 18 || i === 1)) {
        chosenSecondary = candidates[i];
        break;
      }
    }

    return {
      primaryHex: tuneAmbientColor(chosenPrimary, true),
      secondaryHex: tuneAmbientColor(chosenSecondary, false)
    };
  }

  private async fetchImageBytes(url: string): Promise<ArrayBuffer | null> {
    if (!url) {
      return null;
    }
    const req = http.createHttp();
    try {
      const options: http.HttpRequestOptions = {
        method: http.RequestMethod.GET,
        expectDataType: http.HttpDataType.ARRAY_BUFFER,
        connectTimeout: REQUEST_TIMEOUT_MS,
        readTimeout: REQUEST_TIMEOUT_MS,
        usingCache: true
      };
      HttpDownloader.applyProxyToOptions(options, url);
      const response = await req.request(url, options);
      if (response.responseCode >= 200 && response.responseCode < 300 && response.result instanceof ArrayBuffer) {
        return response.result as ArrayBuffer;
      }
      return null;
    } catch (_e) {
      return null;
    } finally {
      req.destroy();
    }
  }
}
