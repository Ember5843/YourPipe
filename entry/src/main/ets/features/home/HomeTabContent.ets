import { LengthMetrics } from '@kit.ArkUI';
import { AuthAccountStatus, AuthExpiredError, AuthSessionManager, VideoItem } from 'youtube_core';
import { AppLog } from '../../common/AppLog';
import { VideoCard } from '../../common/components/VideoCard';
import { VideoCardGrid } from '../../common/components/VideoCardGrid';
import { MediaFeedItemSlot, MediaVideoFeed } from '../../common/components/MediaVideoFeed';
import {
  FONT_BODY_M,
  FONT_BODY_S,
  RADIUS_LG,
  TITLE_BAR_HEIGHT
} from '../../common/components/MediaCardTokens';
import { FeedDataSource } from '../../common/model/FeedDataSource';
import {
  getFeedContentWidthVp,
  getVideoGridColumnCount,
  getWideListColumnCount
} from '../../common/utils/ListLayoutUtils';
import { ErrorPage } from '../../common/components/ErrorPage';
import { customAnimationUtil } from '../../common/AnimationUtil';
import { FeedServiceProvider } from '../../common/FeedServiceProvider';
import { UIConfig } from '../../common/AppState';
import { SubscriptionUser } from '../../common/SubscriptionModel';
import { WatchHistoryStore } from '../../common/WatchHistoryStore';
import { COLOR_PRESETS } from '../../common/ThemeManager';
import { ThemeColorUtil } from '../../common/ThemeColorUtil';
import { HomeFeedChip } from './model/FeedResult';

const logger = AppLog.getInstance('HomeTabContent');

/** 短视频列表少于该条数时，继续翻首页 feed 去收短视频（短视频就在这份混合 feed 里）。 */
const HOME_SHORTS_TOPUP_THRESHOLD: number = 12;
/** 单次补收最多额外翻几页首页 feed。 */
const HOME_SHORTS_HARVEST_PAGES: number = 5;
/** 短视频攒够这个数就停手（首页 feed 的 Shorts 货架位置不固定，多翻几页才碰得到）。 */
const HOME_SHORTS_HARVEST_TARGET: number = 24;
/** feed 到顶后，最多取多少个"我的频道"的 /shorts 标签页。 */
const HOME_SHORTS_MAX_CHANNELS: number = 20;
/**
 * 一轮补货同时查多少个频道。
 * 频道池整体查一遍（串行 await）要十几秒，首屏会被拖死；这里改成
 * **并发查 N 个**、频道池按游标轮转，每轮只花一两秒。
 */
const HOME_SHORTS_CHANNEL_FETCH_PER_ROUND: number = 6;
/** 一轮频道补货最多并入多少条短视频。 */
const HOME_SHORTS_CHANNEL_BATCH: number = 60;

/** 短视频补收用的频道游标（每个频道独立分页）。 */
interface HomeShortsChannelState {
  channelId: string;
  token: string;
  visitor: string;
  exhausted: boolean;
}

/** 一页 feed 按 isShort 拆分的结果。 */
interface HomeFeedSplit {
  long: VideoItem[];
  short: VideoItem[];
}

/** 首页「全部」推荐流快照，用于从筛选分类秒切回 index 0。 */
interface HomeAllFeedSnapshot {
  longList: VideoItem[];
  nextPageToken: string | null;
  visitorData: string;
}

/**
 * 首页 tab 与 Index 之间的控制句柄：feed 重置（启动 / 登录态变化 / 搜索地区
 * 语言切换共用）与滚动容器（HdsNavigation.bindToScrollable 共用同一实例）。
 * 实现由 HomeTabContent 挂载时注册；注册前的 reset 调用排队一次，挂载后立即补放。
 */
export class HomeTabController {
  gridScroller: Scroller = new Scroller();
  listScroller: Scroller = new Scroller();
  private resetImpl: ((clearList: boolean, reload: boolean) => void) | null = null;
  private queuedClearList: boolean = false;
  private queuedReload: boolean = false;
  private hasQueuedReset: boolean = false;
  private modeSwitchImpl: ((mode: string) => void) | null = null;

  registerReset(impl: (clearList: boolean, reload: boolean) => void): void {
    this.resetImpl = impl;
    if (this.hasQueuedReset) {
      this.hasQueuedReset = false;
      impl(this.queuedClearList, this.queuedReload);
    }
  }

  resetFeed(clearList: boolean, reload: boolean): void {
    if (this.resetImpl) {
      this.resetImpl(clearList, reload);
      return;
    }
    this.queuedClearList = clearList;
    this.queuedReload = reload;
    this.hasQueuedReset = true;
  }

  /**
   * 首页维度切换（长视频 / 短视频）：数据源要换一份（两个列表是分开的），
   * 由首页内容侧同步 + 回到顶部。
   */
  registerModeSwitch(impl: (mode: string) => void): void {
    this.modeSwitchImpl = impl;
  }

  switchMode(mode: string): void {
    if (this.modeSwitchImpl) {
      this.modeSwitchImpl(mode);
    }
  }
}

/**
 * 首页 tab 内容宿主：feed 加载状态机（kiosk/推荐双轨 + 分页 + 下拉刷新）、
 * 登录态动态分类 ChipGroup（经 MediaVideoFeed.headerBuilder 随内容自然滚出）、
 * 错误页 / 信息流 / 初始加载遮罩三档视图。
 */
@Component
export struct HomeTabContent {
  controller: HomeTabController = new HomeTabController();
  @Prop feedMode: string = 'long';
  @StorageLink('uiConfig') @Watch('onUiConfigChanged') uiConfig: UIConfig = new UIConfig();
  @StorageLink('deviceWidth') deviceWidth: number = 0;
  @StorageProp('themePrimaryColor') themePrimary: string = COLOR_PRESETS[0].primary;
  @StorageProp('authStatus') @Watch('onAuthStatusChanged') authStatus: AuthAccountStatus = new AuthAccountStatus();
  @Consume('safeAreaTop') safeAreaTop: number = 0;
  @Consume('safeAreaBottom') safeAreaBottom: number = 0;
  @State longList: VideoItem[] = [];
  @State shortList: VideoItem[] = [];
  @State chips: HomeFeedChip[] = [];
  @State selectedChipIndex: number = 0;
  @State isFilteredChipLoading: boolean = false;
  @State isLoadingMore: boolean = false;
  @State isInitialLoading: boolean = false;
  @State isHomeRefreshing: boolean = false;
  @State homeRefreshStatus: RefreshStatus = RefreshStatus.Inactive;
  @State homeErrorMessage: string = '';
  @State homeModeNoticeMessage: string = '';
  @State kioskNextPageToken: string | null = null;
  @State kioskVisitorData: string = '';
  @State homeFeedSource: string = 'kiosk';
  @State homeMode: string = 'kiosk';

