import { SelectOption } from 'mediaservice';
import { PlaybackSectionTitle } from '../../common/components/PlaybackSectionTitle';
import { PlaybackSelectRow } from '../../common/components/PlaybackSelectRow';
import { PlaybackToggleRow } from '../../common/components/PlaybackToggleRow';
import { SECTION_CARD_RADIUS } from '../../common/components/MediaCardTokens';
import { UIConfig, YourtubeDarkMode } from '../../common/AppState';
import { customAnimationUtil } from '../../common/AnimationUtil';
import { ColorPresetItem, COLOR_PRESETS, ThemeManager } from '../../common/ThemeManager';
import { ThemeColorUtil } from '../../common/ThemeColorUtil';
import { MaterialUtil } from '../../common/utils/MaterialUtil';

/** 网格卡片密度档位（与 UIConfig.homeGridDensity 取值一一对应）。 */
const GRID_DENSITY_VALUES: string[] = ['auto', 'compact', 'cozy'];

interface OptionsAppearancePageParams {
  themeColor: ResourceColor;
  applyDarkModeSelection: (mode: YourtubeDarkMode) => void;
  updateUiConfig: (updater: (cfg: UIConfig) => void) => void;
  /** 首页内容相关设置变更后重载首页信息流（首页条目集合本身变了）。 */
  refreshHomeFeed: () => void;
}

@Component
export struct OptionsAppearancePage {
  @StorageLink('uiConfig') uiConfig: UIConfig = new UIConfig();
  @StorageProp('themePrimaryColor') themePrimary: string = COLOR_PRESETS[0].primary;

  @Prop params: OptionsAppearancePageParams = {
    themeColor: '#E53935',
    applyDarkModeSelection: () => {},
    updateUiConfig: () => {},
    refreshHomeFeed: () => {}
  };

  @State private showColorPalette: boolean = false;
  @State private pickerHue: number = 0;
  @State private pickerSaturation: number = 0.78;
  @State private pickerBrightness: number = 0.83;
  @State private hexInput: string = COLOR_PRESETS[0].primary;
  @State private svWidth: number = 280;
  @State private svHeight: number = 168;
  @State private hueWidth: number = 280;
  private isSyncingHexInput: boolean = false;

  aboutToAppear(): void {
    const currentPreset = ThemeManager.getPreset(this.uiConfig.colorPreset);
    this.syncPickerFromHex(currentPreset.primary);
    this.showColorPalette = ThemeManager.isCustomPreset(this.uiConfig.colorPreset);
  }

  private syncPickerFromHex(hex: string): void {
    const normalized = ThemeColorUtil.normalizeHex(hex) ?? COLOR_PRESETS[0].primary;
    const hsv = ThemeColorUtil.hexToHsv(normalized);
    this.pickerHue = hsv[0];
    this.pickerSaturation = hsv[1];
    this.pickerBrightness = hsv[2];
    this.isSyncingHexInput = true;
    this.hexInput = normalized;
  }

  private previewHex(): string {
    return ThemeColorUtil.hsvToHex(this.pickerHue, this.pickerSaturation, this.pickerBrightness);
  }

  private previewCustomColor(): void {
    const hex = this.previewHex();
    this.isSyncingHexInput = true;
    this.hexInput = hex;
    ThemeManager.apply(ThemeManager.makeCustomPresetId(hex));
  }

  private commitCustomColor(hex?: string): void {
    const targetHex = ThemeColorUtil.normalizeHex(hex ?? this.previewHex());
    if (!targetHex) {
      return;
    }
    const presetId = ThemeManager.makeCustomPresetId(targetHex);
    this.params.updateUiConfig((cfg: UIConfig) => { cfg.colorPreset = presetId; });
    ThemeManager.apply(presetId);
  }

  private updateSvFromLocal(localX: number, localY: number): void {
    const w = this.svWidth > 1 ? this.svWidth : 280;
    const h = this.svHeight > 1 ? this.svHeight : 168;
    this.pickerSaturation = Math.max(0, Math.min(1, localX / w));
    this.pickerBrightness = Math.max(0, Math.min(1, 1 - localY / h));
    this.previewCustomColor();
  }

  private updateHueFromLocal(localX: number): void {
    const w = this.hueWidth > 1 ? this.hueWidth : 280;
    const ratio = Math.max(0, Math.min(1, localX / w));
    this.pickerHue = ratio * 360;
    this.previewCustomColor();
  }

