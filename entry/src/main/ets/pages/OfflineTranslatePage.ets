import { settingsStore } from '../services/SettingsStore';
import { TranslateUseCase } from '../services/TranslateUseCase';
import { OFFLINE_PROVIDER } from '../services/ProviderCatalog';
import { OFFLINE_PACK_MULTI, OFFLINE_PACK_ZH_EN, OfflineTranslator } from '../services/OfflineTranslator';
import { NmtBridge, NmtExtractState } from '../services/NmtBridge';
import { PILL_VERSION_KEY } from '../components/EngineSelector';

/**
 * 本地翻译管理页（NavDestination 二级页，从「翻译服务」一级页进入；对外产品名「本地翻译」）：
 *  - 总开关：启用/关闭本地翻译（关闭后引擎行与聚合模式均不出现离线引擎；默认关闭）
 *  - 语言包按需独立下载（各包互不连带）：未下载 →「下载」→ 下载中（行下进度条 +「暂停」）/
 *    排队中 →「继续」（Range 断点续传）→ 已下载「删除」→ 删完回到未下载
 *  - 模型从服务器下载（ModelDownloader：manifest 校验 + request.agent 断点续传）
 */

@Component
export struct OfflineTranslatePage {
  @Consume('navPathStack') pathStack: NavPathStack;
  /** 沉浸式避让高度（vp）：全屏窗口下系统标题栏不避让状态栏，用自定义标题行 + 手动避让 */
  @StorageProp('ux_statusBarH') statusBarH: number = 0;
  @StorageProp('ux_navBarH') navBarH: number = 0;
  /** 总开关与语言包开关的镜像态（aboutToAppear/onShown 时从存储刷新） */
  @State masterOn: boolean = false;
  @State packOn: boolean = true;
  @State multiOn: boolean = true;
  /** 两个包的已下载态（@State：refresh 统一从文件系统同步，删除/下载完成立即生效） */
  @State zhEnInstalled: boolean = false;
  @State multiInstalled: boolean = false;
  /** 下载/解压进度（AppStorage 共享，行内进度条与按钮状态共用） */
  @StorageProp('nmt_extract_state') @Watch('onExtractStateChange') extractStateJson: string = '';
  /** NmtBridge 自动启用总开关的广播：刷新 + 重建引擎行 */
  @StorageProp('nmt_enabled_tick') @Watch('onEnabledTick') enabledTick: number = 0;

  private parseState(): NmtExtractState {
    return NmtBridge.parseExtractState(this.extractStateJson);
  }

  /** 下载进度变化：每次都刷新已下载态（队列换包时上一个包立即显示已下载，不退页） */
  private onExtractStateChange(): void {
    const s = this.parseState();
    if (!s.failed) {
      this.refresh();
    }
  }

  /** 自动启用总开关广播：刷新开关镜像 + 重建引擎行 */
  private onEnabledTick(): void {
    this.refresh();
    this.applyChange();
    if (this.masterOn) {
      this.toast('本地翻译已自动启用');
    }
  }

  /** 该包是否下载中/已暂停（进度条与按钮状态） */
  private packProgressing(packId: string): boolean {
    const s = this.parseState();
    return (s.running || s.paused) && s.packId === packId;
  }

  private packDownloading(packId: string): boolean {
    const s = this.parseState();
    return s.running && !s.paused && s.packId === packId;
  }

  private packPaused(packId: string): boolean {
    const s = this.parseState();
    return s.paused && s.packId === packId;
  }

  /** 该包是否在会话下载队列中排队（另一包在下载/暂停，本包等待接续） */
  private packQueued(packId: string): boolean {
    const s = this.parseState();
    return (s.running || s.paused) && s.packId !== packId && NmtBridge.isQueued(packId);
  }

  private packPct(): number {
    return this.parseState().overallPct;
  }

