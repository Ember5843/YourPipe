import { ConfigurationConstant } from '@kit.AbilityKit';
import { AppLog } from '../../common/AppLog';
import { AppDataEpoch } from '../../common/AppDataEpoch';
import { AuthSessionManager } from 'youtube_core';
import { TITLE_BAR_HEIGHT } from '../../common/components/MediaCardTokens';
import { ActionHub } from '../../common/ActionHub';
import { SearchLocaleManager } from '../../common/SearchLocaleManager';
import { FeedServiceProvider } from '../../common/FeedServiceProvider';
import { SearchChannelItem, SearchPlaylistItem } from 'youtube_core';
import { SubscriptionUser } from '../../common/SubscriptionModel';
import { VideoItem } from 'youtube_core';
import { ChannelInfoService, ChannelProfile } from '../../features/user/ChannelInfoService';

import { SubscriptionFeedService } from '../../features/subscription/SubscriptionFeedService';
import { UIConfig } from '../../common/AppState';
import { customAnimationUtil } from '../../common/AnimationUtil';
import { DEFAULT_THEME_PRIMARY, ThemeColorUtil } from '../../common/ThemeColorUtil';
import { MaterialUtil } from '../../common/utils/MaterialUtil';
import { CoverAmbientColorService, CoverAmbientPalette } from '../../common/utils/CoverAmbientColorService';
import { getFeedContentWidthVp, getWideListColumnCount } from '../../common/utils/ListLayoutUtils';
import { MediaFeedItemSlot, MediaVideoFeed } from '../../common/components/MediaVideoFeed';
import { FeedDataSource } from '../../common/model/FeedDataSource';
import { PlaylistCard } from '../../features/playlist/components/PlaylistCard';
import { HdsNavDestination, HdsNavDestinationTitleMode } from '@kit.UIDesignKit';
import { buildTitleMenu, buildYourTubeTitleBar } from '../../common/components/HdsTitleBar';
import { SubTabBarItem } from '../../common/components/SubTabBar';
import { ChannelVideoTab } from './components/ChannelVideoTab';
import { KioskPageResult } from '../home/ChannelService';
import { sharePlainText } from '../../common/utils/ShareUtil';

const logger = AppLog.getInstance('UserPage');

/** Kiosk 类 Tab（Shorts/Live）的状态读写通道：泛型加载器经闭包适配各自的 @State 字段 */
interface KioskFeedIO {
  getList: () => VideoItem[];
  setList: (v: VideoItem[]) => void;
  getToken: () => string | null;
  setToken: (v: string | null) => void;
  getVisitor: () => string;
  setVisitor: (v: string) => void;
  isBusy: () => boolean;
  setLoading: (v: boolean) => void;
  setLoadingMore: (v: boolean) => void;
  setError: (v: ResourceStr) => void;
}


@Component
export struct UserPage {
  @StorageProp('themePrimaryColor') themePrimary: string = DEFAULT_THEME_PRIMARY;
  @StorageProp('currentColorMode') currentColorMode: number = ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET;
  @Prop channel: SearchChannelItem;
  @Consume('actionHub') actionHub: ActionHub = new ActionHub();
  @Consume('safeAreaTop') safeAreaTop: number = 0;
  @StorageLink('uiConfig') uiConfig: UIConfig = new UIConfig();
  @StorageLink('deviceWidth') deviceWidth: number = 0;

  @State activeTabIndex: number = 0;

  // Videos Tab
  @State videoList: VideoItem[] = [];
  @State channelNextPageToken: string | null = null;
  @State channelVisitorData: string = '';
  @State isLoading: boolean = true;
  @State isLoadingMore: boolean = false;
  @State errorMessage: ResourceStr = '';

  // Shorts Tab
  @State shortsList: VideoItem[] = [];
  @State shortsNextPageToken: string | null = null;
  @State shortsVisitorData: string = '';
  @State isLoadingShorts: boolean = false;
  @State isLoadingMoreShorts: boolean = false;
  @State errorMessageShorts: ResourceStr = '';

  // Live Tab
  @State liveList: VideoItem[] = [];
  @State liveNextPageToken: string | null = null;
  @State liveVisitorData: string = '';
  @State isLoadingLive: boolean = false;
  @State isLoadingMoreLive: boolean = false;
  @State errorMessageLive: ResourceStr = '';

  // Playlists Tab
  @State @Watch('syncPlaylistFeedSource') playlistList: SearchPlaylistItem[] = [];
  @State playlistNextPageToken: string | null = null;
  @State playlistVisitorData: string = '';
  @State isLoadingPlaylists: boolean = false;
  @State isLoadingMorePlaylists: boolean = false;
  @State errorMessagePlaylists: ResourceStr = '';

