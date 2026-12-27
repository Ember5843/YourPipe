import { BusinessError, deviceInfo } from '@kit.BasicServicesKit';
import { uiMaterial } from '@kit.ArkUI';
import { hdsMaterial, SystemMaterialParams } from '@kit.UIDesignKit';
import { AppLog } from '../AppLog';

const logger = AppLog.getInstance('MaterialUtil');
const HDS_SYSCAP = 'SystemCapability.UIDesign.HDSComponent.Core';
const ARKUI_FULL_SYSCAP = 'SystemCapability.ArkUI.ArkUI.Full';

export interface ImmersiveMaterialConfig {
  style?: number;
  materialColor?: ResourceColor;
  interactive?: boolean;
  lightEffect?: uiMaterial.LightEffectOptions | null;
  colorInvert?: boolean;
  applyShadow?: boolean;
  fallbackBackgroundColor?: ResourceColor;
}

/**
 * API 26.0.0 沉浸光感材质安全修饰器（仅用于非视频帧安全区组件）：
 * 4 层兼容护栏（SysCap → sdkApiVersion >= 26 → 非 Car → isImmersiveMaterialSupported + try/catch），
 * 在 API 23/24/Car 或低算力不支持设备上平滑降级到 fallbackBackgroundColor。
 */
export class ImmersiveMaterialModifier implements AttributeModifier<CommonAttribute> {
  private readonly config: ImmersiveMaterialConfig;

  constructor(config: ImmersiveMaterialConfig = {}) {
    this.config = config;
  }

  applyNormalAttribute(instance: CommonAttribute): void {
    if (MaterialUtil.supportsApi26ImmersiveMaterial() && MaterialUtil.getPreferredLevel() !== 'off') {
      try {
        if (deviceInfo.sdkApiVersion >= 26) {
          const opts: uiMaterial.ImmersiveOptions = {
            style: (this.config.style !== undefined
              ? this.config.style
              : uiMaterial.ImmersiveStyle.REGULAR) as uiMaterial.ImmersiveStyle,
            materialColor: this.config.materialColor,
            interactive: this.config.interactive ?? false,
            lightEffect: this.config.lightEffect,
            colorInvert: this.config.colorInvert ?? false,
            applyShadow: this.config.applyShadow ?? true
          };
          instance.systemMaterial(new uiMaterial.ImmersiveMaterial(opts));
          return;
        }
      } catch (e) {
        const err = e as BusinessError;
        logger.warn(`ImmersiveMaterialModifier apply failed: code=${err.code} msg=${err.message}`);
      }
    }
    if (this.config.fallbackBackgroundColor !== undefined) {
      instance.backgroundColor(this.config.fallbackBackgroundColor);
    }
  }
}

/**
 * Select 下拉菜单 API 26 沉浸材质按用户档位动态同步（低版本自动静默忽略）。
 */
export class SelectMenuMaterialModifier implements AttributeModifier<SelectAttribute> {
  private readonly level: string;

  constructor(level: string = 'adaptive') {
    this.level = level;
  }

  applyNormalAttribute(instance: SelectAttribute): void {
    const normalized = MaterialUtil.normalizeLevel(this.level);
    if (normalized === 'off') {
      instance.menuBackgroundBlurStyle(BlurStyle.COMPONENT_ULTRA_THICK);
      if (MaterialUtil.supportsApi26ImmersiveMaterial()) {
        try {
          if (deviceInfo.sdkApiVersion >= 26) {
            instance.menuSystemMaterial(uiMaterial.Material.empty);
          }
        } catch (e) {
          const err = e as BusinessError;
          logger.warn(`SelectMenuMaterialModifier off failed: code=${err.code} msg=${err.message}`);
        }
      }
      return;
    }
    if (!MaterialUtil.supportsApi26ImmersiveMaterial()) {
      instance.menuBackgroundBlurStyle(BlurStyle.COMPONENT_ULTRA_THICK);
      return;
    }
    try {
      if (deviceInfo.sdkApiVersion >= 26) {
        const mat = MaterialUtil.getMenuSystemMaterial(normalized);
        if (mat !== undefined) {
          instance.menuSystemMaterial(mat);
        }
      }
    } catch (e) {
      const err = e as BusinessError;
      logger.warn(`SelectMenuMaterialModifier apply failed: code=${err.code} msg=${err.message}`);
    }
  }
}

