import { common } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { hilog } from '@kit.PerformanceAnalysisKit';

/**
 * 全局敏感词检测（归一化词库哈希匹配，双桶策略）：
 * 词库来自 rawfile/sensitive_words.json（按类别分组），命中即拒译——
 * 不发网络请求、不写历史，UI 展示中性提示且不回显命中词。
 * - 中文/混合词条：归一化（全角→半角、剔零宽与空白、转小写）后做连续子串匹配，
 *   防「藏 独」「ｆｕｃｋ」式简单绕过；
 * - 纯 ASCII 词条（≥4 字母）：先分词再按词边界匹配（整词或词内子串）。
 *   不能跨词子串匹配：去空格后 "this is a" 会撞上真实敏感词 isis。
 * （曾用嵌套 Map 字典树实现，10 万词级词库下构建 ~500ms/内存 ~90MB，
 *  改哈希 Map 后构建 ~15ms/内存 ~6MB，查询同为毫秒级。）
 * 词库懒加载：首次检测时构建，构建失败按「词库不可用=放行」处理（不阻断主流程）。
 */

/** 词库 JSON 反序列化载体（ArkTS 显式接口） */
interface Wordlist {
  version: number;
  categories: Record<string, string[]>;
}

/** 检测结果：命中词与类别（词仅用于本地日志，不回显到界面） */
export interface SensitiveHit {
  word: string;
  category: string;
}

/** 拒译统一文案（各页面错误栏直接展示） */
export const SENSITIVE_BLOCK_MSG = '内容包含受限词汇，无法提供翻译';

class SensitiveFilter {
  /** 中文/混合词条：key=归一化词，value=类别 */
  private cjkWords: Map<string, string> | null = null;
  private maxCjkLen: number = 0;
  /** 纯 ASCII 词条：按词边界匹配 */
  private asciiWords: Map<string, string> | null = null;
  private maxAsciiLen: number = 0;
  /** 词库条数（诊断用） */
  wordCount: number = 0;
  private loading: Promise<void> | null = null;

  /** 懒加载词库（幂等；并发调用共享同一次加载） */
  ensureLoaded(ctx: common.Context): void {
    if (this.cjkWords !== null || this.loading !== null) {
      return;
    }
    this.loading = this.build(ctx).then((): void => {
      this.loading = null;
    }).catch((): void => {
      // 构建失败按无词库处理：放行 + 允许下次重试
      this.cjkWords = null;
      this.asciiWords = null;
      this.loading = null;
    });
  }

  private async build(ctx: common.Context): Promise<void> {
    const raw = await ctx.resourceManager.getRawFileContent('sensitive_words.json');
    const decoder = util.TextDecoder.create('utf-8');
    const text = decoder.decodeToString(raw);
    const parsed = JSON.parse(text) as Wordlist;
    const cjk: Map<string, string> = new Map();
    const ascii: Map<string, string> = new Map();
    let cjkMax = 0;
    let asciiMax = 0;
    for (const cat of Object.keys(parsed.categories)) {
      for (const w of parsed.categories[cat]) {
        const norm = SensitiveFilter.normalize(w);
        if (norm.length === 0) {
          continue;
        }
        if (SensitiveFilter.isPureAscii(norm)) {
          // 短 ASCII 词（2~3 字母）会在普通英文文本里大面积子串误命中，生成侧已滤、此处双保险
          if (norm.length < 4 || ascii.has(norm)) {
            continue;
          }
          ascii.set(norm, cat);
          if (norm.length > asciiMax) {
            asciiMax = norm.length;
          }
        } else {
          if (cjk.has(norm)) {
            continue;
          }
          cjk.set(norm, cat);
          if (norm.length > cjkMax) {
            cjkMax = norm.length;
          }
        }
      }
    }
    this.wordCount = cjk.size + ascii.size;
    this.maxCjkLen = cjkMax;
    this.maxAsciiLen = asciiMax;
    this.cjkWords = cjk;
    this.asciiWords = ascii;
  }

