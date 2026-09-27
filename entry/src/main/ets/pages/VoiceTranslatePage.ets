/**
 * 语音翻译页（底部第 2 个页签「语音」）：
 * - 语言对/引擎 chips/输入输出卡与翻译页同款；语言对独立记忆（voice_from_lang/voice_to_lang），
 *   引擎 chips 与翻译页共享同一默认引擎（同一存储键 + 版本广播，实时同步）；
 * - 底部「语音翻译」长条按钮，官方 onTouch 闭环事件驱动两种收音方式：
 *   · TouchType.Down：麦克风权限（首次）→ 弹收音浮层 + startAsr 开始收音；
 *   · TouchType.Up：按压 < 500ms → 持续收音模式（浮层保留，✕ 丢弃 / ✓ 结束）；
 *     ≥ 500ms → 长按模式松手结束：识别文字 → 自动翻译 → 关浮层；
 *   · TouchType.Cancel（回桌面/折叠屏切换）：按松手收尾，保证闭环不悬挂；
 * - 收音复用 SpeechService ASR 多通道（系统/云端实例自动分派，断网回退）；
 * - 翻译复用 TranslateUseCase（引擎聚合/敏感词/历史写入自动继承），
 *   历史打「语音」标签（recordType=2），不存音频。
 */

import { pasteboard } from '@kit.BasicServicesKit';
import { abilityAccessCtrl, common, Permissions } from '@kit.AbilityKit';
import { curves } from '@kit.ArkUI';
import { AUTO_DETECT, AggregateItem, LangCode } from '../models/TranslationTypes';
import { EngineRegistry } from '../services/EngineRegistry';
import { TranslateUseCase } from '../services/TranslateUseCase';
import { settingsStore } from '../services/SettingsStore';
import { OFFLINE_ENGINE_ID } from '../services/OfflineTranslator';
import { SpeechService } from '../services/SpeechService';
import { handleTtsGateError } from './AccountPage';
import { AGGREGATE_ID, EngineSelector, PILL_VERSION_KEY } from '../components/EngineSelector';
import { LangSelector } from '../components/LangSelector';
import { AddProviderPanel } from '../components/AddProviderPanel';

/** 长按判定阈值（毫秒）：短按进入持续收音，达到阈值按长按收音处理 */
const VOICE_PRESS_MS = 500;

@Component
export struct VoiceTranslatePageContent {
  /** 当前 tab 索引（Index 常驻挂载，切页时刷新偏好/清理收音） */
  @Link @Watch('onTabChange') currentIndex: number;
  @Consume('navPathStack') pathStack: NavPathStack;
  @State fromLang: LangCode = AUTO_DETECT;
  @State toLang: LangCode = 'en';
  @State engineId: string = 'edge';
  @State inputText: string = '';
  @State resultText: string = '';
  @State resultMeta: string = '';
  @State detectedFrom: LangCode = '';
  @State loading: boolean = false;
  @State errMsg: string = '';
  @State speakInputState: string = '';
  @State speakResultState: string = '';
  /** 非系统 TTS（云端/插件，均为 AI 合成）播放中的通道；'' = 未在播放 */
  @StorageProp('ttsAiChannel') ttsAiChannel: string = '';
  /** 引擎行版本号：任意页 bump 后引擎 chip 行重算（跨页同步） */
  @StorageProp('ux_pill_version') pillVersion: number = 0;
  @StorageProp('ux_statusBarH') statusBarH: number = 0;
  @StorageProp('ux_navBarH') navBarH: number = 0;
  /** 窗口宽度（vp）：≥600 判定宽屏（平板/横屏/自由多窗），语音页切双列通栏工作台 */
  @StorageProp('ux_winW') winW: number = 0;

  /** 宽屏判定（官方断点 ≥600vp），与翻译页同规则 */
  private isWide(): boolean {
    return this.winW >= 600;
  }
  /** 添加服务商面板（与翻译页同款半模态） */
  @State addPanelShow: boolean = false;

  // ---- 收音条状态（按钮原位变形，无浮层） ----
  @State recActive: boolean = false;
  /** 收音模式：'hold' = 长按中（无 ✕/✓）；'continuous' = 持续收音（✕/✓） */
  @State recMode: string = 'hold';
  /** 波形条高度（8=静止；收音中按「中间高两边低」包络随机律动） */
  @State waveH: number[] = [8, 8, 8, 8, 8];
  private readonly wavePeak: number[] = [20, 32, 40, 30, 16];
  private waveTimer: number = -1;
  /** 按压跟踪：Down 记时间，Up 按时长分流；异步权限/建连期间 Up 先到则暂存结论 */
  private pressing: boolean = false;
  private pressDownMs: number = 0;
  private recStarted: boolean = false;
  private upSeen: boolean = false;
  private upMode: string = '';
  private finishing: boolean = false;
  /** 翻译轮次守卫：切引擎/清空后作废旧回调 */
  private runSeq: number = 0;
  /** 用户是否明确选择过目标语言（智能默认不再覆盖） */
  private toLangTouched: boolean = false;
  private appCtx: common.UIAbilityContext | null = null;

