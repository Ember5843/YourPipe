/**
 * 播放页「重新进入播放」信号（AppStorage 键）。
 *
 * - PLAYER_REVIVE_REQUEST_KEY：写时间戳即请求一次完整重进。写入方：
 *   EntryAbility.onForeground（长时间锁屏 / 后台冻结后回到前台）与 AVPlayer 的
 *   灰态播放键（用户手动兜底）；PlayerPage 用 @StorageProp + @Watch 监听。
 * - PLAYER_HAS_STREAMS_KEY：AVPlayer 镜像自己的 hasStreams（播放键 / 进度条
 *   的可用性判据），让播放页看门狗用与 UI 完全一致的判据识别「灰态」。
 */
export const PLAYER_REVIVE_REQUEST_KEY: string = 'playerReviveRequestAt';
export const PLAYER_HAS_STREAMS_KEY: string = 'playerHasStreams';
