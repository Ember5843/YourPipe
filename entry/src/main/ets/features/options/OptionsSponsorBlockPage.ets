import { SelectOption } from 'mediaservice';
import { PlaybackSectionTitle } from '../../common/components/PlaybackSectionTitle';
import { PlaybackSelectRow } from '../../common/components/PlaybackSelectRow';
import { PlaybackToggleRow } from '../../common/components/PlaybackToggleRow';
import { OptionItem } from '../../common/components/OptionItem';
import { SECTION_CARD_RADIUS } from '../../common/components/MediaCardTokens';
import {
  ExperimentalConfig,
  EXP_SB_BEHAVIORS,
  EXP_SB_BEHAVIOR_TOAST,
  EXP_SPONSOR_CATEGORIES,
  EXP_UNSKIP_SECONDS_VALUES
} from '../../common/experimental/ExperimentalConfig';
import { SponsorBlockClient } from '../../common/experimental/SponsorBlockClient';
import { SubscriptionUser } from '../../common/SubscriptionModel';
import { AppLog } from '../../common/AppLog';

const logger = AppLog.getInstance('OptionsSponsorBlockPage');

interface SponsorBlockPageParams {
  updateConfig: (mutator: (cfg: ExperimentalConfig) => void) => void;
}

@Component
export struct OptionsSponsorBlockPage {
  @StorageLink('experimentalConfig') cfg: ExperimentalConfig = new ExperimentalConfig();
  @StorageProp('themePrimaryColor') themePrimary: string = '#E53935';
  @Prop params: SponsorBlockPageParams = {
    updateConfig: () => {}
  };

  private categoryLabel(category: string): Resource {
    switch (category) {
      case 'sponsor': return $r('app.string.yt_exp_sb_cat_sponsor');
      case 'selfpromo': return $r('app.string.yt_exp_sb_cat_selfpromo');
      case 'interaction': return $r('app.string.yt_exp_sb_cat_interaction');
      case 'intro': return $r('app.string.yt_exp_sb_cat_intro');
      case 'outro': return $r('app.string.yt_exp_sb_cat_outro');
      case 'preview': return $r('app.string.yt_exp_sb_cat_preview');
      case 'music_offtopic': return $r('app.string.yt_exp_sb_cat_music');
      case 'filler': return $r('app.string.yt_exp_sb_cat_filler');
      case 'poi_highlight': return $r('app.string.yt_exp_sb_cat_highlight');
      default: return $r('app.string.yt_exp_sb_categories');
    }
  }

  private behaviorOptions(): SelectOption[] {
    return [
      { value: $r('app.string.yt_exp_sb_behavior_toast') } as SelectOption,
      { value: $r('app.string.yt_exp_sb_behavior_silent') } as SelectOption,
      { value: $r('app.string.yt_exp_sb_behavior_manual') } as SelectOption
    ];
  }

  private behaviorIndex(): number {
    const index = EXP_SB_BEHAVIORS.indexOf(this.cfg.sponsorBehavior);
    return index >= 0 ? index : 0;
  }

  private unskipOptions(): SelectOption[] {
    const rm = getContext().resourceManager;
    return EXP_UNSKIP_SECONDS_VALUES.map((seconds: number) => {
      return {
        value: rm.getStringSync($r('app.string.yt_exp_sb_unskip_value').id, seconds)
      } as SelectOption;
    });
  }

  private unskipIndex(): number {
    const index = EXP_UNSKIP_SECONDS_VALUES.indexOf(this.cfg.sponsorUnskipSeconds);
    return index >= 0 ? index : 1;
  }

  private resolveChannelTitle(channelId: string): string {
    const subs = AppStorage.get<SubscriptionUser[]>('subscriptions');
    if (subs) {
      const matched = subs.find((sub: SubscriptionUser): boolean => sub.channelId === channelId);
      if (matched && matched.displayName && matched.displayName.trim().length > 0) {
        return matched.displayName.trim();
      }
    }
    return channelId;
  }