  /** 「全部」推荐流快照（切换回 index 0 时秒回缓存）。 */
  private cachedAllFeed: HomeAllFeedSnapshot | null = null;
  /** 顶部分类栏横向滚动控制器与偏移记忆（跨切分类、加载态、列表/空态切换保持位置不回弹至 x=0）。 */
  private chipScroller: Scroller = new Scroller();
  private chipScrollOffsetX: number = 0;
  private pendingChipScrollRestore: boolean = false;
  /** 正在进行的 feed 拉取（"多翻几页收短视频"要串行等它）。 */
  private feedLoadInFlight: Promise<void> = Promise.resolve();
  /** 短视频补收（多翻 feed 页）的 in-flight 标记。 */
  private shortsHarvestInFlight: boolean = false;
  /** 频道补货（feed 到顶后接"我的频道"）的状态与 in-flight 标记。 */
  private shortsChannels: HomeShortsChannelState[] = [];
  private shortsChannelTopUpInFlight: boolean = false;
  /** 频道池轮转游标：每轮从这里开始挑频道。 */
  private shortsChannelCursor: number = 0;
  private shortsIdCursor: number = 1000000;
  /** 首页信息流 LazyForEach 数据源：当前维度的列表变更后由 syncHomeFeedDataSource 同步 */
  private homeFeedDataSource: FeedDataSource = new FeedDataSource();
  /**
   * 首页 feed 请求代次：每次 reset/刷新/切分类递增。旧请求晚返回时不得覆盖新结果
   * （登录态/内容源切换与启动加载并发时，旧的 kiosk 响应会把推荐列表顶掉）。
   */
  private homeLoadGeneration: number = 0;
  /** 本会话下拉刷新已曝光过的视频 ID 集合，用于下拉刷新优先推送全新视频（真换一批）。 */
  private seenRefreshIds: Set<string> = new Set<string>();

  private resolveString(res: Resource): string {
    try {
      const host = this.getUIContext().getHostContext();
      if (host && host.resourceManager) {
        return host.resourceManager.getStringSync(res.id);
      }
    } catch (_e) {
      // ignore
    }
    return '';
  }

  private recordSeenRefreshItems(items: VideoItem[]): void {
    const cap = Math.min(items.length, 30);
    for (let i = 0; i < cap; i++) {
      const vid = (items[i].videoId || '').trim();
      if (vid.length > 0) {
        this.seenRefreshIds.add(vid);
      }
    }
    if (this.seenRefreshIds.size > 400) {
      this.seenRefreshIds.clear();
      for (let i = 0; i < cap; i++) {
        const vid = (items[i].videoId || '').trim();
        if (vid.length > 0) {
          this.seenRefreshIds.add(vid);
        }
      }
    }
  }

  aboutToAppear() {
    this.controller.registerReset((clearList: boolean, reload: boolean) => {
      this.resetHomeFeed(clearList, reload);
    });
    this.controller.registerModeSwitch((mode: string) => {
      this.onHomeModeSwitched(mode);
    });
  }

  private onAuthStatusChanged(): void {
    if (!this.authStatus.canPersonalizedHome) {
      const hadPersonalized = this.chips.length > 0
        || this.selectedChipIndex !== 0
        || this.cachedAllFeed !== null
        || this.homeFeedSource.startsWith('recommended');
      this.clearChipState(hadPersonalized);
    }
  }

  private onUiConfigChanged(): void {
    if (UIConfig.normalizeHomeFeedStyle(this.uiConfig.homeFeedStyle) !== 'recommended') {
      if (this.chips.length > 0 || this.selectedChipIndex !== 0 || this.cachedAllFeed !== null) {
        this.clearChipState(false);
      }
    }
  }

  private clearChipState(bumpGeneration: boolean = false): void {
    if (bumpGeneration) {
      this.homeLoadGeneration += 1;
    }
    this.chips = [];
    this.selectedChipIndex = 0;
    this.cachedAllFeed = null;
    this.isFilteredChipLoading = false;
    this.chipScrollOffsetX = 0;
    this.pendingChipScrollRestore = false;
  }

  private captureChipScrollOffset(): void {
    try {
      const offset = this.chipScroller.currentOffset();
      if (offset && typeof offset.xOffset === 'number' && offset.xOffset >= 0) {
        this.chipScrollOffsetX = offset.xOffset;
      }
    } catch (_e) {
      // ignore
    }
  }

  private applyChipScrollOffset(targetX: number): void {
    try {
      this.chipScroller.scrollTo({ xOffset: targetX, yOffset: 0, animation: false });
    } catch (_e) {
      // ignore
    }
  }

  private restoreChipScrollOffset(): void {
    if (this.chipScrollOffsetX <= 0) {
      this.pendingChipScrollRestore = false;
      return;
    }
    const targetX = this.chipScrollOffsetX;
    this.pendingChipScrollRestore = true;
    this.applyChipScrollOffset(targetX);
    setTimeout(() => {
      if (this.pendingChipScrollRestore && this.chipScrollOffsetX === targetX) {
        this.pendingChipScrollRestore = false;
        this.applyChipScrollOffset(targetX);
      }
    }, 16);
  }

  private hasSameChipLabels(a: Array<HomeFeedChip>, b: Array<HomeFeedChip>): boolean {
    if (a.length !== b.length) {
      return false;
    }
    for (let i = 0; i < a.length; i++) {
      if (a[i].label !== b[i].label) {
        return false;
      }
    }
    return true;
  }

  private shouldShowChipBar(): boolean {
    return !this.isShortMode()
      && this.authStatus.canPersonalizedHome === true
      && UIConfig.normalizeHomeFeedStyle(this.uiConfig.homeFeedStyle) === 'recommended'
      && this.homeFeedSource.startsWith('recommended')
      && this.chips.length >= 2;
  }

  private shouldShowFeedHeader(): boolean {
    return this.shouldShowChipBar() || this.homeModeNoticeMessage.length > 0;
  }

  private onBackToAllFromState(): void {
    this.chipScrollOffsetX = 0;
    this.pendingChipScrollRestore = false;
    try {
      this.chipScroller.scrollTo({ xOffset: 0, yOffset: 0, animation: this.uiConfig.isAnimation });
    } catch (_e) {
      // ignore
    }
    this.onSelectChip(0, false);
  }

  private findChipIndexBySelectionOrLabel(list: Array<HomeFeedChip>, preferredLabel: string): number {
    for (let i = 0; i < list.length; i++) {
      if (list[i].isSelected) {
        return i;
      }
    }
    if (preferredLabel.length > 0) {
      for (let i = 0; i < list.length; i++) {
        if (list[i].label === preferredLabel) {
          return i;
        }
      }
    }
    return 0;
  }

  /**
   * 首页维度切换（长视频 ↔ 短视频）：两个列表是分开维护的，切换只换显示的
   * 那一份（数据源换 key 序列 → 整列重建），不重新请求。
   */
  private onHomeModeSwitched(mode: string): void {
    logger.info(`[HomeFeed] stage=mode_switch mode=${mode} `
      + `long=${this.longList.length} short=${this.shortList.length}`);
    this.scrollHomeFeedToTop();
    this.syncHomeFeedDataSource();
    if (mode === 'short') {
      if (this.shortList.length < HOME_SHORTS_TOPUP_THRESHOLD) {
        this.harvestShortsFromFeed().catch(() => undefined);
      } else if (!this.kioskNextPageToken) {
        this.topUpShortsFromChannels().catch(() => undefined);
      }
    }
  }

  /**
   * 首页 feed 重置单一入口（启动 / 登录态变化 / 搜索地区语言切换共用）：
   * 清空分类状态、分页状态与（可选）列表后按需立即重载。
   * 下拉刷新（refreshHomeFeed）刻意不走这里——它要保留当前 rail
   * （homeFeedSource 可能是 recommended）和旧列表防白屏。
   */
  private resetHomeFeed(clearList: boolean, reload: boolean): void {
    this.homeMode = 'kiosk';
    this.kioskNextPageToken = null;
    this.kioskVisitorData = '';
    this.homeFeedSource = 'kiosk';
    this.homeErrorMessage = '';
    this.homeModeNoticeMessage = '';
    this.clearChipState(false);
    this.seenRefreshIds.clear();
    if (clearList) {
      this.longList = [];
      this.shortList = [];
      this.syncHomeFeedDataSource();
    }
    if (reload) {
      this.loadLiveVideos(true);
    }
  }

