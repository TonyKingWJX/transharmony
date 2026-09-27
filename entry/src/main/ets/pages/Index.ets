/**
 * 首页：官方 Navigation 容器承载路由，首页内容为 Stack 悬浮胶囊页签。
 * 页签对齐鸿蒙官方设计规范（design-guides「底部页签·悬浮式」）：
 * 胶囊容器 248×56vp（3 页签固定宽）、沉浸光感模糊材质、页签文字 2 字、
 * 未选中置灰弱化、底部避让系统手势导航条。
 * 三个子页常驻挂载（visibility 切换），保留各自的输入/滚动状态；
 * 二级页（翻译服务系列）通过 NavDestination 官方标题栏承载（自动返回箭头）。
 */

import { TranslatePageContent } from './TranslatePage';
import { VoiceTranslatePageContent } from './VoiceTranslatePage';
import { HistoryPageContent } from './HistoryPage';
import { SettingsPageContent } from './SettingsPage';
import { ServicesPage } from './ServicesPage';
import { BuiltinServicesPage } from './BuiltinServicesPage';
import { OfflineTranslatePage } from './OfflineTranslatePage';
import { ServiceConfigPage } from './ServiceConfigPage';
import { PrivacyPage, AboutPage, FeedbackPage } from './AboutPage';
import { AccountPage } from './AccountPage';
import { DeveloperPage } from './DeveloperPage';
import { DevLogPage } from './DevLogPage';
import { ImageTranslatePage, ImageTransParam } from './ImageTranslatePage';
import { HistoryDetailPage, HistoryDetailParam } from './HistoryDetailPage';
import { PluginLabPage } from './PluginLabPage';
import { PluginServicesPage } from './PluginServicesPage';
import { PluginConfigPage } from './PluginConfigPage';
import { CloudServicesPage } from './CloudServicesPage';
import { HISTORY_VERSION_KEY } from '../services/HistoryStore';
import { settingsStore } from '../services/SettingsStore';
import { devLogStore } from '../services/DevLogStore';
import { FirstUseGuideSheet, FirstUseGuideDialog } from '../components/FirstUseGuideSheet';
import { privacyManager } from '@kit.AppGalleryKit';
import { commonEventManager, BusinessError } from '@kit.BasicServicesKit';

/** 首次使用引导版本：内容改版时 bump 可对老用户重展一次；卸载重装自然重置 */
const FIRST_USE_GUIDE_VERSION = '1';

/** 路由表：navDestination 要求 @Builder 函数引用（官方约束，不能用行内 lambda） */
@Builder
function PageMap(name: string, param: object) {
  if (name === 'ServicesPage') {
    ServicesPage()
  } else if (name === 'BuiltinServicesPage') {
    BuiltinServicesPage()
  } else if (name === 'OfflineTranslatePage') {
    OfflineTranslatePage()
  } else if (name === 'ServiceConfigPage') {
    ServiceConfigPage({
      serviceId: (param as Record<string, string>)['serviceId'],
      list: (param as Record<string, string>)['list'] ?? 'translate'
    })
  } else if (name === 'TtsServicesPage') {
    CloudServicesPage({ pageKind: 'tts' })
  } else if (name === 'OcrServicesPage') {
    CloudServicesPage({ pageKind: 'ocr' })
  } else if (name === 'AsrServicesPage') {
    CloudServicesPage({ pageKind: 'asr' })
  } else if (name === 'PrivacyPage') {
    PrivacyPage()
  } else if (name === 'AboutPage') {
    AboutPage()
  } else if (name === 'AccountPage') {
    AccountPage()
  } else if (name === 'FeedbackPage') {
    FeedbackPage()
  } else if (name === 'ImageTranslatePage') {
    ImageTranslatePage({ session: param as ImageTransParam })
  } else if (name === 'HistoryDetailPage') {
    HistoryDetailPage({ recordId: (param as HistoryDetailParam).id })
  } else if (name === 'PluginLabPage') {
    // 插件实验室调试页：入口已移入开发者模式页（关于页连点图标开启）
    PluginLabPage()
  } else if (name === 'DeveloperPage') {
    DeveloperPage()
  } else if (name === 'DevLogPage') {
    DevLogPage()
  } else if (name === 'PluginServicesPage') {
    PluginServicesPage()
  } else if (name === 'PluginConfigPage') {
    PluginConfigPage({
      pluginId: (param as Record<string, string>)['pluginId'],
      serviceId: (param as Record<string, string>)['serviceId'] ?? ''
    })
  }
}

