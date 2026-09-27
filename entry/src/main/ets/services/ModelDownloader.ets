import { common } from '@kit.AbilityKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { http } from '@kit.NetworkKit';
import { request } from '@kit.BasicServicesKit';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { TranslateError } from '../models/TranslationTypes';
import { OFFLINE_ENGINE_ID } from './OfflineTranslator';

/**
 * 离线翻译模型下载器（服务器静态托管 + manifest 校验）。
 *
 * ⚠️ 换域名/换服务器只改下面的 MODEL_BASE_URLS（多个候选按序尝试，全部失败才报错）；
 * manifest.json 由 tools/gen-manifest.mjs 生成后随模型一起上传，含每个文件的 size + SHA-256。
 *
 * 下载策略：
 *  - manifest.json 与小文件（<5MB）：http 一次拉取入内存，直接落盘；
 *  - model.bin 大文件：request.agent 后台下载（进度 + 断点续传），saveas 只能落 cache
 *    目录（官方约束），下载完校验大小后 fs.renameSync 挪到 <filesDir>/offline/ 目标位置；
 *  - 后台任务仅显示进度通知（VISIBILITY_PROGRESS），完成/失败自动退出；新建任务前清理
 *    历史遗留孤儿任务（应用重启/恢复失败滞留），避免通知栏堆积；
 *  - 所有文件下载后按 manifest 的 size + SHA-256 校验，不匹配清掉重试，防止半截包。
 */

/** 模型服务器地址（换域名/换服务器只改这里；顺序即优先级） */
const MODEL_BASE_URLS: string[] = ['https://YOUR-MODEL-SERVER.example/models'];

/** 小文件阈值：http 一次拉取入内存的上限（超过走 request.agent 后台下载） */
const SMALL_FILE_MAX = 5 * 1024 * 1024;

/** SHA-256 校验分块大小 */
const HASH_CHUNK = 4 * 1024 * 1024;

/** 日志 tag（真机排查用：hilog | grep ModelDownloader） */
const TAG = 'ModelDownloader';
const DOMAIN = 0x0001;

/** manifest 里单个文件的清单项（tools/gen-manifest.mjs 生成） */
export interface ModelManifestFile {
  name: string;
  size: number;
  sha256: string;
  path: string;
}

/** manifest 里单个方向的包项 */
export interface ModelManifestPack {
  id: string;
  direction: string;
  version: number;
  totalSize: number;
  files: ModelManifestFile[];
}

/** 服务器模型清单 */
export interface ModelManifest {
  schemaVersion: number;
  packVersion: number;
  updatedAt: string;
  packs: ModelManifestPack[];
}

/** 暂停信号（用户主动暂停，非错误；NmtBridge 捕获后置 paused 状态，不清进度） */
export class PauseSignal extends Error {
  constructor() {
    super('download paused');
  }
}

export class ModelDownloader {
  /** 进程内缓存一份 manifest（每个应用生命周期拉一次） */
  private static manifestCache: ModelManifest | null = null;

  /** 暂停请求（NmtBridge.pauseDownload 置位，下一个进度回调时真正 pause 任务） */
  private static pauseRequested: boolean = false;
  /** 暂停中的任务（resume 时复用同一任务句柄，走 Range 断点续传） */
  private static resumeTask: request.agent.Task | null = null;
  private static resumeUrl: string = '';
  private static resumeCacheName: string = '';

  /** 拉取模型清单（多个 base URL 按序尝试；单次进程内缓存） */
  static async fetchManifest(context: common.Context): Promise<ModelManifest> {
    if (ModelDownloader.manifestCache !== null) {
      return ModelDownloader.manifestCache;
    }
    let lastErr: Error = new Error('未尝试任何服务器');
    for (const base of MODEL_BASE_URLS) {
      try {
        const json = await ModelDownloader.httpGetString(`${base}/manifest.json`);
        const manifest = JSON.parse(json) as ModelManifest;
        if (manifest.packs === undefined || manifest.packs.length === 0) {
          throw new Error('清单格式非法（packs 为空）');
        }
        ModelDownloader.manifestCache = manifest;
        return manifest;
      } catch (e) {
        lastErr = e instanceof Error ? e : new Error(String(e));
      }
    }
    throw ModelDownloader.wrapError(lastErr, '模型清单获取失败');
  }

  /** 清单里是否带该方向包（换模型/换服务器后客户端自动跟随） */
  static manifestHas(manifest: ModelManifest, packId: string, direction: string): boolean {
    return ModelDownloader.packOf(manifest, packId, direction) !== null;
  }

