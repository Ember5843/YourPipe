import { AppLog } from '../../common/AppLog';
import inputMethod from '@ohos.inputMethod';
import { ActionHub } from '../../common/ActionHub';
import { SearchChannelItem, SearchInfoItem, SearchInfoType, SearchPlaylistItem, SearchStreamItem, SearchContentFilter } from 'youtube_core';

import { ChannelCard } from '../../features/user/components/ChannelCard';
import { VideoCard } from '../../common/components/VideoCard';
import { VideoCardGrid } from '../../common/components/VideoCardGrid';
import { ErrorPage } from '../../common/components/ErrorPage';
import { PlaylistCard } from '../../features/playlist/components/PlaylistCard';

import { SearchViewModel } from './SearchViewModel';
import { customAnimationUtil } from '../../common/AnimationUtil';
import { DEFAULT_THEME_PRIMARY } from '../../common/ThemeColorUtil';
import { MaterialUtil } from '../../common/utils/MaterialUtil';
import { getFeedContentWidthVp, getVideoGridColumnCount, getWideListColumnCount } from '../../common/utils/ListLayoutUtils';
import { MediaFeedItemSlot, MediaVideoFeed } from '../../common/components/MediaVideoFeed';
import { UIConfig } from '../../common/AppState';
import { SearchHistoryStore, SearchHistoryItem } from '../../common/SearchHistoryStore';
import type { BusinessError } from '@kit.BasicServicesKit';
import { HdsNavDestination, HdsNavDestinationTitleMode } from '@kit.UIDesignKit';
import { buildYourTubeTitleBar } from '../../common/components/HdsTitleBar';

import { TITLE_BAR_HEIGHT } from '../../common/components/MediaCardTokens';

const logger = AppLog.getInstance('SearchPage');

export class SearchPageLaunchParams {
  initialQuery: string;

  constructor(initialQuery: string = '') {
    this.initialQuery = initialQuery;
  }
}

@Preview
@Component
export struct SearchPage {
  @StorageProp('themePrimaryColor') themePrimary: string = DEFAULT_THEME_PRIMARY;
  @Consume('actionHub') actionHub: ActionHub = new ActionHub();
  @Consume('safeAreaTop') safeAreaTop: number = 0;
  @Consume('safeAreaBottom') safeAreaBottom: number = 0;
  @StorageLink('uiConfig') uiConfig: UIConfig = new UIConfig();
  @Prop initialQuery: string = '';

  @State query: string = '';
  @State private vm: SearchViewModel = new SearchViewModel();
  @State lastOptionBeforeDialog: string = '';
  @State searchInputFocusable: boolean = this.initialQuery.trim().length === 0;
  @StorageLink('deviceWidth') deviceWidth: number = 0;
  private isProgrammaticUpdate: boolean = false;

  private readonly SEARCH_RESULT_SIDE_PADDING: number = 12;
  private pageActive: boolean = false;
  private readonly resultScroller: Scroller = new Scroller();
  private readonly suggestionScroller: Scroller = new Scroller();
  private hasAppliedInitialQuery: boolean = false;
  private isInitialSearchInFlight: boolean = false;
  @State selectedOption: string = 'yt_all';
  @State searchHistory: SearchHistoryItem[] = [];
  private dialogController: CustomDialogController | undefined = new CustomDialogController({
    builder: this.tipDialogBuilder,
    cancel: this.existApp,
    onWillDismiss: (dismissDialogAction: DismissDialogAction) => {
      if (dismissDialogAction.reason === DismissReason.PRESS_BACK) {
        dismissDialogAction.dismiss();
      }
      if (dismissDialogAction.reason === DismissReason.TOUCH_OUTSIDE) {
        dismissDialogAction.dismiss();
      }
      if (this.selectedOption !== this.lastOptionBeforeDialog) {
        const keyword = this.query.trim();
        if (keyword.length > 0) {
          this.runSearch(true);
        }
      }
    },
    alignment: DialogAlignment.Center,
    autoCancel: true,
    cornerRadius: $r('sys.float.corner_radius_level10')
  });


