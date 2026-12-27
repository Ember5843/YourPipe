import { AppLog } from './AppLog';
import { ThemeColorUtil } from './ThemeColorUtil';

const logger = AppLog.getInstance('ThemeManager');

export interface ColorPresetItem {
  id: string;
  displayName: string;
  primary: string;
  primaryDeep: string;
  /** 暗色表面（#1A1D21）上的提亮强调色，确保满足 WCAG AA >= 4.5:1 对比度。 */
  primaryDark: string;
}

export const COLOR_PRESETS: ColorPresetItem[] = [
  { id: 'default', displayName: 'Red',      primary: '#D32F2F', primaryDeep: '#B71C1C', primaryDark: '#FF6B6B' },
  { id: 'orange',  displayName: 'Orange',   primary: '#F1680D', primaryDeep: '#D15C00', primaryDark: '#FB923C' },
  { id: 'pink',    displayName: 'Pink',     primary: '#EC4899', primaryDeep: '#BE185D', primaryDark: '#F472B6' },
  { id: 'purple',  displayName: 'Purple',   primary: '#8B5CF6', primaryDeep: '#6D28D9', primaryDark: '#A78BFA' },
  { id: 'blue',    displayName: 'Blue',     primary: '#2563EB', primaryDeep: '#1E40AF', primaryDark: '#60A5FA' },
  { id: 'cyan',    displayName: 'Cyan',     primary: '#0891B2', primaryDeep: '#0E7490', primaryDark: '#22D3EE' },
  { id: 'green',   displayName: 'Green',    primary: '#16A34A', primaryDeep: '#15803D', primaryDark: '#4ADE80' },
  { id: 'amber',   displayName: 'Amber',    primary: '#D97706', primaryDeep: '#B45309', primaryDark: '#FBBF24' },
  { id: 'gray',    displayName: 'Gray',     primary: '#475569', primaryDeep: '#334155', primaryDark: '#94A3B8' }
];

const APP_STORAGE_PRIMARY = 'themePrimaryColor';
const APP_STORAGE_PRIMARY_DEEP = 'themePrimaryDeepColor';
const APP_STORAGE_PRIMARY_DARK = 'themePrimaryDarkColor';
const APP_STORAGE_PRESET_ID = 'themePresetId';
const CUSTOM_PRESET_PREFIX = 'custom:';

export class ThemeManager {
  static isCustomPreset(id: string): boolean {
    return ThemeManager.parseCustomHex(id) !== null;
  }

  static parseCustomHex(id: string): string | null {
    if (!id || !id.startsWith(CUSTOM_PRESET_PREFIX)) {
      return null;
    }
    return ThemeColorUtil.normalizeHex(id.substring(CUSTOM_PRESET_PREFIX.length));
  }

  static makeCustomPresetId(hex: string): string {
    const normalized = ThemeColorUtil.normalizeHex(hex) ?? COLOR_PRESETS[0].primary;
    return `${CUSTOM_PRESET_PREFIX}${normalized}`;
  }

  static getPreset(id: string): ColorPresetItem {
    const found = COLOR_PRESETS.find((p: ColorPresetItem): boolean => p.id === id);
    if (found) {
      return found;
    }
    const customHex = ThemeManager.parseCustomHex(id);
    if (customHex) {
      return {
        id: `${CUSTOM_PRESET_PREFIX}${customHex}`,
        displayName: customHex,
        primary: customHex,
        primaryDeep: ThemeColorUtil.darkenHex(customHex, 0.82),
        primaryDark: ThemeColorUtil.darkAccent(customHex)
      };
    }
    return COLOR_PRESETS[0];
  }

  static apply(id: string): void {
    const preset = ThemeManager.getPreset(id);
    AppStorage.setOrCreate(APP_STORAGE_PRIMARY, preset.primary);
    AppStorage.setOrCreate(APP_STORAGE_PRIMARY_DEEP, preset.primaryDeep);
    AppStorage.setOrCreate(APP_STORAGE_PRIMARY_DARK, preset.primaryDark);
    AppStorage.setOrCreate(APP_STORAGE_PRESET_ID, preset.id);
    logger.info(`Theme preset applied: ${preset.id} -> ${preset.primary} (dark=${preset.primaryDark})`);
  }

  static initFromConfig(colorPreset: string): void {
    ThemeManager.apply(colorPreset);
  }

  static currentPrimary(): string {
    return AppStorage.get<string>(APP_STORAGE_PRIMARY) ?? COLOR_PRESETS[0].primary;
  }

  /** 返回当前主题在暗色表面上提亮后的强调色（保证 gray/blue 等满足 WCAG AA）。 */
  static currentDarkAccent(): string {
    return AppStorage.get<string>(APP_STORAGE_PRIMARY_DARK) ?? COLOR_PRESETS[0].primaryDark;
  }

  /** 根据明暗态返回适合文字/图标的强调色（深色态自动提亮）。 */
  static resolveAccent(primaryColor: string, isDark: boolean): string {
    if (!isDark) {
      return primaryColor;
    }
    const normalized = primaryColor.trim().toUpperCase();
    const matched = COLOR_PRESETS.find((p: ColorPresetItem): boolean => p.primary.toUpperCase() === normalized);
    if (matched) {
      return matched.primaryDark;
    }
    return ThemeColorUtil.darkAccent(primaryColor);
  }
}