  /** 中英包状态文案（四态 + 失败） */
  private zhEnStatusText(): string {
    const pair = OFFLINE_PACK_ZH_EN.pair;
    const id = OFFLINE_PACK_ZH_EN.id;
    const s = this.parseState();
    if (s.failed && s.packId === id) {
      return pair + ' · 下载失败，请重试';
    }
    if (this.zhEnInstalled) {
      return pair + ' · 已下载';
    }
    if (this.packDownloading(id)) {
      return pair + ` · 下载中 ${this.packPct()}%`;
    }
    if (this.packPaused(id)) {
      return pair + ` · 已暂停 ${this.packPct()}%`;
    }
    if (this.packQueued(id)) {
      return pair + ' · 排队中';
    }
    return pair + ' · 未下载';
  }

  private zhEnStatusColor(): ResourceColor {
    const id = OFFLINE_PACK_ZH_EN.id;
    const s = this.parseState();
    if (s.failed && s.packId === id) {
      return $r('app.color.font_secondary');
    }
    if (this.zhEnInstalled) {
      return this.packOn && this.masterOn ? $r('app.color.confirm') : $r('app.color.font_fourth');
    }
    if (this.packDownloading(id) || this.packPaused(id) || this.packQueued(id)) {
      return $r('app.color.font_secondary');
    }
    return $r('app.color.font_fourth');
  }

  /** 多语包状态文案（四态 + 失败） */
  private multiStatusText(): string {
    const pair = OFFLINE_PACK_MULTI.pair;
    const id = OFFLINE_PACK_MULTI.id;
    const s = this.parseState();
    if (s.failed && s.packId === id) {
      return pair + ' · 下载失败，请重试';
    }
    if (this.multiInstalled) {
      return pair + ' · 已下载';
    }
    if (this.packDownloading(id)) {
      return pair + ` · 下载中 ${this.packPct()}%`;
    }
    if (this.packPaused(id)) {
      return pair + ` · 已暂停 ${this.packPct()}%`;
    }
    if (this.packQueued(id)) {
      return pair + ' · 排队中';
    }
    return pair + ' · 未下载';
  }

  private multiStatusColor(): ResourceColor {
    const id = OFFLINE_PACK_MULTI.id;
    const s = this.parseState();
    if (s.failed && s.packId === id) {
      return $r('app.color.font_secondary');
    }
    if (this.multiInstalled) {
      return this.multiOn && this.masterOn ? $r('app.color.confirm') : $r('app.color.font_fourth');
    }
    if (this.packDownloading(id) || this.packPaused(id) || this.packQueued(id)) {
      return $r('app.color.font_secondary');
    }
    return $r('app.color.font_fourth');
  }

  aboutToAppear(): void {
    this.refresh();
  }

  private refresh(): void {
    this.masterOn = settingsStore.getOfflineEnabled();
    this.packOn = settingsStore.getOfflinePackEnabled();
    this.multiOn = settingsStore.getOfflineMultiEnabled();
    this.zhEnInstalled = NmtBridge.modelInstalled(OFFLINE_PACK_ZH_EN.id, 'zh2en')
      && NmtBridge.modelInstalled(OFFLINE_PACK_ZH_EN.id, 'en2zh');
    this.multiInstalled = NmtBridge.modelInstalled(OFFLINE_PACK_MULTI.id, 'any');
  }

  private toast(msg: string): void {
    this.getUIContext().getPromptAction().showToast({ message: msg });
  }

  /** 删除语言包（弹确认框；删除后需重新下载） */
  private confirmDelete(packId: string, label: string): void {
    if (this.packProgressing(packId)) {
      this.toast('下载进行中，请先暂停再删除');
      return;
    }
    AlertDialog.show({
      title: `删除${label}`,
      message: '删除后需重新下载才能离线翻译，确定删除？',
      primaryButton: { value: '取消', action: () => {} },
      secondaryButton: {
        value: '删除',
        fontColor: Color.Red,
        action: () => {
          NmtBridge.deletePack(packId);
          this.refresh();
          if (!this.zhEnInstalled && !this.multiInstalled) {
            // 包删光：总开关回到关闭（再次下载完成后自动打开）
            settingsStore.setOfflineEnabled(false).then((): void => {
              this.masterOn = false;
            });
          }
          this.applyChange();
          this.toast(`已删除${label}，可重新下载`);
        }
      }
    });
  }

