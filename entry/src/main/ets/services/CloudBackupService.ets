import { cloudSync, fileIo as fs, fileUri } from '@kit.CoreFileKit';
import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { BackupService, BackupPayload, cloudBackupFileName } from './BackupService';
import { settingsStore } from './SettingsStore';
import { devLogStore } from './DevLogStore';
import { deviceDisplayName, deviceTagFromFileName, sanitizeFileTag } from '../utils/DeviceName';

/**
 * 云空间备份与恢复（华为云空间·端云文件协同）：
 * - 备份：复用 BackupService 的载荷收集与加密（恒无密码 THBK2，与本地无密码备份同构），
 *   写入云同步沙箱目录 context.cloudFileDir（/data/storage/el2/cloud），
 *   端云协同服务自动将文件同步上云并同步至同账号其他鸿蒙设备，实现换机迁移。
 * - 前提：AppScope/app.json5 配置 cloudFileSyncEnabled: true，且用户在
 *   「设置 > 云空间」中打开鸿译的同步开关；低版本设备（无 CloudSync 系统能力）入口隐藏。
 * - 同步状态：FileSync 订阅 progress（监听与触发必须同一对象，进程内复用），
 *   备份时仅上传侧状态更新 AppStorage（后台元数据下行不干扰）；恢复拉取
 *   （pullRemoteSync）时下载侧也更新（同步中/失败），弱网/低电/高温按官方
 *   功耗管控会延迟上云，展示为「等待上云」而非失败。FileSync.start 并发受限，
 *   只在用户主动备份/打开恢复列表时调用，勿高频。
 * - 恢复：列出目录内 .htrans（Stat.location：1 仅本地未上云 / 2 仅云上 / 3 两端），
 *   仅云上文件先经 CloudFileCache 下载到本机（并发上限 10，单文件安全），
 *   再走 BackupService.parse + apply，密码固定空串（云备份恒无密码）。
 * - 删除：unlink 云目录内文件会同步删除云端与各端副本，用于清理历史备份腾出云空间。
 */

/** 云备份条目（恢复/删除列表用） */
export interface CloudBackupItem {
  path: string;
  /** file:// 形式 URI（CloudFileCache 下载入参） */
  uri: string;
  fileName: string;
  /** 字节 */
  size: number;
  /** 秒级时间戳（fs.Stat.mtime） */
  mtime: number;
  /** fs.Stat.location：1 仅本地未上云 / 2 仅云上 / 3 本地+云上 */
  location: number;
  /** 来源设备标识（文件名解析；旧格式无标识为空串，列表不展示） */
  deviceLabel: string;
}

/** AppStorage 键：云同步状态（值见下方状态常量） */
export const CLOUD_SYNC_STATE_KEY = 'cloud_backup_sync_state';
/** AppStorage 键：失败/等待原因文案（状态为失败/等待时非空，其余为空串） */
export const CLOUD_SYNC_ERR_KEY = 'cloud_backup_sync_err';

/** 云同步状态值 */
export const CLOUD_SYNC_IDLE = 0;      // 空闲/未知
export const CLOUD_SYNC_UPLOADING = 1; // 同步中
export const CLOUD_SYNC_DONE = 2;      // 已上云
export const CLOUD_SYNC_FAILED = 3;    // 上云失败
export const CLOUD_SYNC_WAITING = 4;   // 等待上云（无网/低电/温度等功耗管控）

/** fs.Stat.location 位标志（LocationType 枚举未随 fileIo 命名空间导出，取字面量：LOCAL=1、CLOUD=2） */
const LOC_LOCAL = 1;
const LOC_CLOUD = 2;

export class CloudBackupService {
  /** FileSync 实例：官方约束「添加监听的对象和触发同步的对象保持一致」，进程内复用 */
  private static fileSync: cloudSync.FileSync | null = null;
  private static listening: boolean = false;
  /** 本次 start 由恢复列表拉取触发：progress 才更新下载侧状态（后台元数据下行仍不干扰备份展示） */
  private static pulling: boolean = false;

  /** 设备是否支持端云文件协同（不支持时数据区隐藏云备份入口，优雅降级） */
  static isSupported(ctx: common.UIAbilityContext): boolean {
    try {
      if (!canIUse('SystemCapability.FileManagement.DistributedFileService.CloudSync.Core')) {
        return false;
      }
      return ctx.cloudFileDir.length > 0;
    } catch (e) {
      return false;
    }
  }

  /** 备份到云空间（恒含插件、恒无密码）。返回文件名；失败抛错（已采集日志） */
  static async backupToCloud(ctx: common.UIAbilityContext): Promise<string> {
    try {
      return await CloudBackupService.doBackupToCloud(ctx);
    } catch (e) {
      devLogStore.append('error', 'cloud-backup', '云空间备份失败：' + ((e instanceof Error) ? e.message : String(e)));
      throw e instanceof Error ? e : new Error(String(e));
    }
  }