  private toast(msg: string): void {
    this.getUIContext().getPromptAction().showToast({ message: msg });
  }

  /** 官方隐式动画（弹簧曲线）：按钮原位变形/显隐的过渡（官方触摸衔接动画推荐曲线） */
  private morph(fn: () => void): void {
    this.getUIContext()?.animateTo({ curve: curves.springMotion() }, fn);
  }

  /** 波形随机律动：每拍 5 根竖条随机取新高度（中间高两边低包络），弹性滑入新高度 */
  private startWave(): void {
    if (this.waveTimer < 0) {
      this.randomizeWave();
      this.waveTimer = setInterval((): void => {
        this.randomizeWave();
      }, 160);
    }
  }

  private stopWave(): void {
    if (this.waveTimer >= 0) {
      clearInterval(this.waveTimer);
      this.waveTimer = -1;
    }
    this.waveH = [8, 8, 8, 8, 8];
  }

  private randomizeWave(): void {
    const next: number[] = [];
    for (let i = 0; i < this.wavePeak.length; i++) {
      next.push(8 + Math.random() * (this.wavePeak[i] - 8));
    }
    this.waveH = next;
  }

  onTabChange(): void {
    if (this.currentIndex === 1) {
      this.reloadPrefs();
      return;
    }
    // 离开语音页：若在收音，取消并复位
    if (this.recActive) {
      this.cancelRecording();
    }
  }

  private reloadPrefs(): void {
    const savedEngine = settingsStore.getEngineId();
    if (savedEngine !== undefined && savedEngine.length > 0) {
      this.engineId = savedEngine;
    }
    // 启动时 bootstrap 可能未完成（pref 未就绪读值异常），回退默认语对
    const savedFrom = settingsStore.getVoiceFromLang();
    this.fromLang = savedFrom !== undefined && savedFrom.length > 0 ? savedFrom : AUTO_DETECT;
    const savedTo = settingsStore.getVoiceToLang();
    this.toLang = savedTo !== undefined && savedTo.length > 0 ? savedTo : 'en';
  }

  aboutToAppear(): void {
    this.appCtx = getContext(this) as common.UIAbilityContext;
    this.reloadPrefs();
  }

  private bumpPill(): void {
    AppStorage.setOrCreate(PILL_VERSION_KEY, Date.now());
  }

  // ---- 语言对 / 引擎（与翻译页同款交互，语言对独立记忆） ----

  private pickFrom(code: LangCode): void {
    if (this.toLang === code) {
      this.toLang = this.fromLang !== AUTO_DETECT ? this.fromLang : 'zh';
      settingsStore.setVoiceToLang(this.toLang);
    }
    this.fromLang = code;
    this.detectedFrom = '';
    settingsStore.setVoiceFromLang(code);
  }

  private pickTo(code: LangCode): void {
    if (this.fromLang === code) {
      this.fromLang = this.toLang;
      settingsStore.setVoiceFromLang(this.fromLang);
    }
    this.toLang = code;
    this.toLangTouched = true;
    settingsStore.setVoiceToLang(code);
  }

  private swap(): void {
    if (this.fromLang === AUTO_DETECT) {
      this.toast('自动检测状态下不能交换，请先选择源语言');
      return;
    }
    const tmp = this.fromLang;
    this.fromLang = this.toLang;
    this.toLang = tmp;
    this.detectedFrom = '';
    this.toLangTouched = true;
    settingsStore.setVoiceFromLang(this.fromLang);
    settingsStore.setVoiceToLang(this.toLang);
  }

  private pickEngine(id: string): void {
    if (id === AGGREGATE_ID) {
      this.engineId = AGGREGATE_ID;
    } else {
      this.engineId = id;
      settingsStore.setEngineId(id);
    }
    AppStorage.setOrCreate('pref_engine_id', this.engineId);
  }

  private async reorderService(fromId: string, toId: string): Promise<void> {
    await settingsStore.reorderService(fromId, toId);
    TranslateUseCase.refreshServices();
    this.bumpPill();
  }

  /** 关闭（停用）：与翻译页同规则；当前引擎被停用时回落到可用引擎 */
  private async disableService(id: string): Promise<void> {
    const adapter = EngineRegistry.byId(id);
    if (id === OFFLINE_ENGINE_ID) {
      await settingsStore.setOfflineEnabled(false);
    } else if (EngineRegistry.isBuiltin(id)) {
      await settingsStore.setBuiltinEnabled(
        settingsStore.getBuiltinEnabled().filter((e: string): boolean => e !== id));
    } else {
      await settingsStore.setServiceEnabled(id, false);
    }
    TranslateUseCase.refreshServices();
    this.bumpPill();
    if (!this.isAggregateMode()) {
      const ids = TranslateUseCase.usableEngineIds();
      if (!ids.includes(this.engineId) && ids.length > 0) {
        this.engineId = ids[0];
        settingsStore.setEngineId(this.engineId);
        AppStorage.setOrCreate('pref_engine_id', this.engineId);
      }
    }
    this.toast('已停用 ' + (adapter !== undefined ? adapter.label : id));
  }