  /** 清单里该方向包的总体积（字节；无该项返回 0） */
  static manifestPackSize(manifest: ModelManifest, packId: string, direction: string): number {
    const pack = ModelDownloader.packOf(manifest, packId, direction);
    return pack === null ? 0 : pack.totalSize;
  }

  /** 清单里该方向包的项（无则 null） */
  private static packOf(manifest: ModelManifest, packId: string, direction: string): ModelManifestPack | null {
    for (const p of manifest.packs) {
      if (p.id === packId && p.direction === direction) {
        return p;
      }
    }
    return null;
  }

  /** 请求暂停（在途下载在下一个进度回调时暂停；任务句柄保留供 resume） */
  static requestPause(): void {
    ModelDownloader.pauseRequested = true;
  }

  /** 清除暂停请求（resume 前调用） */
  static clearPause(): void {
    ModelDownloader.pauseRequested = false;
  }

  /** 作废暂停续传状态（删除语言包时调用；任务句柄与 cache 文件一并清理，避免续传引用已删文件） */
  static clearResume(): void {
    const task = ModelDownloader.resumeTask;
    ModelDownloader.resumeTask = null;
    ModelDownloader.resumeUrl = '';
    ModelDownloader.resumeCacheName = '';
    if (task !== null) {
      request.agent.remove(task.tid).then((): void => {
        // 清理完成
      }).catch((): void => {
        // 任务可能已自行结束，忽略
      });
    }
  }

  /** 下载一个方向包的全部文件（落位 <dir>/；幂等：已就绪的文件跳过；暂停抛 PauseSignal）。
   *  进度按包累计上报：已完成的文件字节数之和 + 当前文件已写入，分母 = 整包 totalSize。 */
  static async ensurePack(context: common.Context, packId: string, direction: string,
    dir: string, onProgress?: (written: number, total: number) => void): Promise<void> {
    const manifest = await ModelDownloader.fetchManifest(context);
    const pack = ModelDownloader.packOf(manifest, packId, direction);
    if (pack === null) {
      throw new TranslateError(OFFLINE_ENGINE_ID, 2603,
        `服务器清单中没有 ${packId}/${direction} 模型包`);
    }
    try {
      fs.mkdirSync(dir, true);
    } catch (e) {
      // 目录已存在
    }
    if (ModelDownloader.pauseRequested) {
      throw new PauseSignal();
    }
    let doneBefore = 0;  // 包内已完成文件的字节数（累计进度的基线）
    for (const mf of pack.files) {
      if (ModelDownloader.pauseRequested) {
        throw new PauseSignal();  // 文件间暂停点（小文件阶段秒级生效）
      }
      if (ModelDownloader.fileReady(dir, mf)) {
        doneBefore += mf.size;
        if (onProgress !== undefined) {
          onProgress(doneBefore, pack.totalSize);
        }
        continue;
      }
      const url = `${ModelDownloader.pickBase()}/${mf.path}`;
      hilog.info(DOMAIN, TAG, `start ${mf.name} size=${mf.size}`);
      await ModelDownloader.downloadFile(context, url, `${dir}/${mf.name}`, mf,
        onProgress === undefined ? undefined
          : (written: number): void => onProgress(doneBefore + written, pack.totalSize));
      doneBefore += mf.size;
    }
  }

  /** 下载单文件：小文件 http 直拉，大文件 request.agent 后台下载；统一按清单校验。
   *  暂停信号原样透传（不当作失败、不清缓存文件）。 */
  private static async downloadFile(context: common.Context, url: string, destPath: string,
    mf: ModelManifestFile, onProgress?: (written: number) => void): Promise<void> {
    try {
      if (mf.size <= SMALL_FILE_MAX) {
        await ModelDownloader.downloadSmall(url, destPath, onProgress);
      } else {
        await ModelDownloader.downloadBig(context, url, destPath, mf, onProgress);
      }
      const actual = fs.statSync(destPath).size;
      if (actual !== mf.size) {
        throw new Error(`大小不匹配：期望 ${mf.size}，实际 ${actual}`);
      }
      const hash = await ModelDownloader.sha256Of(destPath);
      if (hash !== mf.sha256) {
        throw new Error('SHA-256 校验失败');
      }
      hilog.info(DOMAIN, TAG, `ok ${mf.name} size=${actual}`);
    } catch (e) {
      if (e instanceof PauseSignal) {
        throw e;  // 暂停：部分文件保留，resume 续传
      }
      hilog.error(DOMAIN, TAG, `fail ${mf.name}: ${e instanceof Error ? e.message : String(e)}`);
      // 半截/损坏文件清掉，下次重下
      try {
        fs.unlinkSync(destPath);
      } catch (e2) {
        // 文件不存在
      }
      throw ModelDownloader.wrapError(e instanceof Error ? e : new Error(String(e)), '模型文件下载失败');
    }
  }

