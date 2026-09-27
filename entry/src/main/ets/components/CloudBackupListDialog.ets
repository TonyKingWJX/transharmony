import { common } from '@kit.AbilityKit';
import {
  CloudBackupItem, CloudBackupService,
  CLOUD_SYNC_STATE_KEY, CLOUD_SYNC_ERR_KEY, CLOUD_SYNC_UPLOADING, CLOUD_SYNC_DONE
} from '../services/CloudBackupService';

/**
 * 云端备份列表弹窗（从华为云空间恢复）：
 * - 列出云同步目录内全部 .htrans 备份（新→旧），条目展示 时间/大小/位置标注
 *   （「仅云端」恢复时需先下载，「未上云」表示本机新备份尚未同步成功）。
 * - 打开时触发一次 FileSync.start() 拉取云端清单——重装后本机云沙箱镜像是空的，
 *   云端文件不会自动下行，不主动拉取列表恒为空（真机实测）；同步完成自动刷新，
 *   空态分三档：同步中（LoadingProgress）/ 失败原因（引导处置）/ 确无备份（先备份引导）。
 * - 点击条目：弹窗先自关，回调 onRestore（父页负责下载→解析→确认恢复流程）。
 * - 删除：二次确认后回调 onDelete（父页执行 unlink，删除会同步云端与各端副本），
 *   成功后刷新列表。
 * - 宽度：@StorageProp('ux_winW') 显式计算 min(winW−32, 400)——customStyle 弹窗根节点的
 *   constraintSize maxWidth 真机不生效（曾致弹窗铺满屏宽贴边），须显式宽度。
 */

@CustomDialog
export struct CloudBackupListDialog {
  controller?: CustomDialogController;
  /** 选中恢复（弹窗先关闭，父页执行下载/解析/确认） */
  onRestore: (item: CloudBackupItem) => void = (_item: CloudBackupItem): void => {
  };
  /** 删除备份（父页执行），返回错误文案（空串=成功），弹窗据此刷新列表 */
  onDelete: (item: CloudBackupItem) => Promise<string> = (_item: CloudBackupItem): Promise<string> => {
    return Promise.resolve('');
  };
  @State items: CloudBackupItem[] = [];
  /** 正在删除的文件名（防重复点击；空串=无进行中删除） */
  @State deleting: string = '';
  /** 云同步状态（CloudBackupService 写入；拉取完成时自动刷新列表） */
  @StorageProp(CLOUD_SYNC_STATE_KEY) @Watch('onSyncState') syncState: number = CLOUD_SYNC_DONE;
  @StorageProp(CLOUD_SYNC_ERR_KEY) syncErr: string = '';
  /** 窗口宽度（vp）：Ux 写入 AppStorage，弹窗宽度据此计算 */
  @StorageProp('ux_winW') winW: number = 0;

  aboutToAppear(): void {
    this.reload();
    // 主动拉取云端清单（已在同步中时内部去重）：下载/下行完成经 onSyncState 刷新
    CloudBackupService.pullRemoteSync();
  }

  /** 拉取/同步完成：本地云沙箱镜像已更新，重新列举（失败态列表不变，空态展示原因） */
  private onSyncState(): void {
    if (this.syncState === CLOUD_SYNC_DONE) {
      this.reload();
    }
  }

  /** 弹窗宽度：手机留 16vp 边距，平板封顶 400 */
  private dialogWidth(): number {
    const w = this.winW > 0 ? this.winW - 32 : 360;
    return Math.max(280, Math.min(w, 400));
  }

  private reload(): void {
    try {
      this.items = CloudBackupService.listBackups(getContext(this) as common.UIAbilityContext);
    } catch (e) {
      this.items = [];
    }
  }

  private timeText(mtimeSec: number): string {
    const d = new Date(mtimeSec * 1000);
    const p = (n: number): string => (n < 10 ? '0' + n : '' + n);
    return d.getFullYear() + '-' + p(d.getMonth() + 1) + '-' + p(d.getDate())
      + ' ' + p(d.getHours()) + ':' + p(d.getMinutes());
  }

  private sizeText(size: number): string {
    return size >= 1024 * 1024 ? (size / 1024 / 1024).toFixed(1) + ' MB' : Math.max(1, Math.round(size / 1024)) + ' KB';
  }

  /** 位置标注：仅云端（恢复时需先下载）/ 未上云（本地新备份尚未同步） */
  private locationText(location: number): string {
    if ((location & 1) === 0) {
      return '仅云端';
    }
    if ((location & 2) === 0) {
      return '未上云';
    }
    return '';
  }

  private restore(item: CloudBackupItem): void {
    this.controller?.close();
    this.onRestore(item);
  }