  aboutToAppear() {
    this.pageActive = true;
    this.vm.activate();
    this.loadSearchHistory();
    const initialQuery = this.initialQuery.trim();
    if (!this.hasAppliedInitialQuery && initialQuery.length > 0) {
      this.hasAppliedInitialQuery = true;
      this.isProgrammaticUpdate = true;
      this.query = initialQuery;
      this.selectedOption = 'yt_all';
      this.isInitialSearchInFlight = true;
      logger.info(`auto search requested source=tag query=${initialQuery}`);
      this.runInitialSearch();
    }
  }

  aboutToDisappear() {
    this.pageActive = false;
    this.vm.deactivate();
    this.dialogController = undefined;
  }

  private getSearchContentWidth(): number {
    return getFeedContentWidthVp(this.getUIContext(), this.deviceWidth, this.SEARCH_RESULT_SIDE_PADDING);
  }

  private static keyOfResult(item: Object): string {
    return (item as SearchInfoItem).id.toString();
  }

  private gridColumns(): number {
    return getVideoGridColumnCount(this.getSearchContentWidth(),
      UIConfig.gridDensityOffset(this.uiConfig.homeGridDensity));
  }

  /** 条式结果列表在宽屏（平板展开/2in1/电视）下的列数 */
  private getWideListColumns(): number {
    return getWideListColumnCount(this.getSearchContentWidth());
  }

  @Builder
  tipDialogBuilder() {
    Column() {
      Row() {
        Column() {
          Text($r('app.string.yt_search_youtube'))
            .fontSize(14)
            .fontColor($r('app.color.yourtube_text_primary'))
            .fontWeight(FontWeight.Medium)
            .margin({ bottom: 12 })

          this.OptionRow($r('app.string.yt_filter_all'), 'yt_all')
          this.OptionRow($r('app.string.yt_filter_videos'), 'yt_videos')
          this.OptionRow($r('app.string.yt_filter_channels'), 'yt_channels')
          this.OptionRow($r('app.string.yt_filter_playlists'), 'yt_playlists')
        }
        .width('50%')


        Column() {
          Text($r('app.string.yt_search_youtube_music'))
            .fontSize(14)
            .fontColor($r('app.color.yourtube_text_primary'))
            .fontWeight(FontWeight.Medium)
            .margin({ bottom: 12 })

          this.OptionRow($r('app.string.yt_filter_songs'), 'ytm_songs')
          this.OptionRow($r('app.string.yt_filter_videos'), 'ytm_videos')
          this.OptionRow($r('app.string.yt_filter_albums'), 'ytm_albums')
          this.OptionRow($r('app.string.yt_filter_playlists'), 'ytm_playlists')
        }
        .width('50%')
      }
      .width('100%')
      .justifyContent(FlexAlign.SpaceBetween)

      Divider()
        .color($r('sys.color.comp_divider'))
        .margin({ top: 12, bottom: 8 })

      Row() {
        SymbolGlyph($r('sys.symbol.trash'))
          .fontSize(16)
          .fontColor([this.themePrimary])
          .margin({ right: 8 })
        Text($r('app.string.yt_action_clear_search_history'))
          .fontSize(14)
          .fontColor(this.themePrimary)
      }
      .width('100%')
      .padding({ top: 8, bottom: 8 })
      .justifyContent(FlexAlign.Center)
      .onClick(() => {
        this.dialogController?.close();
        setTimeout(() => {
          this.showClearAllConfirmDialog();
        }, 100);
      })
    }
    .width('100%')
    .padding(16)
    .backgroundColor($r('app.color.yourtube_bg_surface'))
    .borderRadius($r('sys.float.corner_radius_level10'))
  }

  private selectFilterOption(key: string): void {
    if (this.selectedOption === key) {
      return;
    }
    if (this.uiConfig.isAnimation) {
      this.getUIContext().animateTo({ duration: 240, curve: Curve.EaseInOut }, () => {
        this.selectedOption = key;
      });
    } else {
      this.selectedOption = key;
    }
  }

