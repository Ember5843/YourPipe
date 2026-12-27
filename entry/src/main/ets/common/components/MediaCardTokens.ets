/**
 * Shared geometry / type scale for media list rows and video cards.
 * Keep History / Download / Queue / VideoMediaCard aligned.
 */
export const MEDIA_CARD_RADIUS: number = 12;
export const MEDIA_THUMB_RADIUS: number = 8;
export const MEDIA_LIST_THUMB_WIDTH: number = 160;
export const MEDIA_LIST_THUMB_HEIGHT: number = 90;
export const MEDIA_LIST_THUMB_GAP: number = 12;
export const MEDIA_LIST_ITEM_SPACING: number = 8;
export const MEDIA_TITLE_SIZE: number = 14;
export const MEDIA_TITLE_LINE_HEIGHT: number = 18;
export const MEDIA_META_SIZE: number = 12;
export const MEDIA_CARD_SHADOW_RADIUS: number = 4;
export const MEDIA_CARD_SHADOW_OFFSET_Y: number = 2;
/** Radius for section card containers (options groups, about cards, log panels). */
export const SECTION_CARD_RADIUS: number = 16;
/** HDS 单行标题栏高度；浮动标题栏布局时用于内容区顶部预留。 */
export const TITLE_BAR_HEIGHT: number = 56;

// ── HarmonyOS 官方语义排版 Token（全工程统一字阶，兼容 6.1.0(23)+） ──
export const FONT_TITLE_S: Resource = $r('sys.float.Title_S');
export const FONT_SUBTITLE_S: Resource = $r('sys.float.Subtitle_S');
export const FONT_BODY_L: Resource = $r('sys.float.Body_L');
export const FONT_BODY_M: Resource = $r('sys.float.Body_M');
export const FONT_BODY_S: Resource = $r('sys.float.Body_S');
/** 非随系统放大缩放的角标/徽章字号（>=10vp，防角标裁剪溢出）。 */
export const FONT_CAPTION_M_VP: Resource = $r('sys.float.Caption_M_VP');

// ── HarmonyOS 官方语义圆角 Token ──
export const RADIUS_XS: Resource = $r('sys.float.corner_radius_level2');
export const RADIUS_SM: Resource = $r('sys.float.corner_radius_level4');
export const RADIUS_MD: Resource = $r('sys.float.corner_radius_level6');
export const RADIUS_LG: Resource = $r('sys.float.corner_radius_level8');
export const RADIUS_XL: Resource = $r('sys.float.corner_radius_level10');

// ── HarmonyOS 官方语义间距 Token ──
export const SPACE_2: Resource = $r('sys.float.padding_level1');
export const SPACE_4: Resource = $r('sys.float.padding_level2');
export const SPACE_8: Resource = $r('sys.float.padding_level4');
export const SPACE_12: Resource = $r('sys.float.padding_level6');
export const SPACE_16: Resource = $r('sys.float.padding_level8');
export const SPACE_20: Resource = $r('sys.float.padding_level10');
export const SPACE_24: Resource = $r('sys.float.padding_level12');