  private static isPureAscii(s: string): boolean {
    for (const ch of s) {
      const cc = ch.codePointAt(0) ?? 0;
      if (!((cc >= 0x61 && cc <= 0x7a) || (cc >= 0x30 && cc <= 0x39))) {
        return false;
      }
    }
    return true;
  }

  /** 归一化：全角→半角、剔零宽与空白、转小写 */
  static normalize(s: string): string {
    let out = '';
    for (const ch of s) {
      const code = ch.codePointAt(0) ?? 0;
      let c = ch;
      if (code === 0x3000) {
        c = ' '; // 全角空格
      } else if (code >= 0xff01 && code <= 0xff5e) {
        c = String.fromCharCode(code - 0xfee0); // 全角 ASCII → 半角
      }
      if (c === ' ') {
        continue;
      }
      const cc = c.codePointAt(0) ?? 0;
      if (cc <= 0x20 || (cc >= 0x200b && cc <= 0x200f) || cc === 0xfeff
        || (cc >= 0x202a && cc <= 0x202e) || cc === 0x2060) {
        continue; // 控制字符 / 零宽字符
      }
      out += c.toLowerCase();
    }
    return out;
  }

  /** ASCII 分词：全角折叠 + 小写后按非字母数字切分（词边界匹配用） */
  private static tokens(s: string): string[] {
    let folded = '';
    for (const ch of s) {
      const code = ch.codePointAt(0) ?? 0;
      if (code >= 0xff01 && code <= 0xff5e) {
        folded += String.fromCharCode(code - 0xfee0);
      } else if (code === 0x3000) {
        folded += ' ';
      } else {
        folded += ch;
      }
    }
    return folded.toLowerCase().split(/[^a-z0-9]+/).filter((t: string): boolean => t.length > 0);
  }

  /** 是否命中敏感词（命中返回词与类别，未命中返回 null）。词库未就绪时放行 */
  check(text: string): SensitiveHit | null {
    if (text.length === 0) {
      return null;
    }
    // 中文/混合词条：去空白连续子串匹配
    const cjk = this.cjkWords;
    if (cjk !== null) {
      const norm = SensitiveFilter.normalize(text);
      const n = norm.length;
      for (let i = 0; i < n; i++) {
        const lenCap = Math.min(this.maxCjkLen, n - i);
        for (let l = 2; l <= lenCap; l++) {
          const cand = norm.substring(i, i + l);
          const cat = cjk.get(cand);
          if (cat !== undefined) {
            return { word: cand, category: cat };
          }
        }
      }
    }
    // 纯 ASCII 词条：分词后整词或词内子串（≥4），不跨词匹配
    const ascii = this.asciiWords;
    if (ascii !== null) {
      const toks = SensitiveFilter.tokens(text);
      for (const tok of toks) {
        const whole = ascii.get(tok);
        if (whole !== undefined) {
          return { word: tok, category: whole };
        }
        const cap = Math.min(this.maxAsciiLen, tok.length);
        for (let l = 4; l <= cap; l++) {
          for (let i = 0; i + l <= tok.length; i++) {
            const cand = tok.substring(i, i + l);
            const cat = ascii.get(cand);
            if (cat !== undefined) {
              return { word: cand, category: cat };
            }
          }
        }
      }
    }
    return null;
  }

  /** 检测 + 拒译抛错（UseCase/朗读入口统一调用；词库未就绪时等待构建完成再检测） */
  async guard(text: string, ctx?: common.Context): Promise<void> {
    if (ctx !== undefined) {
      this.ensureLoaded(ctx);
    }
    // 首次检测时词库可能仍在后台构建：等待本次构建完成，避免首翻漏检
    if (this.cjkWords === null && this.loading !== null) {
      await this.loading;
    }
    const hit = this.check(text);
    if (hit !== null) {
      // 本地调试日志：记录命中的词与类别，便于排查误拦（不回显到界面、不上传）
      hilog.info(0x0001, 'SensitiveFilter', '命中敏感词 %{public}s 类别 %{public}s',
        hit.word, hit.category);
      throw new Error(SENSITIVE_BLOCK_MSG);
    }
  }
}

export const sensitiveFilter = new SensitiveFilter();