/**
 * 在全局开启 API 26 沉浸光感（ohos.arkui.UIMaterial.state=enable）时，
 * 显式关闭动态视频层上控件（如播放页进度条 Slider）的系统材质，
 * 避免实时 60fps HDR 视频帧触发不必要的 GPU 模糊/折射功耗。
 */
export class DisableImmersiveMaterialModifier implements AttributeModifier<CommonAttribute> {
  applyNormalAttribute(instance: CommonAttribute): void {
    if (!MaterialUtil.supportsApi26ImmersiveMaterial()) {
      return;
    }
    try {
      if (deviceInfo.sdkApiVersion >= 26) {
        instance.systemMaterial(uiMaterial.Material.empty);
      }
    } catch (e) {
      const err = e as BusinessError;
      logger.warn(`DisableImmersiveMaterialModifier apply failed: code=${err.code} msg=${err.message}`);
    }
  }
}

export class MaterialUtil {
  private static cached: boolean | null = null;
  private static api26Cached: boolean | null = null;
  private static preferredLevel: string = 'adaptive';

  public static normalizeLevel(level: string): string {
    return level === 'off' ? 'off' : 'adaptive';
  }

  public static setPreferredLevel(level: string): void {
    const normalized = MaterialUtil.normalizeLevel(level);
    MaterialUtil.preferredLevel = normalized;
    AppStorage.setOrCreate('immersiveMaterialLevel', normalized);
  }

  public static getPreferredLevel(): string {
    return MaterialUtil.preferredLevel;
  }

  /**
   * 检测当前设备是否支持 HDS 悬浮底栏智感握姿（仅 phone / tablet / 2in1；TV 无效、Car 不支持）。
   */
  public static isHandednessAdaptiveDevice(): boolean {
    try {
      const dt: string = deviceInfo.deviceType;
      return dt !== deviceInfo.DeviceTypes.TYPE_TV && dt !== deviceInfo.DeviceTypes.TYPE_CAR;
    } catch (_e) {
      return false;
    }
  }

  /**
   * 检测当前设备是否支持沉浸光感材质（HarmonyOS 6.1 / API 23+ 设备能力）。
   * 判定条件：
   *   1. 非 TV / Car 设备（避免无效果调用与 28073 告警）
   *   2. canIUse('SystemCapability.UIDesign.HDSComponent.Core') —— 旧设备无此 syscap
   *   3. hdsMaterial.getSystemMaterialTypes().length > 0 —— 设备能力白名单
   * 不支持时直接返回 false，让调用方走"不传 systemMaterialEffect"的降级路径，
   * 避免低端机 / 官方模拟器上出现"灰白实色玻璃"的反效果。
   */
  public static supportsImmersive(): boolean {
    if (MaterialUtil.cached !== null) {
      return MaterialUtil.cached;
    }
    let ok: boolean = false;
    try {
      const dt: string = deviceInfo.deviceType;
      if (dt === deviceInfo.DeviceTypes.TYPE_TV || dt === deviceInfo.DeviceTypes.TYPE_CAR) {
        MaterialUtil.cached = false;
        return false;
      }
      const syscapOk: boolean = canIUse(HDS_SYSCAP);
      const types: Array<hdsMaterial.MaterialType> = hdsMaterial.getSystemMaterialTypes();
      ok = syscapOk && types.length > 0;
      logger.info(`supportsImmersive dt=${dt} syscapOk=${syscapOk} types=${JSON.stringify(types)} -> ${ok}`);
    } catch (e) {
      const err = e as BusinessError;
      logger.warn(`supportsImmersive check failed: code=${err.code} msg=${err.message}`);
      ok = false;
    }
    MaterialUtil.cached = ok;
    return ok;
  }

  /**
   * API 26.0.0 `@kit.ArkUI` `uiMaterial.ImmersiveMaterial` 4 层兼容能力探测：
   *   1. SysCap: ArkUI.Full
   *   2. API 版本: sdkApiVersion >= 26
   *   3. 设备类型: 非 Car（API 26 uiMaterial 不支持车机）
   *   4. 运行时白名单: uiMaterial.isImmersiveMaterialSupported()（try/catch 隔离）
   */
  public static supportsApi26ImmersiveMaterial(): boolean {
    if (MaterialUtil.api26Cached !== null) {
      return MaterialUtil.api26Cached;
    }
    let ok: boolean = false;
    try {
      const dt: string = deviceInfo.deviceType;
      const apiVer: number = deviceInfo.sdkApiVersion;
      if (apiVer >= 26 && dt !== deviceInfo.DeviceTypes.TYPE_CAR && canIUse(ARKUI_FULL_SYSCAP)) {
        ok = uiMaterial.isImmersiveMaterialSupported();
      }
      logger.info(`supportsApi26ImmersiveMaterial api=${apiVer} dt=${dt} -> ${ok}`);
    } catch (e) {
      const err = e as BusinessError;
      logger.warn(`supportsApi26ImmersiveMaterial check failed: code=${err.code} msg=${err.message}`);
      ok = false;
    }
    MaterialUtil.api26Cached = ok;
    return ok;
  }