  /** 点击顶部分类 Chip 切换内容（仅真实服务端分类，零搜索降级，保持横向滚动位置）。 */
  private onSelectChip(index: number, preserveScrollOffset: boolean = true): void {
    if (index < 0 || index >= this.chips.length) {
      return;
    }
    if (preserveScrollOffset) {
      this.captureChipScrollOffset();
    }
    if (this.selectedChipIndex === index && this.longList.length > 0 && !this.isFilteredChipLoading) {
      this.scrollHomeFeedToTop();
      return;
    }
    this.selectedChipIndex = index;
    const chip = this.chips[index];
    logger.info(`[HomeFeed] stage=chip_select index=${index} label=${chip.label} `
      + `hasToken=${chip.continuationToken.length > 0} isAll=${chip.isAllChip}`);

    if (index === 0 || chip.isAllChip) {
      this.homeLoadGeneration += 1;
      this.isFilteredChipLoading = false;
      this.isLoadingMore = false;
      this.homeErrorMessage = '';
      if (this.cachedAllFeed !== null && this.cachedAllFeed.longList.length > 0) {
        this.longList = this.cachedAllFeed.longList.slice();
        this.kioskNextPageToken = this.cachedAllFeed.nextPageToken;
        this.kioskVisitorData = this.cachedAllFeed.visitorData;
        this.scrollHomeFeedToTop();
        this.syncHomeFeedDataSource();
        return;
      }
      if (chip.continuationToken.length > 0) {
        const task = this.doLoadChipVideos(chip);
        this.feedLoadInFlight = task.then((): void => undefined);
        return;
      }
      this.loadLiveVideos(true);
      return;
    }

    if (chip.continuationToken.length === 0) {
      return;
    }
    const task = this.doLoadChipVideos(chip);
    this.feedLoadInFlight = task.then((): void => undefined);
  }

  private handleAuthExpiredFallback(reason: string): void {
    const session = AuthSessionManager.getInstance();
    const rail = this.homeFeedSource === 'recommended-tv' ? 'tv' : 'web';
    session?.noteAuthRejection(rail, reason);
    this.clearChipState(false);
    this.homeFeedSource = 'kiosk';
    this.homeErrorMessage = '';
    this.homeModeNoticeMessage = this.resolveString($r('app.string.yt_home_auth_expired_notice'));
    this.loadLiveVideos(true, false, true).catch(() => undefined);
  }

  private async doLoadChipVideos(chip: HomeFeedChip): Promise<boolean> {
    this.homeLoadGeneration += 1;
    const generation = this.homeLoadGeneration;
    this.isLoadingMore = false;
    this.isFilteredChipLoading = true;
    this.homeErrorMessage = '';
    const startedAt = Date.now();
    try {
      const homeService = FeedServiceProvider.getInstance().getHomeFeedService();
      const result = await homeService.fetchHomeKioskNext(
        chip.continuationToken,
        this.kioskVisitorData,
        1,
        true,
        this.homeFeedSource
      );
      if (generation !== this.homeLoadGeneration) {
        return false;
      }
      const split = this.splitByType(result.items);
      // 仅更新长视频列表，绝不覆写 shortList。
      this.longList = split.long;
      this.kioskNextPageToken = result.nextPageToken;
      if (result.visitorData && result.visitorData.length > 0) {
        this.kioskVisitorData = result.visitorData;
      }
      if (result.chips && result.chips.length >= 2) {
        this.mergeRefreshedChips(result.chips, chip.label);
      }
      if (this.selectedChipIndex === 0 && split.long.length > 0) {
        this.cachedAllFeed = {
          longList: split.long.slice(),
          nextPageToken: this.kioskNextPageToken,
          visitorData: this.kioskVisitorData
        };
      }
      this.scrollHomeFeedToTop();
      this.syncHomeFeedDataSource();
      logger.info(`[HomeFeed] stage=chip_done label=${chip.label} items=${result.items.length} `
        + `long=${this.longList.length} elapsed=${Date.now() - startedAt}ms`);
      return true;
    } catch (err) {
      if (generation !== this.homeLoadGeneration) {
        return false;
      }
      if (err instanceof AuthExpiredError) {
        logger.warn(`[HomeFeed] stage=chip_auth_expired label=${chip.label}`);
        this.handleAuthExpiredFallback('chip-browse-rejected');
        return false;
      }
      logger.error(`[HomeFeed] stage=chip_failed label=${chip.label} ${this.describeThrowable(err)}`);
      this.longList = [];
      this.kioskNextPageToken = null;
      this.syncHomeFeedDataSource();
      this.homeErrorMessage = this.formatHomeRequestError(
        err as Object,
        this.resolveString($r('app.string.yt_home_load_error'))
      );
      return false;
    } finally {
      if (generation === this.homeLoadGeneration) {
        this.isFilteredChipLoading = false;
        this.isLoadingMore = false;
      }
    }
  }

  /**
   * 合并 RELOAD_CONTINUATION_SLOT_HEADER 返回的最新分类栏（含「全部」重载 token）。
   * 若标签顺序未变，仅就地更新 token 与选中态而不替换数组，避免横向列表重排或滚动复位；
   * 若标签集合有变更，更新后恢复横向滚动偏移。
   */
  private mergeRefreshedChips(refreshed: Array<HomeFeedChip>, activeLabel: string): void {
    let matchedIdx = -1;
    for (let i = 0; i < refreshed.length; i++) {
      if (refreshed[i].isSelected) {
        matchedIdx = i;
        break;
      }
    }
    if (matchedIdx < 0 && activeLabel.length > 0) {
      for (let i = 0; i < refreshed.length; i++) {
        if (refreshed[i].label === activeLabel) {
          matchedIdx = i;
          break;
        }
      }
    }
    if (matchedIdx >= 0) {
      if (this.hasSameChipLabels(this.chips, refreshed)) {
        for (let i = 0; i < this.chips.length; i++) {
          this.chips[i].continuationToken = refreshed[i].continuationToken;
          this.chips[i].isSelected = refreshed[i].isSelected;
          this.chips[i].isAllChip = refreshed[i].isAllChip;
        }
        this.selectedChipIndex = matchedIdx;
        return;
      }
      this.captureChipScrollOffset();
      this.chips = refreshed;
      this.selectedChipIndex = matchedIdx;
      this.restoreChipScrollOffset();
      return;
    }
    if (this.chips.length > 0 && refreshed.length > 0
      && refreshed[0].isAllChip && refreshed[0].continuationToken.length > 0) {
      this.chips[0].continuationToken = refreshed[0].continuationToken;
      this.chips[0].isAllChip = true;
    }
  }

  /** 记录在飞的 feed 请求：短视频补收要串行等它结束再要下一页。 */
  private loadLiveVideos(
    reset: boolean = false,
    preferFreshOnRefresh: boolean = false,
    forceKiosk: boolean = false
  ): Promise<void> {
    const task = this.doLoadLiveVideos(reset, preferFreshOnRefresh, forceKiosk);
    this.feedLoadInFlight = task;
    return task;
  }

