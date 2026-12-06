import { PreferencesStore } from './PreferencesStore';
import { AppLog } from './AppLog';

const logger = AppLog.getInstance('PlaybackRestoreGuard');

/** 非空 = 用户显式停止 / 离开过播放页，UIAbility 备份恢复不得再把播放页顶回来。 */
const PREF_EXPLICIT_STOP = 'cfg_continuation_explicit_stop';

/**
 * 播放恢复封锁标记（跨进程持久化）。
 *
 * 系统在后台回收进程前调 onSaveState 存下的播放现场无法事后清除（备份数据在应用沙箱里
 * 保留 7 天），所以「用户已经明确停下 / 离开播放页」必须落成一个我们自己能读到的标记：
 * 保存时跳过、恢复时忽略，直到下一次真正开始播放（beginPrepare / beginLocalPrepare）才解除。
 *
 * 这样「后台正在播被系统回收 → 播放器活过来」保留，而「用户已经放下 → 不再跳回那个视频」。
 */
export class PlaybackRestoreGuard {
  static markExplicitStop(reason: string): void {
    if (PreferencesStore.getString(PREF_EXPLICIT_STOP, '').length > 0) {
      return;
    }
    PreferencesStore.setString(PREF_EXPLICIT_STOP, `${Date.now()}`);
    logger.info(`explicit stop marked reason=${reason}`);
  }

  static clearExplicitStop(reason: string): void {
    if (PreferencesStore.getString(PREF_EXPLICIT_STOP, '').length === 0) {
      return;
    }
    PreferencesStore.setString(PREF_EXPLICIT_STOP, '');
    logger.info(`explicit stop cleared reason=${reason}`);
  }

  static isExplicitlyStopped(): boolean {
    return PreferencesStore.getString(PREF_EXPLICIT_STOP, '').length > 0;
  }
}
