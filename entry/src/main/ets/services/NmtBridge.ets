import { common } from '@kit.AbilityKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { resourceManager } from '@kit.LocalizationKit';
import nmt from 'libnmt.so';
import { TranslateError } from '../models/TranslationTypes';
import { OFFLINE_ENGINE_ID } from './OfflineTranslator';

/**
 * 离线翻译 native 桥（libnmt.so：CTranslate2 + SentencePiece）。
 *
 * 职责：
 *  - 模型包管理：目录约定 <filesDir>/offline/<packId>/<direction>/；缺失时从
 *    rawfile/offline/... 释放（chunked 拷贝，避免大文件整体入内存）；
 *  - 引擎生命周期：懒加载 + 方向切换重载（当前引擎单实例只持一个方向模型）；
 *  - 错误映射：native {code,msg} → TranslateError(26xx)。
 *
 * native 结果码：0 成功 / 2601 模型加载失败 / 2602 推理失败 / 2603 未加载 /
 * 2604 参数非法 / 2605 ABI 不支持（x86_64 桩）。
 * ArkTS 侧错误码：2601 引擎不可用（加载失败/ABI 不支持）/ 2603 模型包未安装 /
 * 2604 推理失败（2602 语言对不支持由 OfflineTranslator.resolveDirection 负责）。
 */

/** native 返回的统一结果对象 */
interface NmtResult {
  code: number;
  msg: string;
  text?: string;
  timeMs?: number;
}

/** 模型子目录名（与转换产物/安装脚本一致：快包按方向，多语包固定 any） */
export type OfflineDirection = 'zh2en' | 'en2zh' | 'any';

/** 每个方向的模型文件清单（rawfile 释放时逐个拷出；config.json 为 CT2 加载必需） */
const MODEL_FILES: string[] = ['model.bin', 'shared_vocabulary.json', 'source.spm', 'target.spm', 'config.json'];

const CHUNK_SIZE = 4 * 1024 * 1024;  // 4MB 分块拷贝

/** 解压进度状态（AppStorage 'nmt_extract_state'，引导面板/管理页/翻译页共享） */
export interface NmtExtractState {
  running: boolean;
  packId: string;
  packLabel: string;
  overallPct: number;
  failed: boolean;
  errMsg: string;
}

/** 解压队列单元（与安装脚本/沙箱目录一致；小包在前尽早可用） */
interface ExtractJobDef {
  packId: string;
  direction: OfflineDirection;
  label: string;
}

export class NmtBridge {
  private static context: common.Context | null = null;
  /** 已 init 的模型目录（native 单实例；换方向会触发重载） */
  private static loadedDir: string = '';
  // ---- 解压任务中心 ----
  private static extractJobs: Map<string, Promise<void>> = new Map();
  private static extractRunning: boolean = false;
  /** 本会话是否已发起过解压（用户已做过选择时，回前台不再重复弹引导） */
  private static extractionStarted: boolean = false;
  private static extractTotalBytes: number = 0;
  private static extractDoneBytes: number = 0;
  private static extractCurPackId: string = '';
  private static extractCurLabel: string = '';
  private static extractLastPct: number = -1;
  // ---- 空闲自动释放 ----
  private static idleTimer: number = -1;
  /** native 正忙（init/translate 在途）：此时不强制释放，避免 destroy 等锁卡 UI */
  private static nativeBusy: boolean = false;

  /** EntryAbility 启动时注入（经 OfflineTranslator.init 转发） */
  static init(context: common.Context): void {
    NmtBridge.context = context;
  }

  static async release(): Promise<void> {
    try {
      nmt.destroy();
    } catch (e) {
      // 桩实现 destroy 无副作用；忽略任何异常
    }
    NmtBridge.loadedDir = '';
  }

  /** 沙箱模型目录 */
  private static modelDir(packId: string, direction: OfflineDirection): string {
    return `${NmtBridge.context!.filesDir}/offline/${packId}/${direction}`;
  }

  /** 沙箱模型是否已解压就绪（逐文件校验；模型包升级新增文件后会自动触发重新释放） */
  static modelInstalled(packId: string, direction: OfflineDirection): boolean {
    if (NmtBridge.context === null) {
      return false;
    }
    const dir = NmtBridge.modelDir(packId, direction);
    for (const name of MODEL_FILES) {
      try {
        fs.statSync(`${dir}/${name}`);
      } catch (e) {
        return false;
      }
    }
    return true;
  }

