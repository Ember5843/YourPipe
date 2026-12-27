import { AppLog } from '../../common/AppLog';
import { customAnimationUtil } from '../../common/AnimationUtil';
import { NetworkProxyConfig } from '../../common/NetworkProxyConfig';
import { LanguagePickerItem } from '../../common/components/LanguagePickerDialog';
import { LogPage } from '../../common/components/LogPage';
import { AboutPage, OpenSourcePage, AiModelsPage, ChangelogPage } from '../../common/components/AboutPage';
import { buildTitleMenu, buildSheetTitleBar } from '../../common/components/HdsTitleBar';
import { MaterialUtil } from '../../common/utils/MaterialUtil';
import { UIConfig, YourtubeDarkMode } from '../../common/AppState';
import { COLOR_PRESETS } from '../../common/ThemeManager';
import { PlaybackConfig, VideoQualityCap } from '../../common/PlaybackConfig';
import { ExperimentalConfig } from '../../common/experimental/ExperimentalConfig';
import { OptionsMainPage } from './OptionsMainPage';
import { OptionsAppearancePage } from './OptionsAppearancePage';
import { OptionsPlaybackPage } from './OptionsPlaybackPage';
import { OptionsGestureControlPage } from './OptionsGestureControlPage';
import { OptionsSubtitlePage } from './OptionsSubtitlePage';
import { OptionsTranslationPage } from './OptionsTranslationPage';
import { OptionsPerformancePage } from './OptionsPerformancePage';
import { OptionsLanguageAndRegionPage } from './OptionsLanguageAndRegionPage';
import { OptionsDataAccountPage } from './OptionsDataAccountPage';
import { OptionsExperimentalPage } from './OptionsExperimentalPage';
import { OptionsSponsorBlockPage } from './OptionsSponsorBlockPage';
import { OptionsDeArrowPage } from './OptionsDeArrowPage';
import { OptionsAiListPage } from './OptionsAiListPage';
import { OptionsHeatmapPage } from './OptionsHeatmapPage';
import { OptionsUpdatePage } from './OptionsUpdatePage';
import { OptionsNetworkPage } from './OptionsNetworkPage';
// [DISABLED] P3：import { OptionsAiTranslatePage } from './OptionsAiTranslatePage';
import { HelpGuidePage } from '../help/HelpGuidePage';
import { WebViewLoginPage } from '../auth/WebViewLoginPage';
import { DeviceQrLoginPage } from '../auth/DeviceQrLoginPage';
import {
  HdsNavigation,
  HdsNavDestination,
  HdsNavDestinationTitleMode,
  HdsNavigationTitleMode
} from '@kit.UIDesignKit';

const logger = AppLog.getInstance('OptionsSheetHost');

/**
 * Index 侧 bindSheet.onDisappear 需要清栈，但 optionsNavStack 归
 * OptionsSheetHost 持有；host 挂载时把实现注册进来（sheet 弹出必在挂载之后，
 * 默认值不会被真实触发）。
 */
export class OptionsSheetActions {
  clearPath: () => void = () => {};
  openRoute: (route: string) => void = () => {};
  pendingRoute: string = '';
}

/** OptionsSheetHost 入参（单对象 @Prop，与 OptionsMainPageParams 同模式）。 */
export interface OptionsSheetHostParams {
  actions: OptionsSheetActions;
  appLangItems: LanguagePickerItem[];
  contentLangItems: LanguagePickerItem[];
  contentCountryItems: LanguagePickerItem[];
  onClose: () => void;
  updateUiConfig: (mutator: (cfg: UIConfig) => void) => void;
  updatePlaybackConfig: (mutator: (cfg: PlaybackConfig) => void) => void;
  updateExperimentalConfig: (mutator: (cfg: ExperimentalConfig) => void) => void;
  applyLanguageSelection: (languageCode: string) => void;
  applyDarkModeSelection: (mode: YourtubeDarkMode) => void;
  reloadHomeForSearchLocaleChange: () => void;
  refreshHomeAfterAuthChange: () => void;
  /** 首页内容源（推荐/直播）变更：始终重载，不受当前 tab 限制。 */
  refreshHomeAfterFeedStyleChange: () => void;
  handleLoginSuccess: () => void;
  onPlayerClientChanged: (guest: string, auth: string) => void;
  onResetSettings: () => void;
  onClearAllData: () => void;
}