  private confirmDelete(item: CloudBackupItem): void {
    if (this.deleting.length > 0) {
      return;
    }
    this.getUIContext().showAlertDialog({
      title: '删除云端备份',
      message: '将从云空间与所有设备删除该备份（' + this.timeText(item.mtime) + '），删除后不可恢复。确定删除？',
      autoCancel: true,
      alignment: DialogAlignment.Center,
      primaryButton: {
        value: '取消',
        fontColor: $r('app.color.font_secondary'),
        action: (): void => {
        }
      },
      secondaryButton: {
        value: '删除',
        fontColor: $r('app.color.warning'),
        action: (): void => {
          this.deleting = item.fileName;
          this.onDelete(item).then((err: string) => {
            this.deleting = '';
            if (err.length > 0) {
              this.getUIContext().getPromptAction().showToast({ message: '删除失败：' + err });
            } else {
              this.reload();
            }
          });
        }
      }
    });
  }

  build() {
    Column({ space: 16 }) {
      Row() {
        Text('云端备份')
          .fontSize(17)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.font_primary'))
        Blank()
        Text('删除将同步移除云端与各设备副本')
          .fontSize(10)
          .fontColor($r('app.color.font_fourth'))
      }
      .width('100%')

      if (this.items.length === 0) {
        if (this.syncState === CLOUD_SYNC_UPLOADING) {
          // 拉取中：本机镜像尚空，云端清单正在下行
          Column({ space: 10 }) {
            LoadingProgress()
              .width(28)
              .height(28)
              .color($r('app.color.brand'))
            Text('正在从云空间同步…')
              .fontSize(13)
              .fontColor($r('app.color.font_secondary'))
          }
          .width('100%')
          .padding({ top: 24, bottom: 24 })
        } else if (this.syncErr.length > 0) {
          // 拉取失败/被系统推迟（未登录/同步开关未开/无网等）：展示原因引导处置
          Column({ space: 8 }) {
            Text('暂时看不到云空间备份')
              .fontSize(14)
              .fontColor($r('app.color.font_secondary'))
            Text(this.syncErr)
              .fontSize(11)
              .lineHeight(16)
              .fontColor($r('app.color.font_tertiary'))
              .textAlign(TextAlign.Center)
              .width('100%')
          }
          .width('100%')
          .padding({ top: 20, bottom: 20 })
        } else {
          Column({ space: 8 }) {
            Text('暂无云空间备份')
              .fontSize(14)
              .fontColor($r('app.color.font_secondary'))
            Text('点击「备份至华为云空间」创建备份，同步完成后在此可见')
              .fontSize(11)
              .fontColor($r('app.color.font_tertiary'))
          }
          .width('100%')
          .padding({ top: 20, bottom: 20 })
        }
      } else {
        List() {
          ForEach(this.items, (item: CloudBackupItem) => {
            ListItem() {
              Row({ space: 10 }) {
                Column({ space: 3 }) {
                  Text(this.timeText(item.mtime))
                    .fontSize(14)
                    .fontColor($r('app.color.font_primary'))
                  Row({ space: 6 }) {
                    Text(this.sizeText(item.size))
                      .fontSize(11)
                      .fontColor($r('app.color.font_tertiary'))
                    if (this.locationText(item.location).length > 0) {
                      Text(this.locationText(item.location))
                        .fontSize(10)
                        .fontColor($r('app.color.warning'))
                    }
                    if (item.deviceLabel.length > 0) {
                      Text(item.deviceLabel)
                        .fontSize(10)
                        .fontColor($r('app.color.font_fourth'))
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                        .constraintSize({ maxWidth: 160 })
                    }
                  }
                  .alignItems(VerticalAlign.Center)
                }
                .alignItems(HorizontalAlign.Start)
                .layoutWeight(1)
                .onClick((): void => {
                  this.restore(item);
                })

                if (this.deleting === item.fileName) {
                  LoadingProgress()
                    .width(20)
                    .height(20)
                    .color($r('app.color.brand'))
                } else {
                  Text('删除')
                    .fontSize(12)
                    .fontColor($r('app.color.warning'))
                    .padding({ left: 8, right: 8, top: 6, bottom: 6 })
                    .onClick((): void => {
                      this.confirmDelete(item);
                    })
                }
              }
              .width('100%')
              .padding({ top: 10, bottom: 10 })
              .alignItems(VerticalAlign.Center)
            }
          }, (item: CloudBackupItem) => item.fileName)
        }
        .width('100%')
        .constraintSize({ maxHeight: 320 })
      }

      Button('关闭')
        .fontSize(14)
        .fontColor($r('app.color.font_secondary'))
        .backgroundColor($r('app.color.bg_container'))
        .width('100%')
        .height(40)
        .onClick((): void => {
          this.controller?.close();
        })
    }
    .width(this.dialogWidth())
    .padding(16)
    .borderRadius(24)
    .backgroundColor($r('app.color.card_bg'))
  }
}