  @Builder
  OptionRow(label: string | Resource, key: string) {
    Row() {
      Text(label)
        .fontSize(14)
        .fontColor($r('app.color.yourtube_text_secondary'))
        .layoutWeight(1)
        .padding({ left: 8 })
      Radio({ value: key, group: 'searchFilterGroup' })
        .checked(this.selectedOption === key)
        .radioStyle({ checkedBackgroundColor: this.themePrimary })
        .onChange((isChecked: boolean) => {
          if (!isChecked) {
            return;
          }
          this.selectFilterOption(key);
        })
    }
    .width('100%')
    .padding({ top: 6, bottom: 6, right: 8 })
    .borderRadius(8)
    .alignItems(VerticalAlign.Center)
    .hoverEffect(HoverEffect.Highlight)
    .animation(this.uiConfig.isAnimation ? { duration: 240, curve: Curve.EaseInOut } : undefined)
    .onClick(() => {
      this.selectFilterOption(key);
    })
  }

  existApp() {
    logger.info('Click the callback in the blank area');
  }

  private getSelectedContentFilters(): string[] {
    switch (this.selectedOption) {
      case 'yt_all':
        return [SearchContentFilter.ALL];
      case 'yt_videos':
        return [SearchContentFilter.VIDEOS];
      case 'yt_channels':
        return [SearchContentFilter.CHANNELS];
      case 'yt_playlists':
        return [SearchContentFilter.PLAYLISTS];
      case 'ytm_songs':
        return [SearchContentFilter.MUSIC_SONGS];
      case 'ytm_videos':
        return [SearchContentFilter.MUSIC_VIDEOS];
      case 'ytm_albums':
        return [SearchContentFilter.MUSIC_ALBUMS];
      case 'ytm_playlists':
        return [SearchContentFilter.MUSIC_PLAYLISTS];
      default:
        return [SearchContentFilter.ALL];
    }
  }

  private async runInitialSearch(): Promise<void> {
    try {
      await this.runSearch(true);
    } finally {
      if (this.pageActive) {
        this.isInitialSearchInFlight = false;
        this.searchInputFocusable = true;
      }
    }
  }



  private async runSearch(reset: boolean): Promise<void> {
    const keyword = this.query.trim();
    if (reset && keyword) {
      SearchHistoryStore.addSearchHistory(keyword);
      this.loadSearchHistory();
      try {
        inputMethod.getController().hideTextInput();
      } catch (e) {
        logger.warn(`Failed to hide keyboard: ${(e as Error).message}`);
      }
    }
    await this.vm.search(keyword, this.getSelectedContentFilters(), reset);
  }

  private scheduleSuggestions(): void {
    this.vm.scheduleSuggestions(this.query);
  }

  private loadSearchHistory(): void {
    this.searchHistory = SearchHistoryStore.getSearchHistory();
  }

  private showDeleteConfirmDialog(query: string): void {
    const uiContext: UIContext = this.getUIContext();
    uiContext.showAlertDialog({
      title: $r('app.string.yt_dialog_delete_search_record'),
      message: getContext().resourceManager.getStringSync($r('app.string.yt_confirm_delete_search_item').id, query),
      autoCancel: true,
      alignment: DialogAlignment.Center,
      offset: { dx: 0, dy: -20 },
      buttonDirection: DialogButtonDirection.HORIZONTAL,
      buttons: [
        {
          value: $r('app.string.yt_action_cancel'),
          action: () => {}
        },
        {
          value: $r('app.string.yt_action_delete'),
          fontColor: this.themePrimary,
          action: () => {
            SearchHistoryStore.deleteSearchHistory(query);
            customAnimationUtil.animateListMutation(this.uiConfig, () => {
              this.loadSearchHistory();
            }, this.getUIContext());
          }
        }
      ],
      cancel: () => {},
      onWillDismiss: (dismissDialogAction: DismissDialogAction) => {
        if (dismissDialogAction.reason === DismissReason.PRESS_BACK) {
          dismissDialogAction.dismiss();
        }
        if (dismissDialogAction.reason === DismissReason.TOUCH_OUTSIDE) {
          dismissDialogAction.dismiss();
        }
      }
    });
  }

