import { loginComponentManager, LoginWithHuaweiIDButton } from '@kit.AccountKit';
import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { AccountService, HuaweiAccountInfo } from '../services/AccountService';

/**
 * 首次使用引导内容（三页，Swiper 承载：左右滑动 + 两侧圆形前进/后退箭头切换，仿官方邀请测样式）：
 * - 页1 使用介绍：标题 + 4 条「圆点 + 标题 + 说明」要点行（密钥/离线翻译/插件/云备份）+ 费用声明；
 * - 页2 华为账号登录：默认头像 + 官方红色登录按钮（复用 AccountService.completeLogin）；
 *   已登录态（进入引导前已登录）显示头像昵称 + 退出登录按钮（二次确认后 AccountService.logout）；
 *   登录/退出成功后自动翻到页3（不在本页原地切换按钮分支——真机实测登录后原地重排会冻结面板交互）；
 * - 页3 进入应用：应用图标 + 应用名 +「进入鸿译」按钮。
 * 展示时机由 Index 控制（隐私政策已同意 + 「已展示」标记未写入）；手机走 bindSheet（系统右上角×、
 * 下滑关闭），平板走 FirstUseGuideDialog 居中大卡片（自绘×、点蒙层关闭）。
 */

/** 引导页序号 */
const PAGE_INTRO = 0;
const PAGE_ACCOUNT = 1;
const PAGE_WELCOME = 2;

@Component
export struct FirstUseGuideSheet {
  /** 请求关闭引导（页3「进入鸿译」；下滑/×关闭走容器默认行为，不经此回调） */
  onClose: () => void = (): void => {
  };
  /** 底部手势条避让高度（手机 bindSheet 容器传 navBarH；平板 dialog 容器传 0） */
  @Prop bottomSafePad: number = 0;
  /** 当前页（由 Swiper onChange 回写，驱动指示点与两侧箭头显隐） */
  @State page: number = PAGE_INTRO;
  /** 账号信息（null = 未登录） */
  @State account: HuaweiAccountInfo | null = null;
  /** 用户头像网络图加载失败时回退默认头像 */
  @State avatarLoadFailed: boolean = false;
  /** 登录/登出进行中（防重复点击） */
  @State busy: boolean = false;
  /** 账号状态广播：登录/登出后刷新账号展示 */
  @StorageProp('account_state_version') @Watch('reloadAccount') accountVersion: number = 0;

  private swiperController: SwiperController = new SwiperController();

  controller: loginComponentManager.LoginWithHuaweiIDButtonController =
    new loginComponentManager.LoginWithHuaweiIDButtonController()
      // 引导内无协议勾选框：协议确认在华为授权页内完成，这里直接放行按钮
      .setAgreementStatus(loginComponentManager.AgreementStatus.ACCEPTED)
      .onClickLoginWithHuaweiIDButton((error: BusinessError, response: loginComponentManager.HuaweiIDCredential) => {
        if (error) {
          this.toast(AccountService.humanize(error).message);
          return;
        }
        if (response) {
          this.completeLogin();
        }
      });

  aboutToAppear(): void {
    this.reloadAccount();
  }

  private reloadAccount(): void {
    this.account = AccountService.storedInfo(getContext(this) as common.UIAbilityContext);
    this.avatarLoadFailed = false;
  }

  private toast(msg: string): void {
    this.getUIContext().getPromptAction().showToast({ message: msg });
  }

  private async completeLogin(): Promise<void> {
    if (this.busy) {
      return;
    }
    this.busy = true;
    try {
      const ctx = getContext(this) as common.UIAbilityContext;
      await AccountService.completeLogin(ctx);
      this.reloadAccount();
      this.toast('已登录，正在进入应用…');
      // 稍候再翻页：让账号授权流程彻底收尾，避免引导面板交互冻结（真机实测）
      setTimeout((): void => {
        this.swiperController.changeIndex(PAGE_WELCOME, true);
      }, 600);
    } catch (e) {
      this.toast(AccountService.humanize(e).message);
    } finally {
      this.busy = false;
    }
  }

