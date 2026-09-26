/**
 * 「账号」二级页（NavDestination，自定义标题栏 + 手动避让状态栏）：
 *  - 未登录：说明文字（朗读功能的实名要求 / 隐私边界）+ 协议勾选 + 官方红色登录按钮；
 *  - 已登录：头像昵称 + 隐私说明 + 解除授权（删除本机数据并取消华为侧授权）。
 * 登录走官方 LoginWithHuaweiIDButton（BUTTON_RED 样式，符合华为账号登录视觉规范），
 * 按钮回调后由 AccountService.completeLogin 静默补全用户字段。
 */

import { loginComponentManager, LoginWithHuaweiIDButton } from '@kit.AccountKit';
import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { AccountService, HuaweiAccountInfo } from '../services/AccountService';
import { TtsGateError } from '../services/SpeechService';

/**
 * 朗读实名门槛统一处理：识别 speak() 抛出的 TtsGateError。
 * 首次（mode='prompt'）弹引导窗（取消=关闭；去登录=跳转账号页）；
 * 已提示过（mode='toast'）回调页面 toast「请登录已经实名的华为账号」。
 * 返回 true 表示该错误已被门槛逻辑处理，页面无需再走原有错误提示。
 */
export function handleTtsGateError(e: Object, onGoLogin: () => void,
  onToast: (msg: string) => void): boolean {
  if (!(e instanceof TtsGateError)) {
    return false;
  }
  const gate = e as TtsGateError;
  if (gate.mode === 'prompt') {
    AlertDialog.show({
      title: '需要实名认证',
      message: gate.message,
      primaryButton: {
        value: '取消',
        action: (): void => {
        }
      },
      secondaryButton: {
        value: '去登录',
        fontColor: '#0A59F7',
        action: (): void => {
          onGoLogin();
        }
      }
    });
  } else {
    onToast(gate.message);
  }
  return true;
}

const ERR_AGREEMENT_NOT_ACCEPTED = 1005300001; // 用户未同意协议

@Component
export struct AccountPage {
  @Consume('navPathStack') pathStack: NavPathStack;
  @StorageProp('ux_statusBarH') statusBarH: number = 0;
  /** 账号状态广播：登录/登出后刷新本页 */
  @StorageProp('account_state_version') @Watch('reloadAccount') accountVersion: number = 0;
  @State account: HuaweiAccountInfo | null = null;
  /** 用户头像网络图加载失败时回退默认头像 */
  @State avatarLoadFailed: boolean = false;
  @State agreementChecked: boolean = false;
  @State busy: boolean = false;