@Entry
@Component
struct Index {
  @Provide('navPathStack') pathStack: NavPathStack = new NavPathStack();
  @State currentIndex: number = 0;
  /** 历史页多选/回收站子模式：隐藏底部胶囊页签与渐隐蒙版，返回键拦截退出子模式而非应用 */
  @State historySubmode: boolean = false;
  /** 返回键命令计数：onBackPress 拦截后递增，经 @Param 桥接给 V2 历史页（@Monitor 响应） */
  @State historyBackCmd: number = 0;
  /** 沉浸式避让高度（vp），由 Ux 写入 AppStorage */
  @StorageProp('ux_statusBarH') statusBarH: number = 0;
  @StorageProp('ux_navBarH') navBarH: number = 0;
  /** 窗口宽度（vp）：平板宽屏断点依据，Ux 写入 AppStorage */
  @StorageProp('ux_winW') winW: number = 0;
  /** 历史数据版本号：HistoryStore 每次写操作后 bump，桥接给 V2 历史页实时刷新 */
  @StorageProp(HISTORY_VERSION_KEY) historyVersion: number = 0;
  /** 首次使用引导半模态（隐私政策同意后首启展示一次） */
  @State guideShow: boolean = false;
  /** 隐私弹框签署结果公共事件订阅者（用户点「同意」时实时触发引导判定） */
  private guidePrivacySubscriber: commonEventManager.CommonEventSubscriber | null = null;
  /** 引导防重入（事件/查询多通道同时就绪时只开一次） */
  private guideOpening: boolean = false;
  /** 平板/宽屏（≥600vp）引导容器：居中大卡片对话框 */
  guideDialogController: CustomDialogController = new CustomDialogController({
    builder: FirstUseGuideDialog({
      onClosed: (): void => {
        this.onGuideClosed();
      }
    }),
    customStyle: true,
    alignment: DialogAlignment.Center,
    autoCancel: true
  });

  /** 页签图标：选中态用 fill 变体（官方底部页签规范） */
  private readonly TAB_ICONS: [Resource, Resource][] = [
    [$r('sys.symbol.house'), $r('sys.symbol.house_fill')],
    [$r('sys.symbol.mic'), $r('sys.symbol.mic_fill')],
    [$r('sys.symbol.clock'), $r('sys.symbol.clock_fill')],
    [$r('sys.symbol.person_crop_circle_fill'), $r('sys.symbol.person_crop_circle_fill')]
  ];
  private readonly TAB_LABELS: string[] = ['翻译', '语音', '历史', '我的'];

  /** 系统返回键：历史页多选/回收站态时拦截，通知历史页退出子模式而非退出应用 */
  onBackPress(): boolean {
    if (this.historySubmode) {
      this.historyBackCmd = Date.now();
      return true;
    }
    return false;
  }

  aboutToAppear(): void {
    this.subscribePrivacyEvent();
    // 启动单次查询延后 3 秒：给系统托管弹窗留出呈现时间（过早查询与弹窗展示争抢服务，实测会偶发延迟弹窗）
    setTimeout((): void => {
      this.tryShowFirstUseGuide();
    }, 3000);
  }

  /**
   * 官方页面回调：每次页面显示（含应用从后台切回）补查一次引导判定，
   * 覆盖「同意隐私后切走再回来」与公共事件未送达的场景（官方 onPageShow，替代自造前台广播）。
   */
  onPageShow(): void {
    this.tryShowFirstUseGuide();
  }