/**
 * Options sheet 宿主：单个内层 HdsNavigation(optionsNavStack) + 各 options 子页
 * destination（原 Index.OptionsPanel / OptionsPageMap 纯迁移）。涉及 Index 状态
 * 的动作（关 sheet、重置/清数据确认弹窗、登录后置动作、首页刷新）全部经
 * params 回调回 Index。
 */
@Component
export struct OptionsSheetHost {
  @Prop params: OptionsSheetHostParams = {
    actions: new OptionsSheetActions(),
    appLangItems: [] as LanguagePickerItem[],
    contentLangItems: [] as LanguagePickerItem[],
    contentCountryItems: [] as LanguagePickerItem[],
    onClose: () => {},
    updateUiConfig: () => {},
    updatePlaybackConfig: () => {},
    updateExperimentalConfig: () => {},
    applyLanguageSelection: () => {},
    applyDarkModeSelection: () => {},
    reloadHomeForSearchLocaleChange: () => {},
    refreshHomeAfterAuthChange: () => {},
    refreshHomeAfterFeedStyleChange: () => {},
    handleLoginSuccess: () => {},
    onPlayerClientChanged: () => {},
    onResetSettings: () => {},
    onClearAllData: () => {}
  };
  @StorageLink('uiConfig') uiConfig: UIConfig = new UIConfig();
  @StorageProp('themePrimaryColor') themePrimary: string = COLOR_PRESETS[0].primary;
  @State optionsNavStack: NavPathStack = new NavPathStack();
  @State optionsDepth: number = 0;
  private webViewLoginBackHandler: (() => boolean) | null = null;

  aboutToAppear() {
    this.params.actions.clearPath = () => {
      this.clearOptionsPath();
    };
    this.params.actions.openRoute = (route: string) => {
      this.openTargetRoute(route);
    };
    if (this.params.actions.pendingRoute.length > 0) {
      const initialRoute = this.params.actions.pendingRoute;
      this.params.actions.pendingRoute = '';
      setTimeout(() => {
        this.openTargetRoute(initialRoute);
      }, 0);
    }
  }

  private openTargetRoute(route: string): void {
    if (!route || route.length === 0) {
      return;
    }
    this.optionsNavStack.clear();
    this.optionsDepth = 0;
    this.pushOptionsPath(route);
  }

  private pushOptionsPath(name: string): void {
    this.optionsNavStack.pushPathByName(name, null);
    this.optionsDepth = this.optionsNavStack.size();
  }

  private popOptionsPath(): void {
    this.optionsNavStack.pop();
    this.optionsDepth = Math.max(0, this.optionsDepth - 1);
  }

  private clearOptionsPath(): void {
    this.optionsNavStack.clear();
    this.optionsDepth = 0;
  }

  private getQualityDisplay(quality: VideoQualityCap): ResourceStr {
    switch (quality) {
      case 'best': return $r('app.string.yt_quality_best');
      case '4320p': return '8K (4320p)';
      case '2160p': return '4K (2160p)';
      case '1440p': return '2K (1440p)';
      default: return quality;
    }
  }

  build() {
    // 超宽窗口（2in1/TV 横屏）下限制选项页最大宽度并居中，避免整行拉满全宽
    Column() {
      HdsNavigation(this.optionsNavStack) {
        OptionsMainPage({
            params: {
              clickEffectEnabled: customAnimationUtil.isClickEffect(this.uiConfig),
              appLangItems: this.params.appLangItems,
              contentLangItems: this.params.contentLangItems,
              contentCountryItems: this.params.contentCountryItems,
              onDataAccountClick: () => { this.pushOptionsPath('data_account'); },
              onLanguageClick: () => { this.pushOptionsPath('language'); },
              onPlaybackClick: () => { this.pushOptionsPath('playback'); },
              onGestureControlClick: () => { this.pushOptionsPath('gesture_control'); },
              onSubtitleClick: () => { this.pushOptionsPath('subtitle'); },
              onPerformanceClick: () => { this.pushOptionsPath('performance'); },
              onExperimentalClick: () => { this.pushOptionsPath('experimental'); },
              onNetworkClick: () => { this.pushOptionsPath('network'); },
              // [DISABLED] P3：onAiTranslateClick: () => { this.pushOptionsPath('ai_translate'); },
              onAppearanceClick: () => { this.pushOptionsPath('appearance'); },
              onLogClick: () => { this.pushOptionsPath('log_page'); },
              onHelpClick: () => { this.pushOptionsPath('help_page'); },
              onUpdateClick: () => { this.pushOptionsPath('update_page'); },
              onAboutClick: () => { this.pushOptionsPath('about_page'); }
            }
          })
          .width('100%')
          .height('100%')
      }
      .mode(NavigationMode.Stack)
      .navDestination(this.OptionsPageMap)
      .titleMode(HdsNavigationTitleMode.MODAL)
      // 隐藏 HdsNavigation 自带的返回键：一级菜单（栈空）不需要返回，
      // 子页返回由 OptionsNavScaffold 的自定义 backIcon 承担
      .hideBackButton(true)
      .titleBar(buildSheetTitleBar({
        title: $r('app.string.yt_option_title'),
        materialEffect: MaterialUtil.getSystemMaterialEffect(),
        onBack: this.optionsDepth > 0 ? () => {
          this.popOptionsPath();
        } : undefined,
        menus: [
          buildTitleMenu($r('sys.symbol.xmark'), $r('app.string.yt_action_close'), () => {
            this.params.onClose();
          })
        ]
      }))
      .backgroundColor($r('sys.color.background_secondary'))
      .clip(true)
      .width('100%')
      .height('100%')
      .constraintSize({ maxWidth: 720 })
    }
    .width('100%')
    .height('100%')
  }

