import { SECTION_CARD_RADIUS } from '../../common/components/MediaCardTokens';
import { ExperimentalConfig } from '../../common/experimental/ExperimentalConfig';
import { AppLog } from '../../common/AppLog';

const logger = AppLog.getInstance('OptionsExperimentalPage');

interface ExperimentalPageParams {
  onNavigate: (name: string) => void;
  updateConfig: (mutator: (cfg: ExperimentalConfig) => void) => void;
}

/**
 * 设置 → 实验性功能：三个内置增强模块的统一入口。
 * 列表页只负责开关与状态，具体参数在各自的设置页。
 */
@Component
export struct OptionsExperimentalPage {
  @StorageLink('experimentalConfig') cfg: ExperimentalConfig = new ExperimentalConfig();
  @StorageProp('themePrimaryColor') themePrimary: string = '#E53935';
  @Prop params: ExperimentalPageParams = {
    onNavigate: () => {},
    updateConfig: () => {}
  };

  private sponsorSubtitle(): string {
    const state = this.cfg.sponsorBlockEnabled
      ? getContext().resourceManager.getStringSync($r('app.string.yt_exp_enabled').id)
      : getContext().resourceManager.getStringSync($r('app.string.yt_exp_disabled').id);
    const count = this.cfg.enabledSponsorCategories().length;
    const detail = getContext().resourceManager.getStringSync(
      $r('app.string.yt_exp_sb_categories_count').id, count);
    return `${state} · ${detail}`;
  }

  private simpleStateSubtitle(enabled: boolean): string {
    return enabled
      ? getContext().resourceManager.getStringSync($r('app.string.yt_exp_enabled').id)
      : getContext().resourceManager.getStringSync($r('app.string.yt_exp_disabled').id);
  }

  @Builder
  PluginRow(icon: Resource, title: ResourceStr, subtitle: string, enabled: boolean,
    onChange: (value: boolean) => void, onOpen: () => void) {
    Row({ space: 12 }) {
      SymbolGlyph(icon)
        .fontSize(24)
        .fontColor([$r('sys.color.icon_primary')])
        .width(24)

      Column({ space: 3 }) {
        Text(title)
          .fontSize($r('sys.float.Body_L'))
          .fontWeight(FontWeight.Medium)
          .fontColor($r('sys.color.font_primary'))
        Text(subtitle)
          .fontSize($r('sys.float.Body_S'))
          .fontColor($r('sys.color.font_secondary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)
      .onClick(() => onOpen())

      SymbolGlyph($r('sys.symbol.chevron_right'))
        .fontSize(18)
        .fontColor([$r('sys.color.icon_fourth')])

      Toggle({ type: ToggleType.Switch, isOn: enabled })
        .selectedColor(this.themePrimary)
        .onChange((value: boolean) => onChange(value))
    }
    .width('100%')
    .constraintSize({ minHeight: 60 })
    .padding({ left: 16, right: 16, top: 12, bottom: 12 })
    .hoverEffect(HoverEffect.Highlight)
  }

  build() {
    List({ space: 6 }) {
      ListItemGroup() {
        ListItem() {
          this.PluginRow(
            $r('sys.symbol.clock'),
            $r('app.string.yt_exp_sb_title'),
            this.sponsorSubtitle(),
            this.cfg.sponsorBlockEnabled,
            (value: boolean) => {
              logger.info(`sponsorblock toggle enabled=${value}`);
              this.params.updateConfig((cfg: ExperimentalConfig) => {
                cfg.sponsorBlockEnabled = value;
              });
            },
            () => this.params.onNavigate('experimental_sponsorblock')
          )
        }

        ListItem() {
          this.PluginRow(
            $r('sys.symbol.star_fill'),
            $r('app.string.yt_exp_da_title'),
            this.simpleStateSubtitle(this.cfg.deArrowEnabled),
            this.cfg.deArrowEnabled,
            (value: boolean) => {
              logger.info(`dearrow toggle enabled=${value}`);
              this.params.updateConfig((cfg: ExperimentalConfig) => {
                cfg.deArrowEnabled = value;
              });
            },
            () => this.params.onNavigate('experimental_dearrow')
          )
        }

        ListItem() {
          this.PluginRow(
            $r('sys.symbol.doc_plaintext'),
            $r('app.string.yt_exp_ai_title'),
            this.simpleStateSubtitle(this.cfg.aiListEnabled),
            this.cfg.aiListEnabled,
            (value: boolean) => {
              logger.info(`ailist toggle enabled=${value}`);
              this.params.updateConfig((cfg: ExperimentalConfig) => {
                cfg.aiListEnabled = value;
              });
            },
            () => this.params.onNavigate('experimental_ailist')
          )
        }

        ListItem() {
          this.PluginRow(
            $r('sys.symbol.waveform'),
            $r('app.string.yt_exp_hm_title'),
            this.simpleStateSubtitle(this.cfg.heatmapPluginEnabled),
            this.cfg.heatmapPluginEnabled,
            (value: boolean) => {
              logger.info(`heatmap plugin toggle enabled=${value}`);
              this.params.updateConfig((cfg: ExperimentalConfig) => {
                cfg.heatmapPluginEnabled = value;
              });
            },
            () => this.params.onNavigate('experimental_heatmap')
          )
        }
      }
      .backgroundColor($r('sys.color.comp_background_list_card'))
      .borderRadius(SECTION_CARD_RADIUS)
      .clip(true)
      .divider({ strokeWidth: 0.5, color: $r('sys.color.comp_divider'), startMargin: 52, endMargin: 16 })

      ListItem() {
        Text($r('app.string.yt_exp_footer'))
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