  aboutToDisappear(): void {
    if (this.guidePrivacySubscriber !== null) {
      try {
        commonEventManager.unsubscribe(this.guidePrivacySubscriber);
      } catch (e) {
        // 进程退出场景，忽略解订异常
      }
      this.guidePrivacySubscriber = null;
    }
  }

  /** 订阅隐私弹框签署结果公共事件（应用市场在用户点「同意」时发送，resultType=1 已同意） */
  private subscribePrivacyEvent(): void {
    const info: commonEventManager.CommonEventSubscribeInfo = {
      events: ['usual.event.PRIVACY_STATE_CHANGED']
    };
    commonEventManager.createSubscriber(info).then((sub: commonEventManager.CommonEventSubscriber) => {
      this.guidePrivacySubscriber = sub;
      devLogStore.append('info', 'guide', '隐私事件订阅成功');
      commonEventManager.subscribe(sub, (err, data) => {
        if (err) {
          devLogStore.append('warn', 'guide', '隐私事件回调异常(' + err.code + ')');
          return;
        }
        // 事件数据位置兼容：官方示例走 data.data JSON，兜底 parameters（部分系统事件走 parameters）
        let resultType = NaN;
        let source = '';
        try {
          const payload = JSON.parse(data?.data ?? '{}') as Record<string, Object>;
          resultType = Number(payload['resultType']);
          if (!Number.isNaN(resultType)) {
            source = 'data';
          }
        } catch (e) {
          // data 非JSON时走 parameters
        }
        if (Number.isNaN(resultType)) {
          try {
            const params = data?.parameters as Record<string, Object>;
            resultType = Number(params?.['resultType']);
            source = 'parameters';
          } catch (e) {
            return;
          }
        }
        devLogStore.append('info', 'guide', '收到隐私事件：resultType=' + resultType + ' 来源=' + source);
        if (resultType === 1) {
          // 稍候再弹：等托管弹窗收尾动画走完，避免引导与弹窗 dismissal 叠加（真机实测叠加会冻结交互）
          setTimeout((): void => {
            this.showGuide();
          }, 800);
        }
      });
    }).catch((e: BusinessError): void => {
      devLogStore.append('warn', 'guide', '隐私事件订阅失败(' + e.code + ')：' + (e.message ?? ''));
    });
  }

  /**
   * 隐私政策是否已同意：全部协议 FULL_MODE_AGREED。
   * ⚠️ 空列表 ≠ 已同意：托管服务在弹窗流程完成前可能返回空列表（签署记录尚未注册），
   * 此前把空列表当"无隐私门槛"导致引导抢在隐私弹窗之前弹出——空列表必须视为未同意。
   */
  private privacyAgreed(): boolean {
    const results: privacyManager.AppPrivacyResult[] = privacyManager.getAppPrivacyResult();
    if (results.length === 0) {
      return false;
    }
    for (const r of results) {
      if (r.result !== privacyManager.AppPrivacyResultType.FULL_MODE_AGREED) {
        return false;
      }
    }
    return true;
  }

  /** 隐私签署状态原文（诊断日志用：size + 各协议 result 值，异常带错误码） */
  private privacyStateText(): string {
    try {
      const results: privacyManager.AppPrivacyResult[] = privacyManager.getAppPrivacyResult();
      if (results.length === 0) {
        return 'size=0(签署记录未注册)';
      }
      let text = 'size=' + results.length;
      for (const r of results) {
        text += ' result=' + r.result;
      }
      return text;
    } catch (e) {
      const be = e as BusinessError;
      return '异常(' + be.code + '):' + (be.message ?? '');
    }
  }

  /** 按屏宽分端展示：平板/宽屏走居中大卡片对话框，手机走 bindSheet 半模态（防重入） */
  private showGuide(): void {
    if (this.guideOpening) {
      return;
    }
    this.guideOpening = true;
    devLogStore.append('info', 'guide', '展示引导：容器=' + (this.winW >= 600 ? '平板对话框' : '手机半模态'));
    if (this.winW >= 600) {
      this.guideDialogController.open();
    } else {
      this.guideShow = true;
    }
  }