  private showClearAllConfirmDialog(): void {
    const uiContext: UIContext = this.getUIContext();
    uiContext.showAlertDialog({
      title: $r('app.string.yt_action_clear_search_history'),
      message: $r('app.string.yt_confirm_clear_search_history'),
      autoCancel: true,
      alignment: DialogAlignment.Center,
      offset: { dx: 0, dy: -20 },
      buttonDirection: DialogButtonDirection.HORIZONTAL,
      buttons: [
        {
          value: $r('app.string.yt_action_cancel'),
          action: () => {}
        },
        {
          value: $r('app.string.yt_action_clear'),
          fontColor: this.themePrimary,
          action: () => {
            SearchHistoryStore.clearSearchHistory();
            this.loadSearchHistory();
            try {
              uiContext.getPromptAction().showToast({
                message: $r('app.string.yt_toast_cleared'),
                duration: 1500
              });
            } catch (err) {
              const error: BusinessError = err as BusinessError;
              logger.error(`Show toast error: ${error.message}`);
            }
          }
        }
      ],
      cancel: () => {},
      onWillDismiss: (dismissDialogAction: DismissDialogAction) => {
        if (dismissDialogAction.reason === DismissReason.PRESS_BACK) {
          dismissDialogAction.dismiss();
        }
        if (dismissDialogAction.reason === DismissReason.TOUCH_OUTSIDE) {
          dismissDialogAction.dismiss();
        }
      }
    });
  }

  @Builder SuggestionView() {
    Column() {
      if (this.query.trim().length === 0) {
        if (this.searchHistory.length > 0) {
          Row() {
            Text($r('app.string.yt_search_history'))
              .fontSize(14)
              .fontColor($r('app.color.yourtube_text_secondary'))
              .fontWeight(FontWeight.Medium)
          }
          .width('100%')
          .padding({ left: 16, right: 16, top: 8, bottom: 8 })

          List({ space: 4, scroller: this.suggestionScroller }) {
            ForEach(this.searchHistory, (item: SearchHistoryItem, index: number) => {
              ListItem() {
                Row() {
                  SymbolGlyph($r('sys.symbol.clock'))
                    .fontSize(16)
                    .fontColor([$r('app.color.yourtube_text_quaternary')])
                    .margin({ right: 12 })
                  Text(item.query)
                    .fontSize(14)
                    .fontColor($r('app.color.yourtube_text_primary'))
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .layoutWeight(1)
                  Row() {
                    SymbolGlyph($r('sys.symbol.arrow_up_left'))
                      .fontSize(16)
                      .fontColor([$r('app.color.yourtube_icon_hint')])
                  }
                  .width(36)
                  .height(36)
                  .borderRadius(18)
                  .justifyContent(FlexAlign.Center)
                  .alignItems(VerticalAlign.Center)
                  .hoverEffect(HoverEffect.Highlight)
                  .onClick(() => {
                    this.query = item.query;
                    this.scheduleSuggestions();
                  })
                }
                .width('100%')
                .padding({ left: 16, right: 8, top: 6, bottom: 6 })
                .alignItems(VerticalAlign.Center)
                .hoverEffect(HoverEffect.Highlight)
                .clickEffect(customAnimationUtil.isClickEffect(this.uiConfig))
              }
              .transition(customAnimationUtil.listItemCrudTransition(this.uiConfig))
              .onClick(() => {
                this.isProgrammaticUpdate = true;
                this.query = item.query;
                this.vm.suggestions = [];
                this.runSearch(true);
              })
              .gesture(LongPressGesture()
                .onAction(() => {
                  this.showDeleteConfirmDialog(item.query);
                }))
            }, (item: SearchHistoryItem) => item.query + item.timestamp.toString())
          }
          .width('100%')
          .layoutWeight(1)
          .backgroundColor($r('app.color.yourtube_bg_page'))
          .clipContent(ContentClipMode.SAFE_AREA)
          .contentEndOffset(this.safeAreaBottom + 32)
          .edgeEffect(EdgeEffect.Spring)
          .scrollBar(BarState.Off)
        } else {
          Column() {
            SymbolGlyph($r('sys.symbol.clock'))
              .fontSize(36)
              .fontColor([$r('app.color.yourtube_text_disabled')])
              .margin({ bottom: 10 })
            Text($r('app.string.yt_empty_no_search_history'))
              .fontSize(13)
              .fontColor($r('app.color.yourtube_text_quaternary'))
          }
          .width('100%')
          .padding({ top: 32 })
          .alignItems(HorizontalAlign.Center)
        }
      } else if (this.vm.isSuggesting && this.vm.suggestions.length === 0) {
        Row() {
          LoadingProgress()
            .color(this.themePrimary)
            .width(30)
            .height(30)
        }
        .width('100%')
        .justifyContent(FlexAlign.Center)
        .margin({ top: 8 })
      } else if (this.vm.suggestions.length > 0) {
        List({ space: 4, scroller: this.suggestionScroller }) {
          ForEach(this.vm.suggestions, (item: string, index: number) => {
            ListItem() {
              Row() {
                SymbolGlyph($r('sys.symbol.magnifyingglass'))
                  .fontSize(16)
                  .fontColor([$r('app.color.yourtube_text_quaternary')])
                  .margin({ right: 12 })
                Text(item)
                  .fontSize(14)
                  .fontColor($r('app.color.yourtube_text_primary'))
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .layoutWeight(1)
                Row() {
                  SymbolGlyph($r('sys.symbol.arrow_up_left'))
                    .fontSize(16)
                    .fontColor([$r('app.color.yourtube_icon_hint')])
                }
                .width(36)
                .height(36)
                .borderRadius(18)
                .justifyContent(FlexAlign.Center)
                .alignItems(VerticalAlign.Center)
                .hoverEffect(HoverEffect.Highlight)
                .onClick(() => {
                  this.query = item;
                  // Trigger suggestion fetch for the new term, keeping suggestion mode
                  this.scheduleSuggestions();
                })
              }
              .width('100%')
              .padding({ left: 16, right: 8, top: 6, bottom: 6 })
              .alignItems(VerticalAlign.Center)
              .hoverEffect(HoverEffect.Highlight)
              .clickEffect(customAnimationUtil.isClickEffect(this.uiConfig))
            }
            .transition(customAnimationUtil.listItemEnterOrdered(index, this.uiConfig))
            .onClick(() => {
              this.isProgrammaticUpdate = true;
              this.query = item;
              this.vm.suggestions = [];
              this.runSearch(true);
            })
          }, (item: string) => item)
        }
        .width('100%')
        .layoutWeight(1)
        .backgroundColor($r('app.color.yourtube_bg_page'))
        .clipContent(ContentClipMode.SAFE_AREA)
        .contentEndOffset(this.safeAreaBottom + 32)
        .edgeEffect(EdgeEffect.Spring)
        .scrollBar(BarState.Off)
      }
    }
    .width('100%')
    .layoutWeight(1)
    .backgroundColor($r('app.color.yourtube_bg_page'))
    .padding({ top: this.safeAreaTop + TITLE_BAR_HEIGHT })
  }

