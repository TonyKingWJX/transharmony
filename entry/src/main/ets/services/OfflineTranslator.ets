import { Context } from '@kit.AbilityKit';
import {
  AUTO_DETECT,
  LangCode,
  TranslationRequest,
  TranslationResult,
  TranslateError
} from '../models/TranslationTypes';
import { NmtBridge, OfflineDirection } from './NmtBridge';
import { settingsStore } from './SettingsStore';

/**
 * 本地翻译内核（专用 NMT：CTranslate2 int8，无网络依赖）。双包架构：
 *  - 中英本地包（内置）：OPUS-MT 专用模型 ×2（zh→en / en→zh），亚秒级，质量最佳；
 *  - 多语本地包（按需安装）：M2M100-418M 单模型覆盖日/韩/法/德/西/俄/泰/越/印尼，
 *    目标语言经 targetPrefix 语言码指定（M2M100 无需源语码），约 2~4 秒/句。
 * 推理本体在 libnmt.so（native），模型包管理/引擎生命周期由 NmtBridge 负责；
 * 方向解析/语言包路由等外围逻辑在本文件，UI 与引擎接入层不变。
 * 模型包未安装或引擎不可用时返回明确错误（2601/2603），聚合模式下表现为单卡失败。
 */

/** 离线引擎 id（引擎行/聚合/历史里的 engineId） */
export const OFFLINE_ENGINE_ID = 'offline';

/**
 * 本地翻译功能总闸（当前已点亮）。
 * 需要整体隐藏该功能时改为 false：服务页卡片/添加面板分区/引擎 chips 全部随之隐藏。
 */
export const OFFLINE_FEATURE_ENABLED = true;

/** 语言包 */
export interface OfflinePack {
  id: string;
  label: string;
  /** 覆盖的语言对描述（管理页展示） */
  pair: string;
  /** 是否随应用内置（内置包不可删除；非内置包按需安装） */
  builtin: boolean;
}

/** 内置中英双向语言包（专用模型，快） */
export const OFFLINE_PACK_ZH_EN: OfflinePack = {
  id: 'zh-en',
  label: '中英本地包',
  pair: '中 ⇄ 英',
  builtin: true
};

/** 多语本地包（M2M100，按需安装，约 450MB） */
export const OFFLINE_PACK_MULTI: OfflinePack = {
  id: 'multi',
  label: '多语本地包',
  pair: '中 ⇄ 日/韩/法/德/西/俄/泰/越/印尼',
  builtin: false
};

/** 多语包覆盖语言（与应用内置语言目录对齐；M2M100 词表内均有） */
export const MULTI_LANGS: LangCode[] = ['ja', 'ko', 'fr', 'de', 'ru', 'es', 'th', 'vi', 'id'];

/** 方向解析结果（ArkTS 禁止内联对象类型，显式声明接口） */
interface DirectionResolution {
  /** 语言包 id（'zh-en' | 'multi'） */
  packId: string;
  /** 模型子目录：'zh2en' | 'en2zh' | 'any'；空串 = 源语与目标相同（直接回显） */
  dir: string;
  /** 多语模型目标语言码（如 '__ja__'）；专用模型为空串 */
  targetPrefix: string;
  resolvedFrom: LangCode;
}

export class OfflineTranslator {
  private static appCtx: Context | null = null;

  /** bootstrap 时注入应用上下文（模型包落位与 rawfile 读取需要 resourceManager） */
  static init(context: Context): void {
    OfflineTranslator.appCtx = context;
    NmtBridge.init(context);
  }

  /** 多语包是否可用（沙箱已解压 或 随安装包内置；不含开关状态） */
  static multiAvailable(): boolean {
    return NmtBridge.modelAvailable(OFFLINE_PACK_MULTI.id, 'any');
  }

  /** 多语包是否生效（可用 且 未被「多语本地包」开关停用；语言表扩展与路由共用） */
  static multiEnabled(): boolean {
    return settingsStore.getOfflineMultiEnabled() && OfflineTranslator.multiAvailable();
  }