  private async doLoadLiveVideos(
    reset: boolean = false,
    preferFreshOnRefresh: boolean = false,
    forceKiosk: boolean = false
  ): Promise<void> {
    if (reset) {
      this.homeLoadGeneration += 1;
      this.isLoadingMore = false;
      this.isFilteredChipLoading = false;
      this.isInitialLoading = this.activeList().length === 0;
      this.homeErrorMessage = '';
    } else {
      if (this.isLoadingMore || this.isFilteredChipLoading) {
        return;
      }
    }
    const generation = this.homeLoadGeneration;

    const startId = reset ? 1 : (this.longList.length + this.shortList.length + 1);
    const loadStartedAt = Date.now();
    logger.info(`[HomeFeed] stage=load_start reset=${reset} mode=${this.homeMode} `
      + `source=${this.homeFeedSource} startId=${startId} long=${this.longList.length} `
      + `short=${this.shortList.length}`);
    try {
      if (this.homeMode === 'kiosk') {
        if (!reset) {
          if (!this.kioskNextPageToken) {
            return;
          }
          this.isLoadingMore = true;
        }
        const homeService = FeedServiceProvider.getInstance().getHomeFeedService();
        const useAuthContinuation = this.homeFeedSource.startsWith('recommended');
        const feedStyle = forceKiosk
          ? 'kiosk'
          : UIConfig.normalizeHomeFeedStyle(this.uiConfig.homeFeedStyle);
        const kioskResult = reset
          ? await homeService.fetchHomeKioskInitial(startId, feedStyle)
          : await homeService.fetchHomeKioskNext(
            this.kioskNextPageToken ?? '',
            this.kioskVisitorData,
            startId,
            useAuthContinuation,
            this.homeFeedSource
          );
        if (generation !== this.homeLoadGeneration) {
          logger.info(`[HomeFeed] stage=stale_drop reset=${reset} generation=${generation} `
            + `current=${this.homeLoadGeneration}`);
          return;
        }
        if (reset) {
          let effectiveItems: VideoItem[] = kioskResult.items;
          let effectiveNextToken: string | null = kioskResult.nextPageToken;
          let effectiveVisitor: string = kioskResult.visitorData || '';
          const effectiveSource: string = kioskResult.source || 'kiosk';

          if (preferFreshOnRefresh && this.seenRefreshIds.size > 0) {
            const unseen: VideoItem[] = [];
            const seenFallback: VideoItem[] = [];
            const pickedIds: Set<string> = new Set<string>();
            const isShortTarget = this.isShortMode();
            const countTargetMatches = (arr: VideoItem[]): number => {
              let n = 0;
              for (let i = 0; i < arr.length; i++) {
                if ((arr[i].isShort === true) === isShortTarget) {
                  n++;
                }
              }
              return n;
            };
            for (let i = 0; i < effectiveItems.length; i++) {
              const it = effectiveItems[i];
              const vid = (it.videoId || '').trim();
              if (vid.length > 0 && pickedIds.has(vid)) {
                continue;
              }
              if (vid.length > 0) {
                pickedIds.add(vid);
              }
              if (vid.length > 0 && this.seenRefreshIds.has(vid)) {
                seenFallback.push(it);
              } else {
                unseen.push(it);
              }
            }

            // 若 YouTube 首屏强缓存导致全新视频不足一屏，自动顺着 continuation 多拉 1-2 页补齐新内容。
            const useAuthForExtra = effectiveSource.startsWith('recommended');
            for (let extra = 0; extra < 2 && countTargetMatches(unseen) < 12 && effectiveNextToken && effectiveNextToken.length > 0; extra++) {
              try {
                const extraRes = await homeService.fetchHomeKioskNext(
                  effectiveNextToken,
                  effectiveVisitor,
                  startId + unseen.length + seenFallback.length + 1,
                  useAuthForExtra,
                  effectiveSource
                );
                if (generation !== this.homeLoadGeneration) {
                  return;
                }
                effectiveNextToken = extraRes.nextPageToken;
                if (extraRes.visitorData && extraRes.visitorData.length > 0) {
                  effectiveVisitor = extraRes.visitorData;
                }
                for (let k = 0; k < extraRes.items.length; k++) {
                  const it = extraRes.items[k];
                  const vid = (it.videoId || '').trim();
                  if (vid.length > 0 && pickedIds.has(vid)) {
                    continue;
                  }
                  if (vid.length > 0) {
                    pickedIds.add(vid);
                  }
                  if (vid.length > 0 && this.seenRefreshIds.has(vid)) {
                    seenFallback.push(it);
                  } else {
                    unseen.push(it);
                  }
                }
              } catch (extraErr) {
                logger.warn(`[HomeRefresh] extra page ${extra + 1} failed: ${this.describeThrowable(extraErr)}`);
                break;
              }
            }

            if (countTargetMatches(unseen) > 0) {
              // 全新视频排在最前；若不足 6 条才在末尾补老视频，避免首屏空白。
              effectiveItems = countTargetMatches(unseen) >= 6 ? unseen : unseen.concat(seenFallback);
            } else {
              // 连续刷新把当前推荐池刷完：清空已看记录自然回卷。
              this.seenRefreshIds.clear();
            }
          }

          const split = this.splitByType(effectiveItems);
          this.longList = split.long;
          this.shortList = split.short;
          this.homeFeedSource = effectiveSource;
          this.kioskNextPageToken = effectiveNextToken;
          if (effectiveVisitor.length > 0) {
            this.kioskVisitorData = effectiveVisitor;
          }

          const serverChips = kioskResult.chips ?? [];
          if (!this.isShortMode()
            && this.authStatus.canPersonalizedHome
            && feedStyle === 'recommended'
            && effectiveSource.startsWith('recommended')
            && serverChips.length >= 2) {
            this.chips = serverChips;
            this.selectedChipIndex = this.findChipIndexBySelectionOrLabel(serverChips, '');
            this.cachedAllFeed = {
              longList: split.long.slice(),
              nextPageToken: effectiveNextToken,
              visitorData: this.kioskVisitorData
            };
          } else {
            this.chips = [];
            this.selectedChipIndex = 0;
            this.cachedAllFeed = null;
          }

          this.recordSeenRefreshItems(this.activeList());
          this.scrollHomeFeedToTop();
        } else {
          const split = this.splitByType(kioskResult.items);
          this.longList = this.longList.concat(split.long);
          // 筛选分类分页期间不覆写 shortList；仅在「全部」流更新 shortList 与缓存快照。
          if (this.selectedChipIndex === 0) {
            this.shortList = this.shortList.concat(split.short);
          }
          this.kioskNextPageToken = kioskResult.nextPageToken;
          if (kioskResult.visitorData && kioskResult.visitorData.length > 0) {
            this.kioskVisitorData = kioskResult.visitorData;
          }
          if (this.selectedChipIndex === 0 && this.cachedAllFeed !== null) {
            this.cachedAllFeed = {
              longList: this.longList.slice(),
              nextPageToken: this.kioskNextPageToken,
              visitorData: this.kioskVisitorData
            };
          }
        }
        this.syncHomeFeedDataSource();
        this.homeErrorMessage = '';
        if (!forceKiosk) {
          this.homeModeNoticeMessage = '';
        }
        if (reset && kioskResult.source === 'kiosk' && feedStyle === 'recommended') {
          const authRejected = AuthSessionManager.getInstance()?.consumeAuthRejectionNotice() === true;
          if (authRejected) {
            // 登录态被拒后已回落到游客 kiosk，提示用户重新登录。
            this.homeModeNoticeMessage = this.resolveString($r('app.string.yt_home_auth_expired_notice'));
          } else if (AuthSessionManager.getInstance()?.hasAuthForUserData() === true) {
            // 有用户数据权限但推荐源失败/为空时已回退 kiosk：明确提示，
            // 否则用户会以为「推荐/直播」设置没有生效。
            this.homeModeNoticeMessage = this.resolveString($r('app.string.yt_home_recommended_error'));
          }
        }
        logger.info(`[HomeFeed] stage=load_done reset=${reset} mode=kiosk source=${this.homeFeedSource} `
          + `items=${kioskResult.items.length} long=${this.longList.length} `
          + `short=${this.shortList.length} chips=${this.chips.length} elapsed=${Date.now() - loadStartedAt}ms`);
        // 短视频维度：
        // - 短视频还不够 → 往后再翻几页 feed，把 Shorts 货架收进来；
        // - feed 已经翻到头（continuation 有限）→ 换「我的频道」的 /shorts 续上。
        if (this.isShortMode()) {
          if (this.shortList.length < HOME_SHORTS_TOPUP_THRESHOLD) {
            this.harvestShortsFromFeed().catch(() => undefined);
          } else if (!this.kioskNextPageToken) {
            this.topUpShortsFromChannels().catch(() => undefined);
          }
        }
        return;
      }
    } catch (err) {
      if (generation !== this.homeLoadGeneration) {
        logger.info(`[HomeFeed] stage=stale_error_drop reset=${reset} generation=${generation} `
          + `current=${this.homeLoadGeneration}`);
        return;
      }
      if (!reset && err instanceof AuthExpiredError) {
        logger.warn('[HomeFeed] stage=next_auth_expired — falling back to guest kiosk');
        this.handleAuthExpiredFallback('browse-next-rejected');
        return;
      }
      // Never JSON.stringify(Error) alone — enumerable fields are empty → "{}" in user logs.
      logger.error(`[HomeFeed] stage=failed reset=${reset} mode=${this.homeMode} `
        + `source=${this.homeFeedSource} ${this.describeThrowable(err)}`);
      if (reset && this.homeMode === 'kiosk') {
        const wantedRecommended = !forceKiosk
          && UIConfig.normalizeHomeFeedStyle(this.uiConfig.homeFeedStyle) === 'recommended'
          && AuthSessionManager.getInstance()?.hasAuthForUserData() === true;
        const fallbackRes = wantedRecommended
          ? $r('app.string.yt_home_recommended_error')
          : $r('app.string.yt_home_kiosk_error');
        this.homeErrorMessage = this.formatHomeRequestError(
          err as Object,
          this.resolveString(fallbackRes)
        );
      } else {
        this.homeErrorMessage = this.formatHomeRequestError(
          err as Object,
          this.resolveString($r('app.string.yt_home_load_error'))
        );
      }
      // 保留已有列表，避免加载失败时清空
    } finally {
      // 旧代次的收尾不得清掉新请求的 loading 状态。
      if (generation === this.homeLoadGeneration) {
        this.isLoadingMore = false;
        if (reset) {
          this.isInitialLoading = false;
        }
      }
    }
  }