  /** 网格模式卡片：STREAM=视频网格卡；频道/播放列表=整行卡（gridItemSpan 占满整行） */
  @LocalBuilder
  SearchGridCard(slot: MediaFeedItemSlot) {
    if ((slot.item as SearchInfoItem).type === SearchInfoType.STREAM) {
      VideoCardGrid({
        video: (slot.item as SearchStreamItem).video,
        actionLabel: $r('app.string.yt_action_favorite'),
        actionType: 'favorite',
        typeLabel: $r('app.string.yt_filter_videos'),
        useFavoriteToggle: true
      })
    } else if ((slot.item as SearchInfoItem).type === SearchInfoType.CHANNEL) {
      ChannelCard({
        channel: slot.item as SearchChannelItem,
        typeLabel: $r('app.string.yt_label_user')
      })
    } else if ((slot.item as SearchInfoItem).type === SearchInfoType.PLAYLIST) {
      PlaylistCard({
        playlist: slot.item as SearchPlaylistItem,
        typeLabel: $r('app.string.yt_filter_playlists')
      })
    }
  }

  /** 条式卡片（单列 List 与宽列条式共用） */
  @LocalBuilder
  SearchListCard(slot: MediaFeedItemSlot) {
    if ((slot.item as SearchInfoItem).type === SearchInfoType.STREAM) {
      VideoCard({
        video: (slot.item as SearchStreamItem).video,
        actionLabel: $r('app.string.yt_action_favorite'),
        actionType: 'favorite',
        typeLabel: $r('app.string.yt_filter_videos'),
        useFavoriteToggle: true
      })
    } else if ((slot.item as SearchInfoItem).type === SearchInfoType.CHANNEL) {
      ChannelCard({
        channel: slot.item as SearchChannelItem,
        typeLabel: $r('app.string.yt_label_user')
      })
    } else if ((slot.item as SearchInfoItem).type === SearchInfoType.PLAYLIST) {
      PlaylistCard({
        playlist: slot.item as SearchPlaylistItem,
        typeLabel: $r('app.string.yt_filter_playlists')
      })
    }
  }

