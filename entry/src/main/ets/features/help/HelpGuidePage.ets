import { curves } from '@kit.ArkUI';
import { AppLog } from '../../common/AppLog';
import { UIConfig } from '../../common/AppState';
import { PreferencesStore } from '../../common/PreferencesStore';
import { SECTION_CARD_RADIUS } from '../../common/components/MediaCardTokens';

const logger = AppLog.getInstance('HelpGuidePage');

/** Preferences key: 'true' = guide already seen, no auto popup on launch. */
export const PREF_HELP_GUIDE_SEEN: string = 'cfg_help_seen';

export type HelpGuideMode = 'firstLaunch' | 'fromSettings';

export interface HelpGuidePageParams {
  mode: HelpGuideMode;
  onResetSettings: () => void;
  onFinish: () => void;
}

interface GuidePageItem {
  illustration: Resource | null;
  title: ResourceStr;
  desc: ResourceStr;
  isWelcome: boolean;
}

/**
 * 新手引导/帮助页：3 张精炼视觉卡片（1. 畅快播放、2. 账号与隐私、3. 代理与离线）。
 * firstLaunch 模式带"跳过"并作为全屏覆盖层；fromSettings 模式嵌入设置面板。
 * 结束或跳过都会把 cfg_help_seen 置为已读。
 */
@Component
export struct HelpGuidePage {
  @StorageProp('themePrimaryColor') themePrimary: string = '#E53935';
  @StorageLink('uiConfig') uiConfig: UIConfig = new UIConfig();
  @Consume('safeAreaTop') safeAreaTop: number;
  @Consume('safeAreaBottom') safeAreaBottom: number;
  @Prop params: HelpGuidePageParams = {
    mode: 'fromSettings',
    onResetSettings: () => {},
    onFinish: () => {}
  };
  @State currentIndex: number = 0;
  @State welcomeShown: boolean = false;

  private readonly pages: GuidePageItem[] = [
    {
      illustration: null,
      title: $r('app.string.yt_guide_c1_title'),
      desc: $r('app.string.yt_guide_p1_desc'),
      isWelcome: true
    },
    {
      illustration: $r('app.media.guide_account'),
      title: $r('app.string.yt_guide_p2_title'),
      desc: $r('app.string.yt_guide_p2_desc'),
      isWelcome: false
    },
    {
      illustration: $r('app.media.guide_download'),
      title: $r('app.string.yt_guide_p6_title'),
      desc: $r('app.string.yt_guide_p6_desc'),
      isWelcome: false
    }
  ];

  aboutToAppear(): void {
    if (!this.uiConfig.isAnimation) {
      this.welcomeShown = true;
      return;
    }
    // 欢迎页入场动画：等初始帧渲染后再触发
    setTimeout(() => {
      this.welcomeShown = true;
    }, 80);
  }

  private isLastPage(): boolean {
    return this.currentIndex >= this.pages.length - 1;
  }

  private finishGuide(): void {
    PreferencesStore.setString(PREF_HELP_GUIDE_SEEN, 'true');
    logger.info(`help guide marked seen, mode=${this.params.mode}`);
    this.params.onFinish();
  }

  private onPrimaryClick(): void {
    if (this.isLastPage()) {
      this.finishGuide();
    } else {
      this.currentIndex += 1;
    }
  }

  @Builder
  private WelcomeContent(item: GuidePageItem) {
    Column({ space: 0 }) {
      Image($r('app.media.app_icon'))
        .width(96)
        .height(96)
        .borderRadius(SECTION_CARD_RADIUS)
        .scale({ x: this.welcomeShown ? 1 : 0.6, y: this.welcomeShown ? 1 : 0.6 })
        .opacity(this.welcomeShown ? 1 : 0)
        .animation(this.uiConfig.isAnimation ? { duration: 500, curve: curves.springMotion(0.5, 0.7) } : undefined)

      Text($r('app.string.new_app_name'))
        .fontSize($r('sys.float.Title_L'))
        .fontWeight(FontWeight.Bold)
        .fontColor($r('sys.color.font_primary'))
        .margin({ top: 24 })
        .opacity(this.welcomeShown ? 1 : 0)
        .translate({ x: 0, y: this.welcomeShown ? 0 : 16 })
        .animation(this.uiConfig.isAnimation ? { duration: 400, delay: 120, curve: Curve.EaseOut } : undefined)

      Text(item.title)
        .fontSize($r('sys.float.Title_S'))
        .fontWeight(FontWeight.Medium)
        .fontColor(this.themePrimary)
        .margin({ top: 8 })
        .opacity(this.welcomeShown ? 1 : 0)
        .translate({ x: 0, y: this.welcomeShown ? 0 : 16 })
        .animation(this.uiConfig.isAnimation ? { duration: 400, delay: 180, curve: Curve.EaseOut } : undefined)

      Text(item.desc)
        .fontSize($r('sys.float.Body_M'))
        .fontColor($r('sys.color.font_secondary'))
        .textAlign(TextAlign.Center)
        .lineHeight(22)
        .margin({ top: 12 })
        .opacity(this.welcomeShown ? 1 : 0)
        .translate({ x: 0, y: this.welcomeShown ? 0 : 16 })
        .animation(this.uiConfig.isAnimation ? { duration: 400, delay: 240, curve: Curve.EaseOut } : undefined)
    }
    .width('100%')
    .alignItems(HorizontalAlign.Center)
  }