  /** 退出登录（二次确认后），成功后与登录一致自动翻到页3 */
  private confirmLogout(): void {
    if (this.busy) {
      return;
    }
    this.getUIContext().showAlertDialog({
      title: '解除华为账号授权',
      message: '将删除本机保存的账号信息（昵称、匿名标识），并取消华为账号授权。翻译功能与历史记录不受影响。',
      autoCancel: true,
      alignment: DialogAlignment.Center,
      primaryButton: {
        value: '取消',
        fontColor: $r('app.color.font_secondary'),
        action: (): void => {
        }
      },
      secondaryButton: {
        value: '解除授权',
        fontColor: $r('app.color.warning'),
        action: (): void => {
          this.doLogout();
        }
      }
    });
  }

  private async doLogout(): Promise<void> {
    if (this.busy) {
      return;
    }
    this.busy = true;
    try {
      const ctx = getContext(this) as common.UIAbilityContext;
      await AccountService.logout(ctx);
      this.reloadAccount();
      this.toast('已退出登录');
      setTimeout((): void => {
        this.swiperController.changeIndex(PAGE_WELCOME, true);
      }, 600);
    } catch (e) {
      this.toast(AccountService.humanize(e).message);
    } finally {
      this.busy = false;
    }
  }

  private avatarSrc(): string | Resource {
    const acc = this.account;
    if (acc !== null && acc.avatarUri.length > 0 && !this.avatarLoadFailed) {
      return acc.avatarUri;
    }
    return $r('app.media.ic_account_default');
  }

  /**
   * 两侧前进/后退箭头：实心圆 + 加粗 chevron（Stack 居中保证不偏）。
   * ⚠️ 显隐必须在 builder 内直读 this.page——@Builder 按值传参（含 this.page 计算结果）
   * 在状态变化后不会重渲染，箭头会永远停留在首页初始态（后退恒隐、前进恒显，真机实测）。
   * visible=false 时透明且禁点（恒挂载，翻页后无出现延迟）。
   */
  @Builder
  navArrow(forward: boolean) {
    Stack() {
      Circle()
        .width(52)
        .height(52)
        .fill($r('app.color.bg_container'))
        .stroke($r('app.color.divider'))
        .strokeWidth(0.8)
      SymbolGlyph(forward ? $r('sys.symbol.chevron_right') : $r('sys.symbol.chevron_left'))
        .fontSize(24)
        .fontWeight(FontWeight.Bold)
        .fontColor([$r('app.color.font_primary')])
    }
    .width(56)
    .height(56)
    .opacity((forward ? this.page < PAGE_WELCOME : this.page > PAGE_INTRO) ? 1 : 0)
    .enabled(forward ? this.page < PAGE_WELCOME : this.page > PAGE_INTRO)
    .onClick(() => {
      if (forward) {
        this.swiperController.showNext();
      } else {
        this.swiperController.showPrevious();
      }
    })
  }

  /** 页1 · 使用介绍（圆点要点行，替代整段文字排版） */
  @Builder
  featureRow(title: string, desc: string) {
    Row({ space: 10 }) {
      Circle()
        .width(6)
        .height(6)
        .fill($r('app.color.brand'))
        .margin({ top: 7 })
      Column({ space: 3 }) {
        Text(title)
          .fontSize(15)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.font_primary'))
        Text(desc)
          .fontSize(12)
          .lineHeight(17)
          .fontColor($r('app.color.font_tertiary'))
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)
    }
    .width('100%')
    .alignItems(VerticalAlign.Top)
  }

  @Builder
  introPage() {
    Column({ space: 20 }) {
      Blank().height(28)

      Column({ space: 6 }) {
        Text('欢迎使用鸿译')
          .fontSize(24)
          .fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.font_primary'))
        Text('多引擎聚合翻译')
          .fontSize(13)
          .fontColor($r('app.color.font_tertiary'))
      }
      .alignItems(HorizontalAlign.Center)

      Scroll() {
        Column({ space: 18 }) {
          this.featureRow('添加服务商并填入密钥', '翻译、语音合成、文字识别随心组合，密钥仅保存在本机')
          this.featureRow('下载离线翻译包', '无网络也能翻译，译文不出设备')
          this.featureRow('安装翻译插件', '即刻扩展更多引擎')
          this.featureRow('备份至华为云空间', '换机迁移更方便')
          Text('各项服务商产生的费用与本软件无关。')
            .fontSize(11)
            .fontColor($r('app.color.font_tertiary'))
            .width('100%')
        }
        .alignItems(HorizontalAlign.Start)
        .width('100%')
        .padding({ top: 8 })
      }
      .layoutWeight(1)
      .scrollBar(BarState.Auto)
      .align(Alignment.TopStart)

      Blank().height(4)
    }
    .width('100%')
    .height('100%')
    .padding({ left: 28, right: 28 })
  }

