import {
  BottomBuilderShowType,
  DividerShowType,
  HdsNavigationBackgroundStyle,
  HdsNavigationDividerStyle,
  HdsNavigationIconItemStyle,
  HdsNavigationMenuItemOptions,
  HdsNavigationMenuContentOptions,
  HdsNavigationTitle,
  HdsNavigationTitleBarStyle,
  HdsNavigationTitleBarOptions,
  HdsNavigationTitleStyle,
  IconStyleMode,
  ScrollEffectType,
  SystemMaterialParams,
  TitleBarContentOptions,
  TitleBarStyleOptions
} from '@kit.UIDesignKit';
import { MaterialUtil } from '../utils/MaterialUtil';

export interface YourTubeTitleBarOptions {
  title: ResourceStr;
  subtitle?: ResourceStr;
  menus?: HdsNavigationMenuItemOptions[];
  onBack?: () => void;
  backIcon?: Resource;
  backLabel?: ResourceStr;
  bottomBuilder?: () => void;
  bottomHeight?: Length;
  stackBuilder?: () => void;
  immersiveShadow?: boolean;
  /**
   * 顶部头图沉浸模式（仅用于 UserPage / PlaylistDetailPage 等顶部有头图的页面）：
   * true -> ScrollEffectType.IMMERSIVE_GRADIENT_BLUR + 透明初态底色；
   * false（默认）-> ScrollEffectType.GRADIENT_BLUR，确保纯列表页在浅色 scroll=0 时标题清晰可读。
   */
  immersiveHero?: boolean;
  materialEffect?: SystemMaterialParams;
  avoidLayoutSafeArea?: boolean;
}

export function buildYourTubeTitleBar(options: YourTubeTitleBarOptions): HdsNavigationTitleBarOptions {
  const isImmersiveHero: boolean = options.immersiveHero === true;
  const iconStyle: HdsNavigationIconItemStyle = {
    backgroundColor: $r('app.color.yourtube_bg_surface_muted'),
    iconColor: $r('app.color.yourtube_text_primary'),
    textColor: $r('app.color.yourtube_text_primary')
  };
  // 标题文字固定主/次文字色，不做透明态反色。
  const titleStyle: HdsNavigationTitleStyle = {
    mainTitleColor: $r('app.color.yourtube_text_primary'),
    subTitleColor: $r('app.color.yourtube_text_secondary'),
    mainTitleShadowColor: (options.immersiveShadow || isImmersiveHero) ? $r('app.color.yourtube_shadow') : Color.Transparent,
    subTitleShadowColor: (options.immersiveShadow || isImmersiveHero) ? $r('app.color.yourtube_shadow') : Color.Transparent
  };
  const title: HdsNavigationTitle = {
    mainTitle: options.title,
    subTitle: options.subtitle
  };
  const content: TitleBarContentOptions = {
    title,
    divider: {
      showType: DividerShowType.AUTO
    }
  };

  if (options.onBack) {
    content.backIcon = {
      icon: options.backIcon ?? $r('sys.symbol.arrow_left'),
      label: options.backLabel ?? 'Back',
      action: options.onBack,
      type: IconStyleMode.NORMAL
    };
  }

  if (options.menus && options.menus.length > 0) {
    const menu: HdsNavigationMenuContentOptions = {
      value: options.menus,
      maxCount: 3
    };
    content.menu = menu;
  }

  if (options.bottomBuilder) {
    content.bottomBuilder = {
      builder: options.bottomBuilder,
      height: options.bottomHeight ?? 52,
      showType: BottomBuilderShowType.DIRECTLY_SHOW
    };
  }

  if (options.stackBuilder) {
    content.stackBuilder = options.stackBuilder;
  }

  const transparentBackground: HdsNavigationBackgroundStyle = {
    backgroundColor: isImmersiveHero ? Color.Transparent : $r('app.color.yourtube_titlebar_bg'),
    maskExtraHeight: 0,
    blurRadius: 24
  };
  const materialBackground: HdsNavigationBackgroundStyle = {
    backgroundColor: $r('app.color.yourtube_titlebar_bg_scrolled'),
    maskExtraHeight: 0,
    blurRadius: 28
  };
  const transparentDivider: HdsNavigationDividerStyle = {
    dividerColor: Color.Transparent
  };
  const materialDivider: HdsNavigationDividerStyle = {
    dividerColor: $r('app.color.yourtube_divider')
  };
  const originalStyle: HdsNavigationTitleBarStyle = {
    backgroundStyle: transparentBackground,
    contentStyle: {
      titleStyle: titleStyle,
      menuStyle: iconStyle,
      backIconStyle: iconStyle,
      subIconStyle: iconStyle,
      dividerStyle: transparentDivider
    }
  };
  const scrollEffectStyle: HdsNavigationTitleBarStyle = {
    backgroundStyle: materialBackground,
    contentStyle: {
      titleStyle: titleStyle,
      menuStyle: iconStyle,
      backIconStyle: iconStyle,
      subIconStyle: iconStyle,
      dividerStyle: materialDivider
    }
  };
  const style: TitleBarStyleOptions = {
    scrollEffectOpts: {
      enableScrollEffect: true,
      scrollEffectType: isImmersiveHero
        ? ScrollEffectType.IMMERSIVE_GRADIENT_BLUR
        : ScrollEffectType.GRADIENT_BLUR
    },
    thermoCtrl: true,
    originalStyle,
    scrollEffectStyle
  };
  const resolvedMaterial: SystemMaterialParams | undefined = options.materialEffect !== undefined
    ? options.materialEffect
    : MaterialUtil.getSystemMaterialEffect();
  if (resolvedMaterial !== undefined) {
    style.systemMaterialEffect = resolvedMaterial;
  }

  return {
    avoidLayoutSafeArea: options.avoidLayoutSafeArea ?? false,
    enableComponentSafeArea: false,
    style,
    content
  };
}

/**
 * 半模态/弹窗内嵌导航标题栏（适配 HdsNavigationTitleMode.MODAL）。
 */
export function buildSheetTitleBar(options: YourTubeTitleBarOptions): HdsNavigationTitleBarOptions {
  const opts = buildYourTubeTitleBar({
    title: options.title,
    subtitle: options.subtitle,
    menus: options.menus,
    onBack: options.onBack,
    backIcon: options.backIcon,
    backLabel: options.backLabel,
    bottomBuilder: options.bottomBuilder,
    bottomHeight: options.bottomHeight,
    stackBuilder: options.stackBuilder,
    immersiveShadow: options.immersiveShadow,
    immersiveHero: false,
    materialEffect: options.materialEffect,
    avoidLayoutSafeArea: false
  });
  opts.avoidLayoutSafeArea = false;
  opts.enableComponentSafeArea = true;
  return opts;
}

export function buildTitleMenu(icon: Resource, label: ResourceStr, action: () => void, componentId?: string): HdsNavigationMenuItemOptions {
  return {
    content: {
      icon,
      label,
      action,
      componentId,
      type: IconStyleMode.NORMAL
    }
  };
}