  @Builder
  private StandardContent(item: GuidePageItem) {
    Column({ space: 0 }) {
      if (item.illustration !== null) {
        if (this.params.mode === 'firstLaunch') {
          Column() {
            Image(item.illustration)
              .width('100%')
              .constraintSize({ maxWidth: 480, maxHeight: '100%' })
              .aspectRatio(1.5)
              .objectFit(ImageFit.Contain)
              .borderRadius($r('app.float.common_border_radius_7'))
              .clip(true)
          }
          .width('100%')
          .layoutWeight(1)
          .justifyContent(FlexAlign.Center)
        } else {
          Image(item.illustration)
            .width('100%')
            .constraintSize({ maxWidth: 480 })
            .aspectRatio(1.5)
            .objectFit(ImageFit.Contain)
            .borderRadius($r('app.float.common_border_radius_7'))
            .clip(true)
            .margin({ top: 12 })
        }
      }

      Text(item.title)
        .fontSize($r('sys.float.Title_S'))
        .fontWeight(FontWeight.Bold)
        .fontColor($r('sys.color.font_primary'))
        .textAlign(TextAlign.Center)
        .margin({ top: 20 })

      Text(item.desc)
        .fontSize($r('sys.float.Body_M'))
        .fontColor($r('sys.color.font_secondary'))
        .textAlign(TextAlign.Center)
        .lineHeight(22)
        .margin({ top: 10 })
    }
    .width('100%')
    .height(this.params.mode === 'firstLaunch' ? '100%' : 'auto')
    .alignItems(HorizontalAlign.Center)
    .padding({ bottom: 12 })
  }

  build() {
    Column() {
      // 顶部：跳过（仅首次启动模式）
      Row() {
        Blank()
        if (this.params.mode === 'firstLaunch' && !this.isLastPage()) {
          Text($r('app.string.yt_guide_skip'))
            .fontSize($r('sys.float.Body_M'))
            .fontColor($r('sys.color.font_secondary'))
            .padding({ left: 16, right: 16, top: 8, bottom: 8 })
            .hoverEffect(HoverEffect.Highlight)
            .onClick(() => {
              this.finishGuide();
            })
        }
      }
      .width('100%')
      .height(this.params.mode === 'firstLaunch' ? 44 : 8)
      .margin({ top: this.params.mode === 'firstLaunch' ? this.safeAreaTop + 48 : 0 })

      // 内容：Swiper 翻页
      Swiper() {
        ForEach(this.pages, (item: GuidePageItem, index: number) => {
          Column() {
            if (item.isWelcome) {
              this.WelcomeContent(item)
            } else if (this.params.mode === 'firstLaunch') {
              this.StandardContent(item)
            } else {
              Scroll() {
                this.StandardContent(item)
              }
              .width('100%')
              .height('100%')
              .align(Alignment.Top)
              .scrollBar(BarState.Off)
            }
          }
          .width('100%')
          .height('100%')
          .justifyContent(item.isWelcome ? FlexAlign.Center : FlexAlign.Start)
          .padding({ left: 32, right: 32 })
          .opacity(this.currentIndex === index ? 1 : 0)
          .translate({ x: this.currentIndex === index ? 0 : (index < this.currentIndex ? -24 : 24) })
          .animation(this.uiConfig.isAnimation ? { duration: 300, curve: Curve.EaseOut } : undefined)
        }, (_item: GuidePageItem, index: number) => index.toString())
      }
      .index($$this.currentIndex)
      .loop(false)
      .indicator(false)
      .duration(this.uiConfig.isAnimation ? 300 : 0)
      .width('100%')
      .layoutWeight(1)

      // 圆点指示器
      Row({ space: 8 }) {
        ForEach(this.pages, (_dot: GuidePageItem, index: number) => {
          Row()
            .width(this.currentIndex === index ? 20 : 8)
            .height(8)
            .borderRadius(4)
            .backgroundColor(this.currentIndex === index
              ? this.themePrimary
              : $r('sys.color.comp_divider'))
            .animation(this.uiConfig.isAnimation ? { duration: 200, curve: Curve.EaseOut } : undefined)
        }, (_dot: GuidePageItem, index: number) => `dot_${index}`)
      }
      .justifyContent(FlexAlign.Center)
      .margin({ bottom: 20 })

      if (this.isLastPage()) {
        Button($r('app.string.yt_option_reset_settings'))
          .fontSize($r('sys.float.Body_L'))
          .fontWeight(FontWeight.Medium)
          .fontColor($r('sys.color.font_primary'))
          .backgroundColor($r('sys.color.comp_background_tertiary'))
          .borderRadius(24)
          .width('72%')
          .constraintSize({ maxWidth: 400 })
          .height(44)
          .margin({ bottom: 12 })
          .hoverEffect(HoverEffect.Highlight)
          .onClick(() => {
            this.params.onResetSettings();
          })
      }

      // 主按钮：下一页 / 完成
      Button(this.isLastPage() ? $r('app.string.yt_guide_done') : $r('app.string.yt_guide_next'))
        .fontSize($r('sys.float.Body_L'))
        .fontWeight(FontWeight.Medium)
        .fontColor(Color.White)
        .backgroundColor(this.themePrimary)
        .borderRadius(24)
        .width('72%')
        .constraintSize({ maxWidth: 400 })
        .height(48)
        .margin({ bottom: this.safeAreaBottom > 0 ? this.safeAreaBottom + 16 : 32 })
        .onClick(() => {
          this.onPrimaryClick();
        })
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('sys.color.background_secondary'))
  }
}