  /** 状态落盘后的公共收尾：重建引擎 + 广播引擎行刷新 */
  private applyChange(): void {
    TranslateUseCase.refreshServices();
    AppStorage.setOrCreate(PILL_VERSION_KEY, Date.now());
  }

  /** 总开关：开启时视为已添加（从本页开启即明确表达启用意图，添加面板条目随之消失） */
  private async toggleMaster(on: boolean): Promise<void> {
    this.masterOn = on;
    await settingsStore.setOfflineEnabled(on);
    if (on && !settingsStore.getOfflineAdded()) {
      await settingsStore.setOfflineAdded(true);
    }
    this.applyChange();
    this.toast(on ? '已启用本地翻译，引擎行与聚合模式将使用端侧模型' : '已关闭本地翻译');
  }

  /** 语言包开关：仅停用/启用该包，不删除（内置包不可删除） */
  private async togglePack(on: boolean): Promise<void> {
    this.packOn = on;
    await settingsStore.setOfflinePackEnabled(on);
    this.applyChange();
    if (!on && this.masterOn) {
      this.toast('已停用中英本地包，本地翻译暂不可用');
    }
  }

  /** 多语包开关：仅停用/启用该包（内置包不可删除；中英包不受影响） */
  private async toggleMulti(on: boolean): Promise<void> {
    this.multiOn = on;
    await settingsStore.setOfflineMultiEnabled(on);
    this.applyChange();
    if (!on && this.masterOn) {
      this.toast('已停用多语本地包，中英互译不受影响');
    }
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

          Text('本地翻译')
            .fontSize(20)
            .fontWeight(FontWeight.Bold)
            .fontColor($r('app.color.font_primary'))
          Blank()
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: 4, bottom: 12 })
        .alignItems(VerticalAlign.Center)

        Scroll() {
          Column({ space: 12 }) {
            // ── 总开关 ──
            Column() {
              Row({ space: 12 }) {
                Text(OFFLINE_PROVIDER.badge)
                  .fontSize(16)
                  .fontWeight(FontWeight.Medium)
                  .fontColor(Color.White)
                  .width(40)
                  .height(40)
                  .textAlign(TextAlign.Center)
                  .borderRadius(12)
                  .linearGradient({ angle: 135, colors: [['#0BB36B', 0.0], ['#3ED598', 1.0]] })
                Column({ space: 3 }) {
                  Text('启用本地翻译')
                    .fontSize(15)
                    .fontWeight(FontWeight.Medium)
                    .fontColor($r('app.color.font_primary'))
                  Text('引擎行出现「本地翻译」，聚合模式参与并发；断网时自动启用')
                    .fontSize(11)
                    .fontColor($r('app.color.font_tertiary'))
                }
                .alignItems(HorizontalAlign.Start)
                .layoutWeight(1)

                Toggle({ type: ToggleType.Switch, isOn: this.masterOn })
                  .width(40)
                  .height(24)
                  .selectedColor($r('app.color.brand'))
                  .onChange((on: boolean) => {
                    this.toggleMaster(on);
                  })
              }
              .width('100%')
              .padding(14)
              .alignItems(VerticalAlign.Center)
            }
            .width('100%')
            .borderRadius(16)
            .backgroundColor($r('app.color.card_bg'))
            .border({ width: 0.8, color: $r('app.color.divider') })

            // ── 语言包（按需下载：未下载 → 下载/暂停/继续 → 已下载/删除） ──
            Column() {
              Text('语言包')
                .fontSize(13)
                .fontWeight(FontWeight.Medium)
                .fontColor($r('app.color.font_secondary'))
                .letterSpacing(1)
                .width('100%')
                .margin({ left: 4, bottom: 8 })

              Column() {
                // 中英本地包（zh2en + en2zh 两个方向模型，一并下载/删除）
                Column() {
                  Row({ space: 12 }) {
                    Text(OFFLINE_PROVIDER.badge)
                      .fontSize(16)
                      .fontWeight(FontWeight.Medium)
                      .fontColor(Color.White)
                      .width(40)
                      .height(40)
                      .textAlign(TextAlign.Center)
                      .borderRadius(12)
                      .backgroundColor(OFFLINE_PROVIDER.color)
                    Column({ space: 4 }) {
                      Text(OFFLINE_PACK_ZH_EN.label)
                        .fontSize(15)
                        .fontWeight(FontWeight.Medium)
                        .fontColor($r('app.color.font_primary'))
                      Row({ space: 5 }) {
                        Circle()
                          .width(6)
                          .height(6)
                          .fill(this.zhEnStatusColor())
                        Text(this.zhEnStatusText())
                          .fontSize(11)
                          .fontColor(this.zhEnStatusColor())
                      }
                      .alignItems(VerticalAlign.Center)
                    }
                    .alignItems(HorizontalAlign.Start)
                    .layoutWeight(1)

                    // 包开关：未下载时置灰不可开；下载完成后自动打开；之后可手动关闭/打开
                    Toggle({ type: ToggleType.Switch, isOn: this.packOn && this.zhEnInstalled })
                      .width(40)
                      .height(24)
                      .selectedColor($r('app.color.brand'))
                      .enabled(this.zhEnInstalled)
                      .opacity(this.zhEnInstalled ? 1 : 0.4)
                      .onChange((on: boolean) => {
                        this.togglePack(on);
                      })

                    if (this.zhEnInstalled) {
                      SymbolGlyph($r('sys.symbol.trash'))
                        .fontSize(16)
                        .fontColor([$r('app.color.font_secondary')])
                        .padding(6)
                        .onClick(() => {
                          this.confirmDelete(OFFLINE_PACK_ZH_EN.id, OFFLINE_PACK_ZH_EN.label);
                        })
                    } else if (this.packDownloading(OFFLINE_PACK_ZH_EN.id)) {
                      SymbolGlyph($r('sys.symbol.pause'))
                        .fontSize(16)
                        .fontColor([$r('app.color.font_secondary')])
                        .padding(6)
                        .onClick(() => {
                          NmtBridge.pauseDownload();
                        })
                    } else if (this.packPaused(OFFLINE_PACK_ZH_EN.id)) {
                      SymbolGlyph($r('sys.symbol.play_fill'))
                        .fontSize(16)
                        .fontColor([$r('app.color.brand')])
                        .padding(6)
                        .onClick(() => {
                          NmtBridge.resumeDownload();
                        })
                    } else {
                      SymbolGlyph($r('sys.symbol.arrow_down'))
                        .fontSize(16)
                        .fontColor([$r('app.color.brand')])
                        .padding(6)
                        .onClick(() => {
                          NmtBridge.downloadPack(OFFLINE_PACK_ZH_EN.id);
                        })
                    }
                  }
                  .width('100%')
                  .padding({ left: 12, right: 12, top: 11, bottom: this.packProgressing(OFFLINE_PACK_ZH_EN.id) ? 4 : 11 })
                  .alignItems(VerticalAlign.Center)
                  .opacity(this.masterOn ? 1 : 0.55)

                  // 行下进度条（下载中/已暂停）
                  if (this.packProgressing(OFFLINE_PACK_ZH_EN.id)) {
                    Progress({ value: this.packPct(), total: 100, type: ProgressType.Linear })
                      .color($r('app.color.brand'))
                      .width('100%')
                      .padding({ left: 12, right: 12 })
                      .margin({ bottom: 10 })
                  }
                }
                .width('100%')

                // 多语本地包（M2M100 单模型覆盖日/韩/法/德/西/俄/泰/越/印尼）
                Column() {
                  Row({ space: 12 }) {
                    Text('多')
                      .fontSize(16)
                      .fontWeight(FontWeight.Medium)
                      .fontColor(Color.White)
                      .width(40)
                      .height(40)
                      .textAlign(TextAlign.Center)
                      .borderRadius(12)
                      .backgroundColor(OFFLINE_PROVIDER.color)
                    Column({ space: 4 }) {
                      Text(OFFLINE_PACK_MULTI.label)
                        .fontSize(15)
                        .fontWeight(FontWeight.Medium)
                        .fontColor($r('app.color.font_primary'))
                      Row({ space: 5 }) {
                        Circle()
                          .width(6)
                          .height(6)
                          .fill(this.multiStatusColor())
                        Text(this.multiStatusText())
                          .fontSize(11)
                          .fontColor(this.multiStatusColor())
                      }
                      .alignItems(VerticalAlign.Center)
                    }
                    .alignItems(HorizontalAlign.Start)
                    .layoutWeight(1)

                    // 包开关：未下载时置灰不可开；下载完成后自动打开；之后可手动关闭/打开
                    Toggle({ type: ToggleType.Switch, isOn: this.multiOn && this.multiInstalled })
                      .width(40)
                      .height(24)
                      .selectedColor($r('app.color.brand'))
                      .enabled(this.multiInstalled)
                      .opacity(this.multiInstalled ? 1 : 0.4)
                      .onChange((on: boolean) => {
                        this.toggleMulti(on);
                      })

                    if (this.multiInstalled) {
                      SymbolGlyph($r('sys.symbol.trash'))
                        .fontSize(16)
                        .fontColor([$r('app.color.font_secondary')])
                        .padding(6)
                        .onClick(() => {
                          this.confirmDelete(OFFLINE_PACK_MULTI.id, OFFLINE_PACK_MULTI.label);
                        })
                    } else if (this.packDownloading(OFFLINE_PACK_MULTI.id)) {
                      SymbolGlyph($r('sys.symbol.pause'))
                        .fontSize(16)
                        .fontColor([$r('app.color.font_secondary')])
                        .padding(6)
                        .onClick(() => {
                          NmtBridge.pauseDownload();
                        })
                    } else if (this.packPaused(OFFLINE_PACK_MULTI.id)) {
                      SymbolGlyph($r('sys.symbol.play_fill'))
                        .fontSize(16)
                        .fontColor([$r('app.color.brand')])
                        .padding(6)
                        .onClick(() => {
                          NmtBridge.resumeDownload();
                        })
                    } else {
                      SymbolGlyph($r('sys.symbol.arrow_down'))
                        .fontSize(16)
                        .fontColor([$r('app.color.brand')])
                        .padding(6)
                        .onClick(() => {
                          NmtBridge.downloadPack(OFFLINE_PACK_MULTI.id);
                        })
                    }
                  }
                  .width('100%')
                  .padding({ left: 12, right: 12, top: 11, bottom: this.packProgressing(OFFLINE_PACK_MULTI.id) ? 4 : 11 })
                  .alignItems(VerticalAlign.Center)
                  .opacity(this.masterOn ? 1 : 0.55)

                  // 行下进度条（下载中/已暂停）
                  if (this.packProgressing(OFFLINE_PACK_MULTI.id)) {
                    Progress({ value: this.packPct(), total: 100, type: ProgressType.Linear })
                      .color($r('app.color.brand'))
                      .width('100%')
                      .padding({ left: 12, right: 12 })
                      .margin({ bottom: 10 })
                  }
                }
                .width('100%')
              }
              .width('100%')
              .borderRadius(16)
              .backgroundColor($r('app.color.card_bg'))
              .border({ width: 0.8, color: $r('app.color.divider') })
              .padding({ left: 12, right: 12, top: 4, bottom: 8 })
            }
            .width('100%')
            .alignItems(HorizontalAlign.Start)

            Text('语言包需联网下载 · 翻译完全在本机完成，内容不出设备')
              .fontSize(11)
              .fontColor($r('app.color.font_fourth'))
              .width('100%')
              .textAlign(TextAlign.Center)
              .margin({ top: 2 })
          }
          .width('100%')
          .padding({ left: 16, right: 16, top: 8, bottom: 30 + this.navBarH })
        }
        .width('100%')
        .layoutWeight(1)
        .scrollable(ScrollDirection.Vertical)
        .align(Alignment.Top)
        .edgeEffect(EdgeEffect.Spring)
        .scrollBar(BarState.Off)
      }
      .width('100%')
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)
    }
    .hideTitleBar(true)
    .backgroundColor($r('app.color.bg_page'))
    .onShown(() => {
      this.refresh();
    })
  }
}