  /** 滚动头部：顶部安全区退避 + 结果来源说明 */
  @LocalBuilder
  SearchResultHeader() {
    Column() {
      Blank().height(this.safeAreaTop + TITLE_BAR_HEIGHT)

      Row() {
        Text(getContext().resourceManager.getStringSync($r('app.string.yt_search_results_from').id, this.query))
          .fontSize(12)
          .fontColor($r('app.color.yourtube_text_secondary'))
          .fontWeight(FontWeight.Medium)
      }
      .width('100%')
      .padding({ left: 4, right: 4, top: 12, bottom: 8 })
    }
    .width('100%')
  }

  @LocalBuilder
  SearchLoading() {
    Row() {
      LoadingProgress()
        .color(this.themePrimary)
        .width(36)
        .height(36)
    }
    .width('100%')
    .justifyContent(FlexAlign.Center)
    .margin({ top: this.safeAreaTop + TITLE_BAR_HEIGHT + 20 })
  }

  @LocalBuilder
  SearchError() {
    ErrorPage({
      errorMessage: this.vm.errorMessage,
      onRetry: () => {
        this.runSearch(true);
      }
    })
  }

  @LocalBuilder
  SearchEmpty() {
    Column() {
      SymbolGlyph($r('sys.symbol.magnifyingglass'))
        .fontSize(36)
        .fontColor([$r('app.color.yourtube_text_disabled')])
        .margin({ bottom: 10 })
      Text($r('app.string.yt_search_no_results'))
        .fontSize(13)
        .fontColor($r('app.color.yourtube_text_quaternary'))
    }
    .width('100%')
    .padding({ top: this.safeAreaTop + TITLE_BAR_HEIGHT + 32 })
    .alignItems(HorizontalAlign.Center)
  }

  /**
   * 骨架收敛进 MediaVideoFeed（Grid / 宽列 / 单列 List + LazyForEach）。
   * 原网格分支的 Flex+定宽卡片改为 columnsTemplate Grid；频道/播放列表卡整行占列。
   */
  @Builder ResultView() {
    MediaVideoFeed({
      dataSource: this.vm.feedSource,
      gridScroller: this.resultScroller,
      listScroller: this.resultScroller,
      itemKey: SearchPage.keyOfResult,
      gridItemSpan: (item: Object) => (item as SearchInfoItem).type === SearchInfoType.STREAM ? 1 : 99,
      gridItemBuilder: this.SearchGridCard,
      itemBuilder: this.SearchListCard,
      headerBuilder: this.SearchResultHeader,
      loadingBuilder: this.SearchLoading,
      errorBuilder: this.SearchError,
      emptyBuilder: this.SearchEmpty,
      onReachEnd: () => {
        this.runSearch(false);
      },
      params: {
        layoutPreference: this.uiConfig.homeLayoutMode,
        gridColumns: this.gridColumns(),
        listColumns: this.getWideListColumns(),
        isLoading: this.vm.isSearching && this.vm.results.length === 0,
        isLoadingMore: this.vm.isLoadingMore,
        errorMessage: this.vm.errorMessage,
        emptyText: '',
        hasHeader: true,
        headerHorizontalBleed: 0,
        gridContentPadding: { left: 12, right: 12, top: 4, bottom: this.safeAreaBottom + 28 },
        listContentPadding: { left: 12, right: 12, top: 4, bottom: 0 },
        listContentEndOffset: this.safeAreaBottom + 28,
        stateScrollable: false,
        useLayoutWeight: false
      }
    })
  }

