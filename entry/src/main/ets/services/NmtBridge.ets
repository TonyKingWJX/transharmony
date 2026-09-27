import { common } from '@kit.AbilityKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { resourceManager } from '@kit.LocalizationKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import nmt from 'libnmt.so';
import { TranslateError } from '../models/TranslationTypes';
import { OFFLINE_ENGINE_ID } from './OfflineTranslator';
import { ModelDownloader, PauseSignal } from './ModelDownloader';
import { settingsStore } from './SettingsStore';

/**
 * 离线翻译 native 桥（libnmt.so：CTranslate2 + SentencePiece）。
 *
 * 职责：
 *  - 模型包管理：目录约定 <filesDir>/offline/<packId>/<direction>/；缺失时从
 *    rawfile/offline/... 释放（chunked 拷贝，避免大文件整体入内存），无 rawfile 时
 *    从服务器下载（ModelDownloader：manifest 校验 + request.agent 断点续传）；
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

/** 解压/下载进度状态（AppStorage 'nmt_extract_state'，引导面板/管理页/翻译页共享） */
export interface NmtExtractState {
  running: boolean;
  paused: boolean;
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
  /** 会话内用户点过「下载」的语言包集合：决定队列范围与「继续」的续传范围（下载中英不再连带多语包） */
  private static sessionQueuedPacks: Set<string> = new Set<string>();
  private static extractRunning: boolean = false;
  /** 当前是否处于暂停态（管理页「暂停」后为 true，resume 清除） */
  private static pausedNow: boolean = false;
  /** 首译兜底路径直接下载中（不经 ensureAllExtracted 的队列，running 状态用它并入） */
  private static singleDownloading: boolean = false;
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
    NmtBridge.migrateLegacyModels();
  }

  /** 自带包时代模型一次性清理：从 v1.0.8（rawfile 内置模型）升级上来的安装，
   *  沙箱里留有旧解压模型且无版本记录——启动时删掉，统一走服务器下载 + manifest 版本管理。
   *  全新安装无目录、升级清理过一次后有标记，均不动（用户后来下载的模型不会被误删）。 */
  private static migrateLegacyModels(): void {
    if (settingsStore.isNmtModelsMigrated()) {
      return;
    }
    try {
      const dir = `${NmtBridge.context!.filesDir}/offline`;
      fs.statSync(dir);
      fs.rmdirSync(dir);
      hilog.info(0x0001, 'NmtBridge', `legacy bundled-era models removed: ${dir}`);
    } catch (e) {
      // 目录不存在（全新安装）或删除失败（残留会在下载时按覆盖模式处理）
    }
    settingsStore.setNmtModelsMigrated();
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

  // ---- 解压任务中心（管理页「下载/继续」与首译搭车共用） ----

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
      const s = JSON.parse(json) as NmtExtractState;
      s.paused = s.paused === true;
      return s;
    } catch (e) {
      const idle: NmtExtractState = {
        running: false, paused: false, packId: '', packLabel: '', overallPct: 0, failed: false, errMsg: ''
      };
      return idle;
    }
  }

  /** 后台下载指定语言包（管理页「下载」；幂等；队列运行中点其他包会在本轮结束后自动接续） */
  static downloadPack(packId: string): void {
    NmtBridge.extractionStarted = true;
    NmtBridge.sessionQueuedPacks.add(packId);
    NmtBridge.ensureAllExtracted().catch((e: Object): void => {
      // 失败状态已写入 AppStorage（failed=true），由界面提示重试
    });
  }

  /** 该包是否已加入本会话下载队列（排队中状态供管理页展示） */
  static isQueued(packId: string): boolean {
    return NmtBridge.sessionQueuedPacks.has(packId);
  }

  /** 请求暂停当前下载（管理页「暂停」；任务句柄保留，resume 时 Range 续传） */
  static pauseDownload(): void {
    ModelDownloader.requestPause();
    NmtBridge.pausedNow = true;
    NmtBridge.pushExtractState(false, '', true);
  }

  /** 继续下载（管理页「继续」；复用暂停任务句柄 Range 续传；范围仍限本会话点过的包） */
  static resumeDownload(): void {
    ModelDownloader.clearPause();
    NmtBridge.pausedNow = false;
    if (NmtBridge.sessionQueuedPacks.size === 0) {
      // 会话队列丢失（如进程重启后的残留暂停态）：退回全量下载
      for (const job of NmtBridge.EXTRACT_QUEUE) {
        NmtBridge.sessionQueuedPacks.add(job.packId);
      }
    }
    NmtBridge.ensureAllExtracted().catch((e: Object): void => {
      // 失败状态已写入 AppStorage（failed=true），由界面提示重试
    });
  }

  /** 删除语言包（管理页「删除」；释放引擎 + 清沙箱目录 + 清缓存残留，删完回到未下载态） */
  static deletePack(packId: string): void {
    if (NmtBridge.context === null) {
      return;
    }
    // 引擎可能持有该包方向的模型：整体释放（下次翻译自动重新加载）
    NmtBridge.releaseNow();
    // 暂停续传句柄仅在该包自身被删时作废（删其他包不能破坏其断点续传）
    if (NmtBridge.extractCurPackId === packId) {
      ModelDownloader.clearResume();
    }
    try {
      fs.rmdirSync(`${NmtBridge.context.filesDir}/offline/${packId}`);
    } catch (e) {
      // 目录不存在
    }
    // 清掉下载缓存残留（nmt_dl_*；暂停中其他包的续传文件保留）
    ModelDownloader.sweepTemp(NmtBridge.context);
    // 从会话队列移除：排队中的轮次不再把刚删的包重新拉回来
    NmtBridge.sessionQueuedPacks.delete(packId);
    // 删除后终止当前任务中心（正在下载同包时引用已失效，下次重下走新任务）
    if (NmtBridge.extractCurPackId === packId) {
      NmtBridge.extractCurPackId = '';
      NmtBridge.extractCurLabel = '';
      NmtBridge.pushExtractState(false, '', false);
    }
  }

  /** 第一个包下载完成时自动启用本地翻译（默认关闭 → 下载完成自动打开；可手动关闭） */
  private static autoEnableIfNeeded(): void {
    if (settingsStore.getOfflineEnabled()) {
      return;
    }
    settingsStore.setOfflineEnabled(true).then((): void => {
      AppStorage.setOrCreate('nmt_enabled_tick', Date.now());
    });
  }

  /** 包下载完成后自动打开该包开关（默认关 → 下载完成自动打开；之后可手动关闭） */
  private static autoOpenPackSwitch(packId: string): void {
    if (packId === 'zh-en') {
      settingsStore.setOfflinePackEnabled(true);
    } else {
      settingsStore.setOfflineMultiEnabled(true);
    }
  }

  /** 某方向包 model.bin 的本地字节数（已装返回实际大小，未装返回 -1） */
  private static installedModelBytes(packId: string, direction: OfflineDirection): number {
    try {
      return fs.statSync(`${NmtBridge.modelDir(packId, direction)}/model.bin`).size;
    } catch (e) {
      return -1;
    }
  }

  /** 未装方向包的 model.bin 体积：rawfile 优先，无 rawfile 从 manifest 取（都拿不到记 0，进度退化为单包百分比） */
  private static async pendingPackBytes(packId: string, direction: OfflineDirection): Promise<number> {
    if (NmtBridge.context === null) {
      return 0;
    }
    const rawName = `offline/${packId}/${direction}/model.bin`;
    try {
      const rawFd = await NmtBridge.context.resourceManager.getRawFd(rawName);
      const len = rawFd.length;
      NmtBridge.context.resourceManager.closeRawFd(rawName);
      return len;
    } catch (e) {
      try {
        const manifest = await ModelDownloader.fetchManifest(NmtBridge.context);
        return ModelDownloader.manifestPackSize(manifest, packId, direction);
      } catch (e2) {
        return 0;
      }
    }
  }

  /** 顺序下载会话队列中未就绪的包（管理页「下载/继续」；幂等；进度按本轮所选包累计）。
   *  轮内运行中又点选其他包时，本轮结束后自动再来一轮接续（新包进度从 0 计到 100）。 */
  static async ensureAllExtracted(): Promise<void> {
    if (NmtBridge.extractRunning) {
      return;
    }
    NmtBridge.extractRunning = true;
    NmtBridge.singleDownloading = false;  // 队列接管后，单包搭车下载的进度让位给队列口径
    NmtBridge.extractLastPct = -1;
    try {
      for (; ; ) {
        // 本轮范围：会话内点过的包 × 全部方向（含已装方向——其字节数预记进分子，保证进度单调）
        const jobs: ExtractJobDef[] = [];
        for (const job of NmtBridge.EXTRACT_QUEUE) {
          if (NmtBridge.sessionQueuedPacks.has(job.packId)) {
            jobs.push(job);
          }
        }
        let hasPending = false;
        for (const job of jobs) {
          if (!NmtBridge.modelInstalled(job.packId, job.direction)) {
            hasPending = true;
            break;
          }
        }
        if (!hasPending) {
          break;
        }
        // 统计本轮总字节（仅 model.bin 计入；每轮重算，不再跨轮累加）
        const sizes: number[] = [];
        const preInstalled: boolean[] = [];
        let total = 0;
        let done = 0;
        for (const job of jobs) {
          const installedBytes = NmtBridge.installedModelBytes(job.packId, job.direction);
          preInstalled.push(installedBytes >= 0);
          let size: number;
          if (installedBytes >= 0) {
            size = installedBytes;
            done += size;
          } else {
            size = await NmtBridge.pendingPackBytes(job.packId, job.direction);
          }
          sizes.push(size);
          total += size;
        }
        NmtBridge.extractTotalBytes = total;
        NmtBridge.extractDoneBytes = done;
        NmtBridge.extractLastPct = total > 0 ? Math.floor(done * 100 / total) : -1;
        for (let i = 0; i < jobs.length; i++) {
          const job = jobs[i];
          if (!NmtBridge.sessionQueuedPacks.has(job.packId)) {
            // 本轮中该包被用户删除：分母剔除其字节（下一轮重新统计），进度保持一致
            NmtBridge.extractTotalBytes = Math.max(0, NmtBridge.extractTotalBytes - sizes[i]);
            if (preInstalled[i]) {
              NmtBridge.extractDoneBytes = Math.max(0, NmtBridge.extractDoneBytes - sizes[i]);
            }
            continue;
          }
          if (NmtBridge.modelInstalled(job.packId, job.direction)) {
            if (!preInstalled[i]) {
              // 轮内被翻译搭车任务装好：字节数补进分子
              NmtBridge.extractDoneBytes += sizes[i];
            }
            continue;  // 已就绪（可能是首译已解压）
          }
          NmtBridge.extractCurPackId = job.packId;
          NmtBridge.extractCurLabel = job.label;
          NmtBridge.pushExtractState(false, '');
          const base = NmtBridge.extractDoneBytes;
          const key = `${job.packId}/${job.direction}`;
          const existing = NmtBridge.extractJobs.get(key);
          if (existing !== undefined) {
            await existing;  // 翻译搭车等共享任务在途：复用同一任务，不重复下载
          } else {
            const p = NmtBridge.doEnsureModel(job.packId, job.direction,
              NmtBridge.modelDir(job.packId, job.direction),
              (written: number, _total: number): void => {
                NmtBridge.pushProgress(base + written);
              });
            NmtBridge.extractJobs.set(key, p);
            const cleanup = (): void => {
              NmtBridge.extractJobs.delete(key);
            };
            p.then(cleanup, cleanup);
            await p;
          }
          NmtBridge.extractDoneBytes = base + sizes[i];  // 绝对赋值：进度回调已按 base+written 写回字段，避免叠加双计
          NmtBridge.autoEnableIfNeeded();  // 第一个包下载完成自动启用总开关
          NmtBridge.autoOpenPackSwitch(job.packId);  // 下载完成自动打开该包开关
        }
      }
      NmtBridge.extractRunning = false;
      NmtBridge.pushExtractState(false, '');
    } catch (e) {
      NmtBridge.extractRunning = false;
      if (e instanceof PauseSignal) {
        // 用户主动暂停：任务句柄与缓存保留，resume 时同任务 Range 续传
        NmtBridge.pushExtractState(false, '', true);
        return;
      }
      NmtBridge.pushExtractState(true, e instanceof Error ? e.message : String(e));
      throw e as Error;
    }
  }

  private static pushProgress(doneBytes: number): void {
    // 写回字段：pushExtractState 的 overallPct 读字段而非参数，不写回会导致应用内进度恒 0%
    NmtBridge.extractDoneBytes = doneBytes;
    const pct = NmtBridge.extractTotalBytes > 0
      ? Math.floor(doneBytes * 100 / NmtBridge.extractTotalBytes) : 0;
    if (pct !== NmtBridge.extractLastPct) {
      NmtBridge.extractLastPct = pct;
      NmtBridge.pushExtractState(false, '');
    }
  }

  private static pushExtractState(failed: boolean, errMsg: string, paused: boolean = false): void {
    const state: NmtExtractState = {
      running: (NmtBridge.extractRunning || NmtBridge.singleDownloading) && !paused,
      paused: paused,
      packId: NmtBridge.extractCurPackId,
      packLabel: NmtBridge.extractCurLabel,
      // 按包累计口径，进度单调递增，直接计算（不再用 max 防回跳）
      overallPct: NmtBridge.extractTotalBytes > 0
        ? Math.floor(NmtBridge.extractDoneBytes * 100 / NmtBridge.extractTotalBytes) : 0,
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

  /** 确保单个模型包就绪（翻译路径入口；与后台队列共享 extractJobs 同一任务，防重复下载/首译搭车互踩） */
  private static async ensureModel(packId: string, direction: OfflineDirection, dir: string): Promise<void> {
    const key = `${packId}/${direction}`;
    let job = NmtBridge.extractJobs.get(key);
    if (job === undefined) {
      job = NmtBridge.doEnsureModel(packId, direction, dir, (written: number, total: number): void => {
        // 首译兜底路径直接触发下载：单包口径同步进度（管理页/翻译页可见）
        // 后台队列在跑时让位：进度口径由队列维护，这里只等任务完成
        if (NmtBridge.extractRunning) {
          return;
        }
        NmtBridge.extractTotalBytes = total;
        NmtBridge.extractDoneBytes = written;
        NmtBridge.extractLastPct = total > 0 ? Math.floor(written * 100 / total) : 0;
        NmtBridge.extractCurPackId = packId;
        NmtBridge.extractCurLabel = direction === 'any' ? '多语本地包'
          : (direction === 'zh2en' ? '中→英' : '英→中');
        NmtBridge.singleDownloading = true;
        NmtBridge.pushExtractState(false, '', NmtBridge.pausedNow);
      });
      NmtBridge.extractJobs.set(key, job);
      const cleanup = (): void => {
        NmtBridge.extractJobs.delete(key);
      };
      job.then(cleanup, cleanup);
    }
    try {
      await job;
      if (NmtBridge.singleDownloading) {
        NmtBridge.singleDownloading = false;
        NmtBridge.pushExtractState(false, '', false);
      }
      NmtBridge.autoEnableIfNeeded();  // 第一个包下载完成自动启用总开关
      NmtBridge.autoOpenPackSwitch(packId);  // 下载完成自动打开该包开关
    } catch (e) {
      if (NmtBridge.singleDownloading) {
        NmtBridge.singleDownloading = false;
        if (e instanceof PauseSignal) {
          NmtBridge.pushExtractState(false, '', true);
        } else {
          NmtBridge.pushExtractState(true, e instanceof Error ? e.message : String(e), false);
        }
      }
      throw e as Error;
    }
  }

  /** 模型文件缺失时从 rawfile 释放（安装包内置形态）；无 rawfile 则从服务器下载（manifest 校验）。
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
    // rawfile 优先（安装包内置形态）；无 rawfile 走服务器下载（ModelDownloader 统一校验落位）
    if (!NmtBridge.hasRawModel(packId, direction)) {
      await ModelDownloader.ensurePack(NmtBridge.context, packId, direction, dir, onProgress);
      return;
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