  private clearCache(): void {
    SponsorBlockClient.getInstance().clearCache();
    logger.info('sponsorblock cache cleared by user');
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
            title: $r('app.string.yt_exp_sb_master'),
            subtitle: $r('app.string.yt_exp_sb_desc'),
            isOn: this.cfg.sponsorBlockEnabled,
            themeColor: this.themePrimary,
            transparentBackground: true,
            onChange: (value: boolean) => {
              logger.info(`sponsorblock master=${value}`);
              this.params.updateConfig((cfg: ExperimentalConfig) => {
                cfg.sponsorBlockEnabled = value;
              });
            }
          })
        }
      }
      .backgroundColor($r('sys.color.comp_background_list_card'))
      .borderRadius(SECTION_CARD_RADIUS)
      .clip(true)

      if (this.cfg.sponsorBlockEnabled) {
        ListItem() {
          PlaybackSectionTitle({ title: $r('app.string.yt_exp_sb_categories') })
        }

        ListItemGroup() {
          ForEach(EXP_SPONSOR_CATEGORIES, (category: string) => {
            ListItem() {
              PlaybackToggleRow({
                title: this.categoryLabel(category),
                isOn: this.cfg.isSponsorCategoryEnabled(category),
                themeColor: this.themePrimary,
                transparentBackground: true,
                onChange: (value: boolean) => {
                  this.params.updateConfig((cfg: ExperimentalConfig) => {
                    cfg.setSponsorCategoryEnabled(category, value);
                  });
                  logger.info(`category=${category} enabled=${value}`);
                }
              })
            }
          }, (category: string) => category)
        }
        .backgroundColor($r('sys.color.comp_background_list_card'))
        .borderRadius(SECTION_CARD_RADIUS)
        .clip(true)
        .divider({ strokeWidth: 0.5, color: $r('sys.color.comp_divider'), startMargin: 16, endMargin: 16 })

        ListItem() {
          PlaybackSectionTitle({ title: $r('app.string.yt_exp_sb_behavior') })
        }

        ListItemGroup() {
          ListItem() {
            PlaybackSelectRow({
              title: $r('app.string.yt_exp_sb_behavior'),
              options: this.behaviorOptions(),
              selectedIndex: this.behaviorIndex(),
              transparentBackground: true,
              onChange: (index: number) => {
                const behavior = EXP_SB_BEHAVIORS[index] || EXP_SB_BEHAVIOR_TOAST;
                this.params.updateConfig((cfg: ExperimentalConfig) => {
                  cfg.sponsorBehavior = behavior;
                });
                logger.info(`behavior=${behavior}`);
              }
            })
          }

          ListItem() {
            PlaybackSelectRow({
              title: $r('app.string.yt_exp_sb_unskip'),
              options: this.unskipOptions(),
              selectedIndex: this.unskipIndex(),
              transparentBackground: true,
              onChange: (index: number) => {
                const seconds = EXP_UNSKIP_SECONDS_VALUES[index] || 5;
                this.params.updateConfig((cfg: ExperimentalConfig) => {
                  cfg.sponsorUnskipSeconds = seconds;
                });
              }
            })
          }

          ListItem() {
            PlaybackToggleRow({
              title: $r('app.string.yt_exp_sb_privacy'),
              subtitle: $r('app.string.yt_exp_sb_privacy_desc'),
              isOn: this.cfg.sponsorPrivacyMode,
              themeColor: this.themePrimary,
              transparentBackground: true,
              onChange: (value: boolean) => {
                this.params.updateConfig((cfg: ExperimentalConfig) => {
                  cfg.sponsorPrivacyMode = value;
                });
              }
            })
          }
        }
        .backgroundColor($r('sys.color.comp_background_list_card'))
        .borderRadius(SECTION_CARD_RADIUS)
        .clip(true)
        .divider({ strokeWidth: 0.5, color: $r('sys.color.comp_divider'), startMargin: 16, endMargin: 16 })

        ListItem() {
          PlaybackSectionTitle({ title: $r('app.string.yt_exp_sb_whitelist') })
        }

        ListItemGroup() {
          if (this.cfg.whitelistedChannels().length === 0) {
            ListItem() {
              Text($r('app.string.yt_exp_sb_whitelist_empty'))
                .fontSize($r('sys.float.Body_S'))
                .fontColor($r('sys.color.font_secondary'))
                .width('100%')
                .padding({ left: 16, right: 16, top: 14, bottom: 14 })
            }
          } else {
            ForEach(this.cfg.whitelistedChannels(), (channelId: string) => {
              ListItem() {
                Row({ space: 12 }) {
                  Column({ space: 2 }) {
                    Text(this.resolveChannelTitle(channelId))
                      .fontSize($r('sys.float.Body_L'))
                      .fontWeight(FontWeight.Medium)
                      .fontColor($r('sys.color.font_primary'))
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                    if (this.resolveChannelTitle(channelId) !== channelId) {
                      Text(channelId)
                        .fontSize($r('sys.float.Body_S'))
                        .fontColor($r('sys.color.font_secondary'))
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                    }
                  }
                  .alignItems(HorizontalAlign.Start)
                  .layoutWeight(1)

                  Button() {
                    SymbolGlyph($r('sys.symbol.trash'))
                      .fontSize(16)
                      .fontColor([$r('sys.color.font_secondary')])
                  }
                  .width(34)
                  .height(34)
                  .backgroundColor(Color.Transparent)
                  .accessibilityText($r('app.string.yt_exp_sb_whitelist_remove'))
                  .hoverEffect(HoverEffect.Highlight)
                  .onClick(() => {
                    this.params.updateConfig((cfg: ExperimentalConfig) => {
                      cfg.removeChannelWhitelist(channelId);
                    });
                    logger.info(`whitelist channel removed id=${channelId}`);
                  })
                }
                .width('100%')
                .constraintSize({ minHeight: 56 })
                .padding({ left: 16, right: 12, top: 10, bottom: 10 })
                .alignItems(VerticalAlign.Center)
              }
            }, (channelId: string) => channelId)
          }
        }
        .backgroundColor($r('sys.color.comp_background_list_card'))
        .borderRadius(SECTION_CARD_RADIUS)
        .clip(true)
        .divider({ strokeWidth: 0.5, color: $r('sys.color.comp_divider'), startMargin: 16, endMargin: 16 })

        ListItemGroup() {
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
        .margin({ top: 8 })
      }

      ListItem() {
        Column().height(24)
      }
    }
    .width('100%')
    .height('100%')
    .padding({ left: 16, right: 16, top: 8, bottom: 12 })
    .edgeEffect(EdgeEffect.Spring)
    .scrollBar(BarState.Off)
  }
}