  // ---- 翻译（与翻译页同管线，历史打「语音」标签） ----

  private isAggregateMode(): boolean {
    return this.engineId === AGGREGATE_ID;
  }

  private isAISelected(): boolean {
    const adapter = this.isAggregateMode() ? undefined : EngineRegistry.byId(this.engineId);
    return adapter !== undefined && adapter.isAI;
  }

  /** 是否包含中日韩汉字（智能语言对用） */
  private hasCJK(s: string): boolean {
    return /[\u4e00-\u9fff]/.test(s);
  }

  /** 智能语言对：仅「自动检测 + 未手动选过目标语言」时，中文→英、外语→中 */
  private smartTarget(): void {
    if (this.fromLang !== AUTO_DETECT || this.toLangTouched || this.inputText.trim().length === 0) {
      return;
    }
    const want: LangCode = this.hasCJK(this.inputText) ? 'en' : 'zh';
    if (this.toLang !== want) {
      this.toLang = want;
    }
  }

  private runTranslate(): void {
    if (this.inputText.trim().length === 0 || this.loading) {
      return;
    }
    if (!this.isAggregateMode()) {
      const ids = TranslateUseCase.usableEngineIds();
      if (ids.length === 0) {
        this.toast('还没有可用的翻译服务，请在「添加服务商」面板开启内置免费通道或添加服务商');
        return;
      }
    }
    this.smartTarget();
    if (this.isAggregateMode()) {
      this.runAggregate();
    } else {
      this.runSingle();
    }
  }

  private async runSingle(): Promise<void> {
    const text = this.inputText.trim();
    if (text.length === 0 || this.loading) {
      return;
    }
    this.loading = true;
    this.errMsg = '';
    this.resultText = '';
    this.resultMeta = '';
    const seq = ++this.runSeq;
    try {
      const result = await TranslateUseCase.translate(text, this.fromLang, this.toLang,
        this.engineId, this.isAISelected() ? 'polished' : 'plain', { recordType: 2 },
        (fullText: string): void => {
          if (seq !== this.runSeq) {
            return;
          }
          this.resultText = fullText;
        });
      if (seq !== this.runSeq) {
        return;
      }
      this.resultText = result.text;
      this.detectedFrom = result.detectedFrom ?? '';
      const pair = TranslateUseCase.describePair(result.detectedFrom ?? this.fromLang, this.toLang);
      const actual = EngineRegistry.byId(result.providerId);
      this.resultMeta = (actual !== undefined ? actual.label + ' · ' : '') + pair;
      if (result.providerId !== this.engineId) {
        // 断网自动切换到本地翻译：chip 高亮跟随实际执行的引擎（会话态，不写偏好）
        this.engineId = result.providerId;
        this.toast('当前无网络，已自动切换至本地翻译');
      }
    } catch (e) {
      if (seq !== this.runSeq) {
        return;
      }
      this.errMsg = e instanceof Error ? (this.isAISelected() ? 'AI 翻译失败：' : '翻译失败：') + e.message
        : '翻译失败，请检查网络后重试';
    } finally {
      if (seq === this.runSeq) {
        this.loading = false;
      }
    }
  }

  private runAggregate(): void {
    const text = this.inputText.trim();
    if (text.length === 0 || this.loading) {
      return;
    }
    const ids = TranslateUseCase.configuredEngineIds();
    if (ids.length === 0) {
      this.toast('还没有可用的翻译服务，请到「我的 → 翻译服务」添加');
      return;
    }
    this.loading = true;
    this.errMsg = '';
    this.resultText = '';
    this.resultMeta = '';
    const seq = ++this.runSeq;
    const start = Date.now();
    TranslateUseCase.aggregate(text, this.fromLang, this.toLang, ids, 'polished',
      (items: AggregateItem[]): void => {
        if (seq !== this.runSeq) {
          return;
        }
        this.aggItems = items;
        const allDone = items.every((it: AggregateItem): boolean => it.status !== 'loading');
        if (allDone) {
          this.loading = false;
          this.resultMeta = items.length + ' 个引擎已返回 · 耗时 ' + (Date.now() - start) + 'ms';
          // 聚合无「采用」交互：自动取首个完成引擎的结果存入历史（打语音标签）
          void this.autoSaveAggregate(items);
        }
      }).catch((e: Object): void => {
        if (seq !== this.runSeq) {
          return;
        }
        this.loading = false;
        this.errMsg = e instanceof Error ? e.message : '翻译失败，请检查网络后重试';
      });
  }