  controller: loginComponentManager.LoginWithHuaweiIDButtonController =
    new loginComponentManager.LoginWithHuaweiIDButtonController()
      .setAgreementStatus(loginComponentManager.AgreementStatus.NOT_ACCEPTED)
      .onClickLoginWithHuaweiIDButton((error: BusinessError, response: loginComponentManager.HuaweiIDCredential) => {
        if (error) {
          this.toastLoginError(error);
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

  private async completeLogin(): Promise<void> {
    if (this.busy) {
      return;
    }
    this.busy = true;
    try {
      const ctx = getContext(this) as common.UIAbilityContext;
      await AccountService.completeLogin(ctx);
      this.reloadAccount();
    } catch (e) {
      this.toast(AccountService.humanize(e).message);
    } finally {
      this.busy = false;
    }
  }

  private confirmUnlink(): void {
    AlertDialog.show({
      title: '解除华为账号授权',
      message: '将删除本机保存的账号信息（昵称、匿名标识），并取消华为账号授权。翻译功能与历史记录不受影响。',
      primaryButton: {
        value: '取消',
        action: (): void => {
        }
      },
      secondaryButton: {
        value: '解除授权',
        fontColor: Color.Red,
        action: (): void => {
          this.unlink();
        }
      }
    });
  }

  private async unlink(): Promise<void> {
    if (this.busy) {
      return;
    }
    this.busy = true;
    try {
      const ctx = getContext(this) as common.UIAbilityContext;
      await AccountService.logout(ctx);
      this.reloadAccount();
    } catch (e) {
      this.toast(AccountService.humanize(e).message);
    } finally {
      this.busy = false;
    }
  }

  private toastLoginError(error: BusinessError): void {
    if (error.code === ERR_AGREEMENT_NOT_ACCEPTED) {
      this.toast('请先勾选同意《鸿译隐私政策》');
      return;
    }
    this.toast(AccountService.humanize(error).message);
  }

  private toast(msg: string): void {
    this.getUIContext().getPromptAction().showToast({ message: msg, duration: 2200 });
  }

  /** 头像源：已登录且未加载失败用网络头像，否则默认头像 */
  private avatarSrc(): string | Resource {
    const acc = this.account;
    if (acc !== null && acc.avatarUri.length > 0 && !this.avatarLoadFailed) {
      return acc.avatarUri;
    }
    return $r('app.media.ic_account_default');
  }

  private displayName(): string {
    const acc = this.account;
    if (acc === null) {
      return '未登录';
    }
    return acc.nickName.length > 0 ? acc.nickName : '华为账号用户';
  }

  build() {
    NavDestination() {
      Column() {
        Blank().height(this.statusBarH)

        // 自定义标题栏（全屏窗口下 hideTitleBar + 手动避让状态栏）
        Row({ space: 12 }) {
          Stack() {
            Circle()
              .width(36)
              .height(36)
              .fill($r('app.color.card_bg'))
              .stroke($r('app.color.divider'))
              .strokeWidth(0.8)
            SymbolGlyph($r('sys.symbol.chevron_left'))
              .fontSize(17)
              .fontColor([$r('app.color.font_primary')])
          }
          .width(36)
          .height(36)
          .onClick(() => {
            this.pathStack.pop();
          })

          Text('账号')
            .fontSize(20)
            .fontWeight(FontWeight.Bold)
            .fontColor($r('app.color.font_primary'))
          Blank()
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: 4, bottom: 12 })
        .alignItems(VerticalAlign.Center)

        Scroll() {
          Column({ space: 14 }) {
            // ── 头像与昵称 ──
            Column() {
              Column({ space: 10 }) {
                Image(this.avatarSrc())
                  .width(72)
                  .height(72)
                  .borderRadius(36)
                  .objectFit(ImageFit.Cover)
                  .backgroundColor($r('app.color.card_bg'))
                  .onError(() => {
                    this.avatarLoadFailed = true;
                  })
                  .draggable(false)
                  .copyOption(CopyOptions.None)
                Text(this.displayName())
                  .fontSize(17)
                  .fontWeight(FontWeight.Medium)
                  .fontColor($r('app.color.font_primary'))
                Text(this.account === null ? '登录后可使用文字朗读等账号功能' : '华为账号')
                  .fontSize(12)
                  .fontColor($r('app.color.font_tertiary'))
              }
              .width('100%')
              .padding({ top: 22, bottom: 22 })
            }
            .width('100%')
            .borderRadius(16)
            .backgroundColor($r('app.color.card_bg'))
            .border({ width: 0.8, color: $r('app.color.divider') })

            // ── 说明 ──
            Column({ space: 12 }) {
              Text('登录说明')
                .fontSize(13)
                .fontWeight(FontWeight.Medium)
                .fontColor($r('app.color.font_secondary'))

              Text('为什么需要登录？')
                .fontSize(14)
                .fontWeight(FontWeight.Medium)
                .fontColor($r('app.color.font_primary'))
              Text('文字朗读功能仅面向已实名的华为账号用户开放。使用已实名的华为账号登录后即可使用，无需额外提交任何资料。')
                .fontSize(13)
                .lineHeight(20)
                .fontColor($r('app.color.font_secondary'))

              Text('实名如何完成？')
                .fontSize(14)
                .fontWeight(FontWeight.Medium)
                .fontColor($r('app.color.font_primary'))
              Text('实名校验由华为账号完成。若您的华为账号尚未实名，登录时会引导您前往「系统设置 > 华为账号中心 > 个人信息 > 实名认证」完成，全程约 1 分钟。')
                .fontSize(13)
                .lineHeight(20)
                .fontColor($r('app.color.font_secondary'))

              Text('隐私说明')
                .fontSize(14)
                .fontWeight(FontWeight.Medium)
                .fontColor($r('app.color.font_primary'))
              Text('本应用仅在本机保存您的昵称与匿名用户标识（OpenID），不获取手机号、姓名、身份证号，不上传任何服务器。您可以随时解除授权，本机信息将一并删除。')
                .fontSize(13)
                .lineHeight(20)
                .fontColor($r('app.color.font_secondary'))
            }
            .width('100%')
            .alignItems(HorizontalAlign.Start)
            .padding(16)
            .borderRadius(16)
            .backgroundColor($r('app.color.card_bg'))
            .border({ width: 0.8, color: $r('app.color.divider') })

            // ── 登录区（未登录）/ 解除授权（已登录）──
            if (this.account === null) {
              Column({ space: 14 }) {
                Row({ space: 8 }) {
                  Checkbox({ name: 'account_privacy_checkbox' })
                    .width(20)
                    .height(20)
                    .selectedColor('#0A59F7')
                    .onChange((value: boolean) => {
                      this.agreementChecked = value;
                      this.controller.setAgreementStatus(value
                        ? loginComponentManager.AgreementStatus.ACCEPTED
                        : loginComponentManager.AgreementStatus.NOT_ACCEPTED);
                    })
                  Text() {
                    Span('我已阅读并同意 ')
                      .fontSize(12)
                      .fontColor($r('app.color.font_secondary'))
                    Span('《鸿译隐私政策》')
                      .fontSize(12)
                      .fontWeight(FontWeight.Medium)
                      .fontColor('#0A59F7')
                      .onClick(() => {
                        this.pathStack.pushPath({ name: 'AboutPage' });
                      })
                  }
                  .lineHeight(18)
                }
                .width('100%')
                .alignItems(VerticalAlign.Center)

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
                  .height(40)
                  .width('100%')
              }
              .width('100%')
              .padding(16)
              .borderRadius(16)
              .backgroundColor($r('app.color.card_bg'))
              .border({ width: 0.8, color: $r('app.color.divider') })
            } else {
              Button('解除华为账号授权')
                .fontSize(14)
                .fontColor('#D1352B')
                .backgroundColor($r('app.color.card_bg'))
                .border({ width: 0.8, color: $r('app.color.divider') })
                .borderRadius(16)
                .height(44)
                .width('100%')
                .enabled(!this.busy)
                .onClick(() => {
                  this.confirmUnlink();
                })
            }
          }
          .width('100%')
          .padding({ left: 16, right: 16, bottom: 24 })
        }
        .width('100%')
        .layoutWeight(1)
        .scrollBar(BarState.Off)
        .align(Alignment.Top)
      }
      .width('100%')
      .height('100%')
    }
    .hideTitleBar(true)
  }
}