  @State @Watch('loadChannelAmbientColor') bannerUrl: string = '';
  @State fullDescription: string = '';
  @State displayChannel: SearchChannelItem = new SearchChannelItem(0, '', 'Unknown', '', '', '', '', '');
  @State private heroAmbientPrimary: string = '';
  @State private heroAmbientSecondary: string = '';
  @StorageLink('subscriptions') subscriptions: SubscriptionUser[] = [];

  /** 频道 banner 高度：宽屏按内容宽分档放大，避免被 Cover 裁成细带 */
  private getBannerHeightVp(): number {
    const contentWidthVp = getFeedContentWidthVp(this.getUIContext(), this.deviceWidth);
    if (contentWidthVp >= 1080) {
      return 140;
    }
    if (contentWidthVp >= 760) {
      return 110;
    }
    if (contentWidthVp >= 520) {
      return 90;
    }
    return 70;
  }
  /** 播放列表 Tab 的 LazyForEach 数据源（playlistList 重赋值经 @Watch 同步） */
  private playlistFeedSource: FeedDataSource = new FeedDataSource();

  private rssFallbackService: SubscriptionFeedService = new SubscriptionFeedService();
  private channelInfoService: ChannelInfoService = new ChannelInfoService();
  private scrollerForScroll: Scroller = new Scroller();
  private scrollerForList: Scroller = new Scroller();
  private readonly SHARE_BUTTON_ID: string = 'shareButtonId';

  /** 条式列表在宽屏（平板展开/2in1/电视）下的列数 */
  private getWideListColumns(): number {
    return getWideListColumnCount(getFeedContentWidthVp(this.getUIContext(), this.deviceWidth));
  }

  private syncPlaylistFeedSource(): void {
    this.playlistFeedSource.setData(this.playlistList, UserPage.keyOfPlaylist);
  }

  private static keyOfPlaylist(item: Object): string {
    const playlist = item as SearchPlaylistItem;
    return playlist.playlistId || playlist.id.toString();
  }

  private getChannelId(): string {
    return (this.channel.channelId || '').trim();
  }

  private fillChannelInfo(video: VideoItem): VideoItem {
    const channelId = this.displayChannel.channelId || this.channel.channelId || '';
    const author = this.displayChannel.name || this.channel.name || video.author || '';
    const channelAvatarUrl = this.displayChannel.avatarUrl || this.channel.avatarUrl || '';
    const channelHandle = this.displayChannel.handle || this.channel.handle || '';

    return new VideoItem(
      video.id,
      video.videoId,
      video.title,
      author,
      video.viewCount,
      video.thumbnailUrl,
      video.isLive,
      video.thumbnailColor,
      channelId,
      channelAvatarUrl,
      channelHandle,
      video.videoDescription,
      video.videoDescriptionError,
      video.isPremium,
      video.requiresMembership
    );
  }

  /**
   * 频道资料（含 @handle）通常比视频列表晚到；把 handle 回填进已加载的条目，
   * 再换数组引用触发 ChannelVideoTab 的 @Watch → setData，让 AiSList 角标 /
   * DeArrow 回填能作用到这些条目。
   */
  private backfillChannelHandle(handle: string): void {
    const normalized = (handle || '').trim();
    if (normalized.length === 0) {
      return;
    }
    let changed = false;
    const apply = (list: VideoItem[]): void => {
      for (const video of list) {
        if (video.channelHandle !== normalized) {
          video.channelHandle = normalized;
          changed = true;
        }
      }
    };
    apply(this.videoList);
    apply(this.shortsList);
    apply(this.liveList);
    if (changed) {
      this.videoList = this.videoList.slice();
      this.shortsList = this.shortsList.slice();
      this.liveList = this.liveList.slice();
      logger.info(`channel handle backfilled handle=${normalized}`);
    }
  }

  private fillChannelInfoList(videos: VideoItem[]): VideoItem[] {    // fillChannelInfo 重建 VideoItem 会丢构造参数之外的字段，补回发布时间。
    return videos.map(video => {
      const filled = this.fillChannelInfo(video);
      filled.publishedTimeText = video.publishedTimeText;
      filled.durationText = video.durationText;
      filled.viewCountExact = video.viewCountExact;
      filled.uploaderVerified = video.uploaderVerified;
      return filled;
    });
  }

  private isSubscribed(): boolean {
    const channelId = this.getChannelId();
    if (!channelId) {
      return false;
    }
    return this.subscriptions.some((item) => item.channelId === channelId);
  }

  private resolveSubscriberText(stored: string, latest: string): string {
    const trimmed = (latest || '').trim();
    if (trimmed.length > 0 && !trimmed.startsWith('@')) {
      return trimmed;
    }
    return (stored || '').trim();
  }

