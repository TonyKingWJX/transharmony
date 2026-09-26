import { authentication } from '@kit.AccountKit';
import { common } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { preferences } from '@kit.ArkData';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

/**
 * 华为账号登录（纯客户端，无服务器）：
 * - 登录入口为官方 LoginWithHuaweiIDButton（账号二级页），按钮回调后调用
 *   completeLogin：先静默获取用户字段（OpenID/昵称/头像），用户尚未授权
 *   profile scope 时自动拉起一次授权页；
 * - scopes：openid + profile。实测 verifyRealName（实名信息校验）scope 对
 *   个人开发者的应用返回 1001502003 "scope not support"（未对个人开放申请），
 *   故不携带；实名校验依赖华为账号侧的账号实名状态；
 * - OpenID/昵称仅存本机 preferences，不上传任何服务器；解除授权时一并清除。
 * 参考文档：Account Kit「华为账号登录按钮」「获取头像昵称」。
 */

/** 本机账号信息（登录成功后持久化） */
export interface HuaweiAccountInfo {
  /** 应用维度用户标识 */
  openId: string;
  /** 开发者维度用户标识（可能为空） */
  unionId: string;
  /** 华为账号昵称（未设置时可能为空） */
  nickName: string;
  /** 头像链接（时效性短，仅作展示参考） */
  avatarUri: string;
}

/** 本模块关心的错误码（详见 Account Kit ArkTS 错误码文档） */
const ERR_NOT_AUTHORIZED = 1001502002;      // 应用未授权（静默请求时用户尚未授权对应 scope）
const ERR_USER_CANCELED = 1001502012;       // 用户取消授权
const ERR_NOT_LOGGED_IN = 1001502001;       // 用户未登录华为账号

const TAG = 'AccountService';
const PREF_NAME = 'hw_account';
const KEY_OPEN_ID = 'openId';
const KEY_UNION_ID = 'unionId';
const KEY_NICK = 'nickName';
const KEY_AVATAR = 'avatarUri';
const KEY_TTS_GATE_PROMPTED = 'ttsGatePrompted';
/** 账号状态广播键：登录/登出后 bump，首页与账号页据此刷新 */
export const ACCOUNT_STATE_VERSION_KEY = 'account_state_version';

class AccountService {
  /** 进程内存缓存：首次访问读盘一次，之后读写全走内存（唯一写入口为 authorize/logout） */
  private static cache: HuaweiAccountInfo | null = null;
  private static cacheLoaded: boolean = false;
  /** 朗读实名门"已提示"标记（同走内存缓存；弹过一次后不再弹窗，仅 toast） */
  private static gatePrompted: boolean = false;
  private static gatePromptedLoaded: boolean = false;

  /** 本机已保存的账号信息（未登录返回 null）。进程内后续调用为纯内存读取 */
  static storedInfo(ctx: common.UIAbilityContext): HuaweiAccountInfo | null {
    if (!AccountService.cacheLoaded) {
      const p = preferences.getPreferencesSync(ctx, { name: PREF_NAME });
      const openId = p.getSync(KEY_OPEN_ID, '') as string;
      AccountService.cache = openId.length === 0 ? null : {
        openId: openId,
        unionId: p.getSync(KEY_UNION_ID, '') as string,
        nickName: p.getSync(KEY_NICK, '') as string,
        avatarUri: p.getSync(KEY_AVATAR, '') as string
      };
      AccountService.cacheLoaded = true;
    }
    return AccountService.cache;
  }

  /** 是否已登录华为账号（内存读取，纳秒级；离线同样有效） */
  static isLoggedIn(ctx: common.UIAbilityContext): boolean {
    return AccountService.storedInfo(ctx) !== null;
  }

  /** 朗读实名门是否已提示过（首次弹窗后置位，之后仅 toast 不再弹窗） */
  static isTtsGatePrompted(ctx: common.UIAbilityContext): boolean {
    if (!AccountService.gatePromptedLoaded) {
      const p = preferences.getPreferencesSync(ctx, { name: PREF_NAME });
      AccountService.gatePrompted = p.getSync(KEY_TTS_GATE_PROMPTED, false) as boolean;
      AccountService.gatePromptedLoaded = true;
    }
    return AccountService.gatePrompted;
  }

  /** 置"已提示"标记（弹窗展示时即写入；取消/去登录都不再二次弹窗） */
  static markTtsGatePrompted(ctx: common.UIAbilityContext): void {
    const p = preferences.getPreferencesSync(ctx, { name: PREF_NAME });
    p.putSync(KEY_TTS_GATE_PROMPTED, true);
    p.flush();
    AccountService.gatePrompted = true;
    AccountService.gatePromptedLoaded = true;
  }