  private toggleColorPalette(): void {
    const nextOpen = !this.showColorPalette;
    if (nextOpen) {
      const currentPreset = ThemeManager.getPreset(this.uiConfig.colorPreset);
      this.syncPickerFromHex(currentPreset.primary);
    }
    if (this.uiConfig.isAnimation) {
      this.getUIContext().animateTo({ duration: 220, curve: Curve.EaseInOut }, () => {
        this.showColorPalette = nextOpen;
      });
    } else {
      this.showColorPalette = nextOpen;
    }
  }

  private getDarkModeOptions(): SelectOption[] {
    return [
      $r('app.string.yt_dark_mode_system'),
      $r('app.string.yt_dark_mode_light'),
      $r('app.string.yt_dark_mode_dark')
    ].map(label => ({ value: label } as SelectOption));
  }

  private getDarkModeIndex(): number {
    return [YourtubeDarkMode.SYSTEM, YourtubeDarkMode.LIGHT, YourtubeDarkMode.DARK]
      .indexOf(this.uiConfig.darkMode);
  }

  private getGridDensityOptions(): SelectOption[] {
    return [
      $r('app.string.yt_density_auto'),
      $r('app.string.yt_density_compact'),
      $r('app.string.yt_density_cozy')
    ].map(label => ({ value: label } as SelectOption));
  }

  private getGridDensityIndex(): number {
    const index: number = GRID_DENSITY_VALUES.indexOf(this.uiConfig.homeGridDensity);
    return index >= 0 ? index : 0;
  }

  private applyColorPreset(preset: ColorPresetItem): void {
    this.params.updateUiConfig(cfg => { cfg.colorPreset = preset.id; });
    ThemeManager.apply(preset.id);
    this.syncPickerFromHex(preset.primary);
  }

  @Builder
  ColorSwatch(preset: ColorPresetItem) {
    Stack() {
      Column()
        .width(36)
        .height(36)
        .borderRadius(18)
        .backgroundColor(preset.primary)

      if (this.uiConfig.colorPreset === preset.id) {
        SymbolGlyph($r('sys.symbol.checkmark'))
          .fontSize(18)
          .fontColor([ThemeColorUtil.onPrimary(preset.primary)])
      }
    }
    .width(44)
    .height(44)
    .borderRadius(22)
    .border(this.uiConfig.colorPreset === preset.id
      ? { width: 2, color: preset.primary, style: BorderStyle.Solid }
      : { width: 0 })
    .padding(this.uiConfig.colorPreset === preset.id ? 2 : 4)
    .hoverEffect(HoverEffect.Highlight)
    .clickEffect(customAnimationUtil.isClickEffect(this.uiConfig))
    .onClick(() => {
      this.applyColorPreset(preset);
    })
  }

  @Builder
  CustomPaletteSwatch() {
    Stack() {
      Column()
        .width(36)
        .height(36)
        .borderRadius(18)
        .linearGradient({
          angle: 135,
          colors: [
            ['#EF4444', 0.0],
            ['#F59E0B', 0.25],
            ['#10B981', 0.5],
            ['#3B82F6', 0.75],
            ['#A855F7', 1.0]
          ]
        })

      if (ThemeManager.isCustomPreset(this.uiConfig.colorPreset)) {
        Column()
          .width(26)
          .height(26)
          .borderRadius(13)
          .backgroundColor(this.themePrimary)
          .border({ width: 1.5, color: Color.White })
        SymbolGlyph($r('sys.symbol.paintpalette_fill'))
          .fontSize(14)
          .fontColor([ThemeColorUtil.onPrimary(this.themePrimary)])
      } else {
        SymbolGlyph($r('sys.symbol.paintpalette_fill'))
          .fontSize(18)
          .fontColor([Color.White])
      }
    }
    .width(44)
    .height(44)
    .borderRadius(22)
    .border(this.showColorPalette || ThemeManager.isCustomPreset(this.uiConfig.colorPreset)
      ? { width: 2, color: this.themePrimary, style: BorderStyle.Solid }
      : { width: 0 })
    .padding(this.showColorPalette || ThemeManager.isCustomPreset(this.uiConfig.colorPreset) ? 2 : 4)
    .hoverEffect(HoverEffect.Highlight)
    .clickEffect(customAnimationUtil.isClickEffect(this.uiConfig))
    .onClick(() => {
      this.toggleColorPalette();
    })
  }