  private resolveVideoCountText(stored: string, latest: string): string {
    const storedTrim = (stored || '').trim();
    if (storedTrim.startsWith('@')) {
      return storedTrim;
    }
    const latestTrim = (latest || '').trim();
    if (latestTrim.length > 0) {
      return latestTrim;
    }
    return storedTrim;
  }

  private handleSubscription(): void {
    const channelId = this.getChannelId();
    if (!channelId) {
      return;
    }
    if (this.isSubscribed()) {
      this.actionHub.removeSubscription(channelId);
      return;
    }
    this.actionHub.addSubscription(this.displayChannel);
  }

  aboutToAppear() {
    this.pageGeneration++;
    this.displayChannel = this.channel;
    this.loadChannelAmbientColor();
    this.loadAllContent();
  }

  private loadChannelAmbientColor(): void {
    const sourceUrl = (this.bannerUrl || this.displayChannel.avatarUrl || '').trim();
    if (!sourceUrl) {
      return;
    }
    const key = `ch_${this.getChannelId() || sourceUrl}_${this.bannerUrl ? 'b' : 'a'}`;
    const generation = this.pageGeneration;
    const service = CoverAmbientColorService.getInstance();
    const cached = service.getCached(key);
    if (cached) {
      this.heroAmbientPrimary = cached.primaryHex;
      this.heroAmbientSecondary = cached.secondaryHex;
      return;
    }
    service.extract(key, sourceUrl).then((palette: CoverAmbientPalette | null) => {
      if (generation !== this.pageGeneration || !palette) {
        return;
      }
      this.heroAmbientPrimary = palette.primaryHex;
      this.heroAmbientSecondary = palette.secondaryHex;
    }).catch(() => undefined);
  }

  private isDarkMode(): boolean {
    return this.currentColorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
  }

  private pageGeneration: number = 0;
  private requestGenerations: Map<string, number> = new Map();

  aboutToDisappear(): void {
    this.pageGeneration++;
    this.isLoading = false;
    this.isLoadingMore = false;
    this.isLoadingShorts = false;
    this.isLoadingMoreShorts = false;
    this.isLoadingLive = false;
    this.isLoadingMoreLive = false;
    this.isLoadingPlaylists = false;
    this.isLoadingMorePlaylists = false;
  }

  private requestContext(scope: string, reset: boolean = false): string {
    if (reset) this.requestGenerations.set(scope, (this.requestGenerations.get(scope) ?? 0) + 1);
    return `${this.pageGeneration}|${this.requestGenerations.get(scope) ?? 0}|${this.getChannelId()}|`
      + `${AppDataEpoch.capture()}|${AuthSessionManager.getInstance()?.getUserDataContextKey() ?? ''}`;
  }

  private requestCurrent(scope: string, context: string): boolean {
    return this.requestContext(scope) === context && AppDataEpoch.isCurrent(AppDataEpoch.capture());
  }

  private async loadAllContent() {
    // Load everything in parallel
    this.loadChannelInfo();
    this.loadVideos();
    this.loadShorts();
    this.loadLive();
    this.loadPlaylists();
  }


  private async loadChannelInfo(): Promise<void> {
    const context = this.requestContext('profile', true);
    try {
      const channelId = this.channel.channelId || '';
      const profile = await this.channelInfoService.fetchChannelProfile(channelId);
      if (!this.requestCurrent('profile', context)) return;
      if (profile.description && profile.description.length > 0) {
        this.fullDescription = profile.description;
      }
      if (profile.bannerUrl && profile.bannerUrl.length > 0) {
        this.bannerUrl = profile.bannerUrl;
      }
      if (profile.name || profile.avatarUrl || profile.subscriberText || profile.videoCountText || profile.handle) {
        const name = profile.name && profile.name.length > 0
          ? profile.name
          : (this.displayChannel.name || this.channel.name || 'Unknown');
        const subscriberText = this.resolveSubscriberText(
          this.displayChannel.subscriberText || '',
          profile.subscriberText || ''
        );
        const videoCountText = profile.videoCountText || ''

        const handle = profile.handle || this.displayChannel.handle || '';
        const next = new SearchChannelItem(
          this.channel.id,
          channelId,
          name,
          subscriberText,
          videoCountText,
          profile.avatarUrl || this.displayChannel.avatarUrl || '',
          profile.description || this.displayChannel.description || '',
          this.displayChannel.thumbnailColor || this.channel.thumbnailColor || '',
          handle
        );
        this.displayChannel = next;
        this.backfillChannelHandle(handle);
      }
    } catch (err) {
      logger.error('loadChannelInfo failed:', JSON.stringify(err));
    }
  }

  private async handleShare(): Promise<void> {
    const channelId = (this.channel.channelId || '').trim();
    const channelName = this.channel.name || getContext().resourceManager.getStringSync($r('app.string.yt_label_user').id);
    const url = channelId ? `https://www.youtube.com/channel/${channelId}` : '';
    sharePlainText(this.getUIContext(), channelName, url, { anchor: this.SHARE_BUTTON_ID });
  }