  private async autoSaveAggregate(items: AggregateItem[]): Promise<void> {
    const done = items.find((it: AggregateItem): boolean => it.status === 'done');
    if (done === undefined) {
      return;
    }
    await TranslateUseCase.saveAdopted(this.inputText.trim(), { text: done.text, providerId: done.engineId },
      done.engineId, this.fromLang, this.toLang, { recordType: 2 });
  }

  // ---- 朗读 / 复制 / 清空（与翻译页同款） ----

  /** Core Speech Kit TTS 仅支持中英（官方文档），其余语种显示「不支持」 */
  private ttsSupported(code: string): boolean {
    return SpeechService.isLangSupported(code);
  }

  /** 输入朗读语言：手动源语言优先；自动检测时用检测结果，尚未检测过则视为中文 */
  private inputLangTag(): string {
    if (this.fromLang !== AUTO_DETECT && this.fromLang !== undefined) {
      return this.fromLang;
    }
    if (this.detectedFrom.length > 0) {
      return this.detectedFrom;
    }
    return 'zh';
  }

  private speakInputLabel(): string {
    if (this.speakInputState === 'playing') {
      return '暂停';
    }
    if (this.speakInputState === 'paused') {
      return '继续';
    }
    return this.ttsSupported(this.inputLangTag()) ? '朗读' : '不支持';
  }

  private async speakInput(): Promise<void> {
    if (this.speakInputState === 'playing') {
      this.speakInputState = 'paused';
      await SpeechService.pauseSpeak();
      return;
    }
    if (this.speakInputState === 'paused') {
      this.speakInputState = 'playing';
      await SpeechService.resumeSpeak();
      return;
    }
    const text = this.inputText.trim();
    if (text.length === 0) {
      this.toast('没有可朗读的内容');
      return;
    }
    const lang = this.inputLangTag();
    if (!this.ttsSupported(lang)) {
      this.toast('当前语音服务不支持该语言');
      return;
    }
    this.speakResultState = '';
    this.speakInputState = 'playing';
    try {
      await SpeechService.speak(text, lang, 'input', (): void => {
        this.speakInputState = '';
      });
    } catch (e) {
      this.speakInputState = '';
      if (handleTtsGateError(e, (): void => {
        this.pathStack.pushPath({ name: 'AccountPage' });
      }, (msg: string): void => {
        this.toast(msg);
      })) {
        return;
      }
      this.toast('朗读启动失败：' + (e instanceof Error ? e.message : String(e)));
    }
  }

  private async speakResult(): Promise<void> {
    if (this.speakResultState === 'playing') {
      this.speakResultState = 'paused';
      await SpeechService.pauseSpeak();
      return;
    }
    if (this.speakResultState === 'paused') {
      this.speakResultState = 'playing';
      await SpeechService.resumeSpeak();
      return;
    }
    if (this.resultText.length === 0) {
      return;
    }
    if (!this.ttsSupported(this.toLang)) {
      this.toast('当前语音服务不支持该语言');
      return;
    }
    this.speakInputState = '';
    this.speakResultState = 'playing';
    try {
      await SpeechService.speak(this.resultText, this.toLang, 'result', (): void => {
        this.speakResultState = '';
      });
    } catch (e) {
      this.speakResultState = '';
      if (handleTtsGateError(e, (): void => {
        this.pathStack.pushPath({ name: 'AccountPage' });
      }, (msg: string): void => {
        this.toast(msg);
      })) {
        return;
      }
      this.toast('朗读启动失败：' + (e instanceof Error ? e.message : String(e)));
    }
  }