  /** 页2 · 华为账号登录（默认头像 + 登录/退出按钮，登录/退出成功自动翻页3） */
  @Builder
  accountPage() {
    Column() {
      Column({ space: 14 }) {
        Blank()

        Image(this.avatarSrc())
          .width(104)
          .height(104)
          .borderRadius(52)
          .objectFit(ImageFit.Cover)
          .backgroundColor($r('app.color.bg_container'))
          .onError(() => {
            this.avatarLoadFailed = true;
          })

        Column({ space: 6 }) {
          Text(this.account !== null && this.account.nickName.length > 0 ? this.account.nickName : '登录账号')
            .fontSize(21)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.font_primary'))
          Text(this.account !== null ? '已登录华为账号' : '体验更多功能')
            .fontSize(14)
            .fontColor($r('app.color.font_tertiary'))
        }
        .alignItems(HorizontalAlign.Center)

        Text(this.account !== null
          ? '登录后可使用译文朗读与云空间备份；退出后相关功能不可用，翻译不受影响。'
          : '登录华为账号后可使用「译文朗读」（实名合规要求），并支持「备份至华为云空间」。账号信息仅存本机。')
          .fontSize(12)
          .lineHeight(18)
          .fontColor($r('app.color.font_tertiary'))
          .textAlign(TextAlign.Center)
          .width('88%')
          .constraintSize({ maxWidth: 360 })

        Blank()

        if (this.account === null) {
          LoginWithHuaweiIDButton({
            params: {
              style: loginComponentManager.Style.BUTTON_RED,
              extraStyle: {
                buttonStyle: new loginComponentManager.ButtonStyle().loadingStyle({ show: true })
              },
              borderRadius: 24,
              loginType: loginComponentManager.LoginType.ID,
              supportDarkMode: true
            },
            controller: this.controller
          })
            .height(44)
            .width('88%')
            .constraintSize({ maxWidth: 360 })
        } else {
          Button('退出华为账号登录')
            .fontSize(14)
            .fontColor($r('app.color.warning'))
            .backgroundColor($r('app.color.card_bg'))
            .border({ width: 0.8, color: $r('app.color.divider') })
            .borderRadius(22)
            .height(44)
            .width('88%')
            .constraintSize({ maxWidth: 360 })
            .enabled(!this.busy)
            .onClick(() => {
              this.confirmLogout();
            })
        }
      }
      .width('100%')
      .height('100%')
      .justifyContent(FlexAlign.Center)

      Blank().height(4)
    }
    .width('100%')
    .height('100%')
    .padding({ left: 28, right: 28 })
  }

  /** 页3 · 进入应用（应用图标 + 应用名 + 进入按钮） */
  @Builder
  welcomePage() {
    Column() {
      Column({ space: 14 }) {
        Blank()

        Image($r('app.media.start_icon'))
          .width(104)
          .height(104)

        Text('鸿译')
          .fontSize(26)
          .fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.font_primary'))
        Text('TransHarmony · 多引擎聚合翻译')
          .fontSize(12)
          .fontColor($r('app.color.font_tertiary'))

        Blank()

        Button('进入鸿译')
          .fontSize(15)
          .fontColor(Color.White)
          .backgroundColor($r('app.color.brand'))
          .height(46)
          .width('88%')
          .constraintSize({ maxWidth: 360 })
          .borderRadius(23)
          .onClick(() => {
            this.onClose();
          })
      }
      .width('100%')
      .height('100%')
      .justifyContent(FlexAlign.Center)

      Blank().height(4)
    }
    .width('100%')
    .height('100%')
    .padding({ left: 28, right: 28 })
  }