  private async loadVideos(): Promise<void> {
    const context = this.requestContext('videos', true);
    this.isLoadingMore = false;
    this.isLoading = true;
    this.errorMessage = '';
    try {
      const channelId = (this.channel.channelId || '').trim();
      if (!channelId) {
        this.videoList = [];
        this.channelNextPageToken = null;
        this.channelVisitorData = '';
        return;
      }
      this.channelNextPageToken = null;
      this.channelVisitorData = '';
      const service = FeedServiceProvider.getInstance().getChannelService();
      const result = await service.fetchChannelVideosInitial(channelId, 1);
      if (!this.requestCurrent('videos', context)) return;
      if (result.items && result.items.length > 0) {
        this.videoList = this.fillChannelInfoList(result.items);
        this.channelNextPageToken = result.nextPageToken;
        if (result.visitorData && result.visitorData.length > 0) {
          this.channelVisitorData = result.visitorData;
        }
      } else {
        const fallback = await this.rssFallbackService.fetchChannelVideos(channelId, this.channel.name || channelId);
        if (!this.requestCurrent('videos', context)) return;
        this.videoList = this.fillChannelInfoList(fallback);
        this.channelNextPageToken = null;
        this.channelVisitorData = '';
      }
      if (!this.bannerUrl || this.bannerUrl.length === 0) {
        this.bannerUrl = (this.videoList && this.videoList.length > 0 && this.videoList[0].thumbnailUrl)
          ? this.videoList[0].thumbnailUrl
          : (this.channel.avatarUrl || '');
      }
    } catch (err) {
      if (!this.requestCurrent('videos', context)) return;
      logger.error('loadChannelVideos failed:', JSON.stringify(err));
      this.videoList = [];
      this.errorMessage = $r('app.string.yt_error_load_user_videos');
    } finally {
      if (this.requestCurrent('videos', context)) this.isLoading = false;
    }
  }

  private async loadMoreVideos(): Promise<void> {
    if (this.isLoading || this.isLoadingMore) {
      return;
    }
    if (!this.channelNextPageToken) {
      return;
    }
    this.isLoadingMore = true;
    const context = this.requestContext('videos');
    this.errorMessage = '';
    try {
      const service = FeedServiceProvider.getInstance().getChannelService();
      const startId = this.videoList.length + 1;
      const token = this.channelNextPageToken ?? '';
      const result = await service.fetchChannelVideosNext(token, this.channelVisitorData, startId);
      if (!this.requestCurrent('videos', context)) return;
      if (result.items && result.items.length > 0) {
        this.videoList = this.videoList.concat(this.fillChannelInfoList(result.items));
      }
      if ((!result.items || result.items.length === 0) && result.nextPageToken === token) {
        this.channelNextPageToken = null;
      } else {
        this.channelNextPageToken = result.nextPageToken;
      }
      if (result.visitorData && result.visitorData.length > 0) {
        this.channelVisitorData = result.visitorData;
      }
    } catch (err) {
      if (!this.requestCurrent('videos', context)) return;
      logger.error('loadMoreVideos failed:', JSON.stringify(err));
      this.errorMessage = $r('app.string.yt_error_load_user_videos');
    } finally {
      if (this.requestCurrent('videos', context)) this.isLoadingMore = false;
    }
  }

  private shortsFeedIO(): KioskFeedIO {
    return {
      getList: () => this.shortsList,
      setList: (v: VideoItem[]) => { this.shortsList = v; },
      getToken: () => this.shortsNextPageToken,
      setToken: (v: string | null) => { this.shortsNextPageToken = v; },
      getVisitor: () => this.shortsVisitorData,
      setVisitor: (v: string) => { this.shortsVisitorData = v; },
      isBusy: () => this.isLoadingShorts || this.isLoadingMoreShorts,
      setLoading: (v: boolean) => { this.isLoadingShorts = v; },
      setLoadingMore: (v: boolean) => { this.isLoadingMoreShorts = v; },
      setError: (v: ResourceStr) => { this.errorMessageShorts = v; }
    };
  }

  private liveFeedIO(): KioskFeedIO {
    return {
      getList: () => this.liveList,
      setList: (v: VideoItem[]) => { this.liveList = v; },
      getToken: () => this.liveNextPageToken,
      setToken: (v: string | null) => { this.liveNextPageToken = v; },
      getVisitor: () => this.liveVisitorData,
      setVisitor: (v: string) => { this.liveVisitorData = v; },
      isBusy: () => this.isLoadingLive || this.isLoadingMoreLive,
      setLoading: (v: boolean) => { this.isLoadingLive = v; },
      setLoadingMore: (v: boolean) => { this.isLoadingMoreLive = v; },
      setError: (v: ResourceStr) => { this.errorMessageLive = v; }
    };
  }