  static supportedLangs(): LangCode[] {
    const langs: LangCode[] = ['zh', 'en'];
    if (OfflineTranslator.multiEnabled()) {
      for (const c of MULTI_LANGS) {
        langs.push(c);
      }
    }
    return langs;
  }

  /** 管理页展示的中英包体积口径 */
  static packSizeLabel(): string {
    return '内置';
  }

  /**
   * 解析翻译方向与语言包路由。
   *  - 目标为中/英且源语为中/英/自动 → 中英快包（from=auto 用 CJK 字符启发式判源语）；
   *  - 其余（目标为多语种语言，或源语为多语种语言）→ 多语包（需已安装）。
   * 返回 resolvedFrom 供历史记录展示真实源语。
   */
  static resolveDirection(from: LangCode, to: LangCode, text: string): DirectionResolution {
    const langs = OfflineTranslator.supportedLangs();
    if (!langs.includes(to)) {
      if (OfflineTranslator.multiAvailable() && !settingsStore.getOfflineMultiEnabled()) {
        throw new TranslateError(OFFLINE_ENGINE_ID, 2602, '多语本地包已停用，可在「本地翻译」页重新开启');
      }
      throw new TranslateError(OFFLINE_ENGINE_ID, 2602,
        OfflineTranslator.multiAvailable() ? '本地翻译不支持此目标语言' : '该语言需安装「多语本地包」');
    }
    if ((to === 'zh' || to === 'en')
      && (from === 'zh' || from === 'en' || from === AUTO_DETECT)) {
      // 中英互译：走专用快包
      const src: LangCode = from === AUTO_DETECT
        ? (OfflineTranslator.looksChinese(text) ? 'zh' : 'en') : from;
      if (src === to) {
        // 源语与目标相同（如英文原文译英文）：直接回显，与云端引擎行为一致
        return { packId: OFFLINE_PACK_ZH_EN.id, dir: '', targetPrefix: '', resolvedFrom: src };
      }
      return { packId: OFFLINE_PACK_ZH_EN.id, dir: src === 'zh' ? 'zh2en' : 'en2zh',
        targetPrefix: '', resolvedFrom: src };
    }
    // 多语包路径：目标语言码作解码前缀；M2M100 无需源语码，from=auto 恒可
    if (from !== AUTO_DETECT && !langs.includes(from)) {
      throw new TranslateError(OFFLINE_ENGINE_ID, 2602, '本地翻译不支持此源语言');
    }
    const resolvedFrom: LangCode = from === AUTO_DETECT
      ? (OfflineTranslator.looksChinese(text) ? 'zh' : 'en') : from;
    return { packId: OFFLINE_PACK_MULTI.id, dir: 'any', targetPrefix: `__${to}__`,
      resolvedFrom: resolvedFrom };
  }

  /** 是否含中日韩统一表意文字（含扩展 A 区） */
  private static looksChinese(text: string): boolean {
    return /[\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff]/.test(text);
  }

  static async translate(req: TranslationRequest): Promise<TranslationResult> {
    const resolved = OfflineTranslator.resolveDirection(req.from, req.to, req.text);
    if (resolved.dir.length === 0) {
      const echo: TranslationResult = { text: req.text, providerId: OFFLINE_ENGINE_ID };
      echo.detectedFrom = resolved.resolvedFrom;
      return echo;
    }
    const out = await OfflineTranslator.infer(resolved, req.text);
    const result: TranslationResult = { text: out, providerId: OFFLINE_ENGINE_ID };
    result.detectedFrom = resolved.resolvedFrom;
    return result;
  }

  /**
   * 翻译本体：经 NmtBridge 调 libnmt.so（CTranslate2 int8）。
   * 模型包缺失/引擎失败抛 TranslateError（2601/2603），聚合模式下表现为单卡失败，不影响其他引擎。
   */
  private static async infer(resolved: DirectionResolution, text: string): Promise<string> {
    const direction: OfflineDirection = resolved.dir as OfflineDirection;
    return await NmtBridge.translate(resolved.packId, direction, text, resolved.targetPrefix);
  }
}