  /** 手机半模态关闭收口（平板走 FirstUseGuideDialog.onClosed） */
  private onGuideClosed(): void {
    settingsStore.setFirstUseGuideShown(FIRST_USE_GUIDE_VERSION);
    devLogStore.append('info', 'guide', '引导关闭 → 写「已展示」标记');
  }

  /**
   * 首启引导判定（「已展示」标记未写入时）：启动/回显时单次查询隐私签署状态——已同意立即弹；
   * 未同意不轮询不重试（回归官方文档做法），等托管弹窗的
   * `usual.event.PRIVACY_STATE_CHANGED` 公共事件或 onPageShow 回切补查触发本判定。
   */
  private tryShowFirstUseGuide(): void {
    if (this.guideOpening) {
      return;
    }
    const shown = settingsStore.getFirstUseGuideShown();
    if (shown === FIRST_USE_GUIDE_VERSION) {
      return;
    }
    try {
      if (this.privacyAgreed()) {
        devLogStore.append('info', 'guide', '判定：已同意 → 弹引导 [' + this.privacyStateText() + ']');
        this.showGuide();
      } else {
        devLogStore.append('info', 'guide', '判定：未同意 → 等隐私事件/回切补查 [' + this.privacyStateText() + ']');
      }
    } catch (e) {
      const be = e as BusinessError;
      devLogStore.append('warn', 'guide', '隐私查询异常(' + be.code + ')：' + (be.message ?? '') + ' → 等隐私事件');
    }
  }

  /** 首次使用引导半模态内容（bindSheet builder：三页引导，见 FirstUseGuideSheet） */
  @Builder
  guideSheetBuilder() {
    FirstUseGuideSheet({
      onClose: (): void => {
        this.guideShow = false;
      },
      bottomSafePad: this.navBarH
    })
  }

  @Builder
  tabItem(index: number) {
    Column({ space: 3 }) {
      SymbolGlyph(this.TAB_ICONS[index][this.currentIndex === index ? 1 : 0])
        .fontSize(21)
        .fontColor([this.currentIndex === index ? $r('app.color.brand') : $r('app.color.font_tertiary')])
      Text(this.TAB_LABELS[index])
        .fontSize(10)
        .letterSpacing(1)
        .fontWeight(this.currentIndex === index ? FontWeight.Medium : FontWeight.Normal)
        .fontColor(this.currentIndex === index ? $r('app.color.brand') : $r('app.color.font_tertiary'))
    }
    .width(64)
    .height(56)
    .justifyContent(FlexAlign.Center)
    .onClick(() => {
      // 页签切换：官方底部页签内容区为无动画即切。整页转场（含位移/透明度）
      // 在真机上均出现抽搐/角落飞入，改为一刀切：不做任何页面级过渡。
      this.currentIndex = index;
    })
  }