  private async refreshHomeFeed(): Promise<void> {
    // Refresh sets the two-way bound value before invoking onRefreshing.
    // Always perform the work and clear it in finally.
    logger.info(`[HomeRefresh] stage=start mode=${this.homeMode} source=${this.homeFeedSource} `
      + `chipIdx=${this.selectedChipIndex}`);
    const startedAt = Date.now();
    const prevHead = this.activeList().length > 0
      ? (this.activeList()[0].videoId || this.activeList()[0].id.toString())
      : '';
    try {
      this.recordSeenRefreshItems(this.activeList());
      this.cachedAllFeed = null;
      this.kioskNextPageToken = null;
      if (this.shouldShowChipBar() && this.selectedChipIndex > 0 && this.selectedChipIndex < this.chips.length) {
        const activeChip = this.chips[this.selectedChipIndex];
        const ok = await this.doLoadChipVideos(activeChip);
        // 若筛选分类 continuation token 已过期，静默重拉推荐首屏并尝试按标签重新定位该分类。
        if (!ok && this.shouldShowChipBar()) {
          this.kioskVisitorData = '';
          await this.loadLiveVideos(true, true);
          if (this.shouldShowChipBar()) {
            const matchedIdx = this.findChipIndexBySelectionOrLabel(this.chips, activeChip.label);
            if (matchedIdx > 0 && matchedIdx < this.chips.length && this.chips[matchedIdx].label === activeChip.label) {
              this.selectedChipIndex = matchedIdx;
              await this.doLoadChipVideos(this.chips[matchedIdx]);
            }
          }
        }
      } else {
        this.kioskVisitorData = '';
        await this.loadLiveVideos(true, true);
      }
      const nextHead = this.activeList().length > 0
        ? (this.activeList()[0].videoId || this.activeList()[0].id.toString())
        : '';
      logger.info(`[HomeRefresh] stage=complete mode=${this.homeMode} source=${this.homeFeedSource} `
        + `elapsed=${Date.now() - startedAt}ms items=${this.activeList().length} head=${nextHead} `
        + `changed=${prevHead !== nextHead} error=${this.homeErrorMessage.length > 0 ? 'yes' : 'no'}`);
    } catch (e) {
      logger.error(`[HomeRefresh] stage=failed elapsed=${Date.now() - startedAt}ms ${this.describeThrowable(e)}`);
    } finally {
      this.isHomeRefreshing = false;
    }
  }

  private scrollHomeFeedToTop(): void {
    try {
      if (this.uiConfig.homeLayoutMode === 'grid' || this.listColumns() > 1) {
        this.controller.gridScroller.scrollTo({ xOffset: 0, yOffset: 0, animation: false });
      } else {
        this.controller.listScroller.scrollTo({ xOffset: 0, yOffset: 0, animation: false });
      }
    } catch (e) {
      logger.warn(`[HomeRefresh] scrollToTop failed: ${JSON.stringify(e)}`);
    }
  }

  /** LazyForEach 稳定 key：videoId 即身份；下拉刷新的整列重建由数据源 onDataReloaded 负责 */
  private homeListItemKey(item: VideoItem): string {
    const videoId = (item.videoId || '').trim();
    return videoId.length > 0 ? videoId : item.id.toString();
  }

