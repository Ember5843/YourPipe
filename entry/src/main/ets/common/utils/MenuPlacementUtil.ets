import { MaterialUtil } from './MaterialUtil';

export interface CardMenuRect {
  leftVp: number;
  widthVp: number;
}

const DEFAULT_WINDOW_WIDTH_VP = 390;
const DEFAULT_CARD_MENU_WIDTH_VP = 268;
const SCREEN_EDGE_MARGIN_VP = 12;

/**
 * 弹性式菜单弹出方向自适应工具：
 * 根据条目在当前页面布局中的实际位置与宽度（单列列表 / 多列网格左中右列 / 屏幕宽度 / 触发入口），
 * 自动选择最自然的向下弹出方式（正下方居中 `Placement.Bottom` 或右上→左下 `Placement.BottomRight`），
 * 避免左侧窄列右对齐越界被系统强翻成左上→右下弹出。
 */
export class MenuPlacementUtil {
  public static resolveWindowWidthVp(uiContext?: UIContext): number {
    const rawPx = AppStorage.get<number>('deviceWidth') ?? 0;
    if (rawPx > 0 && uiContext) {
      try {
        const vp = uiContext.px2vp(rawPx);
        if (Number.isFinite(vp) && vp > 100) {
          return vp;
        }
      } catch (_e) {
        // fall through
      }
    }
    return DEFAULT_WINDOW_WIDTH_VP;
  }

  public static captureAreaRect(area: Area, target: CardMenuRect): void {
    const x = Number(area.globalPosition.x);
    const w = Number(area.width);
    if (Number.isFinite(x)) {
      target.leftVp = x;
    }
    if (Number.isFinite(w) && w > 0) {
      target.widthVp = w;
    }
  }

  /**
   * 弹性计算卡片上下文菜单的最优弹出方位：
   * - 宽卡片 / 单列行：点右下角「…」按钮且右侧余量充足 → `BottomRight`（右上往左下）；长按整卡 → `Bottom`（正下居中）；
   * - 多列网格卡片：右侧列且左展开空间充足 → `BottomRight`（右上往左下）；中间列/左侧列 → `Bottom`（正下居中，不斜飘）。
   */
  public static resolveCardMenuPlacement(
    rect: CardMenuRect,
    uiContext?: UIContext,
    isGridLayout: boolean = false,
    openedByRightButton: boolean = false,
    menuWidthVp: number = DEFAULT_CARD_MENU_WIDTH_VP
  ): Placement {
    const winW = MenuPlacementUtil.resolveWindowWidthVp(uiContext);
    const cardW = rect.widthVp > 0
      ? rect.widthVp
      : (isGridLayout ? Math.max(150, (winW - 32) / 2) : Math.max(280, winW - 24));
    const cardL = Number.isFinite(rect.leftVp) ? rect.leftVp : SCREEN_EDGE_MARGIN_VP;
    const cardR = cardL + cardW;
    const centerRatio = (cardL + cardW / 2) / winW;
    const canAlignRight = cardR >= menuWidthVp + SCREEN_EDGE_MARGIN_VP;

    // 宽卡片 / 单列列表模式
    if (!isGridLayout || cardW >= winW * 0.62) {
      if (openedByRightButton && canAlignRight) {
        return Placement.BottomRight;
      }
      return Placement.Bottom;
    }

    // 多列网格 / 宽屏多列条式模式
    if (centerRatio > 0.58 && canAlignRight) {
      return Placement.BottomRight;
    }
    return Placement.Bottom;
  }

  /**
   * 构造带弹性弹出方向与当前沉浸光感档位的 ContextMenuOptions。
   */
  public static buildAdaptiveContextMenuOptions(
    base: ContextMenuOptions,
    rect: CardMenuRect,
    uiContext?: UIContext,
    isGridLayout: boolean = false,
    openedByRightButton: boolean = false,
    menuWidthVp: number = DEFAULT_CARD_MENU_WIDTH_VP,
    materialLevel?: string
  ): ContextMenuOptions {
    base.placement = MenuPlacementUtil.resolveCardMenuPlacement(
      rect,
      uiContext,
      isGridLayout,
      openedByRightButton,
      menuWidthVp
    );
    return MaterialUtil.applyContextMenuMaterial(base, materialLevel);
  }
}