  @Builder
  CustomColorPalettePanel() {
    Column({ space: 12 }) {
      Divider()
        .color($r('sys.color.comp_divider'))

      // 2D 饱和度 × 明度调色板
      Stack({ alignContent: Alignment.TopStart }) {
        Column()
          .width('100%')
          .height('100%')
          .linearGradient({
            direction: GradientDirection.Right,
            colors: [
              ['#FFFFFF', 0.0],
              [ThemeColorUtil.hsvToHex(this.pickerHue, 1, 1), 1.0]
            ]
          })

        Column()
          .width('100%')
          .height('100%')
          .linearGradient({
            direction: GradientDirection.Bottom,
            colors: [
              ['#00000000', 0.0],
              ['#FF000000', 1.0]
            ]
          })

        Column()
          .width(22)
          .height(22)
          .borderRadius(11)
          .backgroundColor(this.previewHex())
          .border({ width: 2.5, color: Color.White })
          .shadow({ radius: 6, color: '#66000000', offsetY: 1 })
          .position({
            x: Math.max(0, Math.min(this.svWidth - 22, this.svWidth * this.pickerSaturation - 11)),
            y: Math.max(0, Math.min(this.svHeight - 22, this.svHeight * (1 - this.pickerBrightness) - 11))
          })
          .hitTestBehavior(HitTestMode.None)
      }
      .width('100%')
      .height(168)
      .borderRadius(12)
      .clip(true)
      .border({ width: 0.5, color: $r('sys.color.comp_divider') })
      .onAreaChange((_oldVal: Area, newVal: Area) => {
        const w = Number(newVal.width);
        const h = Number(newVal.height);
        if (Number.isFinite(w) && w > 0) {
          this.svWidth = w;
        }
        if (Number.isFinite(h) && h > 0) {
          this.svHeight = h;
        }
      })
      .onTouch((event: TouchEvent) => {
        if (!event.touches || event.touches.length === 0) {
          return;
        }
        const pt = event.touches[0];
        if (event.type === TouchType.Down || event.type === TouchType.Move) {
          event.stopPropagation();
          this.updateSvFromLocal(pt.x, pt.y);
        } else if (event.type === TouchType.Up || event.type === TouchType.Cancel) {
          this.commitCustomColor();
        }
      })
      .gesture(
        PanGesture({ direction: PanDirection.All, distance: 1 })
          .onActionStart((event: GestureEvent) => {
            if (event.fingerList && event.fingerList.length > 0) {
              this.updateSvFromLocal(event.fingerList[0].localX, event.fingerList[0].localY);
            }
          })
          .onActionUpdate((event: GestureEvent) => {
            if (event.fingerList && event.fingerList.length > 0) {
              this.updateSvFromLocal(event.fingerList[0].localX, event.fingerList[0].localY);
            }
          })
          .onActionEnd(() => {
            this.commitCustomColor();
          })
      )

      // 水平色相彩虹滑条
      Stack({ alignContent: Alignment.Start }) {
        Column()
          .width('100%')
          .height(16)
          .borderRadius(8)
          .border({ width: 0.5, color: $r('sys.color.comp_divider') })
          .linearGradient({
            direction: GradientDirection.Right,
            colors: [
              ['#FF0000', 0.0],
              ['#FFFF00', 0.167],
              ['#00FF00', 0.333],
              ['#00FFFF', 0.5],
              ['#0000FF', 0.667],
              ['#FF00FF', 0.833],
              ['#FF0000', 1.0]
            ]
          })

        Column()
          .width(24)
          .height(24)
          .borderRadius(12)
          .backgroundColor(ThemeColorUtil.hsvToHex(this.pickerHue, 1, 1))
          .border({ width: 2.5, color: Color.White })
          .shadow({ radius: 6, color: '#55000000', offsetY: 1 })
          .position({
            x: Math.max(0, Math.min(this.hueWidth - 24, (this.hueWidth - 24) * (this.pickerHue / 360))),
            y: 2
          })
          .hitTestBehavior(HitTestMode.None)
      }
      .width('100%')
      .height(28)
      .onAreaChange((_oldVal: Area, newVal: Area) => {
        const w = Number(newVal.width);
        if (Number.isFinite(w) && w > 0) {
          this.hueWidth = w;
        }
      })
      .onTouch((event: TouchEvent) => {
        if (!event.touches || event.touches.length === 0) {
          return;
        }
        const pt = event.touches[0];
        if (event.type === TouchType.Down || event.type === TouchType.Move) {
          event.stopPropagation();
          this.updateHueFromLocal(pt.x);
        } else if (event.type === TouchType.Up || event.type === TouchType.Cancel) {
          this.commitCustomColor();
        }
      })
      .gesture(
        PanGesture({ direction: PanDirection.Horizontal, distance: 1 })
          .onActionStart((event: GestureEvent) => {
            if (event.fingerList && event.fingerList.length > 0) {
              this.updateHueFromLocal(event.fingerList[0].localX);
            }
          })
          .onActionUpdate((event: GestureEvent) => {
            if (event.fingerList && event.fingerList.length > 0) {
              this.updateHueFromLocal(event.fingerList[0].localX);
            }
          })
          .onActionEnd(() => {
            this.commitCustomColor();
          })
      )

      // 实时预览 + 十六进制色值输入
      Row({ space: 10 }) {
        Column()
          .width(34)
          .height(34)
          .borderRadius(10)
          .backgroundColor(this.previewHex())
          .border({ width: 0.5, color: $r('sys.color.comp_divider') })

        Text($r('app.string.yt_gesture_scheme_custom'))
          .fontSize($r('sys.float.Body_M'))
          .fontColor($r('sys.color.font_secondary'))

        Blank()

        TextInput({ text: this.hexInput, placeholder: '#D32F2F' })
          .width(116)
          .height(36)
          .maxLength(7)
          .fontSize($r('sys.float.Body_M'))
          .fontColor($r('sys.color.font_primary'))
          .textAlign(TextAlign.Center)
          .backgroundColor($r('sys.color.comp_background_tertiary'))
          .borderRadius(10)
          .padding({ left: 8, right: 8 })
          .onChange((val: string) => {
            if (this.isSyncingHexInput) {
              this.isSyncingHexInput = false;
              return;
            }
            this.hexInput = val;
            const parsed = ThemeColorUtil.normalizeHex(val);
            if (parsed) {
              const hsv = ThemeColorUtil.hexToHsv(parsed);
              this.pickerHue = hsv[0];
              this.pickerSaturation = hsv[1];
              this.pickerBrightness = hsv[2];
              this.commitCustomColor(parsed);
            }
          })
          .onSubmit(() => {
            const parsed = ThemeColorUtil.normalizeHex(this.hexInput);
            if (parsed) {
              this.syncPickerFromHex(parsed);
              this.commitCustomColor(parsed);
            } else {
              this.isSyncingHexInput = true;
              this.hexInput = this.previewHex();
            }
          })
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)
    }
    .width('100%')
    .padding({ top: 4 })
  }