  @Builder
  OptionsPageMap(name: string) {
    if (name === 'help_page') {
      OptionsNavScaffold({
        title: $r('app.string.yt_option_help'),
        onBack: () => { this.popOptionsPath(); }
      }) {
        HelpGuidePage({
          params: {
            mode: 'fromSettings',
            onResetSettings: () => {
              this.params.onResetSettings();
            },
            onFinish: () => {
              this.popOptionsPath();
            }
          }
        })
      }
    } else if (name === 'language') {
      OptionsNavScaffold({
        title: $r('app.string.yt_section_language_region'),
        onBack: () => { this.popOptionsPath(); }
      }) {
          OptionsLanguageAndRegionPage({
            params: {
              appLangItems: this.params.appLangItems,
              contentLangItems: this.params.contentLangItems,
              contentCountryItems: this.params.contentCountryItems,
              themeColor: this.themePrimary,
              clickEffectEnabled: customAnimationUtil.isClickEffect(this.uiConfig),
              updateUiConfig: this.params.updateUiConfig,
              reloadHomeForSearchLocaleChange: this.params.reloadHomeForSearchLocaleChange,
              applyLanguageSelection: this.params.applyLanguageSelection,
              onTranslationServiceClick: () => { this.pushOptionsPath('translation_service'); }
            }
          })
      }
    } else if (name === 'translation_service') {
      OptionsNavScaffold({
        title: $r('app.string.yt_option_translation_service'),
        onBack: () => { this.popOptionsPath(); }
      }) {
        OptionsTranslationPage({
          params: {
            themeColor: this.themePrimary
          }
        })
      }
    } else if (name === 'ai_translate') {
      // [DISABLED] P3 AI 字幕设置页 destination（入口已禁用，本分支不可达；代码保留）：
      // OptionsNavScaffold({
      //   title: $r('app.string.yt_option_ai_subtitle'),
      //   onBack: () => { this.popOptionsPath(); }
      // }) {
      //   OptionsAiTranslatePage({
      //     params: {
      //       themeColor: this.themePrimary
      //     }
      //   })
      // }
    } else if (name === 'data_account') {
      OptionsNavScaffold({
        title: $r('app.string.yt_option_data_account'),
        onBack: () => { this.popOptionsPath(); }
      }) {
        OptionsDataAccountPage({
          params: {
            onLoginClick: () => { this.pushOptionsPath('webview_login'); },
            onDeviceQrLoginClick: () => { this.pushOptionsPath('device_qr_login'); },
            updateUiConfig: this.params.updateUiConfig,
            onHomeFeedStyleChanged: () => { this.params.refreshHomeAfterFeedStyleChange(); },
            onAuthChanged: () => { this.params.refreshHomeAfterAuthChange(); },
            onLoginSuccess: () => { this.params.handleLoginSuccess(); },
            onResetSettings: () => { this.params.onResetSettings(); },
            onClearAllData: () => { this.params.onClearAllData(); }
          }
        })
      }
    } else if (name === 'device_qr_login') {
      OptionsNavScaffold({
        title: $r('app.string.yt_device_qr_sign_in'),
        onBack: () => { this.popOptionsPath(); }
      }) {
        DeviceQrLoginPage({
          onSuccess: () => {
            this.params.handleLoginSuccess();
            this.webViewLoginBackHandler = null;
            this.popOptionsPath();
            try {
              this.getUIContext().getPromptAction().showToast({
                message: $r('app.string.yt_toast_login_success'),
                duration: 2000
              });
            } catch (_e) {
              // ignore
            }
          },
          onCancel: () => {
            this.popOptionsPath();
          }
        })
      }
    } else if (name === 'webview_login') {
      OptionsNavScaffold({
        title: $r('app.string.yt_google_web_sign_in_title'),
        onBack: () => {
          // WebView 内部可消费返回（页面栈回退）；消费不了才退出登录页
          if (this.webViewLoginBackHandler && this.webViewLoginBackHandler()) {
            return;
          }
          this.webViewLoginBackHandler = null;
          this.popOptionsPath();
        }
      }) {
        WebViewLoginPage({
          onSuccess: () => {
            this.params.handleLoginSuccess();
            this.popOptionsPath();
            try {
              this.getUIContext().getPromptAction().showToast({
                message: $r('app.string.yt_toast_login_success'),
                duration: 2000
              });
              logger.info('Login success toast shown');
            } catch (error) {
              logger.warn(`Login success toast failed: ${JSON.stringify(error)}`);
            }
          },
          onCancel: () => { this.popOptionsPath(); },
          onRegisterBackHandler: (handler: () => boolean) => {
            this.webViewLoginBackHandler = handler;
          }
        })
      }
    } else if (name === 'appearance') {
      OptionsNavScaffold({
        title: $r('app.string.yt_option_appearance'),
        onBack: () => { this.popOptionsPath(); }
      }) {
          OptionsAppearancePage({
            params: {
              themeColor: this.themePrimary,
              applyDarkModeSelection: this.params.applyDarkModeSelection,
              updateUiConfig: this.params.updateUiConfig,
              refreshHomeFeed: this.params.refreshHomeAfterFeedStyleChange
            }
          })
      }
    } else if (name === 'network') {
      OptionsNavScaffold({
        title: $r('app.string.yt_option_network'),
        onBack: () => { this.popOptionsPath(); }
      }) {
        OptionsNetworkPage({
          params: {
            themeColor: this.themePrimary,
            onConfigChanged: (cfg: NetworkProxyConfig) => {
              AppStorage.setOrCreate('networkProxyConfig', cfg);
            }
          }
        })
      }
    } else if (name === 'log_page') {
      OptionsNavScaffold({
        title: $r('app.string.yt_log_title'),
        onBack: () => { this.popOptionsPath(); }
      }) {
        LogPage({
          onBack: () => { this.popOptionsPath(); }
        })
      }
    } else if (name === 'update_page') {
      OptionsNavScaffold({
        title: $r('app.string.yt_update_page_title'),
        onBack: () => { this.popOptionsPath(); }
      }) {
        OptionsUpdatePage({
          params: {
            updateUiConfig: this.params.updateUiConfig
          }
        })
      }
    } else if (name === 'about_page') {
      OptionsNavScaffold({
        title: $r('app.string.yt_option_about'),
        onBack: () => { this.popOptionsPath(); }
      }) {
        AboutPage({
          onNavigate: (subPage: string) => { this.pushOptionsPath(subPage); }
        })
      }
    } else if (name === 'about_open_source') {
      OptionsNavScaffold({
        title: $r('app.string.yt_about_open_source'),
        onBack: () => { this.popOptionsPath(); }
      }) {
        OpenSourcePage()
      }
    } else if (name === 'about_ai_models') {
      OptionsNavScaffold({
        title: $r('app.string.yt_about_ai_models'),
        onBack: () => { this.popOptionsPath(); }
      }) {
        AiModelsPage()
      }
    } else if (name === 'about_changelog') {
      OptionsNavScaffold({
        title: $r('app.string.yt_about_changelog'),
        onBack: () => { this.popOptionsPath(); }
      }) {
        ChangelogPage()
      }
    } else if (name === 'experimental') {
      OptionsNavScaffold({
        title: $r('app.string.yt_exp_title'),
        onBack: () => { this.popOptionsPath(); }
      }) {
        OptionsExperimentalPage({
          params: {
            onNavigate: (subPage: string) => { this.pushOptionsPath(subPage); },
            updateConfig: this.params.updateExperimentalConfig
          }
        })
      }
    } else if (name === 'experimental_sponsorblock') {
      OptionsNavScaffold({
        title: $r('app.string.yt_exp_sb_title'),
        onBack: () => { this.popOptionsPath(); }
      }) {
        OptionsSponsorBlockPage({
          params: {
            updateConfig: this.params.updateExperimentalConfig
          }
        })
      }
    } else if (name === 'experimental_dearrow') {
      OptionsNavScaffold({
        title: $r('app.string.yt_exp_da_title'),
        onBack: () => { this.popOptionsPath(); }
      }) {
        OptionsDeArrowPage({
          params: {
            updateConfig: this.params.updateExperimentalConfig
          }
        })
      }
    } else if (name === 'experimental_ailist') {
      OptionsNavScaffold({
        title: $r('app.string.yt_exp_ai_title'),
        onBack: () => { this.popOptionsPath(); }
      }) {
        OptionsAiListPage({
          params: {
            updateConfig: this.params.updateExperimentalConfig
          }
        })
      }
    } else if (name === 'experimental_heatmap') {
      OptionsNavScaffold({
        title: $r('app.string.yt_exp_hm_title'),
        onBack: () => { this.popOptionsPath(); }
      }) {
        OptionsHeatmapPage({
          params: {
            updateConfig: this.params.updateExperimentalConfig
          }
        })
      }
    } else if (name === 'playback') {
      OptionsNavScaffold({
        title: $r('app.string.yt_section_playback'),
        onBack: () => { this.popOptionsPath(); }
      }) {
          OptionsPlaybackPage({
            params: {
              themeColor: this.themePrimary,
              clickEffectEnabled: customAnimationUtil.isClickEffect(this.uiConfig),
              updatePlaybackConfig: this.params.updatePlaybackConfig,
              updateUiConfig: this.params.updateUiConfig,
              getQualityDisplay: this.getQualityDisplay.bind(this),
              onPlayerClientChanged: this.params.onPlayerClientChanged
            }
          })
      }
    } else if (name === 'gesture_control') {
      OptionsNavScaffold({
        title: $r('app.string.yt_playback_gestures'),
        onBack: () => { this.popOptionsPath(); }
      }) {
          OptionsGestureControlPage({
            params: {
              themeColor: this.themePrimary,
              clickEffectEnabled: customAnimationUtil.isClickEffect(this.uiConfig),
              updatePlaybackConfig: this.params.updatePlaybackConfig,
              updateUiConfig: this.params.updateUiConfig
            }
          })
      }
    } else if (name === 'subtitle') {
      OptionsNavScaffold({
        title: $r('app.string.yt_player_subtitles'),
        onBack: () => { this.popOptionsPath(); }
      }) {
          OptionsSubtitlePage({
            params: {
              themeColor: this.themePrimary,
              clickEffectEnabled: customAnimationUtil.isClickEffect(this.uiConfig),
              appLangItems: this.params.appLangItems,
              updatePlaybackConfig: this.params.updatePlaybackConfig,
              updateUiConfig: this.params.updateUiConfig
            }
          })
      }
    } else if (name === 'performance') {
      OptionsNavScaffold({
        title: $r('app.string.yt_playback_buffer_network'),
        onBack: () => { this.popOptionsPath(); }
      }) {
          OptionsPerformancePage({
            params: {
              themeColor: this.themePrimary,
              clickEffectEnabled: customAnimationUtil.isClickEffect(this.uiConfig),
              updatePlaybackConfig: this.params.updatePlaybackConfig
            }
          })
      }
    }
  }
}

/**
 * Options 子页通用脚手架：HdsNavDestination + MINI 标题栏 + 返回处理。
 * OptionsPageMap 的各子页只提供标题、onBack 和正文（@BuilderParam content）。
 */
@Component
struct OptionsNavScaffold {
  @Prop title: Resource = $r('app.string.yt_option_title');
  /** 标题栏返回键与系统返回手势共用此回调 */
  onBack: () => void = () => {};
  @BuilderParam content: () => void = this.defaultContent;

  @Builder
  defaultContent() {
  }

  build() {
    HdsNavDestination() {
      this.content()
    }
    .titleMode(HdsNavDestinationTitleMode.MODAL)
    .titleBar(buildSheetTitleBar({
      title: this.title,
      materialEffect: MaterialUtil.getSystemMaterialEffect(),
      onBack: () => {
        this.onBack();
      }
    }))
    .backgroundColor($r('sys.color.background_secondary'))
    .onBackPressed(() => {
      this.onBack();
      return true;
    })
  }
}