  /** 安装包（rawfile）内是否携带该模型 */
  static hasRawModel(packId: string, direction: OfflineDirection): boolean {
    if (NmtBridge.context === null) {
      return false;
    }
    const rawName = `offline/${packId}/${direction}/model.bin`;
    try {
      NmtBridge.context.resourceManager.getRawFdSync(rawName);
      NmtBridge.context.resourceManager.closeRawFd(rawName);
      return true;
    } catch (e) {
      return false;
    }
  }

  /** 模型是否可用（沙箱已解压 或 随安装包内置可解压） */
  static modelAvailable(packId: string, direction: OfflineDirection): boolean {
    return NmtBridge.modelInstalled(packId, direction) || NmtBridge.hasRawModel(packId, direction);
  }

  // ---- 解压任务中心（首启引导「立即/后台解压」与首译搭车共用） ----

  private static readonly EXTRACT_QUEUE: ExtractJobDef[] = [
    { packId: 'zh-en', direction: 'zh2en', label: '中→英' },
    { packId: 'zh-en', direction: 'en2zh', label: '英→中' },
    { packId: 'multi', direction: 'any', label: '多语本地包' }
  ];

  /** 是否还有未解压的包（首启引导触发条件） */
  static hasUndonePacks(): boolean {
    for (const job of NmtBridge.EXTRACT_QUEUE) {
      if (!NmtBridge.modelInstalled(job.packId, job.direction)) {
        return true;
      }
    }
    return false;
  }

  static extractRunningNow(): boolean {
    return NmtBridge.extractRunning;
  }

  static extractionAttempted(): boolean {
    return NmtBridge.extractionStarted;
  }

  /** 解析 AppStorage 里的进度 JSON（UI 层用） */
  static parseExtractState(json: string): NmtExtractState {
    try {
      return JSON.parse(json) as NmtExtractState;
    } catch (e) {
      const idle: NmtExtractState = {
        running: false, packId: '', packLabel: '', overallPct: 0, failed: false, errMsg: ''
      };
      return idle;
    }
  }

  /** 后台解压全部语言包（引导面板「立即解压」「后台解压」、蒙层关闭共用；幂等） */
  static startBackgroundExtraction(): void {
    NmtBridge.extractionStarted = true;
    NmtBridge.ensureAllExtracted().catch((e: Object): void => {
      // 失败状态已写入 AppStorage（failed=true），由界面提示重试
    });
  }

  /** 顺序解压全部未就绪的包（总进度按 model.bin 字节数加权） */
  static async ensureAllExtracted(): Promise<void> {
    if (NmtBridge.extractRunning) {
      return;
    }
    NmtBridge.extractRunning = true;
    NmtBridge.extractDoneBytes = 0;
    NmtBridge.extractLastPct = -1;
    try {
      // 统计总字节（仅 model.bin 计入；未随包的 dir 记 0 跳过）
      const sizes: number[] = [];
      for (const job of NmtBridge.EXTRACT_QUEUE) {
        let size = 0;
        if (!NmtBridge.modelInstalled(job.packId, job.direction) && NmtBridge.context !== null) {
          const rawName = `offline/${job.packId}/${job.direction}/model.bin`;
          try {
            const rawFd = await NmtBridge.context.resourceManager.getRawFd(rawName);
            size = rawFd.length;
            NmtBridge.context.resourceManager.closeRawFd(rawName);
          } catch (e) {
            size = 0;
          }
        }
        sizes.push(size);
        NmtBridge.extractTotalBytes += size;
      }
      for (let i = 0; i < NmtBridge.EXTRACT_QUEUE.length; i++) {
        const job = NmtBridge.EXTRACT_QUEUE[i];
        if (NmtBridge.modelInstalled(job.packId, job.direction)) {
          continue;  // 已就绪（可能是首译已解压）
        }
        NmtBridge.extractCurPackId = job.packId;
        NmtBridge.extractCurLabel = job.label;
        NmtBridge.pushExtractState(false, '');
        const base = NmtBridge.extractDoneBytes;
        await NmtBridge.doEnsureModel(job.packId, job.direction,
          NmtBridge.modelDir(job.packId, job.direction),
          (written: number, _total: number): void => {
            NmtBridge.pushProgress(base + written);
          });
        NmtBridge.extractDoneBytes += sizes[i];
      }
      NmtBridge.extractRunning = false;
      NmtBridge.pushExtractState(false, '');
    } catch (e) {
      NmtBridge.extractRunning = false;
      NmtBridge.pushExtractState(true, e instanceof Error ? e.message : String(e));
      throw e as Error;
    }
  }