  private static async doBackupToCloud(ctx: common.UIAbilityContext): Promise<string> {
    const payload = await BackupService.collectPayload(ctx, true);
    const bytes = await BackupService.payloadToBytesNoPassword(payload);
    const dir = ctx.cloudFileDir;
    if (!(await fs.access(dir))) {
      await fs.mkdir(dir, true);
    }
    const now = Date.now();
    const path = dir + '/' + cloudBackupFileName(now, sanitizeFileTag(deviceDisplayName()));
    const file: fs.File = await fs.open(path, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
    try {
      await fs.write(file.fd, bytes.buffer);
    } finally {
      await fs.close(file);
    }
    await settingsStore.setLastBackupAt(now);
    CloudBackupService.triggerSync();
    return path.substring(path.lastIndexOf('/') + 1);
  }

  /** 触发上云并持续跟踪状态（仅用户主动备份时调用，避免 start() 高频调用拖垮整机） */
  private static triggerSync(): void {
    try {
      if (CloudBackupService.fileSync === null) {
        CloudBackupService.fileSync = new cloudSync.FileSync();
      }
      const s = CloudBackupService.fileSync!;
      if (!CloudBackupService.listening) {
        s.on('progress', (pg: cloudSync.SyncProgress) => {
          CloudBackupService.onProgress(pg.state, pg.error);
        });
        CloudBackupService.listening = true;
      }
      CloudBackupService.setSyncState(CLOUD_SYNC_UPLOADING, '');
      s.start().catch((e: BusinessError) => {
        // 13600001（同步服务未就绪：开关未开/云空间版本低）为硬失败需用户处置；
        // 22400001 云未就绪 / 22400002 无网 / 22400003 低电 属等待类，稍后或处置后自动上云
        if (e.code === 13600001) {
          CloudBackupService.setSyncState(CLOUD_SYNC_FAILED, CloudBackupService.humanizeStartErr(e.code, e.message));
        } else {
          CloudBackupService.setSyncState(CLOUD_SYNC_WAITING, CloudBackupService.humanizeStartErr(e.code, e.message));
        }
      });
    } catch (e) {
      devLogStore.append('error', 'cloud-backup', '触发云同步失败：' + ((e instanceof Error) ? e.message : String(e)));
      CloudBackupService.setSyncState(CLOUD_SYNC_IDLE, '');
    }
  }

  /**
   * 触发云端清单拉取（恢复列表打开时调用；用户主动动作，符合 start() 并发受限约束）。
   * ⚠️ 重装后本机云沙箱镜像为空，云端文件清单不会自动下行——必须 start() 拉一次，
   * 列表才能看到云端备份（真机实测：不去拉只能去系统设置切同步开关强制同步）。
   */
  static pullRemoteSync(): void {
    const st = AppStorage.get<number>(CLOUD_SYNC_STATE_KEY) ?? CLOUD_SYNC_IDLE;
    if (st === CLOUD_SYNC_UPLOADING) {
      return; // 已在同步中，勿重复 start
    }
    CloudBackupService.pulling = true;
    CloudBackupService.triggerSync();
  }

  private static onProgress(state: cloudSync.SyncState, err: cloudSync.ErrorType): void {
    if (state === cloudSync.SyncState.COMPLETED) {
      CloudBackupService.pulling = false;
      CloudBackupService.setSyncState(CLOUD_SYNC_DONE, '');
    } else if (state === cloudSync.SyncState.UPLOADING) {
      CloudBackupService.setSyncState(CLOUD_SYNC_UPLOADING, '');
    } else if (state === cloudSync.SyncState.UPLOAD_FAILED) {
      CloudBackupService.pulling = false;
      CloudBackupService.setSyncState(CLOUD_SYNC_FAILED, CloudBackupService.humanizeErrorType(err));
    } else if (state === cloudSync.SyncState.DOWNLOADING) {
      // 恢复拉取时展示「同步中」；后台元数据下行（非拉取触发）不干扰备份状态展示
      if (CloudBackupService.pulling) {
        CloudBackupService.setSyncState(CLOUD_SYNC_UPLOADING, '');
      }
    } else if (state === cloudSync.SyncState.DOWNLOAD_FAILED) {
      if (CloudBackupService.pulling) {
        CloudBackupService.pulling = false;
        CloudBackupService.setSyncState(CLOUD_SYNC_FAILED, '云端清单下载失败，请检查网络后重试');
      }
    }
    // STOPPED：空闲，不干扰状态展示
  }

  /** ErrorType → 用户可读文案（延迟上云类提示「自动」，不可恢复类提示动作） */
  private static humanizeErrorType(err: cloudSync.ErrorType): string {
    if (err === cloudSync.ErrorType.NETWORK_UNAVAILABLE) {
      return '当前无可用网络，联网后自动上云';
    }
    if (err === cloudSync.ErrorType.WIFI_UNAVAILABLE) {
      return '等待 Wi-Fi 环境后自动上云';
    }
    if (err === cloudSync.ErrorType.BATTERY_LEVEL_LOW || err === cloudSync.ErrorType.BATTERY_LEVEL_WARNING) {
      return '电量较低，充电后自动上云';
    }
    if (err === cloudSync.ErrorType.CLOUD_STORAGE_FULL) {
      return '云空间已满，请清理后重试';
    }
    if (err === cloudSync.ErrorType.LOCAL_STORAGE_FULL) {
      return '本机存储空间不足';
    }
    if (err === cloudSync.ErrorType.DEVICE_TEMPERATURE_TOO_HIGH) {
      return '设备温度过高，稍后自动上云';
    }
    if (err === cloudSync.ErrorType.REMOTE_SERVER_ABNORMAL) {
      return '云空间服务暂不可用，稍后重试';
    }
    return '上云失败，请稍后重试';
  }

  /** FileSync.start 抛错码 → 用户可读文案（等待类提示「自动」，硬失败给可操作引导） */
  private static humanizeStartErr(code: number, msg: string): string {
    if (code === 13600001) {
      return '云同步服务暂不可用：请确认已登录华为账号，并在「设置 > 云空间」开启鸿译的同步开关后重试；'
        + '若开关已开仍失败，多为设备云空间版本过低';
    }
    if (code === 22400001) {
      return '云空间未就绪：请在「设置 > 云空间」开启鸿译的同步开关后重试';
    }
    if (code === 22400002) {
      return '当前无可用网络，联网后自动上云';
    }
    if (code === 22400003) {
      return '电量较低，充电后自动上云';
    }
    return '上云失败（' + code + '）：' + msg;
  }

  private static setSyncState(state: number, errText: string): void {
    AppStorage.setOrCreate(CLOUD_SYNC_STATE_KEY, state);
    AppStorage.setOrCreate(CLOUD_SYNC_ERR_KEY, errText);
  }

  /** 列出云同步目录中的备份（新→旧）；目录不存在/为空返回 [] */
  static listBackups(ctx: common.UIAbilityContext): CloudBackupItem[] {
    const dir = ctx.cloudFileDir;
    let names: string[] = [];
    try {
      names = fs.listFileSync(dir);
    } catch (e) {
      return [];
    }
    const items: CloudBackupItem[] = [];
    for (const n of names) {
      if (!n.endsWith('.htrans')) {
        continue;
      }
      const path = dir + '/' + n;
      try {
        const st = fs.statSync(path);
        items.push({
          path: path,
          uri: fileUri.getUriFromPath(path),
          fileName: n,
          size: st.size,
          mtime: st.mtime,
          location: st.location,
          deviceLabel: deviceTagFromFileName(n)
        });
      } catch (e) {
        // 列举间隙文件可能被其他端删除，忽略
      }
    }
    items.sort((a, b): number => b.mtime - a.mtime);
    return items;
  }

  /**
   * 确保备份文件已在本机（仅云上的文件触发 CloudFileCache 下载）。
   * 成功返回空串；失败返回原因文案（不抛错，调用方直接 toast）。
   */
  static async ensureDownloaded(item: CloudBackupItem): Promise<string> {
    let location = item.location;
    try {
      location = fs.statSync(item.path).location;
    } catch (e) {
      return '备份文件读取失败，请刷新列表重试';
    }
    if ((location & LOC_CLOUD) === 0 || (location & LOC_LOCAL) !== 0) {
      return ''; // 本地已有文件实体，直接可读
    }
    const cache = new cloudSync.CloudFileCache();
    return new Promise<string>((resolve) => {
      const finish = (text: string): void => {
        try {
          cache.off('progress');
        } catch (e) {
          // 已结束，忽略解绑异常
        }
        resolve(text);
      };
      cache.on('progress', (pg: cloudSync.DownloadProgress) => {
        if (pg.state === cloudSync.State.COMPLETED) {
          finish('');
        } else if (pg.state === cloudSync.State.FAILED) {
          finish('云端下载失败，请检查网络后重试');
        } else if (pg.state === cloudSync.State.STOPPED) {
          finish('下载已停止，请重试');
        }
      });
      try {
        cache.start(item.uri).catch((e: BusinessError) => {
          finish('云端下载失败：' + ((e instanceof Error) ? e.message : String(e)));
        });
      } catch (e) {
        finish('云端下载失败：' + ((e instanceof Error) ? e.message : String(e)));
      }
    });
  }

  /** 解析云备份文件（恒无密码），损坏/密码不符抛错（已采集日志） */
  static async parseBackup(item: CloudBackupItem): Promise<BackupPayload> {
    const bytes = await BackupService.readFileBytes(item.path);
    return await BackupService.parse(bytes, '');
  }

  /** 删除云端备份（unlink 同步删除云端与各端副本）；失败抛错（已采集日志） */
  static async deleteBackup(item: CloudBackupItem): Promise<void> {
    try {
      fs.unlinkSync(item.path);
    } catch (e) {
      devLogStore.append('error', 'cloud-backup', '删除云备份失败：' + ((e instanceof Error) ? e.message : String(e)));
      throw e instanceof Error ? e : new Error(String(e));
    }
  }
}