  @Builder
  SearchInputBar() {
    Search({ value: this.query, placeholder: $r('app.string.yt_placeholder_search_content') })
      .textFont({ size: 14 })
      .placeholderFont({ size: 14 })
      .fontColor($r('app.color.yourtube_text_primary'))
      .placeholderColor($r('app.color.yourtube_text_hint'))
      .backgroundColor($r('sys.color.comp_background_list_card'))
      .border({ width: 0.5, color: $r('sys.color.comp_divider') })
      .shadow({ radius: 6, color: $r('app.color.yourtube_shadow'), offsetY: 1 })
      .height(40)
      .layoutWeight(1)
      .defaultFocus(this.initialQuery.trim().length === 0)
      .focusable(this.searchInputFocusable)
      .borderRadius(20)
      .searchIcon({
        size: 20,
        color: $r('app.color.yourtube_text_hint')
      })
      .cancelButton({
        style: CancelButtonStyle.INVISIBLE
      })
      .searchButton($r('app.string.yt_placeholder_search'), {
        fontSize: 16,
        fontColor: this.themePrimary,
        autoDisable: false
      })
      .onFocus(() => {
        if (this.isInitialSearchInFlight) {
          logger.debug('initial tag search ignored automatic focus');
          return;
        }
        this.vm.isResultMode = false;
        if (this.query.trim().length > 0) {
          this.scheduleSuggestions();
        }
      })
      .onChange((value: string) => {
        this.query = value;
        if (this.isProgrammaticUpdate) {
          this.isProgrammaticUpdate = false;
          return;
        }
        this.vm.isResultMode = false;
        this.scheduleSuggestions();
      })
      .onSubmit(() => {
        this.runSearch(true);
      })
  }

  @Builder
  SearchTitleBar() {
    Row({ space: 8 }) {
      Button({ type: ButtonType.Circle, stateEffect: true }) {
        SymbolGlyph($r('sys.symbol.arrow_left'))
          .fontSize(22)
          .fontColor([$r('app.color.yourtube_text_primary')])
      }
      .width(40)
      .height(40)
      .backgroundColor($r('sys.color.comp_background_list_card'))
      .border({ width: 0.5, color: $r('sys.color.comp_divider') })
      .shadow({ radius: 6, color: $r('app.color.yourtube_shadow'), offsetY: 1 })
      .hoverEffect(HoverEffect.Highlight)
      .clickEffect(customAnimationUtil.isClickEffect(this.uiConfig))
      .onClick(() => {
        this.actionHub.closePage();
      })

      this.SearchInputBar()

      Button({ type: ButtonType.Circle, stateEffect: true }) {
        SymbolGlyph($r('sys.symbol.line_3_horizontal'))
          .fontSize(22)
          .fontColor([$r('app.color.yourtube_text_primary')])
      }
      .width(40)
      .height(40)
      .backgroundColor($r('sys.color.comp_background_list_card'))
      .border({ width: 0.5, color: $r('sys.color.comp_divider') })
      .shadow({ radius: 6, color: $r('app.color.yourtube_shadow'), offsetY: 1 })
      .hoverEffect(HoverEffect.Highlight)
      .clickEffect(customAnimationUtil.isClickEffect(this.uiConfig))
      .onClick(() => {
        this.lastOptionBeforeDialog = this.selectedOption;
        this.dialogController?.open();
      })
    }
    .width('100%')
    .height(56)
    .padding({ left: 12, right: 12 })
  }

  build() {
    HdsNavDestination() {
      Column() {
        if (this.vm.isResultMode) {
          this.ResultView()
        } else {
          this.SuggestionView()
        }
      }
      .width('100%')
      .height('100%')
      .backgroundColor($r('app.color.yourtube_bg_page'))
    }
    .titleMode(HdsNavDestinationTitleMode.MINI)
    .titleBar(buildYourTubeTitleBar({
      title: '',
      materialEffect: MaterialUtil.getSystemMaterialEffect(),
      avoidLayoutSafeArea: true,
      stackBuilder: () => { this.SearchTitleBar() }
    }))
    .hideBackButton(true)
    .bindToScrollable([this.resultScroller, this.suggestionScroller])
    .ignoreLayoutSafeArea([LayoutSafeAreaType.SYSTEM], [LayoutSafeAreaEdge.TOP, LayoutSafeAreaEdge.BOTTOM])
    .onBackPressed(() => {
      this.actionHub.closePage();
      return true;
    })
  }
}