  /** Shorts/Live 共用的首屏加载（已有内容时跳过；Videos 有 RSS 兜底，走自己的 loadVideos） */
  private async loadKioskFeedInitial(
    tag: string,
    feed: KioskFeedIO,
    fetchInitial: (channelId: string, startId: number) => Promise<KioskPageResult>,
    errorRes: Resource
  ): Promise<void> {
    if (feed.getList().length > 0) {
      return;
    }
    const scope = tag.toLowerCase().includes('short') ? 'shorts' : 'live';
    const context = this.requestContext(scope, true);
    feed.setLoadingMore(false);
    feed.setLoading(true);
    feed.setError('');
    try {
      const channelId = this.getChannelId();
      if (!channelId) {
        feed.setList([]);
        feed.setToken(null);
        return;
      }
      const result = await fetchInitial(channelId, 1);
      if (!this.requestCurrent(scope, context)) return;
      if (result.items && result.items.length > 0) {
        feed.setList(this.fillChannelInfoList(result.items));
        feed.setToken(result.nextPageToken);
        if (result.visitorData) {
          feed.setVisitor(result.visitorData);
        }
      } else {
        feed.setList([]);
      }
    } catch (err) {
      if (!this.requestCurrent(scope, context)) return;
      logger.error(`${tag} failed:`, JSON.stringify(err));
      feed.setError(errorRes);
    } finally {
      if (this.requestCurrent(scope, context)) feed.setLoading(false);
    }
  }

  /** Shorts/Live 共用的翻页加载 */
  private async loadKioskFeedMore(
    tag: string,
    feed: KioskFeedIO,
    fetchNext: (token: string, visitorData: string, startId: number) => Promise<KioskPageResult>
  ): Promise<void> {
    if (feed.isBusy() || !feed.getToken()) {
      return;
    }
    feed.setLoadingMore(true);
    feed.setError('');
    const scope = tag.toLowerCase().includes('short') ? 'shorts' : 'live';
    const context = this.requestContext(scope);
    try {
      const startId = feed.getList().length + 1;
      const result = await fetchNext(feed.getToken() ?? '', feed.getVisitor(), startId);
      if (!this.requestCurrent(scope, context)) return;
      if (result.items && result.items.length > 0) {
        feed.setList(feed.getList().concat(this.fillChannelInfoList(result.items)));
        feed.setToken(result.nextPageToken);
        if (result.visitorData) {
          feed.setVisitor(result.visitorData);
        }
      } else {
        feed.setToken(null);
      }
    } catch (err) {
      if (!this.requestCurrent(scope, context)) return;
      logger.error(`${tag} failed:`, JSON.stringify(err));
      feed.setError(scope === 'shorts' ? $r('app.string.yt_error_load_shorts') : $r('app.string.yt_error_load_live'));
    } finally {
      if (this.requestCurrent(scope, context)) feed.setLoadingMore(false);
    }
  }

  // Shorts Loading
  private async loadShorts(): Promise<void> {
    await this.loadKioskFeedInitial('loadShorts', this.shortsFeedIO(),
      (channelId: string, startId: number) =>
        FeedServiceProvider.getInstance().getChannelService().fetchChannelShortsInitial(channelId, startId),
      $r('app.string.yt_error_load_shorts'));
  }

  private async loadMoreShorts(): Promise<void> {
    await this.loadKioskFeedMore('loadMoreShorts', this.shortsFeedIO(),
      (token: string, visitorData: string, startId: number) =>
        FeedServiceProvider.getInstance().getChannelService().fetchChannelShortsNext(token, visitorData, startId));
  }

  // Live Loading
  private async loadLive(): Promise<void> {
    await this.loadKioskFeedInitial('loadLive', this.liveFeedIO(),
      (channelId: string, startId: number) =>
        FeedServiceProvider.getInstance().getChannelService().fetchChannelLiveInitial(channelId, startId),
      $r('app.string.yt_error_load_live'));
  }

  private async loadMoreLive(): Promise<void> {
    await this.loadKioskFeedMore('loadMoreLive', this.liveFeedIO(),
      (token: string, visitorData: string, startId: number) =>
        FeedServiceProvider.getInstance().getChannelService().fetchChannelLiveNext(token, visitorData, startId));
  }


