/*
 * 引擎层使用的偏好设置接口。
 *
 * 目的：解耦 mediaservice 与 entry 层的 AppStorage('uiConfig'/'playbackConfig')。
 * UI 层在启动时通过 PlaybackPreferences.setProvider() 注入读取实现，
 * 引擎/控制器只通过 PlaybackPreferences.snapshot() 拿到当前偏好。
 */

export interface PlaybackPreferencesSnapshot {
  /**
   * Preferred audio language for track ranking (also used lightly for subtitle hints).
   * PipePipe default is "original"; explicit content languages use codes like "zh" / "en".
   */
  searchLanguage: string;
  /** 默认清晰度上限：'best' | '4320p' | '2160p' | '1440p' | '1080p' | '720p' | '480p' | '360p' | '240p' | '144p' */
  defaultQuality: string;
  /** 直播 / 受限场景下的清晰度上限。 */
  mobileQuality: string;
  /** 字幕延迟（毫秒，正值 = 延后显示）；覆盖层字幕查找时从播放位置中减去。 */
  subtitleOffsetMs: number;
  /** MPV 原生响度均衡（acompressor + alimiter）。 */
  audioNormalizeEnabled: boolean;
  /** MPV 原生音画延迟（毫秒，范围 -1000..1000）。 */
  audioDelayMs: number;
  /** 同分辨率下优先选择 HDR 流（默认 false，避免移动端软解额外功耗）。 */
  preferHdr: boolean;
}

export type PlaybackPreferencesProvider = () => PlaybackPreferencesSnapshot;

const DEFAULT_SNAPSHOT: PlaybackPreferencesSnapshot = {
  searchLanguage: 'original',
  defaultQuality: 'best',
  mobileQuality: '480p',
  subtitleOffsetMs: 0,
  audioNormalizeEnabled: false,
  audioDelayMs: 0,
  preferHdr: false,
};

export class PlaybackPreferences {
  private static provider: PlaybackPreferencesProvider | undefined = undefined;

  /** 由 entry 层在启动时调用，注入读取偏好的函数。 */
  public static setProvider(provider: PlaybackPreferencesProvider | undefined): void {
    PlaybackPreferences.provider = provider;
  }

  /** 由引擎层调用，拿到当前偏好的快照。未注入时返回默认值。 */
  public static snapshot(): PlaybackPreferencesSnapshot {
    const provider = PlaybackPreferences.provider;
    if (!provider) {
      return DEFAULT_SNAPSHOT;
    }
    try {
      return provider();
    } catch {
      return DEFAULT_SNAPSHOT;
    }
  }
}