  private static pushProgress(doneBytes: number): void {
    const pct = NmtBridge.extractTotalBytes > 0
      ? Math.floor(doneBytes * 100 / NmtBridge.extractTotalBytes) : 0;
    if (pct !== NmtBridge.extractLastPct) {
      NmtBridge.extractLastPct = pct;
      NmtBridge.pushExtractState(false, '');
    }
  }

  private static pushExtractState(failed: boolean, errMsg: string): void {
    const state: NmtExtractState = {
      running: NmtBridge.extractRunning,
      packId: NmtBridge.extractCurPackId,
      packLabel: NmtBridge.extractCurLabel,
      overallPct: Math.max(NmtBridge.extractLastPct,
        NmtBridge.extractTotalBytes > 0
          ? Math.floor(NmtBridge.extractDoneBytes * 100 / NmtBridge.extractTotalBytes) : 0),
      failed: failed,
      errMsg: errMsg
    };
    AppStorage.setOrCreate('nmt_extract_state', JSON.stringify(state));
  }

  /** 空闲自动释放：5 分钟无翻译即释放模型内存（下次翻译自动重新加载，多 1~3 秒） */
  private static scheduleIdleRelease(): void {
    if (NmtBridge.idleTimer >= 0) {
      clearTimeout(NmtBridge.idleTimer);
    }
    NmtBridge.idleTimer = setTimeout((): void => {
      NmtBridge.idleTimer = -1;
      NmtBridge.releaseNow();
    }, 5 * 60 * 1000);
  }

  /**
   * 立即释放模型内存（App 退后台 / 网络恢复时调用；下次翻译自动重新加载）。
   * native 正忙（init/translate 在途）时不强制释放（destroy 会等互斥锁卡 UI），
   * 退回 5 分钟空闲计时兜底。
   */
  static releaseNow(): void {
    if (NmtBridge.nativeBusy) {
      NmtBridge.scheduleIdleRelease();
      return;
    }
    if (NmtBridge.idleTimer >= 0) {
      clearTimeout(NmtBridge.idleTimer);
      NmtBridge.idleTimer = -1;
    }
    try {
      nmt.destroy();
    } catch (e) {
      // 桩实现无副作用
    }
    NmtBridge.loadedDir = '';
  }

  /**
   * 翻译入口：确保模型就绪 + 引擎加载，然后推理。
   * targetPrefix：多语模型（M2M100）的目标语言码（如 '__ja__'）；专用模型（Marian）传空。
   * 失败统一抛 TranslateError（providerId=offline）。
   */
  static async translate(packId: string, direction: OfflineDirection, text: string,
    targetPrefix: string = ''): Promise<string> {
    const dir = NmtBridge.modelDir(packId, direction);
    await NmtBridge.ensureModel(packId, direction, dir);
    await NmtBridge.ensureEngine(dir);
    NmtBridge.nativeBusy = true;
    let res: NmtResult;
    try {
      res = await (nmt.translate(text, 4, 512, targetPrefix) as Promise<NmtResult>);
    } finally {
      NmtBridge.nativeBusy = false;
    }
    if (res.code !== 0) {
      throw new TranslateError(OFFLINE_ENGINE_ID, NmtBridge.mapCode(res.code), res.msg || '本地翻译推理失败');
    }
    NmtBridge.scheduleIdleRelease();  // 翻译成功后重置空闲计时（5 分钟无使用自动释放模型内存）
    return res.text ?? '';
  }

  /** 确保单个模型包就绪（翻译路径入口；与解压任务中心共享任务，防重复解压/首译搭车） */
  private static async ensureModel(packId: string, direction: OfflineDirection, dir: string): Promise<void> {
    const key = `${packId}/${direction}`;
    let job = NmtBridge.extractJobs.get(key);
    if (job === undefined) {
      job = NmtBridge.doEnsureModel(packId, direction, dir);
      NmtBridge.extractJobs.set(key, job);
      const cleanup = (): void => {
        NmtBridge.extractJobs.delete(key);
      };
      job.then(cleanup, cleanup);
    }
    await job;
  }