  // Playlists Loading
  private async loadPlaylists(): Promise<void> {
    if (this.playlistList.length > 0) return;
    const context = this.requestContext('playlists', true);
    this.isLoadingMorePlaylists = false;
    this.isLoadingPlaylists = true;
    this.errorMessagePlaylists = '';
    try {
      const channelId = (this.channel.channelId || '').trim();
      if (!channelId) {
        this.playlistList = [];
        this.playlistNextPageToken = null;
        return;
      }
      const service = FeedServiceProvider.getInstance().getChannelService();
      const result = await service.fetchChannelPlaylistsInitial(channelId, 1);
      if (!this.requestCurrent('playlists', context)) return;
      if (result.items && result.items.length > 0) {
        this.playlistList = result.items;
        this.playlistNextPageToken = result.nextPageToken;
        if (result.visitorData) this.playlistVisitorData = result.visitorData;
      } else {
        this.playlistList = [];
      }
    } catch (err) {
      if (!this.requestCurrent('playlists', context)) return;
      logger.error('loadPlaylists failed:', JSON.stringify(err));
      this.errorMessagePlaylists = $r('app.string.yt_error_load_playlists');
    } finally {
      if (this.requestCurrent('playlists', context)) this.isLoadingPlaylists = false;
    }
  }

  private async loadMorePlaylists(): Promise<void> {
    if (this.isLoadingPlaylists || this.isLoadingMorePlaylists || !this.playlistNextPageToken) return;
    this.isLoadingMorePlaylists = true;
    const context = this.requestContext('playlists');
    this.errorMessagePlaylists = '';
    try {
      const service = FeedServiceProvider.getInstance().getChannelService();
      const startId = this.playlistList.length + 1;
      const result = await service.fetchChannelPlaylistsNext(this.playlistNextPageToken, this.playlistVisitorData, startId);
      if (!this.requestCurrent('playlists', context)) return;
      if (result.items && result.items.length > 0) {
        this.playlistList = this.playlistList.concat(result.items);
        this.playlistNextPageToken = result.nextPageToken;
        if (result.visitorData) this.playlistVisitorData = result.visitorData;
      } else {
        this.playlistNextPageToken = null;
      }
    } catch (err) {
      if (!this.requestCurrent('playlists', context)) return;
      logger.error('loadMorePlaylists failed:', JSON.stringify(err));
      this.errorMessagePlaylists = $r('app.string.yt_error_load_playlists');
    } finally {
      if (this.requestCurrent('playlists', context)) this.isLoadingMorePlaylists = false;
    }
  }