  build() {
    Navigation(this.pathStack) {
      Stack({ alignContent: Alignment.Bottom }) {
        // 内容层：三个子页常驻，visibility 切换保状态。
        // 翻译页不在包裹层做状态栏避让（padding 会把蒙层边界推离避让区，
        // 导致面板蒙层 expandSafeArea 失效、状态栏露出亮带），由页内 header 自行避让。
        Column() {
          TranslatePageContent({ currentIndex: this.currentIndex })
        }
        .width('100%')
        .height('100%')
        .visibility(this.currentIndex === 0 ? Visibility.Visible : Visibility.None)

        Column() {
          VoiceTranslatePageContent({ currentIndex: this.currentIndex })
        }
        .width('100%')
        .height('100%')
        .visibility(this.currentIndex === 1 ? Visibility.Visible : Visibility.None)

        Column() {
          HistoryPageContent({
            currentIndex: this.currentIndex,
            navBarH: this.navBarH,
            winW: this.winW,
            historyVersion: this.historyVersion,
            onOpenDetail: (id: number): void => {
              this.pathStack.pushPath({ name: 'HistoryDetailPage', param: { id: id } as HistoryDetailParam });
            },
            onSubmodeChange: (active: boolean): void => {
              this.historySubmode = active;
            },
            backCmd: this.historyBackCmd
          })
        }
        .width('100%')
        .height('100%')
        .padding({ top: this.statusBarH })
        .visibility(this.currentIndex === 2 ? Visibility.Visible : Visibility.None)

        Column() {
          SettingsPageContent({ currentIndex: this.currentIndex })
        }
        .width('100%')
        .height('100%')
        .padding({ top: this.statusBarH })
        .visibility(this.currentIndex === 3 ? Visibility.Visible : Visibility.None)

        // 底部渐隐蒙版：透明 → 页面底色。列表内容滚入胶囊区域时自然淡出，
        // 避免被不透明胶囊「生硬切割」。高度对齐官方规范（design-guides「底部页签」：
        // 渐变层顶边较页签最顶边高 16vp）＝ 56 胶囊 + 12 边距 + 导航条 + 16；
        // 此前写死 180，静止时最后一张卡片会被整张罩进渐变区。
        // 渐变起点是全透明，空内容时该层不可见。
        // 写法注意：Column 内必须有真实子节点且高度用固定值（Blank+layoutWeight
        // 在无约束容器里高度塌陷，之前蒙版因此没有渲染出来）。
        // 各滚动容器底部 padding 需 ≥ 本层高度（见 HistoryPage / TranslatePage）。
        Column() {
          Row()
            .width('100%')
            .height(1)
        }
        .width('100%')
        .height(84 + this.navBarH)
        .align(Alignment.Bottom)
        .linearGradient({
          angle: 180,
          colors: [
            [$r('app.color.fade_from'), 0.0],
            [$r('app.color.bg_page'), 1.0]
          ]
        })
        .hitTestBehavior(HitTestMode.None)
        // 历史页多选/回收站态：隐藏蒙版，把列表空间全部让出来
        .visibility(this.historySubmode ? Visibility.None : Visibility.Visible)

        // 悬浮胶囊页签：4 页签，紧凑规格（每项 64vp + 8 边距 = 264vp，热区远高于 40vp 底线）
        Row() {
          this.tabItem(0)
          this.tabItem(1)
          this.tabItem(2)
          this.tabItem(3)
        }
        .width(264)
        .height(56)
        .borderRadius(28)
        .backgroundColor($r('app.color.card_bg'))
        .border({ width: 0.8, color: $r('app.color.divider') })
        .shadow({ radius: 24, color: 'rgba(0,0,0,0.14)', offsetY: 6 })
        .margin({ bottom: this.navBarH + 12 })
        .clip(true)
        // 历史页多选/回收站态：隐藏胶囊页签（返回键退出子模式，见 onBackPress）
        .visibility(this.historySubmode ? Visibility.None : Visibility.Visible)
      }
      .width('100%')
      .height('100%')
      .backgroundColor($r('app.color.bg_page'))
    }
    .navDestination(PageMap)
    .hideTitleBar(true)
    .mode(NavigationMode.Stack)
    .backgroundColor($r('app.color.bg_page'))
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
    .width('100%')
    .height('100%')
    // 首次使用引导：高度默认 LARGE（几乎全屏=半模态最高档）；showClose 默认 true（右上角系统×）；
    // 圆角/拖拽条/下滑关闭为官方默认。preferType POPUP：手机底部弹出、平板自动居中（官方折叠屏最佳实践）。
    // $$ 双向绑定必须保留：下滑/×关闭时系统回写 guideShow=false，否则状态残留下次弹不出来。
    .bindSheet($$this.guideShow, this.guideSheetBuilder(), {
      height: SheetSize.LARGE,
      preferType: SheetType.POPUP,
      backgroundColor: $r('app.color.card_bg'),
      // 任意方式关闭（下滑/×/进入鸿译）统一写「已展示」标记，保证只弹一次
      onDisappear: (): void => {
        this.onGuideClosed();
      }
    })
  }
}
