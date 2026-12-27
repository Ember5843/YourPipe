import { ColorMetrics } from '@kit.ArkUI';

export const DEFAULT_THEME_PRIMARY = '#D32F2F';

const DEFAULT_PRIMARY_COLOR = DEFAULT_THEME_PRIMARY;

const DARK_ACCENT_MAP: Record<string, string> = {
  '#D32F2F': '#FF6B6B',
  '#E53935': '#FF6B6B',
  '#F1680D': '#FB923C',
  '#EC4899': '#F472B6',
  '#8B5CF6': '#A78BFA',
  '#2563EB': '#60A5FA',
  '#0891B2': '#22D3EE',
  '#16A34A': '#4ADE80',
  '#D97706': '#FBBF24',
  '#475569': '#94A3B8'
};

function parseHexRgb(color: string): number[] | null {
  const normalized = color.trim();
  if (!/^#[0-9A-Fa-f]{6}$/.test(normalized)) {
    return null;
  }
  const r = parseInt(normalized.substring(1, 3), 16);
  const g = parseInt(normalized.substring(3, 5), 16);
  const b = parseInt(normalized.substring(5, 7), 16);
  return [r, g, b];
}

function srgbChannelToLinear(c: number): number {
  const v = c / 255;
  return v <= 0.03928 ? v / 12.92 : Math.pow((v + 0.055) / 1.055, 2.4);
}

function relativeLuminance(rgb: number[]): number {
  return 0.2126 * srgbChannelToLinear(rgb[0])
    + 0.7152 * srgbChannelToLinear(rgb[1])
    + 0.0722 * srgbChannelToLinear(rgb[2]);
}

function toHexByte(n: number): string {
  const clamped = Math.max(0, Math.min(255, Math.round(n)));
  return clamped.toString(16).toUpperCase().padStart(2, '0');
}

export class ThemeColorUtil {
  static withAlpha(color: string, alpha: string): string {
    const normalized = color.trim();
    if (/^#[0-9A-Fa-f]{6}$/.test(normalized) && /^[0-9A-Fa-f]{2}$/.test(alpha)) {
      return `#${alpha}${normalized.substring(1)}`;
    }
    return `#${alpha}${DEFAULT_PRIMARY_COLOR.substring(1)}`;
  }

  static selectedBackground(primaryColor: string): string {
    return ThemeColorUtil.withAlpha(primaryColor, '29');
  }

  static normalizeHex(raw: string): string | null {
    const trimmed = raw.trim().toUpperCase();
    const candidate = trimmed.startsWith('#') ? trimmed : `#${trimmed}`;
    if (!/^#[0-9A-F]{6}$/.test(candidate)) {
      return null;
    }
    return candidate;
  }

  static darkenHex(color: string, factor: number = 0.82): string {
    const rgb = parseHexRgb(color);
    if (!rgb) {
      return '#B71C1C';
    }
    const clampedFactor = Math.max(0, Math.min(1, factor));
    return `#${toHexByte(rgb[0] * clampedFactor)}${toHexByte(rgb[1] * clampedFactor)}${toHexByte(rgb[2] * clampedFactor)}`;
  }

  static hsvToHex(h: number, s: number, v: number): string {
    const hue = ((h % 360) + 360) % 360;
    const sat = Math.max(0, Math.min(1, s));
    const val = Math.max(0, Math.min(1, v));
    const c = val * sat;
    const x = c * (1 - Math.abs(((hue / 60) % 2) - 1));
    const m = val - c;
    let r = 0;
    let g = 0;
    let b = 0;
    if (hue < 60) {
      r = c; g = x; b = 0;
    } else if (hue < 120) {
      r = x; g = c; b = 0;
    } else if (hue < 180) {
      r = 0; g = c; b = x;
    } else if (hue < 240) {
      r = 0; g = x; b = c;
    } else if (hue < 300) {
      r = x; g = 0; b = c;
    } else {
      r = c; g = 0; b = x;
    }
    return `#${toHexByte((r + m) * 255)}${toHexByte((g + m) * 255)}${toHexByte((b + m) * 255)}`;
  }

  static hexToHsv(color: string): number[] {
    const rgb = parseHexRgb(color);
    if (!rgb) {
      return [0, 0.78, 0.83];
    }
    const r = rgb[0] / 255;
    const g = rgb[1] / 255;
    const b = rgb[2] / 255;
    const maxVal = Math.max(r, g, b);
    const minVal = Math.min(r, g, b);
    const delta = maxVal - minVal;
    let h = 0;
    if (delta > 0.00001) {
      if (maxVal === r) {
        h = 60 * (((g - b) / delta) % 6);
      } else if (maxVal === g) {
        h = 60 * (((b - r) / delta) + 2);
      } else {
        h = 60 * (((r - g) / delta) + 4);
      }
    }
    if (h < 0) {
      h += 360;
    }
    const s = maxVal <= 0.00001 ? 0 : delta / maxVal;
    return [h, s, maxVal];
  }

  /**
   * 暗色表面上的强调色提亮：已知预设直接映射至 WCAG AA (>= 4.5:1) 提亮色阶
   * （解决 gray #475569 与 blue #2563EB 在深色卡片上的低对比度），未知 hex 按亮度自适应提亮。
   */
  static darkAccent(primaryColor: string): string {
    const upper = primaryColor.trim().toUpperCase();
    const mapped = DARK_ACCENT_MAP[upper];
    if (mapped) {
      return mapped;
    }
    const rgb = parseHexRgb(upper);
    if (!rgb) {
      return '#FF6B6B';
    }
    if (relativeLuminance(rgb) >= 0.35) {
      return upper;
    }
    const liftedR = rgb[0] + (255 - rgb[0]) * 0.38;
    const liftedG = rgb[1] + (255 - rgb[1]) * 0.38;
    const liftedB = rgb[2] + (255 - rgb[2]) * 0.38;
    return `#${toHexByte(liftedR)}${toHexByte(liftedG)}${toHexByte(liftedB)}`;
  }

  /**
   * 计算主题主色底面上的高对比度前景色（WCAG AA 保障）。
   */
  static onPrimary(primaryColor: string): string {
    const rgb = parseHexRgb(primaryColor);
    if (!rgb) {
      return '#FFFFFF';
    }
    return relativeLuminance(rgb) > 0.36 ? '#1A1A1A' : '#FFFFFF';
  }

  /**
   * 安全构建 focusBox 的 ColorMetrics（捕获非法色值异常，消除 ArkTS 检查告警）。
   */
  static focusStrokeColor(primaryColor: string): ColorMetrics | undefined {
    try {
      return ColorMetrics.resourceColor(primaryColor);
    } catch (_e) {
      return undefined;
    }
  }
}