  private copyResult(): void {
    if (this.resultText.length === 0) {
      return;
    }
    const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, this.resultText);
    pasteboard.getSystemPasteboard().setData(data);
    this.toast('已复制');
  }

  /** 聚合结果列表（聚合模式下展示各引擎条目） */
  @State aggItems: AggregateItem[] = [];

  private clearInput(): void {
    this.inputText = '';
    this.resultText = '';
    this.resultMeta = '';
    this.errMsg = '';
    this.detectedFrom = '';
    this.runSeq++;
    this.loading = false;
  }

  // ---- 收音（onTouch 闭环事件驱动：Down 开始 / Up 分流 / Cancel 兜底） ----

  private onVoiceTouch(event?: TouchEvent): void {
    if (!event) {
      return;
    }
    if (event.type === TouchType.Down) {
      this.onRecDown();
    } else if (event.type === TouchType.Up) {
      this.onRecUp();
    } else if (event.type === TouchType.Cancel) {
      this.onRecCancel();
    }
  }

  private onRecDown(): void {
    if (this.recActive || this.pressing) {
      return;
    }
    this.pressing = true;
    this.pressDownMs = Date.now();
    this.recStarted = false;
    this.upSeen = false;
    this.finishing = false;
    this.morph((): void => {
      this.recActive = true;
      this.recMode = 'hold';
    });
    this.startWave();
    void this.startRecording();
  }

  private onRecUp(): void {
    if (!this.pressing) {
      return;
    }
    this.pressing = false;
    const held = Date.now() - this.pressDownMs;
    this.upSeen = true;
    this.upMode = held < VOICE_PRESS_MS ? 'continuous' : 'finish';
    if (this.recStarted) {
      this.afterUp();
    }
    // recStarted=false（权限/建连中）：startRecording 完成后按 upMode 收尾
  }

  private onRecCancel(): void {
    if (!this.pressing) {
      return;
    }
    this.pressing = false;
    this.upSeen = true;
    this.upMode = 'cancel';
    if (this.recStarted) {
      this.cancelRecording();
    }
  }

  /** Up/Cancel 发生在权限申请期间时，startRecording 完成后按暂存结论收尾 */
  private afterUp(): void {
    if (this.upMode === 'continuous') {
      this.morph((): void => {
        this.recMode = 'continuous';
      });
    } else if (this.upMode === 'cancel') {
      this.cancelRecording();
    } else {
      this.finishRecording();
    }
  }

  private async startRecording(): Promise<void> {
    const ctx = this.appCtx ?? (getContext(this) as common.UIAbilityContext);
    try {
      const atManager = abilityAccessCtrl.createAtManager();
      const grant = await atManager.requestPermissionsFromUser(ctx,
        ['ohos.permission.MICROPHONE'] as Array<Permissions>);
      let granted = false;
      for (const r of grant.authResults) {
        if (r === 0) {
          granted = true;
        }
      }
      if (!granted) {
        this.pressing = false;
        this.morph((): void => {
          this.recActive = false;
        });
        this.stopWave();
        this.toast('需要麦克风权限才能语音翻译');
        return;
      }
      await SpeechService.startAsr((text: string): void => {
        // 识别文字实时蹦进输入框
        this.inputText = text;
        this.smartTarget();
      }, (errMsg: string): void => {
        this.onAsrEnd(errMsg);
      }, this.fromLang);
      this.recStarted = true;
      if (this.upSeen) {
        this.afterUp();
      }
    } catch (e) {
      this.pressing = false;
      this.recStarted = false;
      this.morph((): void => {
        this.recActive = false;
      });
      this.stopWave();
      this.toast('语音识别启动失败：' + (e instanceof Error ? e.message : String(e)));
    }
  }

  /** 结束收音（✓ / 长按松手）：finish 会话，结果在 onAsrEnd 统一收口 */
  private finishRecording(): void {
    if (!this.recStarted || this.finishing) {
      return;
    }
    this.finishing = true;
    this.stopWave();
    SpeechService.pauseAsr();
  }

  private cancelRecording(): void {
    this.recStarted = false;
    this.finishing = false;
    this.pressing = false;
    this.stopWave();
    SpeechService.cancelAsr();
    this.morph((): void => {
      this.recActive = false;
      this.recMode = 'hold';
    });
  }

  /** ASR 会话结束统一收口：识别文字已在输入框 → 自动翻译 */
  private onAsrEnd(errMsg: string): void {
    const text = this.inputText.trim();
    this.recStarted = false;
    this.finishing = false;
    this.pressing = false;
    this.stopWave();
    this.morph((): void => {
      this.recActive = false;
      this.recMode = 'hold';
    });
    if (errMsg.length > 0) {
      this.toast('语音识别失败：' + errMsg);
      return;
    }
    if (text.length === 0) {
      this.toast('未识别到内容');
      return;
    }
    this.runTranslate();
  }

  // ---- UI ----

  build() {
    Stack() {
      Column() {
        this.header()
        Scroll() {
          Column({ space: 11 }) {
            this.langCard()
            this.engineRow()
            if (this.isWide()) {
              // 宽屏通栏工作台：输入卡与译文卡左右并排（等高拉伸撑满视口），语音翻译按钮通栏收底；
              // 与翻译页同风格（通栏放大 + 撑满），手机保持单列竖排
              Flex({ direction: FlexDirection.Row, alignItems: ItemAlign.Stretch }) {
                Column() {
                  this.inputCard()
                }
                .flexGrow(1)
                .alignItems(HorizontalAlign.Start)
                .margin({ right: 16 })

                Column() {
                  this.resultArea()
                }
                .flexGrow(1)
                .alignItems(HorizontalAlign.Start)
              }
              .width('100%')
              // 撑满内容列剩余高度（内容列 minHeight 100%），语音翻译按钮可见于底部
              .layoutWeight(1)
              this.voiceButton()
            } else {
              this.inputCard()
              this.resultArea()
              this.voiceButton()
            }
          }
          .width('100%')
          .padding({ left: 16, right: 16, top: 4, bottom: 96 + this.navBarH })
          // 宽屏：内容列至少占满视口高（工作台拉伸铺满，不再留大片空白）
          .constraintSize({ minHeight: this.isWide() ? '100%' : 0 })
        }
        .width('100%')
        .layoutWeight(1)
        .scrollable(ScrollDirection.Vertical)
        .align(Alignment.Top)
        .edgeEffect(EdgeEffect.Spring)
        .scrollBar(BarState.Off)
      }
      .width('100%')
      .height('100%')
      .bindSheet($$this.addPanelShow, this.addSheetBuilder(), {
        height: SheetSize.FIT_CONTENT,
        showClose: false,
        preferType: SheetType.POPUP,
        backgroundColor: $r('app.color.card_bg')
      })
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.bg_page'))
  }

  @Builder
  addSheetBuilder() {
    Column() {
      AddProviderPanel({
        onClose: (): void => {
          this.addPanelShow = false;
        },
        onOpenConfig: (serviceId: string): void => {
          const param: Record<string, string> = { 'serviceId': serviceId };
          this.pathStack.pushPath({ name: 'ServiceConfigPage', param: param });
        }
      })
    }
    .width('100%')
    .alignItems(HorizontalAlign.Center)
  }

  /** 标题栏：页内自行避让状态栏（与翻译页同规则） */
  @Builder
  header() {
    Column({ space: 1 }) {
      Text('语音翻译')
        .fontSize(24)
        .fontWeight(FontWeight.Bold)
        .fontColor($r('app.color.font_primary'))
      Text('鸿译 TransHarmony')
        .fontSize(12)
        .fontColor($r('app.color.font_tertiary'))
    }
    .alignItems(HorizontalAlign.Start)
    .width('100%')
    .padding({ left: 20, right: 20, top: this.statusBarH + 4, bottom: 10 })
  }

  @Builder
  langCard() {
    Column() {
      LangSelector({
        fromLang: this.fromLang,
        toLang: this.toLang,
        detectedFrom: this.detectedFrom,
        onPickFrom: (code: LangCode): void => this.pickFrom(code),
        onPickTo: (code: LangCode): void => this.pickTo(code),
        onSwap: (): void => this.swap()
      })
    }
    .width('100%')
    .borderRadius(16)
    .backgroundColor($r('app.color.card_bg'))
    .border({ width: 0.8, color: $r('app.color.divider') })
  }

  @Builder
  engineRow() {
    EngineSelector({
      engineId: this.engineId,
      onPick: (id: string): void => this.pickEngine(id),
      onReorder: (fromId: string, toId: string): void => {
        this.reorderService(fromId, toId);
      },
      onDisable: (id: string): void => {
        this.disableService(id);
      },
      onAdd: (): void => {
        this.addPanelShow = true;
      }
    })
  }

  /** 输入卡：识别文字（可编辑）+ 清空/朗读 + 翻译按钮；宽屏填满列高（Flex 等高拉伸） */
  @Builder
  inputCard() {
    Column({ space: 10 }) {
      Stack({ alignContent: Alignment.TopEnd }) {
        if (this.isWide()) {
          // 宽屏：填满列高（layoutWeight 分配的剩余高度），无 maxHeight 上限
          TextArea({ placeholder: '按住说话，或直接输入', text: this.inputText })
            .fontSize(15)
            .constraintSize({ minHeight: 160 })
            .backgroundColor(Color.Transparent)
            .padding({ right: 36, top: 8 })
            .width('100%')
            .height('100%')
            .onChange((value: string): void => {
              this.inputText = value;
            })
        } else {
          TextArea({ placeholder: '按住说话，或直接输入', text: this.inputText })
            .fontSize(15)
            .constraintSize({ minHeight: 80, maxHeight: 200 })
            .backgroundColor(Color.Transparent)
            .padding({ right: 36, top: 8 })
            .onChange((value: string): void => {
              this.inputText = value;
            })
        }
        if (this.inputText.length > 0) {
          SymbolGlyph($r('sys.symbol.xmark'))
            .fontSize(16)
            .fontColor([$r('app.color.font_fourth')])
            .margin({ top: 8, right: 8 })
            .onClick(() => {
              this.clearInput();
            })
        }
      }
      .width('100%')
      .layoutWeight(this.isWide() ? 1 : 0)

      Row({ space: 8 }) {
        this.speakButton()
        this.clearButton()
      }
      .width('100%')

      Button('翻译')
        .width('100%')
        .height(44)
        .fontSize(16)
        .fontWeight(FontWeight.Medium)
        .type(ButtonType.Capsule)
        .backgroundColor($r('app.color.brand'))
        .enabled(this.inputText.trim().length > 0 && !this.loading)
        .onClick(() => {
          this.runTranslate();
        })
    }
    .width('100%')
    // 宽屏：填满 Flex 列高（等高拉伸）；手机：内容高
    .layoutWeight(this.isWide() ? 1 : 0)
    .padding(14)
    .borderRadius(16)
    .backgroundColor($r('app.color.card_bg'))
    .border({ width: 0.8, color: $r('app.color.divider') })
  }

  /** 输入朗读按钮（与翻译页同款交互） */
  @Builder
  speakButton() {
    Row({ space: 6 }) {
      SymbolGlyph(this.speakInputState === 'paused' ? $r('sys.symbol.play_fill')
        : $r('sys.symbol.speaker_wave_2'))
        .fontSize(16)
        .fontColor(this.speakInputState !== ''
          ? [$r('sys.color.ohos_id_color_text_primary_contrary')] : [$r('app.color.font_secondary')])
      Text(this.speakInputLabel())
        .fontSize(12)
        .fontColor(this.speakInputState !== ''
          ? $r('sys.color.ohos_id_color_text_primary_contrary')
          : (this.ttsSupported(this.inputLangTag())
            ? $r('app.color.font_secondary') : $r('app.color.font_fourth')))
    }
    .justifyContent(FlexAlign.Center)
    .layoutWeight(1)
    .height(44)
    .borderRadius(12)
    .backgroundColor(this.speakInputState !== '' ? $r('app.color.brand') : $r('app.color.bg_container'))
    .animation({ duration: 180, curve: Curve.EaseOut })
    .onClick(() => {
      this.speakInput();
    })
  }

  /** 清空按钮：清空输入与结果，复位翻译轮次 */
  @Builder
  clearButton() {
    Row({ space: 6 }) {
      SymbolGlyph($r('sys.symbol.xmark'))
        .fontSize(16)
        .fontColor([$r('app.color.font_secondary')])
      Text('清空')
        .fontSize(12)
        .fontColor($r('app.color.font_secondary'))
    }
    .justifyContent(FlexAlign.Center)
    .layoutWeight(1)
    .height(44)
    .borderRadius(12)
    .backgroundColor($r('app.color.bg_container'))
    .onClick(() => {
      this.clearInput();
    })
  }

  /** 结果卡：空态 / 加载 / 错误 / 单引擎 / 聚合列表 */
  @Builder
  resultArea() {
    Column({ space: 10 }) {
      if (this.loading) {
        Row({ space: 8 }) {
          LoadingProgress()
            .width(18)
            .height(18)
            .color($r('app.color.brand'))
          Text('翻译中…')
            .fontSize(13)
            .fontColor($r('app.color.font_tertiary'))
        }
        .justifyContent(FlexAlign.Center)
        .width('100%')
        .padding({ top: 24, bottom: 24 })
      } else if (this.errMsg.length > 0) {
        Text(this.errMsg)
          .fontSize(13)
          .fontColor($r('app.color.warning'))
          .width('100%')
      } else if (this.aggItems.length > 0) {
        ForEach(this.aggItems, (it: AggregateItem) => {
          Column({ space: 4 }) {
            Row({ space: 8 }) {
              Text(it.label)
                .fontSize(12)
                .fontWeight(FontWeight.Medium)
                .fontColor($r('app.color.font_primary'))
              Text(it.status === 'loading' ? '翻译中…'
                : (it.status === 'error' ? '失败' : it.elapsedMs + 'ms'))
                .fontSize(11)
                .fontColor($r('app.color.font_tertiary'))
            }
            .width('100%')

            Text(it.status === 'error' ? it.error : it.text)
              .fontSize(14)
              .lineHeight(19)
              .fontColor(it.status === 'error' ? $r('app.color.warning') : $r('app.color.font_secondary'))
              .width('100%')
          }
          .alignItems(HorizontalAlign.Start)
          .width('100%')
          .padding(10)
          .borderRadius(12)
          .backgroundColor($r('app.color.bg_container'))
        }, (it: AggregateItem) => it.engineId)
      } else if (this.resultText.length > 0) {
        Text(this.resultText)
          .fontSize(16)
          .lineHeight(22)
          .fontColor($r('app.color.font_primary'))
          .width('100%')
        if (this.resultMeta.length > 0) {
          Text(this.resultMeta)
            .fontSize(11)
            .fontColor($r('app.color.font_tertiary'))
            .width('100%')
        }
        Row({ space: 8 }) {
          this.resultCopyButton()
          this.resultSpeakButton()
        }
        .width('100%')
        .margin({ top: 4 })
      } else {
        Text('译文将显示在这里')
          .fontSize(13)
          .fontColor($r('app.color.font_tertiary'))
          .width('100%')
          .textAlign(TextAlign.Center)
          .padding({ top: 20, bottom: 20 })
      }
    }
    .width('100%')
    // 宽屏：填满 Flex 列高（等高拉伸，与输入卡一致）；手机：内容高
    .layoutWeight(this.isWide() ? 1 : 0)
    .padding(14)
    .borderRadius(16)
    .backgroundColor($r('app.color.card_bg'))
    .border({ width: 0.8, color: $r('app.color.divider') })
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  resultCopyButton() {
    Row({ space: 6 }) {
      SymbolGlyph($r('sys.symbol.plus_square_on_square'))
        .fontSize(15)
        .fontColor([$r('app.color.font_secondary')])
      Text('复制')
        .fontSize(12)
        .fontColor($r('app.color.font_secondary'))
    }
    .justifyContent(FlexAlign.Center)
    .layoutWeight(1)
    .height(40)
    .borderRadius(12)
    .backgroundColor($r('app.color.bg_container'))
    .onClick(() => {
      this.copyResult();
    })
  }

  /** 译文朗读按钮（与翻译页同款交互） */
  @Builder
  resultSpeakButton() {
    Row({ space: 6 }) {
      SymbolGlyph(this.speakResultState === 'paused' ? $r('sys.symbol.play_fill')
        : $r('sys.symbol.speaker_wave_2'))
        .fontSize(15)
        .fontColor(this.speakResultState !== ''
          ? [$r('sys.color.ohos_id_color_text_primary_contrary')]
          : (this.ttsSupported(this.toLang)
            ? [$r('app.color.font_secondary')] : [$r('app.color.font_fourth')]))
      Text(this.speakResultState === 'playing' ? '暂停'
        : (this.speakResultState === 'paused' ? '继续'
          : (this.ttsSupported(this.toLang) ? '朗读' : '不支持')))
        .fontSize(12)
        .fontColor(this.speakResultState !== ''
          ? $r('sys.color.ohos_id_color_text_primary_contrary')
          : (this.ttsSupported(this.toLang)
            ? $r('app.color.font_secondary') : $r('app.color.font_fourth')))
    }
    .justifyContent(FlexAlign.Center)
    .layoutWeight(1)
    .height(40)
    .borderRadius(12)
    .backgroundColor(this.speakResultState !== '' ? $r('app.color.brand') : $r('app.color.bg_container'))
    .animation({ duration: 180, curve: Curve.EaseOut })
    .onClick(() => {
      this.speakResult();
    })
  }

  /** 「语音翻译」长条按钮：Down 开始收音，Up 按时长分流（短按持续 / 长按松手结束）。
   *  收音态原位变形为收音条——外层 Row 节点保持不变，保证按住期间 Up/Cancel 触摸闭环不丢 */
  @Builder
  voiceButton() {
    Row() {
      if (!this.recActive) {
        Row({ space: 8 }) {
          SymbolGlyph($r('sys.symbol.mic_fill'))
            .fontSize(20)
            .fontColor([Color.White])
          Text('语音翻译')
            .fontSize(16)
            .fontWeight(FontWeight.Medium)
            .fontColor(Color.White)
        }
        .justifyContent(FlexAlign.Center)
        .width('100%')
      } else {
        Row({ space: 12 }) {
          if (this.recMode === 'continuous') {
            this.recCircleButton($r('sys.symbol.xmark'), 'rgba(255,255,255,0.30)',
              Color.White, (): void => {
                this.cancelRecording();
              })
          }
          Row() {
            this.waveRow()
          }
          .layoutWeight(1)
          .justifyContent(FlexAlign.Center)
          if (this.recMode === 'continuous') {
            this.recCircleButton($r('sys.symbol.checkmark'), Color.White,
              $r('app.color.brand'), (): void => {
                this.finishRecording();
              })
          }
        }
        .justifyContent(FlexAlign.Center)
        .width('100%')
        .padding({ left: 12, right: 12 })
      }
    }
    .justifyContent(FlexAlign.Center)
    .width('100%')
    .height(60)
    .borderRadius(30)
    .backgroundColor($r('app.color.brand'))
    .onTouch((event?: TouchEvent): void => {
      this.onVoiceTouch(event);
    })
  }

  /** 收音条圆形按钮（✕ / ✓） */
  @Builder
  recCircleButton(icon: Resource, bg: ResourceColor, fg: ResourceColor, onTap: () => void) {
    Stack() {
      Circle()
        .width(36)
        .height(36)
        .fill(bg)
      SymbolGlyph(icon)
        .fontSize(20)
        .fontWeight(FontWeight.Bold)
        .fontColor([fg])
    }
    .width(36)
    .height(36)
    .responseRegion({ x: -6, y: -6, width: 48, height: 48 })
    .onClick(() => {
      onTap();
    })
  }

  /** 波形动画：5 根竖条在静止/峰值间往复（官方属性动画，无限交替） */
  @Builder
  waveRow() {
    Row({ space: 5 }) {
      this.waveBar(0)
      this.waveBar(1)
      this.waveBar(2)
      this.waveBar(3)
      this.waveBar(4)
    }
    .height(44)
    .justifyContent(FlexAlign.Center)
  }

  @Builder
  waveBar(index: number) {
    Column()
      .width(4)
      .height(this.waveH[index])
      .borderRadius(2)
      .backgroundColor(Color.White)
      .animation({ duration: 140, curve: Curve.EaseOut })
  }
}
