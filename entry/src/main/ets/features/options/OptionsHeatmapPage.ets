import { PlaybackSectionTitle } from '../../common/components/PlaybackSectionTitle';
import { PlaybackToggleRow } from '../../common/components/PlaybackToggleRow';
import { SECTION_CARD_RADIUS } from '../../common/components/MediaCardTokens';
import { ExperimentalConfig } from '../../common/experimental/ExperimentalConfig';
import { AppLog } from '../../common/AppLog';

const logger = AppLog.getInstance('OptionsHeatmapPage');

interface HeatmapPageParams {
  updateConfig: (mutator: (cfg: ExperimentalConfig) => void) => void;
}

@Component
export struct OptionsHeatmapPage {
  @StorageLink('experimentalConfig') cfg: ExperimentalConfig = new ExperimentalConfig();
  @StorageProp('themePrimaryColor') themePrimary: string = '#E53935';
  @Prop params: HeatmapPageParams = {
    updateConfig: () => {}
  };

  build() {
    List({ space: 6 }) {
      ListItemGroup() {
        ListItem() {
          PlaybackToggleRow({
            title: $r('app.string.yt_exp_hm_title'),
            subtitle: $r('app.string.yt_exp_hm_desc'),
            isOn: this.cfg.heatmapPluginEnabled,
            themeColor: this.themePrimary,
            transparentBackground: true,
            onChange: (value: boolean) => {
              logger.info(`heatmap plugin master=${value}`);
              this.params.updateConfig((cfg: ExperimentalConfig) => {
                cfg.heatmapPluginEnabled = value;
              });
            }
          })
        }
      }
      .backgroundColor($r('sys.color.comp_background_list_card'))
      .borderRadius(SECTION_CARD_RADIUS)
      .clip(true)

      if (this.cfg.heatmapPluginEnabled) {
        ListItem() {
          PlaybackSectionTitle({ title: $r('app.string.yt_exp_hm_title') })
        }

        ListItemGroup() {
          ListItem() {
            PlaybackToggleRow({
              title: $r('app.string.yt_exp_hm_show_graph'),
              subtitle: $r('app.string.yt_exp_hm_show_graph_desc'),
              isOn: this.cfg.heatmapShowGraph,
              themeColor: this.themePrimary,
              transparentBackground: true,
              onChange: (value: boolean) => {
                this.params.updateConfig((cfg: ExperimentalConfig) => {
                  cfg.heatmapShowGraph = value;
                });
              }
            })
          }

          ListItem() {
            PlaybackToggleRow({
              title: $r('app.string.yt_exp_hm_jump_ahead'),
              subtitle: $r('app.string.yt_exp_hm_jump_ahead_desc'),
              isOn: this.cfg.heatmapJumpAhead,
              themeColor: this.themePrimary,
              transparentBackground: true,
              onChange: (value: boolean) => {
                this.params.updateConfig((cfg: ExperimentalConfig) => {
                  cfg.heatmapJumpAhead = value;
                });
              }
            })
          }
        }
        .backgroundColor($r('sys.color.comp_background_list_card'))
        .borderRadius(SECTION_CARD_RADIUS)
        .clip(true)
        .divider({ strokeWidth: 0.5, color: $r('sys.color.comp_divider'), startMargin: 16, endMargin: 16 })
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