  /** 小文件：http 一次拉取入内存直接落盘 */
  private static async downloadSmall(url: string, destPath: string,
    onProgress?: (written: number) => void): Promise<void> {
    const buf = await ModelDownloader.httpGetBuffer(url);
    const file = fs.openSync(destPath, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
    fs.writeSync(file.fd, buf);
    fs.closeSync(file);
    if (onProgress !== undefined) {
      onProgress(buf.byteLength);
    }
  }

  /** 大文件：request.agent 后台下载（断点续传 + 暂停/继续），完事从 cache 挪到目标位置。
   *  saveas 落点可能与 context.cacheDir 不同根（app 级 cache vs haps 级 cache），
   *  完成后探测两个候选位置找实际文件；rename 失败降级为分块拷贝。 */
  private static async downloadBig(context: common.Context, url: string, destPath: string,
    mf: ModelManifestFile, onProgress?: (written: number) => void): Promise<void> {
    // 断点续传：同 URL 有暂停中的任务则复用句柄继续（resume 续传，不从头下）
    let task: request.agent.Task;
    let cacheName: string;
    let isResume = false;
    if (ModelDownloader.resumeTask !== null && ModelDownloader.resumeUrl === url) {
      task = ModelDownloader.resumeTask;
      cacheName = ModelDownloader.resumeCacheName;
      ModelDownloader.resumeTask = null;
      ModelDownloader.resumeUrl = '';
      ModelDownloader.resumeCacheName = '';
      isResume = true;
      hilog.info(DOMAIN, TAG, `resume task for ${mf.name}`);
    } else {
      // 清理无句柄引用的历史遗留任务（应用重启/恢复失败滞留，通知随之消失）+ 清扫缓存残留；
      // 有暂停续传句柄时两者都保留
      await ModelDownloader.reapStaleTasks(context);
      ModelDownloader.sweepCache(context, ModelDownloader.resumeCacheName);
      cacheName = `nmt_dl_${Date.now()}_${mf.name}`;
      const config: request.agent.Config = {
        action: request.agent.Action.DOWNLOAD,
        url: url,
        title: '翻译模型包',
        saveas: cacheName,
        gauge: true,
        overwrite: true,
        network: request.agent.Network.ANY,
        // 仅进度通知（API 21+）：下载中一条进度通知，完成/失败自动退出，不遗留
        notification: { visibility: request.agent.VISIBILITY_PROGRESS }
      };
      task = await request.agent.create(context, config);
    }
    let paused = false;
    try {
      await ModelDownloader.awaitTask(task, url, cacheName, mf, onProgress, isResume);
      if (ModelDownloader.resumeTask !== null) {
        // 刚发生了暂停：任务句柄与缓存文件都保留，resume 时同任务续传
        hilog.info(DOMAIN, TAG, `paused ${mf.name}`);
        paused = true;
        throw new PauseSignal();
      }
      const cachePath = ModelDownloader.locateCacheFile(context, cacheName);
      const actual = fs.statSync(cachePath).size;
      if (actual !== mf.size) {
        throw new Error(`下载不完整：期望 ${mf.size}，实际 ${actual}`);
      }
      ModelDownloader.moveToDest(cachePath, destPath);
      hilog.info(DOMAIN, TAG, `moved ${mf.name} -> ${destPath}`);
    } finally {
      // 未暂停：清掉缓存残留与任务；awaitTask 失败（启动/恢复失败等）同样清理，
      // 不把暂停/失败任务滞留在系统下载服务里堆积通知。暂停中则两者都保留（resume 复用）。
      if (!paused && ModelDownloader.resumeTask === null) {
        ModelDownloader.sweepCache(context, '');
        try {
          await request.agent.remove(task.tid);
        } catch (e) {
          // 清理失败忽略
        }
      }
    }
  }

  /** 清理无句柄引用的历史遗留任务（应用重启/恢复失败后滞留在系统下载服务的任务），
   *  其进度通知一并消失；仅处理本模型服务器的下载任务（search 覆盖近 24h）。 */
  private static async reapStaleTasks(context: common.Context): Promise<void> {
    let ids: string[] = [];
    try {
      ids = await new Promise<string[]>((resolve: (v: string[]) => void,
        reject: (e: Error) => void): void => {
        request.agent.search((err: Error, data: string[]): void => {
          if (err) {
            reject(err);
            return;
          }
          resolve(data);
        });
      });
    } catch (e) {
      return;  // 查询失败不阻塞下载
    }
    let reaped = 0;
    for (const id of ids) {
      if (ModelDownloader.resumeTask !== null && id === ModelDownloader.resumeTask.tid) {
        continue;  // 当前暂停续传句柄引用的任务保留
      }
      try {
        const info = await new Promise<request.agent.TaskInfo>((resolve: (v: request.agent.TaskInfo) => void,
          reject: (e: Error) => void): void => {
          request.agent.show(id, (err: Error, data: request.agent.TaskInfo): void => {
            if (err) {
              reject(err);
              return;
            }
            resolve(data);
          });
        });
        if (info.action !== request.agent.Action.DOWNLOAD) {
          continue;
        }
        const taskUrl: string = info.url ?? '';
        let matched = false;
        for (const base of MODEL_BASE_URLS) {
          if (taskUrl.startsWith(base)) {
            matched = true;
            break;
          }
        }
        if (!matched) {
          continue;  // 非本下载器的任务不动
        }
        await request.agent.remove(id);
        reaped++;
      } catch (e) {
        // 单个查询/移除失败忽略（21900006 任务已不存在等）
      }
    }
    if (reaped > 0) {
      hilog.info(DOMAIN, TAG, `reaped ${reaped} stale tasks`);
    }
  }

  /** 探测下载文件的实际 cache 位置（saveas 落点可能与 context.cacheDir 不同根） */
  private static locateCacheFile(context: common.Context, cacheName: string): string {
    const candidates: string[] = [`${context.cacheDir}/${cacheName}`];
    try {
      const appCtx = context.getApplicationContext();
      if (appCtx.cacheDir !== context.cacheDir) {
        candidates.push(`${appCtx.cacheDir}/${cacheName}`);
      }
    } catch (e) {
      // 应用级上下文获取失败，只用第一候选
    }
    for (const c of candidates) {
      try {
        fs.statSync(c);
        return c;
      } catch (e) {
        // 不在此位置，试下一个
      }
    }
    hilog.error(DOMAIN, TAG, `cache file not found: ${cacheName}, tried ${candidates.length} roots`);
    throw new Error('下载文件未找到（cache 目录不匹配），请重试');
  }

  /** 挪移到目标位置：rename 优先，失败降级为分块拷贝 + 删除源文件 */
  private static moveToDest(cachePath: string, destPath: string): void {
    try {
      fs.renameSync(cachePath, destPath);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, `rename failed, fallback to copy: ${e instanceof Error ? e.message : String(e)}`);
      const src = fs.openSync(cachePath, fs.OpenMode.READ_ONLY);
      const file = fs.openSync(destPath, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      try {
        const buf = new ArrayBuffer(HASH_CHUNK);
        let offset = 0;
        for (; ; ) {
          const got = fs.readSync(src.fd, buf, { offset: offset, length: HASH_CHUNK });
          if (got <= 0) {
            break;
          }
          fs.writeSync(file.fd, buf, { length: got });
          offset += got;
        }
      } finally {
        fs.closeSync(src);
        fs.closeSync(file);
      }
      try {
        fs.unlinkSync(cachePath);
      } catch (e2) {
        // 清理失败忽略
      }
    }
  }

  /** 清扫 cache 里的 nmt_dl_* 下载残留（供 deletePack 调用；暂停续传中的文件保留） */
  static sweepTemp(context: common.Context): void {
    ModelDownloader.sweepCache(context, ModelDownloader.resumeCacheName);
  }

  /** 清扫 cache 里的 nmt_dl_* 残留（keep 非空时保留该文件；两个 cache 根都扫） */
  private static sweepCache(context: common.Context, keep: string): void {
    const roots: string[] = [context.cacheDir];
    try {
      const appCtx = context.getApplicationContext();
      if (appCtx.cacheDir !== context.cacheDir) {
        roots.push(appCtx.cacheDir);
      }
    } catch (e) {
      // 应用级上下文获取失败，只扫第一根
    }
    for (const root of roots) {
      try {
        const files = fs.listFileSync(root);
        for (const f of files) {
          if (f.startsWith('nmt_dl_') && f !== keep) {
            try {
              fs.unlinkSync(`${root}/${f}`);
            } catch (e) {
              // 单个清理失败忽略
            }
          }
        }
      } catch (e) {
        // 目录不存在或不可读
      }
    }
  }

  /** 等待任务结束（completed/failed；暂停请求 → 任务 pause 后抛 PauseSignal，部分文件留在 cache 供续传）。
   *  isResume=true 时经 task.resume 恢复暂停任务——start 仅允许新建/失败/停止任务，
   *  对 PAUSED 任务调 start 报 21900007（wrong task state），必须用 resume。 */
  private static async awaitTask(task: request.agent.Task, url: string, cacheName: string,
    mf: ModelManifestFile, onProgress?: (written: number) => void, isResume: boolean = false): Promise<void> {
    await new Promise<void>((resolve, reject) => {
      let pauseTriggered = false;
      task.on('progress', (p: request.agent.Progress): void => {
        if (onProgress !== undefined) {
          onProgress(p.processed);
        }
        if (ModelDownloader.pauseRequested && !pauseTriggered) {
          pauseTriggered = true;
          task.pause((err: Error): void => {
            if (err) {
              reject(new Error(`暂停任务失败：${err.message}`));
              return;
            }
            // 任务句柄与缓存文件都保留，resume 时同任务续传
            ModelDownloader.resumeTask = task;
            ModelDownloader.resumeUrl = url;
            ModelDownloader.resumeCacheName = cacheName;
            resolve();
          });
        }
      });
      task.on('completed', (): void => resolve());
      task.on('failed', (p: request.agent.Progress): void => {
        reject(new Error(`下载任务失败（state=${p.state}）`));
      });
      const kick = (err: Error): void => {
        if (err) {
          reject(new Error(isResume ? `恢复下载任务失败：${err.message}` : `下载任务启动失败：${err.message}`));
        }
      };
      if (isResume) {
        task.resume(kick);
      } else {
        task.start(kick);
      }
    });
  }

  /** 文件是否已就绪（存在且大小与清单一致；SHA 全量校验只在首次下载时做） */
  private static fileReady(dir: string, mf: ModelManifestFile): boolean {
    try {
      return fs.statSync(`${dir}/${mf.name}`).size === mf.size;
    } catch (e) {
      return false;
    }
  }

  private static async sha256Of(path: string): Promise<string> {
    const md = cryptoFramework.createMd('SHA256');
    const file = fs.openSync(path, fs.OpenMode.READ_ONLY);
    try {
      const buf = new ArrayBuffer(HASH_CHUNK);
      let offset = 0;
      for (; ; ) {
        const got = fs.readSync(file.fd, buf, { offset: offset, length: HASH_CHUNK });
        if (got <= 0) {
          break;
        }
        await md.update({ data: new Uint8Array(buf.slice(0, got)) });
        offset += got;
      }
    } finally {
      fs.closeSync(file);
    }
    const digest = await md.digest();
    const bytes = new Uint8Array(digest.data);
    let hex = '';
    for (const b of bytes) {
      hex += b.toString(16).padStart(2, '0');
    }
    return hex;
  }

  private static async httpGetString(url: string): Promise<string> {
    const req = http.createHttp();
    try {
      const res = await req.request(url, {
        method: http.RequestMethod.GET,
        expectDataType: http.HttpDataType.STRING,
        connectTimeout: 10000,
        readTimeout: 30000,
      });
      if (res.responseCode !== 200) {
        throw new Error(`HTTP ${res.responseCode}`);
      }
      return res.result as string;
    } finally {
      req.destroy();
    }
  }

  private static async httpGetBuffer(url: string): Promise<ArrayBuffer> {
    const req = http.createHttp();
    try {
      const res = await req.request(url, {
        method: http.RequestMethod.GET,
        expectDataType: http.HttpDataType.ARRAY_BUFFER,
        connectTimeout: 10000,
        readTimeout: 60000,
      });
      if (res.responseCode !== 200) {
        throw new Error(`HTTP ${res.responseCode}`);
      }
      return res.result as ArrayBuffer;
    } finally {
      req.destroy();
    }
  }

  /** 下载 base（恒取首个候选；多候选的按序回退由 fetchManifest 承担） */
  private static pickBase(): string {
    return MODEL_BASE_URLS[0];
  }

  private static wrapError(e: Error, prefix: string): TranslateError {
    return new TranslateError(OFFLINE_ENGINE_ID, 2603, `${prefix}：${e.message}（请检查网络后重试）`);
  }
}