  build() {
    Column({ space: 12 }) {
      Stack({ alignContent: Alignment.Center }) {
        Swiper(this.swiperController) {
          this.introPage()
          this.accountPage()
          this.welcomePage()
        }
        .index(0)
        .loop(false)
        .indicator(false)
        .duration(300)
        .onChange((idx: number) => {
          this.page = idx;
        })
        .width('100%')
        .height('100%')

        // 两侧箭头：恒挂载（切 opacity/enabled 而非增删节点，翻页后无出现延迟）；
        // 显隐在 navArrow 内直读 this.page（@Builder 按值传参不响应状态变化）；
        // 外层行自身 hitTest None（不挡 Swiper 滑动），仅箭头可点
        Row() {
          this.navArrow(false)
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.Start)
        .alignItems(VerticalAlign.Center)
        .padding({ left: 20 })
        .hitTestBehavior(HitTestMode.None)

        Row() {
          this.navArrow(true)
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.End)
        .alignItems(VerticalAlign.Center)
        .padding({ right: 20 })
        .hitTestBehavior(HitTestMode.None)
      }
      .layoutWeight(1)
      .width('100%')

      this.dots()
    }
    .width('100%')
    .height('100%')
    .padding({ bottom: this.bottomSafePad + 12 })
  }

  @Builder
  dots() {
    Row({ space: 6 }) {
      Row()
        .width(this.page === PAGE_INTRO ? 18 : 6)
        .height(6)
        .borderRadius(3)
        .backgroundColor(this.page === PAGE_INTRO ? $r('app.color.brand') : $r('app.color.font_fourth'))
      Row()
        .width(this.page === PAGE_ACCOUNT ? 18 : 6)
        .height(6)
        .borderRadius(3)
        .backgroundColor(this.page === PAGE_ACCOUNT ? $r('app.color.brand') : $r('app.color.font_fourth'))
      Row()
        .width(this.page === PAGE_WELCOME ? 18 : 6)
        .height(6)
        .borderRadius(3)
        .backgroundColor(this.page === PAGE_WELCOME ? $r('app.color.brand') : $r('app.color.font_fourth'))
    }
    .justifyContent(FlexAlign.Center)
    .width('100%')
  }
}

/**
 * 平板（≥600vp）引导容器：居中大卡片 CustomDialog（bindSheet POPUP 尺寸不可控的替代）。
 * 尺寸约 52% 屏宽（钳制 460–720vp）× 82% 屏高，圆角 32；右上角自绘×，点蒙层/返回键关闭；
 * 关闭时经 aboutToDisappear 统一回写「已展示」标记（onClosed 回调由 Index 提供）。
 */
@CustomDialog
export struct FirstUseGuideDialog {
  controller?: CustomDialogController;
  /** 对话框关闭（任意方式）后的收尾回调：Index 写「已展示」标记 */
  onClosed: () => void = (): void => {
  };
  @StorageProp('ux_winW') winW: number = 0;

  aboutToDisappear(): void {
    this.onClosed();
  }

  /** 卡片宽度：约 60% 屏宽（竖屏平板不至于窄长），钳制 480–640vp */
  private cardWidth(): number {
    const w = this.winW * 0.6;
    return Math.min(640, Math.max(480, Math.round(w)));
  }

  build() {
    Column() {
      Stack({ alignContent: Alignment.TopEnd }) {
        FirstUseGuideSheet({
          onClose: (): void => {
            this.controller?.close();
          },
          bottomSafePad: 0
        })
          .width('100%')
          .height('100%')

        Row() {
          SymbolGlyph($r('sys.symbol.xmark'))
            .fontSize(18)
            .fontColor([$r('app.color.font_primary')])
        }
        .width(36)
        .height(36)
        .borderRadius(18)
        .backgroundColor($r('app.color.bg_container'))
        .border({ width: 0.8, color: $r('app.color.divider') })
        .justifyContent(FlexAlign.Center)
        .margin({ top: 12, right: 12 })
        .onClick(() => {
          this.controller?.close();
        })
      }
      .width('100%')
      .height('100%')
    }
    .width(this.cardWidth())
    .height('70%')
    .borderRadius(32)
    .backgroundColor($r('app.color.card_bg'))
    .clip(true)
  }
}