  build() {
    Column() {
      List({ space: 6 }) {
        ListItem() {
          PlaybackSectionTitle({ title: $r('app.string.yt_dark_mode_title') })
        }
        .padding({ left: 0, right: 0 })

        ListItemGroup() {
          ListItem() {
            PlaybackSelectRow({
              title: $r('app.string.yt_dark_mode_title'),
              options: this.getDarkModeOptions(),
              selectedIndex: this.getDarkModeIndex(),
              transparentBackground: true,
              onChange: (index: number) => {
                const mode = [YourtubeDarkMode.SYSTEM, YourtubeDarkMode.LIGHT, YourtubeDarkMode.DARK][index];
                this.params.applyDarkModeSelection(mode);
              }
            })
          }
        }
        .backgroundColor($r('sys.color.comp_background_list_card'))
        .borderRadius(SECTION_CARD_RADIUS)
        .clip(true)

        ListItem() {
          PlaybackSectionTitle({ title: $r('app.string.yt_appearance_theme_color') })
        }
        .padding({ left: 0, right: 0 })

        ListItemGroup() {
          ListItem() {
            Column({ space: 12 }) {
              Row({ space: 6 }) {
                Text($r('app.string.yt_label_current'))
                  .fontSize($r('sys.float.Body_S'))
                  .fontColor($r('sys.color.font_secondary'))
                  .layoutWeight(1)

                Column()
                  .width(12)
                  .height(12)
                  .borderRadius(6)
                  .backgroundColor(this.themePrimary)
                  .border({ width: 0.5, color: $r('sys.color.comp_divider') })

                Text(ThemeManager.getPreset(this.uiConfig.colorPreset).displayName)
                  .fontSize($r('sys.float.Body_S'))
                  .fontColor($r('sys.color.font_secondary'))
                  .fontWeight(FontWeight.Medium)
              }
              .width('100%')
              .alignItems(VerticalAlign.Center)

              Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.SpaceBetween }) {
                ForEach(COLOR_PRESETS, (preset: ColorPresetItem) => {
                  this.ColorSwatch(preset)
                }, (preset: ColorPresetItem) => preset.id)
                this.CustomPaletteSwatch()
              }
              .width('100%')

              if (this.showColorPalette) {
                this.CustomColorPalettePanel()
              }
            }
            .width('100%')
            .padding({ left: 16, right: 16, top: 12, bottom: 12 })
          }
        }
        .backgroundColor($r('sys.color.comp_background_list_card'))
        .borderRadius(SECTION_CARD_RADIUS)
        .clip(true)

        ListItem() {
          PlaybackSectionTitle({ title: $r('app.string.yt_setting_home_layout') })
        }
        .padding({ left: 0, right: 0 })

        ListItemGroup() {
          ListItem() {
            PlaybackToggleRow({
              title: $r('app.string.yt_layout_grid'),
              subtitle: this.uiConfig.homeLayoutMode === 'grid'
                ? $r('app.string.yt_layout_card_mode') : $r('app.string.yt_layout_list_mode'),
              isOn: this.uiConfig.homeLayoutMode === 'grid',
              themeColor: this.params.themeColor,
              transparentBackground: true,
              onChange: (val: boolean) => {
                this.params.updateUiConfig(cfg => { cfg.homeLayoutMode = val ? 'grid' : 'list'; });
              }
            })
          }
        }
        .backgroundColor($r('sys.color.comp_background_list_card'))
        .borderRadius(SECTION_CARD_RADIUS)
        .clip(true)

        // 卡片密度（紧凑/自动/宽松 = 网格列数 +1/0/-1），仅卡片模式下有意义
        if (this.uiConfig.homeLayoutMode === 'grid') {
          ListItemGroup() {
            ListItem() {
              PlaybackSelectRow({
                title: $r('app.string.yt_setting_card_density'),
                options: this.getGridDensityOptions(),
                selectedIndex: this.getGridDensityIndex(),
                transparentBackground: true,
                onChange: (index: number) => {
                  const density: string = GRID_DENSITY_VALUES[index];
                  this.params.updateUiConfig(cfg => { cfg.homeGridDensity = density; });
                }
              })
            }
          }
          .backgroundColor($r('sys.color.comp_background_list_card'))
          .borderRadius(SECTION_CARD_RADIUS)
          .clip(true)
        }

        ListItem() {
          PlaybackSectionTitle({ title: $r('app.string.yt_appearance_visual_effects') })
        }
        .padding({ left: 0, right: 0 })

        ListItemGroup() {
          ListItem() {
            PlaybackToggleRow({
              title: $r('app.string.yt_appearance_immersive_material'),
              isOn: this.uiConfig.immersiveMaterialLevel !== 'off',
              themeColor: this.params.themeColor,
              transparentBackground: true,
              onChange: (val: boolean) => {
                const level: string = val ? 'adaptive' : 'off';
                this.params.updateUiConfig((cfg: UIConfig) => { cfg.immersiveMaterialLevel = level; });
                MaterialUtil.setPreferredLevel(level);
              }
            })
          }

          ListItem() {
            PlaybackToggleRow({
              title: $r('app.string.yt_appearance_cover_ambient_glow'),
              isOn: this.uiConfig.coverAmbientGlowEnabled,
              themeColor: this.params.themeColor,
              transparentBackground: true,
              onChange: (val: boolean) => {
                this.params.updateUiConfig((cfg: UIConfig) => { cfg.coverAmbientGlowEnabled = val; });
              }
            })
          }
        }
        .backgroundColor($r('sys.color.comp_background_list_card'))
        .borderRadius(SECTION_CARD_RADIUS)
        .clip(true)
        .divider({ strokeWidth: 0.5, color: $r('sys.color.comp_divider'), startMargin: 16, endMargin: 16 })

        ListItem() {
          PlaybackSectionTitle({ title: $r('app.string.yt_section_animation') })
        }
        .padding({ left: 0, right: 0 })

        ListItemGroup() {
          ListItem() {
            PlaybackToggleRow({
              title: $r('app.string.yt_option_interface_animation'),
              isOn: this.uiConfig.isAnimation,
              themeColor: this.params.themeColor,
              transparentBackground: true,
              onChange: (val: boolean) => {
                this.params.updateUiConfig(cfg => { cfg.isAnimation = val; });
              }
            })
          }
        }
        .backgroundColor($r('sys.color.comp_background_list_card'))
        .borderRadius(SECTION_CARD_RADIUS)
        .clip(true)
        // 原「Shorts」分组（悬浮球开关 + 首页显示短视频）随全屏 Shorts 模式
        // 一起下线：短视频现在是**首页标题栏的一个切换维度**（长视频 / 短视频），
        // 不需要设置项。组件代码保留在 features/shorts/，要恢复就把分组放回。
      }
      .width('100%')
      .layoutWeight(1)
      .padding({ left: 16, right: 16, bottom: 12 })
      .edgeEffect(EdgeEffect.Spring)
      .alignListItem(ListItemAlign.Start)
      .scrollBar(BarState.Off)
    }
    .width('100%')
    .height('100%')
    .backgroundColor(Color.Transparent)
  }
}