  /**
   * 创建带 4 层兼容降级的 API 26 沉浸材质 AttributeModifier（供非视频组件使用）。
   */
  public static createImmersiveModifier(config: ImmersiveMaterialConfig = {}): ImmersiveMaterialModifier {
    return new ImmersiveMaterialModifier(config);
  }

  /**
   * 创建关闭 API 26 沉浸材质的 AttributeModifier（用于动态视频表面控件，如播放进度条 Slider）。
   */
  public static createDisableImmersiveModifier(): DisableImmersiveMaterialModifier {
    return new DisableImmersiveMaterialModifier();
  }

  /**
   * 创建 Select 下拉菜单按档位同步沉浸材质的 AttributeModifier。
   */
  public static createSelectMenuModifier(level?: string): SelectMenuMaterialModifier {
    return new SelectMenuMaterialModifier(level ?? MaterialUtil.preferredLevel);
  }

  /**
   * 按用户选择的沉浸光感档位构造 API 26 菜单 systemMaterial（低版本返回 undefined）。
   */
  public static getMenuSystemMaterial(levelOverride?: string): uiMaterial.Material | undefined {
    if (!MaterialUtil.supportsApi26ImmersiveMaterial()) {
      return undefined;
    }
    try {
      if (deviceInfo.sdkApiVersion >= 26) {
        const level = MaterialUtil.normalizeLevel(levelOverride ?? MaterialUtil.preferredLevel);
        if (level === 'off') {
          return uiMaterial.Material.empty;
        }
        return new uiMaterial.ImmersiveMaterial({
          style: uiMaterial.ImmersiveStyle.THICK
        });
      }
    } catch (e) {
      const err = e as BusinessError;
      logger.warn(`getMenuSystemMaterial failed: code=${err.code} msg=${err.message}`);
    }
    return undefined;
  }

  /**
   * 为 ContextMenuOptions / MenuOptions 统一注入当前档位的材质策略：
   * - API 26+ 且未关闭时注入 systemMaterial 并清除冲突的 backgroundBlurStyle；
   * - API 26+ 且关闭时注入 Material.empty + 回退毛玻璃；
   * - 低版本 / Car 保持 COMPONENT_ULTRA_THICK 回退毛玻璃。
   */
  public static applyContextMenuMaterial(options: ContextMenuOptions, levelOverride?: string): ContextMenuOptions {
    const level = MaterialUtil.normalizeLevel(levelOverride ?? MaterialUtil.preferredLevel);
    const mat = MaterialUtil.getMenuSystemMaterial(level);
    if (mat !== undefined) {
      const rec = options as Record<string, ESObject>;
      rec['systemMaterial'] = mat;
      if (level === 'off') {
        options.backgroundBlurStyle = BlurStyle.COMPONENT_ULTRA_THICK;
      } else {
        options.backgroundBlurStyle = undefined;
      }
      return options;
    }
    options.backgroundBlurStyle = BlurStyle.COMPONENT_ULTRA_THICK;
    return options;
  }

  /**
   * 获取适合当前设备与开关状态的 HDS systemMaterialEffect。
   * - 关闭（off）或设备不支持时返回 undefined（绝不传 MaterialType.NONE，否则 HdsTabs 悬浮底栏会失去背板变成全透明），
   *   让 HdsTabs / HdsNavigation 回退到默认的普通毛玻璃样式；
   * - 开启时使用官方推荐的 ADAPTIVE/ADAPTIVE 随设备算力与系统设置自适应。
   */
  public static getSystemMaterialEffect(levelOverride?: string): SystemMaterialParams | undefined {
    if (!MaterialUtil.supportsImmersive()) {
      return undefined;
    }
    const level = MaterialUtil.normalizeLevel(levelOverride ?? MaterialUtil.preferredLevel);
    if (level === 'off') {
      return undefined;
    }
    return {
      materialType: hdsMaterial.MaterialType.ADAPTIVE,
      materialLevel: hdsMaterial.MaterialLevel.ADAPTIVE,
    };
  }
}
