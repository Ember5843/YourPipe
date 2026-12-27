import { SelectOption } from 'mediaservice';
import { PlaybackSectionTitle } from '../../common/components/PlaybackSectionTitle';
import { PlaybackSelectRow } from '../../common/components/PlaybackSelectRow';
import { PlaybackToggleRow } from '../../common/components/PlaybackToggleRow';
import { OptionItem } from '../../common/components/OptionItem';
import { SECTION_CARD_RADIUS } from '../../common/components/MediaCardTokens';
import {
  ExperimentalConfig,
  EXP_AILIST_MODE_HIDE,
  EXP_AILIST_MODE_MARK,
  EXP_AILIST_SYNC_DAYS_VALUES
} from '../../common/experimental/ExperimentalConfig';
import { AiListStatus, AiListStore } from '../../common/experimental/AiListStore';
import { AppLog } from '../../common/AppLog';

const logger = AppLog.getInstance('OptionsAiListPage');

interface AiListPageParams {
  updateConfig: (mutator: (cfg: ExperimentalConfig) => void) => void;
}

@Component
export struct OptionsAiListPage {
  @StorageLink('experimentalConfig') cfg: ExperimentalConfig = new ExperimentalConfig();
  @StorageLink('aiListStatus') status: AiListStatus = new AiListStatus();
  @StorageProp('themePrimaryColor') themePrimary: string = '#E53935';
  @Prop params: AiListPageParams = {
    updateConfig: () => {}
  };

  private modeOptions(): SelectOption[] {
    return [
      { value: $r('app.string.yt_exp_ai_mode_mark') } as SelectOption,
      { value: $r('app.string.yt_exp_ai_mode_hide') } as SelectOption
    ];
  }

  private modeIndex(): number {
    return this.cfg.aiListMode === EXP_AILIST_MODE_HIDE ? 1 : 0;
  }

  private syncOptions(): SelectOption[] {
    return [
      { value: $r('app.string.yt_exp_ai_sync_daily') } as SelectOption,
      { value: $r('app.string.yt_exp_ai_sync_weekly') } as SelectOption,
      { value: $r('app.string.yt_exp_ai_sync_manual') } as SelectOption
    ];
  }

  private syncIndex(): number {
    const index = EXP_AILIST_SYNC_DAYS_VALUES.indexOf(this.cfg.aiListSyncDays);
    return index >= 0 ? index : 0;
  }

  private statusText(): string {
    if (this.status.syncing) {
      return getContext().resourceManager.getStringSync($r('app.string.yt_exp_ai_syncing').id);
    }
    if (this.status.error.length > 0) {
      return getContext().resourceManager.getStringSync($r('app.string.yt_exp_ai_sync_failed').id);
    }
    if (this.status.lastSyncMs <= 0) {
      return getContext().resourceManager.getStringSync($r('app.string.yt_exp_ai_never').id);
    }
    const date = new Date(this.status.lastSyncMs).toLocaleString();
    return getContext().resourceManager.getStringSync(
      $r('app.string.yt_exp_ai_status').id, date, this.status.blockCount + this.status.warnCount);
  }

  private syncNow(): void {
    if (this.status.syncing) {
      return;
    }
    logger.info('manual sync requested');
    AiListStore.getInstance().syncNow().catch((_e: Error) => {});
  }

  private clearCache(): void {
    AiListStore.getInstance().clear();
    this.params.updateConfig((cfg: ExperimentalConfig) => {
      cfg.aiListLastSyncMs = 0;
    });
    this.getUIContext().getPromptAction().showToast({
      message: $r('app.string.yt_exp_cache_cleared'),
      duration: 2000
    });
  }