  /**
   * feed 到顶后的续供：取「我的频道」的 /shorts 标签页。
   *
   * 频道池 = 订阅频道 → 观看历史里的频道（去重，最多 20 个）。这些频道跟账号
   * 相关，不是泛搜索那种批量内容；每个频道的 Shorts 标签独立分页，能一直翻。
   *
   * **每轮只并发查 N 个频道**（`HOME_SHORTS_CHANNEL_FETCH_PER_ROUND`），
   * 频道池按游标轮转 —— 把整个池子串行查一遍要十几秒，滑动会被拖死。
   *
   * 多频道的条目**轮转交织**后再并入列表 —— 否则一个频道的几十条会把
   * 列表前半段刷成"同一个作者"（这正是全屏 Shorts 页当初的问题）。
   */
  private async topUpShortsFromChannels(): Promise<void> {
    if (this.shortsChannelTopUpInFlight) {
      return;
    }
    this.shortsChannelTopUpInFlight = true;
    const startedAt = Date.now();
    try {
      if (this.shortsChannels.length === 0) {
        this.shortsChannels = this.buildAccountChannelStates();
        logger.info(`[HomeFeed] stage=shorts_channels pool=${this.shortsChannels.length}`);
      }
      if (this.shortsChannels.length === 0) {
        return;
      }
      const picked = this.pickChannelsForRound();
      if (picked.length === 0) {
        logger.info(`[HomeFeed] stage=shorts_channel_topup skipped=all_exhausted`);
        return;
      }
      const service = FeedServiceProvider.getInstance().getChannelService();
      // 并发查本轮选中的频道（browse 请求彼此独立，可以并发）。
      const pages: Array<Array<VideoItem>> = await Promise.all(
        picked.map(async (state: HomeShortsChannelState): Promise<Array<VideoItem>> => {
          try {
            const result = state.token.length > 0
              ? await service.fetchChannelShortsNext(state.token, state.visitor, this.shortsIdCursor)
              : await service.fetchChannelShortsInitial(state.channelId, this.shortsIdCursor);
            state.token = result.nextPageToken ?? '';
            state.visitor = result.visitorData || state.visitor;
            if (state.token.length === 0) {
              state.exhausted = true;
            }
            // /shorts 标签页里的东西按定义就是短视频。
            const shorts: Array<VideoItem> = [];
            for (let k = 0; k < result.items.length; k++) {
              result.items[k].isShort = true;
              shorts.push(result.items[k]);
            }
            return shorts;
          } catch (e) {
            logger.warn(`[HomeFeed] stage=shorts_channel_failed channel=${state.channelId} `
              + `${this.describeThrowable(e)}`);
            state.exhausted = true;
            return [];
          }
        })
      );
      const nonEmpty: Array<Array<VideoItem>> = [];
      for (let i = 0; i < pages.length; i++) {
        if (pages[i].length > 0) {
          nonEmpty.push(pages[i]);
        }
      }
      const merged = this.interleaveByChannel(nonEmpty, HOME_SHORTS_CHANNEL_BATCH);
      const seen = new Set<string>();
      for (let i = 0; i < this.shortList.length; i++) {
        seen.add(this.shortList[i].videoId);
      }
      const added: Array<VideoItem> = [];
      for (let i = 0; i < merged.length; i++) {
        const videoId = merged[i].videoId;
        if (!videoId || seen.has(videoId)) {
          continue;
        }
        seen.add(videoId);
        added.push(merged[i]);
      }
      if (added.length > 0) {
        this.shortList = this.shortList.concat(added);
        if (this.isShortMode()) {
          this.syncHomeFeedDataSource();
        }
      }
      logger.info(`[HomeFeed] stage=shorts_channel_topup added=${added.length} `
        + `total=${this.shortList.length} channels=${nonEmpty.length}/${picked.length} `
        + `elapsed=${Date.now() - startedAt}ms`);
    } catch (e) {
      logger.warn(`[HomeFeed] stage=shorts_channel_topup_failed ${this.describeThrowable(e)}`);
    } finally {
      this.shortsChannelTopUpInFlight = false;
    }
  }

  /**
   * 本轮要查的频道：从游标开始轮转，跳过已翻完的，最多 N 个。
   * 游标推进 → 下一轮自然换一批频道（既能持续供给，作者也更多样）。
   */
  private pickChannelsForRound(): HomeShortsChannelState[] {
    const picked: HomeShortsChannelState[] = [];
    const total = this.shortsChannels.length;
    for (let i = 0; i < total && picked.length < HOME_SHORTS_CHANNEL_FETCH_PER_ROUND; i++) {
      const index = (this.shortsChannelCursor + i) % total;
      const state = this.shortsChannels[index];
      if (!state.exhausted) {
        picked.push(state);
      }
    }
    if (total > 0) {
      this.shortsChannelCursor = (this.shortsChannelCursor + picked.length) % total;
    }
    return picked;
  }

  /** 频道池：订阅频道优先，其次观看历史里的频道（去重、限量）。 */
  private buildAccountChannelStates(): HomeShortsChannelState[] {
    const ids: string[] = [];
    const push = (id: string): void => {
      const trimmed = (id || '').trim();
      if (trimmed.length > 0 && ids.indexOf(trimmed) < 0) {
        ids.push(trimmed);
      }
    };
    try {
      const subs = AppStorage.get<Array<SubscriptionUser>>('subscriptions');
      if (subs) {
        for (let i = 0; i < subs.length; i++) {
          push(subs[i].channelId);
        }
      }
    } catch (e) {
      logger.warn(`[HomeFeed] stage=shorts_channels_subs_failed ${this.describeThrowable(e)}`);
    }
    try {
      const history = WatchHistoryStore.getAll();
      for (let i = 0; i < history.length; i++) {
        push(history[i].channelId);
      }
    } catch (e) {
      logger.warn(`[HomeFeed] stage=shorts_channels_history_failed ${this.describeThrowable(e)}`);
    }
    const states: HomeShortsChannelState[] = [];
    for (let i = 0; i < ids.length && states.length < HOME_SHORTS_MAX_CHANNELS; i++) {
      states.push({ channelId: ids[i], token: '', visitor: '', exhausted: false });
    }
    return states;
  }

  /** 多个频道的条目轮转交织（每个频道轮流出一条），避免整屏同一个作者。 */
  private interleaveByChannel(lists: Array<Array<VideoItem>>, limit: number): Array<VideoItem> {
    const out: Array<VideoItem> = [];
    let index = 0;
    while (out.length < limit) {
      let progressed = false;
      for (let i = 0; i < lists.length; i++) {
        if (index < lists[i].length) {
          out.push(lists[i][index]);
          progressed = true;
        }
        if (out.length >= limit) {
          break;
        }
      }
      if (!progressed) {
        break;
      }
      index += 1;
    }
    return out;
  }

  /**
   * 一页 feed 按 `isShort` 拆成两份：长视频列表 + 短视频列表。
   */
  private splitByType(items: VideoItem[]): HomeFeedSplit {
    const long: VideoItem[] = [];
    const short: VideoItem[] = [];
    for (let i = 0; i < items.length; i++) {
      if (items[i].isShort === true) {
        short.push(items[i]);
      } else {
        long.push(items[i]);
      }
    }
    if (short.length > 0) {
      logger.info(`[HomeFeed] stage=split long=${long.length} short=${short.length}`);
    }
    return { long: long, short: short };
  }

  /** 当前维度（'long' | 'short'）。 */
  private isShortMode(): boolean {
    return this.feedMode === 'short';
  }

  /** 当前维度对应的列表。 */
  private activeList(): VideoItem[] {
    return this.isShortMode() ? this.shortList : this.longList;
  }

  /**
   * 短视频补收：**只从首页那份混合 feed 里收**（长视频 + 短视频本来就混在一页里）。
   */
  private async harvestShortsFromFeed(): Promise<void> {
    if (this.shortsHarvestInFlight) {
      return;
    }
    this.shortsHarvestInFlight = true;
    const startedAt = Date.now();
    let pages = 0;
    try {
      for (let i = 0; i < HOME_SHORTS_HARVEST_PAGES; i++) {
        if (this.shortList.length >= HOME_SHORTS_HARVEST_TARGET) {
          break;
        }
        await this.feedLoadInFlight;
        if (!this.kioskNextPageToken) {
          await this.topUpShortsFromChannels();
          break;
        }
        const before = this.shortList.length;
        await this.loadLiveVideos(false);
        pages += 1;
        if (this.shortList.length > before) {
          break;
        }
      }
      logger.info(`[HomeFeed] stage=shorts_harvest short=${this.shortList.length} `
        + `pages=${pages} elapsed=${Date.now() - startedAt}ms`);
    } catch (e) {
      logger.warn(`[HomeFeed] stage=shorts_harvest_failed ${this.describeThrowable(e)}`);
    } finally {
      this.shortsHarvestInFlight = false;
    }
  }

  /** 首页列表数据 → LazyForEach 数据源；追加=增量，reset=全量刷新 */
  private syncHomeFeedDataSource(): void {
    this.homeFeedDataSource.setData(this.getHomeListVideos(), (item: Object) => this.homeListItemKey(item as VideoItem));
  }