  /** 缓存失效（备用：若未来备份恢复等流程重写账号存储，恢复完成后调用一次） */
  static invalidateCache(): void {
    AccountService.cacheLoaded = false;
    AccountService.gatePromptedLoaded = false;
  }

  /**
   * 官方登录按钮回调完成后的补全流程：
   * 1. 静默请求（forceAuthorization=false）——按钮已授权 openid 时无感通过；
   * 2. profile scope 尚未授权（1001502002）→ 强制拉起一次授权页，用户确认后取到字段。
   */
  static async completeLogin(ctx: common.UIAbilityContext): Promise<HuaweiAccountInfo> {
    try {
      return await AccountService.authorize(ctx, false);
    } catch (e) {
      if ((e as BusinessError).code !== ERR_NOT_AUTHORIZED) {
        throw AccountService.humanize(e);
      }
    }
    hilog.info(0x0001, TAG, 'profile scope 未授权，拉起授权页');
    return await AccountService.authorize(ctx, true);
  }

  /** 解除授权：取消华为侧授权（尽力而为）+ 清空本机账号数据 */
  static async logout(ctx: common.UIAbilityContext): Promise<void> {
    try {
      const req = new authentication.HuaweiIDProvider().createCancelAuthorizationRequest();
      const controller = new authentication.AuthenticationController(ctx);
      await controller.executeRequest(req);
    } catch (e) {
      // 取消华为侧授权失败不阻断本地登出（可能本来未授权）
      hilog.warn(0x0001, TAG, 'cancelAuthorization skipped: %{public}s', (e as BusinessError).message);
    }
    const p = preferences.getPreferencesSync(ctx, { name: PREF_NAME });
    p.clearSync();
    await p.flush();
    // 同步内存缓存（唯一写入口之一）
    AccountService.cache = null;
    AccountService.cacheLoaded = true;
    AccountService.bumpState();
  }

  private static async authorize(ctx: common.UIAbilityContext, forceAuthorization: boolean): Promise<HuaweiAccountInfo> {
    const req = new authentication.HuaweiIDProvider().createAuthorizationWithHuaweiIDRequest();
    req.scopes = ['openid', 'profile'];
    // 纯客户端：不传 serviceauthcode permission，不需要服务端交换 Access Token
    req.forceAuthorization = forceAuthorization;
    req.state = util.generateRandomUUID();
    const controller = new authentication.AuthenticationController(ctx);
    const resp = await controller.executeRequest(req) as authentication.AuthorizationWithHuaweiIDResponse;
    // state 一致性校验（防跨站攻击，官方建议）
    if ((resp?.state ?? '') !== req.state) {
      throw new Error('授权状态校验失败，请重试');
    }
    const cred = resp?.data;
    const openId = cred?.openID ?? '';
    const unionId = cred?.unionID ?? '';
    if (openId.length === 0 && unionId.length === 0) {
      throw new Error('未获取到账号标识，请重试');
    }
    const info: HuaweiAccountInfo = {
      openId: openId,
      unionId: unionId,
      nickName: cred?.nickName ?? '',
      avatarUri: cred?.avatarUri ?? ''
    };
    const p = preferences.getPreferencesSync(ctx, { name: PREF_NAME });
    p.putSync(KEY_OPEN_ID, info.openId);
    p.putSync(KEY_UNION_ID, info.unionId);
    p.putSync(KEY_NICK, info.nickName);
    p.putSync(KEY_AVATAR, info.avatarUri);
    await p.flush();
    // 同步内存缓存（唯一写入口之一；朗读入口读缓存即实时状态）
    AccountService.cache = info;
    AccountService.cacheLoaded = true;
    AccountService.bumpState();
    return info;
  }

  private static bumpState(): void {
    AppStorage.setOrCreate(ACCOUNT_STATE_VERSION_KEY, Date.now());
  }

  /** 错误码 → 用户可读中文文案（页面 toast 统一走此映射，避免 SDK 英文信息直出） */
  static humanize(e: Object): Error {
    if (e instanceof Error) {
      const code = (e as BusinessError).code;
      if (typeof code !== 'number') {
        return e; // 本模块抛出的已是中文 Error，原样返回
      }
    }
    const code = (e as BusinessError).code;
    if (code === ERR_USER_CANCELED) {
      return new Error('您取消了授权');
    }
    if (code === ERR_NOT_LOGGED_IN) {
      return new Error('请先在系统设置中登录华为账号，或重试');
    }
    const msg = (e as BusinessError).message;
    return new Error('登录失败（' + code + '）：' + msg);
  }
}

export { AccountService };