  build() {
    List({ space: 6 }) {
      ListItemGroup() {
        ListItem() {
          PlaybackToggleRow({
            title: $r('app.string.yt_exp_ai_title'),
            subtitle: $r('app.string.yt_exp_ai_desc'),
            isOn: this.cfg.aiListEnabled,
            themeColor: this.themePrimary,
            transparentBackground: true,
            onChange: (value: boolean) => {
              logger.info(`ailist master=${value}`);
              this.params.updateConfig((cfg: ExperimentalConfig) => {
                cfg.aiListEnabled = value;
              });
            }
          })
        }
      }
      .backgroundColor($r('sys.color.comp_background_list_card'))
      .borderRadius(SECTION_CARD_RADIUS)
      .clip(true)

      if (this.cfg.aiListEnabled) {
        ListItem() {
          PlaybackSectionTitle({ title: $r('app.string.yt_exp_ai_title') })
        }

        ListItemGroup() {
          ListItem() {
            PlaybackSelectRow({
              title: $r('app.string.yt_exp_ai_mode'),
              options: this.modeOptions(),
              selectedIndex: this.modeIndex(),
              transparentBackground: true,
              onChange: (index: number) => {
                const mode = index === 1 ? EXP_AILIST_MODE_HIDE : EXP_AILIST_MODE_MARK;
                this.params.updateConfig((cfg: ExperimentalConfig) => {
                  cfg.aiListMode = mode;
                });
                logger.info(`mode=${mode}`);
              }
            })
          }

          ListItem() {
            PlaybackToggleRow({
              title: $r('app.string.yt_exp_ai_warnlist'),
              isOn: this.cfg.aiListWarnList,
              themeColor: this.themePrimary,
              transparentBackground: true,
              onChange: (value: boolean) => {
                this.params.updateConfig((cfg: ExperimentalConfig) => {
                  cfg.aiListWarnList = value;
                });
              }
            })
          }

          ListItem() {
            PlaybackSelectRow({
              title: $r('app.string.yt_exp_ai_sync'),
              options: this.syncOptions(),
              selectedIndex: this.syncIndex(),
              transparentBackground: true,
              onChange: (index: number) => {
                const days = EXP_AILIST_SYNC_DAYS_VALUES[index] ?? 1;
                this.params.updateConfig((cfg: ExperimentalConfig) => {
                  cfg.aiListSyncDays = days;
                });
              }
            })
          }
        }
        .backgroundColor($r('sys.color.comp_background_list_card'))
        .borderRadius(SECTION_CARD_RADIUS)
        .clip(true)
        .divider({ strokeWidth: 0.5, color: $r('sys.color.comp_divider'), startMargin: 16, endMargin: 16 })

        ListItemGroup() {
          ListItem() {
            Row({ space: 8 }) {
              Column({ space: 3 }) {
                Text($r('app.string.yt_exp_ai_status_label'))
                  .fontSize($r('sys.float.Body_L'))
                  .fontWeight(FontWeight.Medium)
                  .fontColor($r('sys.color.font_primary'))
                Text(this.statusText())
                  .fontSize($r('sys.float.Body_S'))
                  .fontColor(this.status.error.length > 0
                    ? $r('sys.color.warning')
                    : $r('sys.color.font_secondary'))
                  .maxLines(2)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
              }
              .alignItems(HorizontalAlign.Start)
              .layoutWeight(1)

              Button($r('app.string.yt_exp_ai_sync_now'))
                .fontSize($r('sys.float.Body_S'))
                .fontWeight(FontWeight.Medium)
                .height(34)
                .padding({ left: 14, right: 14 })
                .backgroundColor($r('sys.color.comp_background_tertiary'))
                .fontColor($r('sys.color.font_primary'))
                .borderRadius(17)
                .enabled(!this.status.syncing)
                .hoverEffect(HoverEffect.Highlight)
                .onClick(() => this.syncNow())
            }
            .width('100%')
            .constraintSize({ minHeight: 56 })
            .padding({ left: 16, right: 16, top: 12, bottom: 12 })
          }

          ListItem() {
            OptionItem({
              icon: $r('sys.symbol.arrow_counterclockwise'),
              title: $r('app.string.yt_exp_clear_cache'),
              iconColor: $r('sys.color.icon_primary'),
              transparentBackground: true,
              showChevron: false,
              onClickAction: () => this.clearCache()
            })
          }
        }
        .backgroundColor($r('sys.color.comp_background_list_card'))
        .borderRadius(SECTION_CARD_RADIUS)
        .clip(true)
        .divider({ strokeWidth: 0.5, color: $r('sys.color.comp_divider'), startMargin: 16, endMargin: 16 })
        .margin({ top: 8 })
      }

      ListItem() {
        Text($r('app.string.yt_exp_ai_license'))
          .fontSize($r('sys.float.Body_S'))
          .fontColor($r('sys.color.font_tertiary'))
          .textAlign(TextAlign.Center)
          .width('100%')
          .padding({ left: 8, right: 8, top: 12, bottom: 24 })
      }
    }
    .width('100%')
    .height('100%')
    .padding({ left: 16, right: 16, top: 8, bottom: 12 })
    .edgeEffect(EdgeEffect.Spring)
    .scrollBar(BarState.Off)
  }
}