  @Builder
  UserInfoSection() {
    Column() {
      if (this.bannerUrl && this.bannerUrl.length > 0) {
        Image(this.bannerUrl)
          .width('100%')
          .height(this.getBannerHeightVp() + this.safeAreaTop + TITLE_BAR_HEIGHT)
          .objectFit(ImageFit.Cover)
          .backgroundColor(this.displayChannel.thumbnailColor || $r('app.color.yourtube_icon_hint'))
      } else {
        Rect()
          .width('100%')
          .height(this.getBannerHeightVp() + this.safeAreaTop + TITLE_BAR_HEIGHT)
          .fill(this.displayChannel.thumbnailColor || $r('app.color.yourtube_icon_hint'))
      }

      Row() {
        if (this.displayChannel.avatarUrl && this.displayChannel.avatarUrl.length > 0) {
          Image(this.displayChannel.avatarUrl)
            .width(72)
            .height(72)
            .objectFit(ImageFit.Cover)
            .borderRadius(36)
            .clip(true)
            .backgroundColor(this.displayChannel.thumbnailColor || $r('app.color.yourtube_icon_hint'))
        } else {
          Circle()
            .width(72)
            .height(72)
            .fill(this.displayChannel.thumbnailColor || $r('app.color.yourtube_icon_hint'))
        }

        Column() {
          Text(this.displayChannel.name || $r('app.string.yt_label_unknown'))
            .fontSize(18)
            .fontColor($r('app.color.yourtube_text_primary'))
            .fontWeight(FontWeight.Medium)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })



          Row() {
            if (this.displayChannel.subscriberText && this.displayChannel.subscriberText.length > 0) {
              Text(this.displayChannel.subscriberText)
                .fontSize(11)
                .fontColor($r('app.color.yourtube_text_secondary'))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }
            if (this.displayChannel.videoCountText && this.displayChannel.videoCountText.length > 0) {
              Text(this.displayChannel.subscriberText && this.displayChannel.subscriberText.length > 0
                ? ` · ${this.displayChannel.videoCountText}`
                : this.displayChannel.videoCountText)
                .fontSize(11)
                .fontColor($r('app.color.yourtube_text_quaternary'))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }
          }
          .margin({ top: 4 })
        }
        .layoutWeight(1)
        .margin({ left: 12 })
        .alignItems(HorizontalAlign.Start)

        Button(this.isSubscribed() ? $r('app.string.yt_action_unsubscribe') : $r('app.string.yt_action_subscribe'))
          .type(ButtonType.Capsule)
          .fontSize(12)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.yourtube_text_inverse'))
          .backgroundColor(this.isSubscribed() ? $r('app.color.yourtube_button_disabled') : this.themePrimary)
          .height(30)
          .padding({ left: 12, right: 12 })
          .hoverEffect(HoverEffect.Highlight)
          .clickEffect(customAnimationUtil.isClickEffect(this.uiConfig))
          .onClick(() => {
            this.handleSubscription();
          })
      }
      .width('100%')
      .padding({ left: 16, right: 16, top: 12, bottom: 12 })
      .alignItems(VerticalAlign.Center)
      .linearGradient(this.uiConfig.coverAmbientGlowEnabled && this.heroAmbientPrimary.length > 0 ? {
        direction: GradientDirection.Bottom,
        colors: [
          [ThemeColorUtil.withAlpha(this.heroAmbientPrimary, this.isDarkMode() ? '54' : '30'), 0.0],
          [ThemeColorUtil.withAlpha(this.heroAmbientSecondary || this.heroAmbientPrimary, this.isDarkMode() ? '1F' : '12'), 0.65],
          ['#00000000', 1.0]
        ]
      } : undefined)
    }
    .width('100%')
    .backgroundColor($r('app.color.yourtube_bg_surface'))
  }

  @Builder
  UserTabBarBuilder(label: ResourceStr, index: number) {
    SubTabBarItem({ label: label, selected: this.activeTabIndex === index, themePrimary: this.themePrimary })
  }


  @LocalBuilder
  PlaylistListCard(slot: MediaFeedItemSlot) {
    PlaylistCard({
      playlist: slot.item as SearchPlaylistItem
    })
  }

  /**
   * 播放列表 Tab：骨架收敛进 MediaVideoFeed（宽列 Grid / 单列 List + LazyForEach，
   * 触底 loadMorePlaylists）。播放列表无网格模式，layoutPreference 恒为 list。
   */
  @Builder
  PlaylistsTab() {
    MediaVideoFeed({
      dataSource: this.playlistFeedSource,
      gridScroller: this.scrollerForList,
      listScroller: this.scrollerForList,
      nestedScrollParentFirst: true,
      itemKey: UserPage.keyOfPlaylist,
      itemBuilder: this.PlaylistListCard,
      onReachEnd: () => {
        this.loadMorePlaylists();
      },
      params: {
        layoutPreference: 'list',
        gridColumns: 1,
        listColumns: this.getWideListColumns(),
        isLoading: this.isLoadingPlaylists,
        isLoadingMore: this.isLoadingMorePlaylists,
        errorMessage: this.errorMessagePlaylists,
        emptyText: $r('app.string.yt_empty_no_playlists'),
        hasHeader: false,
        headerHorizontalBleed: 0,
        gridContentPadding: { left: 12, right: 12, top: 8, bottom: 12 },
        listContentPadding: { left: 12, right: 12, top: 8, bottom: 12 },
        listContentEndOffset: 0,
        stateScrollable: false,
        useLayoutWeight: false
      }
    })
  }

  @Builder
  AboutTab() {
    List({ scroller: this.scrollerForList }) {
      ListItem() {
        Column() {
          Text($r('app.string.yt_channel_info'))
            .fontSize(14)
            .fontColor($r('app.color.yourtube_text_primary'))
            .fontWeight(FontWeight.Medium)
            .margin({ bottom: 8 })
          Row() {
            Text($r('app.string.yt_channel_id'))
              .fontSize(12)
              .fontColor($r('app.color.yourtube_text_hint'))
              .width(80)
            Text(this.displayChannel.channelId || '-')
              .fontSize(12)
              .fontColor($r('app.color.yourtube_text_primary'))
              .layoutWeight(1)
          }
          .margin({ bottom: 6 })

          if (this.displayChannel.subscriberText && this.displayChannel.subscriberText.length > 0) {
            Row() {
              Text($r('app.string.yt_channel_subscribers'))
                .fontSize(12)
                .fontColor($r('app.color.yourtube_text_hint'))
                .width(80)
              Text(this.displayChannel.subscriberText)
                .fontSize(12)
                .fontColor($r('app.color.yourtube_text_primary'))
                .layoutWeight(1)
            }
            .margin({ bottom: 6 })
          }

          if (this.displayChannel.videoCountText && this.displayChannel.videoCountText.length > 0) {
            Row() {
              Text($r('app.string.yt_channel_video_count'))
                .fontSize(12)
                .fontColor($r('app.color.yourtube_text_hint'))
                .width(80)
              Text(this.displayChannel.videoCountText)
                .fontSize(12)
                .fontColor($r('app.color.yourtube_text_primary'))
                .layoutWeight(1)
            }
            .margin({ bottom: 6 })
          }

          if ((this.fullDescription && this.fullDescription.length > 0) ||
            (this.displayChannel.description && this.displayChannel.description.length > 0)) {
            Text($r('app.string.yt_channel_description'))
              .fontSize(12)
              .fontColor($r('app.color.yourtube_text_hint'))
              .margin({ top: 10, bottom: 6 })

            Text((this.fullDescription && this.fullDescription.length > 0)
              ? this.fullDescription
              : this.displayChannel.description)
              .fontSize(12)
              .fontColor($r('app.color.yourtube_text_secondary'))
              .lineHeight(18)
              .width('100%')
          }
        }
        .width('100%')
        .padding(16)
        .backgroundColor($r('sys.color.comp_background_list_card'))
        .borderRadius(12)
      }
      .width('100%')
      .backgroundColor($r('app.color.yourtube_bg_page'))
      .padding({ left: 16, right: 16, top: 8, bottom: 16 })
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.yourtube_bg_page'))
    .scrollBar(BarState.Off)
    .nestedScroll({ scrollForward: NestedScrollMode.PARENT_FIRST, scrollBackward: NestedScrollMode.SELF_FIRST })
    .layoutWeight(1)
  }

  build() {
    HdsNavDestination() {
      Column() {
      Stack({ alignContent: Alignment.Top }) {
        Scroll(this.scrollerForScroll) {
          Column() {
            this.UserInfoSection()
            Tabs({
              barPosition: BarPosition.Start
            }) {
              TabContent() {
                ChannelVideoTab({
                  list: this.videoList,
                  isLoading: this.isLoading,
                  isLoadingMore: this.isLoadingMore,
                  errorMessage: this.errorMessage,
                  emptyText: $r('app.string.yt_empty_no_videos'),
                  scroller: this.scrollerForList,
                  onLoadMore: () => { this.loadMoreVideos(); }
                })
              }
              .tabBar(this.UserTabBarBuilder($r('app.string.yt_tab_videos'), 0))
              TabContent() {
                ChannelVideoTab({
                  list: this.shortsList,
                  isLoading: this.isLoadingShorts,
                  isLoadingMore: this.isLoadingMoreShorts,
                  errorMessage: this.errorMessageShorts,
                  emptyText: $r('app.string.yt_empty_no_shorts'),
                  scroller: this.scrollerForList,
                  onLoadMore: () => { this.loadMoreShorts(); }
                })
              }
              .tabBar(this.UserTabBarBuilder($r('app.string.yt_tab_shorts'), 1))
              TabContent() {
                ChannelVideoTab({
                  list: this.liveList,
                  isLoading: this.isLoadingLive,
                  isLoadingMore: this.isLoadingMoreLive,
                  errorMessage: this.errorMessageLive,
                  emptyText: $r('app.string.yt_empty_no_live'),
                  scroller: this.scrollerForList,
                  onLoadMore: () => { this.loadMoreLive(); }
                })
              }
              .tabBar(this.UserTabBarBuilder($r('app.string.yt_tab_live'), 2))
              TabContent() {
                this.PlaylistsTab()
              }
              .tabBar(this.UserTabBarBuilder($r('app.string.yt_tab_playlists'), 3))
              TabContent() {
                this.AboutTab()
              }
              .tabBar(this.UserTabBarBuilder($r('app.string.yt_tab_about'), 4))
            }
            .vertical(false)
            .barHeight(48)
            .barOverlap(false)
            .barMode(BarMode.Fixed, { nonScrollableLayoutStyle: LayoutStyle.ALWAYS_CENTER })
            .barWidth('100%')
            .barBackgroundColor($r('app.color.yourtube_bg_surface'))
            .onAnimationStart((_index: number, targetIndex: number) => {
              this.activeTabIndex = targetIndex;
            })
          }
        }
        .scrollBar(BarState.Off)
        .clip(false)
        .width('100%')
        .height('100%')
      }
      .width('100%')
      .layoutWeight(1)
      }
      .width('100%')
      .height('100%')
      .backgroundColor($r('app.color.yourtube_bg_page'))
    }
    .titleMode(HdsNavDestinationTitleMode.MINI)
    .titleBar(buildYourTubeTitleBar({
      title: this.displayChannel.name || $r('app.string.yt_label_user'),
      onBack: () => {
        this.actionHub.closePage();
      },
      immersiveHero: true,
      immersiveShadow: true,
      materialEffect: MaterialUtil.getSystemMaterialEffect(),
      avoidLayoutSafeArea: true,
      menus: [
        buildTitleMenu($r('sys.symbol.share'), $r('app.string.yt_action_share'), () => {
          this.handleShare();
        }, this.SHARE_BUTTON_ID)
      ]
    }))
    .bindToScrollable([this.scrollerForScroll])
    .ignoreLayoutSafeArea([LayoutSafeAreaType.SYSTEM], [LayoutSafeAreaEdge.TOP, LayoutSafeAreaEdge.BOTTOM])
    .onBackPressed(() => {
      this.actionHub.closePage();
      return true;
    })
  }
}