  /** 模型文件缺失时从 rawfile 释放（安装包内置形态）；无 rawfile 则报未安装。
   *  每个文件只做一次 getRawFd（共享描述符不做二次开关），失败透传底层原因。 */
  private static async doEnsureModel(packId: string, direction: OfflineDirection, dir: string,
    onProgress?: (written: number, total: number) => void): Promise<void> {
    if (NmtBridge.modelInstalled(packId, direction)) {
      return;
    }
    if (NmtBridge.context === null) {
      throw new TranslateError(OFFLINE_ENGINE_ID, 2603, '本地翻译模型包未安装');
    }
    const rm = NmtBridge.context.resourceManager;
    try {
      fs.mkdirSync(dir, true);
    } catch (e) {
      // 目录已存在
    }
    let copied = false;
    for (const name of MODEL_FILES) {
      const rawName = `offline/${packId}/${direction}/${name}`;
      let rawFd: resourceManager.RawFileDescriptor;
      try {
        rawFd = await rm.getRawFd(rawName);
      } catch (e) {
        continue;  // rawfile 确实没有该文件（未内置该方向模型包）
      }
      try {
        if (name === 'model.bin') {
          // 大文件经 fd 分块拷贝并按字节数校验，防止半截/空文件
          await NmtBridge.copyRawFd(rawFd, `${dir}/${name}`, onProgress);
        } else {
          const raw = await rm.getRawFileContent(rawName);
          const file = fs.openSync(`${dir}/${name}`, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
          fs.writeSync(file.fd, raw.buffer as ArrayBuffer);
          fs.closeSync(file);
        }
        rm.closeRawFd(rawName);
        copied = true;
      } catch (e) {
        try {
          rm.closeRawFd(rawName);
        } catch (e2) {
          // 忽略
        }
        // 解压失败：清掉半截文件，下次翻译自动重新解压
        try {
          fs.unlinkSync(`${dir}/${name}`);
        } catch (e2) {
          // 忽略
        }
        throw new TranslateError(OFFLINE_ENGINE_ID, 2603,
          '模型包解压失败：' + (e instanceof Error ? e.message : String(e)));
      }
    }
    if (!copied || !NmtBridge.modelInstalled(packId, direction)) {
      throw new TranslateError(OFFLINE_ENGINE_ID, 2603, '本地翻译模型包未安装，请检查安装包或重新下载');
    }
  }

  /** 大文件（model.bin）经 fd 分块拷贝，写入字节数必须与源完全一致 */
  private static async copyRawFd(rawFd: resourceManager.RawFileDescriptor, destPath: string,
    onProgress?: (written: number, total: number) => void): Promise<void> {
    const file = fs.openSync(destPath, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
    try {
      const buf = new ArrayBuffer(CHUNK_SIZE);
      let offset = rawFd.offset;
      let remaining = rawFd.length;
      let written = 0;
      while (remaining > 0) {
        const readLen = Math.min(CHUNK_SIZE, remaining);
        const got = fs.readSync(rawFd.fd, buf, { offset: offset, length: readLen });
        if (got <= 0) {
          break;
        }
        const put = fs.writeSync(file.fd, buf, { length: got });
        written += put;
        offset += got;
        remaining -= got;
        if (put < got) {
          break;
        }
        if (onProgress !== undefined) {
          onProgress(written, rawFd.length);
        }
      }
      if (remaining > 0 || written !== rawFd.length) {
        throw new Error(`rawfile copy short: written=${written} expect=${rawFd.length}`);
      }
    } finally {
      fs.closeSync(file);
    }
  }

  /** 引擎加载（幂等：同目录跳过；换目录由 native 侧重载）。失败时清掉沙箱模型目录自愈 */
  private static async ensureEngine(dir: string): Promise<void> {
    if (NmtBridge.loadedDir === dir) {
      return;
    }
    NmtBridge.nativeBusy = true;
    let res: NmtResult;
    try {
      res = await nmt.init(dir, 4) as NmtResult;
    } finally {
      NmtBridge.nativeBusy = false;
    }
    if (res.code !== 0) {
      // 沙箱模型可能损坏（历史半截文件等）：清掉包目录，下次翻译自动重新解压
      try {
        fs.rmdirSync(dir);
      } catch (e) {
        // 清理失败忽略（下次解压按覆盖模式进行）
      }
      NmtBridge.loadedDir = '';
      throw new TranslateError(OFFLINE_ENGINE_ID, 2601, `本地翻译引擎加载失败：${res.msg}`);
    }
    NmtBridge.loadedDir = dir;
  }

  /** native 结果码 → ArkTS TranslateError 码 */
  private static mapCode(nativeCode: number): number {
    if (nativeCode === 2602) {
      return 2604;  // 推理失败
    }
    return 2601;    // 引擎不可用（加载失败 / ABI 不支持 / 未加载）
  }
}

// resourceManager 类型引用（避免额外 import 泛滥的轻量别名）
declare type resourceManager_ResourceManager = import('@kit.LocalizationKit').resourceManager.ResourceManager;