  /** Safe one-line error for hilog / exported app logs (Error → not "{}"). */
  private describeThrowable(err: Object | Error | string | undefined | null): string {
    if (err === undefined || err === null) {
      return 'error=null';
    }
    if (typeof err === 'string') {
      return `error=${err}`;
    }
    if (err instanceof Error) {
      const name = err.name || 'Error';
      const msg = err.message || '';
      return `name=${name} message=${msg}`;
    }
    if (typeof err === 'object') {
      const anyErr = err as Record<string, Object>;
      const parts: string[] = [];
      const name = anyErr['name'];
      const message = anyErr['message'];
      const code = anyErr['code'];
      const errorType = anyErr['errorType'];
      const url = anyErr['url'];
      const method = anyErr['method'];
      if (typeof name === 'string' && name.length > 0) {
        parts.push(`name=${name}`);
      }
      if (typeof message === 'string' && message.length > 0) {
        parts.push(`message=${message}`);
      }
      if (typeof code === 'number' || typeof code === 'string') {
        parts.push(`code=${String(code)}`);
      }
      if (typeof errorType === 'string' && errorType.length > 0) {
        parts.push(`errorType=${errorType}`);
      }
      if (typeof method === 'string' && method.length > 0) {
        parts.push(`method=${method}`);
      }
      if (typeof url === 'string' && url.length > 0) {
        // Host+path only — no query/cookies.
        const m = /^(https?:\/\/[^/?#]+)([^?#]*)/.exec(url);
        parts.push(`target=${m ? `${m[1]}${m[2] || '/'}` : '(url)'}`);
      }
      if (parts.length > 0) {
        return parts.join(' ');
      }
      try {
        const raw = JSON.stringify(err);
        if (raw && raw !== '{}' && raw !== 'null') {
          return `error=${raw}`;
        }
      } catch (_e) {
        // ignore
      }
    }
    return `error=${String(err)}`;
  }

  private formatHomeRequestError(err: Object, fallback: string): string {
    let code = '';
    let message = '';
    if (err instanceof Error) {
      message = err.message || '';
      const name = err.name || '';
      if (name.length > 0 && name !== 'Error') {
        code = name;
      }
    } else if (err && typeof err === 'object') {
      const anyErr = err as Record<string, Object>;
      const errorCode = anyErr['code'];
      const errorMessage = anyErr['message'];
      const errorType = anyErr['errorType'];
      if (typeof errorCode === 'number' || typeof errorCode === 'string') {
        code = String(errorCode);
      } else if (typeof errorType === 'string' && errorType.length > 0) {
        code = errorType;
      }
      if (typeof errorMessage === 'string') {
        message = errorMessage;
      }
    }
    if (!message || message.length === 0) {
      message = fallback;
    }
    return code.length > 0 ? `[${code}] ${message}` : message;
  }

  private gridColumns(): number {
    return getVideoGridColumnCount(
      getFeedContentWidthVp(this.getUIContext(), this.deviceWidth),
      UIConfig.gridDensityOffset(this.uiConfig.homeGridDensity)
    );
  }

  private listColumns(): number {
    return getWideListColumnCount(
      getFeedContentWidthVp(this.getUIContext(), this.deviceWidth)
    );
  }

  private getHomeListVideos(): VideoItem[] {
    return this.activeList();
  }

  @LocalBuilder
  HomeVideoGridCard(slot: MediaFeedItemSlot) {
    VideoCardGrid({
      video: slot.item as VideoItem,
      actionLabel: $r('app.string.yt_action_favorite'),
      actionType: 'favorite',
      useFavoriteToggle: true
    })
  }

  /** 条式卡片：单列 List 侧留 12vp 左右边距，宽屏多列 Grid 由 gridContentPadding 统一提供。 */
  @LocalBuilder
  HomeVideoListCard(slot: MediaFeedItemSlot) {
    Column() {
      VideoCard({
        video: slot.item as VideoItem,
        actionLabel: $r('app.string.yt_action_favorite'),
        actionType: 'favorite',
        useFavoriteToggle: true
      })
    }
    .padding(this.listColumns() <= 1 ? { left: 12, right: 12 } : 0)
  }

  @LocalBuilder
  HomeChipPillStrip() {
    List({ space: 8, scroller: this.chipScroller }) {
      ForEach(this.chips, (chip: HomeFeedChip, index: number) => {
        ListItem() {
          Text(chip.label)
            .fontSize(FONT_BODY_M)
            .fontWeight(this.selectedChipIndex === index ? FontWeight.Medium : FontWeight.Normal)
            .fontColor(this.selectedChipIndex === index
              ? ThemeColorUtil.onPrimary(this.themePrimary)
              : $r('sys.color.font_primary'))
            .backgroundColor(this.selectedChipIndex === index
              ? this.themePrimary
              : $r('sys.color.comp_background_tertiary'))
            .borderRadius(RADIUS_LG)
            .height(32)
            .padding({ left: 14, right: 14 })
            .textAlign(TextAlign.Center)
            .maxLines(1)
            .hoverEffect(HoverEffect.Highlight)
            .focusable(true)
            .focusBox({
              margin: LengthMetrics.vp(2),
              strokeColor: ThemeColorUtil.focusStrokeColor(this.themePrimary),
              strokeWidth: LengthMetrics.vp(2)
            })
            .clickEffect(customAnimationUtil.isClickEffect(this.uiConfig))
            .onClick(() => {
              this.onSelectChip(index);
            })
        }
      }, (chip: HomeFeedChip) => chip.label)
    }
    .listDirection(Axis.Horizontal)
    .alignListItem(ListItemAlign.Center)
    .scrollBar(BarState.Off)
    .edgeEffect(EdgeEffect.Spring)
    .nestedScroll({
      scrollForward: NestedScrollMode.SELF_ONLY,
      scrollBackward: NestedScrollMode.SELF_ONLY
    })
    .width('100%')
    .height(46)
    .padding({ left: 12, right: 12, top: 6, bottom: 8 })
    .onDidScroll((scrollOffset: number, scrollState: ScrollState) => {
      if (Math.abs(scrollOffset) > 0.01
        || scrollState === ScrollState.Scroll
        || scrollState === ScrollState.Fling) {
        this.pendingChipScrollRestore = false;
        this.captureChipScrollOffset();
      }
    })
    .onAppear(() => {
      this.restoreChipScrollOffset();
    })
    .onAreaChange((_oldArea: Area, newArea: Area) => {
      if (this.pendingChipScrollRestore && this.chipScrollOffsetX > 0 && Number(newArea.width) > 0) {
        this.pendingChipScrollRestore = false;
        this.applyChipScrollOffset(this.chipScrollOffsetX);
      }
    })
  }

  /** 滚动内容头部：登录态动态分类横向胶囊条（全端统一 + 保持滚动偏移）与可选回落提示。 */
  @LocalBuilder
  HomeFeedHeader() {
    Column() {
      if (this.homeModeNoticeMessage.length > 0) {
        Text(this.homeModeNoticeMessage)
          .fontSize(FONT_BODY_S)
          .fontColor(this.themePrimary)
          .width('100%')
          .padding({ top: 4, bottom: 4, left: 16, right: 16 })
      }
      if (this.shouldShowChipBar()) {
        this.HomeChipPillStrip()
      }
    }
    .width('100%')
  }

  @LocalBuilder
  HomeFilteredLoadingState() {
    Row() {
      LoadingProgress()
        .color(this.themePrimary)
        .width(32)
        .height(32)
    }
    .width('100%')
    .justifyContent(FlexAlign.Center)
    .padding({ top: 48, bottom: 48 })
  }

  @LocalBuilder
  HomeFilteredErrorState() {
    Column({ space: 12 }) {
      SymbolGlyph($r('sys.symbol.exclamationmark_circle'))
        .fontSize(40)
        .fontColor([$r('sys.color.icon_tertiary')])
      Text(this.homeErrorMessage)
        .fontSize($r('sys.float.Body_M'))
        .fontColor($r('sys.color.font_secondary'))
        .textAlign(TextAlign.Center)
        .maxLines(3)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .padding({ left: 24, right: 24 })
      Row({ space: 12 }) {
        Button($r('app.string.yt_action_retry'))
          .fontSize($r('sys.float.Body_M'))
          .fontColor($r('sys.color.font_on_primary'))
          .backgroundColor(this.themePrimary)
          .height(36)
          .padding({ left: 18, right: 18 })
          .onClick(() => {
            if (this.selectedChipIndex > 0 && this.selectedChipIndex < this.chips.length) {
              this.doLoadChipVideos(this.chips[this.selectedChipIndex]).catch(() => undefined);
            } else {
              this.loadLiveVideos(true);
            }
          })
        if (this.selectedChipIndex > 0) {
          Button($r('app.string.yt_home_chip_back_to_all'))
            .fontSize($r('sys.float.Body_M'))
            .fontColor($r('sys.color.font_primary'))
            .backgroundColor($r('sys.color.comp_background_tertiary'))
            .height(36)
            .padding({ left: 18, right: 18 })
            .onClick(() => {
              this.onBackToAllFromState();
            })
        }
      }
      .justifyContent(FlexAlign.Center)
    }
    .width('100%')
    .padding({ top: 56, bottom: 48 })
    .alignItems(HorizontalAlign.Center)
  }

  @LocalBuilder
  HomeEmptyState() {
    if (!this.isInitialLoading && !this.isFilteredChipLoading
      && this.shouldShowChipBar() && this.selectedChipIndex > 0) {
      Column({ space: 12 }) {
        SymbolGlyph($r('sys.symbol.video'))
          .fontSize(40)
          .fontColor([$r('sys.color.icon_tertiary')])
        Text($r('app.string.yt_empty_no_videos'))
          .fontSize($r('sys.float.Body_M'))
          .fontColor($r('sys.color.font_secondary'))
          .textAlign(TextAlign.Center)
        Button($r('app.string.yt_home_chip_back_to_all'))
          .fontSize(FONT_BODY_M)
          .fontColor(ThemeColorUtil.onPrimary(this.themePrimary))
          .backgroundColor(this.themePrimary)
          .height(36)
          .padding({ left: 20, right: 20 })
          .onClick(() => {
            this.onBackToAllFromState();
          })
      }
      .width('100%')
      .padding({ top: 64, bottom: 48 })
      .alignItems(HorizontalAlign.Center)
    }
  }

  @Builder
  HomeRefreshBuilder() {
    Row() {
      if (this.homeRefreshStatus !== RefreshStatus.Inactive) {
        LoadingProgress()
          .color(this.themePrimary)
          .width(28)
          .height(28)
      }
    }
    .width('100%')
    .height(48)
    .justifyContent(FlexAlign.Center)
    .alignItems(VerticalAlign.Center)
    .offset({ y: this.safeAreaTop + TITLE_BAR_HEIGHT })
  }

  @Builder
  LoadingBuilder() {
    LoadingProgress()
      .color(this.themePrimary)
      .width(40)
      .height(40)
      .margin({ bottom: 15 })
  }

  build() {
    Stack({ alignContent: Alignment.Top }) {
      if (!this.shouldShowChipBar() && this.homeErrorMessage.length > 0 && this.activeList().length === 0) {
        ErrorPage({
          errorMessage: this.homeErrorMessage,
          onRetry: () => {
            this.loadLiveVideos(true);
          }
        })
      } else {
        Column() {
          Refresh({ refreshing: $$this.isHomeRefreshing, builder: this.HomeRefreshBuilder() }) {
            MediaVideoFeed({
              dataSource: this.homeFeedDataSource,
              gridScroller: this.controller.gridScroller,
              listScroller: this.controller.listScroller,
              itemKey: (item: Object) => this.homeListItemKey(item as VideoItem),
              gridItemBuilder: this.HomeVideoGridCard,
              itemBuilder: this.HomeVideoListCard,
              headerBuilder: this.HomeFeedHeader,
              loadingBuilder: this.HomeFilteredLoadingState,
              errorBuilder: this.HomeFilteredErrorState,
              emptyBuilder: this.HomeEmptyState,
              onReachEnd: () => {
                this.loadLiveVideos(false);
                // 短视频维度：往后再翻几页混合 feed，把里面的短视频收进来。
                if (this.isShortMode()) {
                  this.harvestShortsFromFeed().catch(() => undefined);
                }
              },
              params: {
                layoutPreference: this.uiConfig.homeLayoutMode,
                gridColumns: this.gridColumns(),
                listColumns: this.listColumns(),
                isLoading: this.isFilteredChipLoading && this.activeList().length === 0,
                // 原网格分支无加载更多 footer，保持不显示
                isLoadingMore: this.uiConfig.homeLayoutMode === 'grid' ? false : this.isLoadingMore,
                errorMessage: this.homeErrorMessage,
                emptyText: '',
                hasHeader: this.shouldShowFeedHeader(),
                headerHorizontalBleed: 12,
                gridContentPadding: {
                  left: 12,
                  right: 12,
                  top: this.safeAreaTop + TITLE_BAR_HEIGHT,
                  bottom: this.safeAreaBottom + 72
                },
                listContentPadding: {
                  left: 0,
                  right: 0,
                  top: this.safeAreaTop + TITLE_BAR_HEIGHT,
                  bottom: 0
                },
                listContentEndOffset: this.safeAreaBottom + 72,
                // 空列表也保持可滚动（下拉刷新可用）
                stateScrollable: true,
                useLayoutWeight: false,
                // 允许内容从 HDS 半透明模糊标题栏下自然穿行
                clipContent: false,
                scrollBarOff: false
              }
            })
          }
          .width('100%')
          .layoutWeight(1)
          .clip(false)
          .pullToRefresh(true)
          .refreshOffset(64)
          .onStateChange((state: RefreshStatus) => {
            this.homeRefreshStatus = state;
          })
          .onRefreshing(() => {
            this.refreshHomeFeed();
          })
        }
        .width('100%')
        .height('100%')
      }

      if (this.isFilteredChipLoading && this.activeList().length > 0) {
        Row() {
          LoadingProgress()
            .color(this.themePrimary)
            .width(24)
            .height(24)
        }
        .padding({ left: 14, right: 14, top: 8, bottom: 8 })
        .borderRadius(RADIUS_LG)
        .backgroundColor($r('sys.color.comp_background_list_card'))
        .shadow({ radius: 10, color: $r('app.color.yourtube_shadow'), offsetX: 0, offsetY: 2 })
        .margin({ top: this.safeAreaTop + TITLE_BAR_HEIGHT + 52 })
        .hitTestBehavior(HitTestMode.None)
        .transition(this.uiConfig.isAnimation
          ? TransitionEffect.OPACITY.animation({ duration: 150, curve: Curve.EaseOut })
          : TransitionEffect.IDENTITY)
      }

      if (this.isInitialLoading) {
        Column() {
          this.LoadingBuilder()
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Center)
        .backgroundColor($r('app.color.yourtube_bg_overlay'))
      }
    }
  }
}
