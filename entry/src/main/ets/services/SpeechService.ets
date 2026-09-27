import { textToSpeech, speechRecognizer } from '@kit.CoreSpeechKit';
import { audio } from '@kit.AudioKit';
import { connection } from '@kit.NetworkKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { util } from '@kit.ArkTS';
import { BusinessError } from '@kit.BasicServicesKit';
import { common } from '@kit.AbilityKit';
import { settingsStore } from './SettingsStore';
import { findDef } from './ProviderCatalog';
import { devLogStore } from './DevLogStore';
import { SpeechPlayback, PluginTtsPlayback } from './plugin/PluginTtsPlayback';
import { TtsEngine } from './TtsEngine';
import { AsrEngine, AsrChannel } from './AsrEngine';
import { bobPluginEngine } from './plugin/BobPluginEngine';
import { splitServiceRef, parseManggoServices, manggoServiceLangs } from './plugin/ManggoTypes';
import { sensitiveFilter } from './SensitiveFilter';
import { AccountService } from './AccountService';

const TAG = 'SpeechService';

/** 朗读实名门弹窗文案（法规要求：语音合成属深度合成，须先实名后服务） */
const TTS_GATE_PROMPT_MSG = '因为法规要求，使用语音合成服务时需要实名认证，您可以登录已经实名的华为账号来认证';
/** 朗读实名门后续提示文案（首次弹窗后不再弹窗，仅 toast） */
const TTS_GATE_TOAST_MSG = '请登录已经实名的华为账号';

/**
 * 朗读实名门槛错误：未登录华为账号时由 speak() 抛出。
 * mode 'prompt' = 首次（弹引导窗）；'toast' = 已提示过（仅 toast）。
 * 页面侧统一用 handleTtsGateError（AccountPage.ets）处理。
 */
export class TtsGateError extends Error {
  readonly mode: string;

  constructor(mode: string) {
    super(mode === 'prompt' ? TTS_GATE_PROMPT_MSG : TTS_GATE_TOAST_MSG);
    this.mode = mode;
  }
}

/** AppStorage 键：非系统 TTS（云端/插件，均为 AI 合成）播放中的通道，'' = 未在播放。
 *  播放期间界面据此展示「AI 合成」标识（《人工智能生成合成内容标识办法》合规要求） */
const KEY_AI_TTS_CHANNEL = 'ttsAiChannel';

/**
 * TTS 播放通道（官方 speakOnData 模式）：
 * speak 时 extraParams 传 playType:0，引擎只合成不播放，PCM 分片经 onData 按给应用；
 * 分片可能乱序（官方文档要求按 sequence 排序），内部按序拼接成字节流，
 * 交给 AudioRenderer 播放——AudioRenderer 原生 pause/start，从而支持暂停/继续。
 */
class TtsPlayback implements SpeechPlayback {
  private renderer: audio.AudioRenderer | null = null;
  /** sequence → pcm 分片（乱序到达时暂存） */
  private pending: Map<number, Uint8Array> = new Map();
  /** 下一个待拼接的序号 */
  private nextSeq: number = 0;
  /** 按序拼好的可播放字节流 */
  private pcm: Uint8Array = new Uint8Array(0);
  private paused: boolean = false;
  private stopped: boolean = false;
  private finished: boolean = false;
  /** 播放结束通知（合成完成且字节流播尽） */
  private onFinished: (() => void) | null = null;
  private synthesisDone: boolean = false;

  /** 收到一片合成音频（复制入队，按 sequence 归位） */
  pushAudio(seq: number, data: ArrayBuffer): void {
    if (this.stopped) {
      return;
    }
    this.pending.set(seq, new Uint8Array(data.slice(0)));
    this.drainPending();
  }

  /** 把连续到达的分片拼进字节流尾部 */
  private drainPending(): void {
    while (this.pending.has(this.nextSeq)) {
      const chunk = this.pending.get(this.nextSeq);
      this.pending.delete(this.nextSeq);
      this.nextSeq++;
      if (chunk !== undefined) {
        const merged = new Uint8Array(this.pcm.length + chunk.length);
        merged.set(this.pcm);
        merged.set(chunk, this.pcm.length);
        this.pcm = merged;
      }
    }
  }

  markSynthesisDone(): void {
    this.synthesisDone = true;
    this.drainPending();
  }

  isPaused(): boolean {
    return this.paused;
  }

  async start(onFinished: () => void): Promise<void> {
    this.onFinished = onFinished;
    this.stopped = false;
    this.paused = false;
    const streamInfo: audio.AudioStreamInfo = {
      samplingRate: audio.AudioSamplingRate.SAMPLE_RATE_16000,
      channels: audio.AudioChannel.CHANNEL_1,
      sampleFormat: audio.AudioSampleFormat.SAMPLE_FORMAT_S16LE,
      encodingType: audio.AudioEncodingType.ENCODING_TYPE_RAW
    };
    const options: audio.AudioRendererOptions = {
      streamInfo: streamInfo,
      rendererInfo: {
        usage: audio.StreamUsage.STREAM_USAGE_MUSIC,
        rendererFlags: 0
      }
    };
    this.renderer = await audio.createAudioRenderer(options);
    this.renderer.on('writeData', (buffer: ArrayBuffer): audio.AudioDataCallbackResult | void => {
      if (this.stopped) {
        return audio.AudioDataCallbackResult.INVALID;
      }
      this.drainPending();
      if (this.pcm.length === 0) {
        // 合成完成且播尽 → 结束；否则等下一轮取数（合成仍在进行）
        if (this.synthesisDone && this.pending.size === 0 && !this.finished) {
          this.finished = true;
          const done = this.onFinished;
          this.onFinished = null;
          if (done !== null) {
            done();
          }
        }
        return audio.AudioDataCallbackResult.INVALID;
      }
      // 按渲染器要的字节数从流头取数据；不足一帧的尾部补静音，避免杂音
      const n = Math.min(buffer.byteLength, this.pcm.length);
      const view = new Uint8Array(buffer);
      view.set(this.pcm.subarray(0, n));
      for (let i = n; i < view.length; i++) {
        view[i] = 0;
      }
      this.pcm = this.pcm.slice(n);
      return audio.AudioDataCallbackResult.VALID;
    });
    await this.renderer.start();
  }

  /** 暂停：渲染器停止消费，字节流原地保留 */
  async pause(): Promise<void> {
    if (this.renderer !== null && !this.paused) {
      this.paused = true;
      try {
        await this.renderer.pause();
      } catch (e) {
        // 状态不允许时忽略
      }
    }
  }

  /** 继续 */
  async resume(): Promise<void> {
    if (this.renderer !== null && this.paused) {
      this.paused = false;
      try {
        await this.renderer.start();
      } catch (e) {
        // 已在 running 时忽略
      }
    }
  }

  /** 停止并释放资源 */
  async stop(): Promise<void> {
    this.stopped = true;
    this.pending.clear();
    this.pcm = new Uint8Array(0);
    const r = this.renderer;
    this.renderer = null;
    if (r !== null) {
      try {
        await r.stop();
        await r.release();
      } catch (e) {
        // 已释放时忽略
      }
    }
  }
}

export class SpeechService {
  private static ttsEngines: Map<string, textToSpeech.TextToSpeechEngine> = new Map();
  private static asrEngine: speechRecognizer.SpeechRecognitionEngine | null = null;
  /** 当前 TTS 播放通道（系统 TtsPlayback 或插件 PluginTtsPlayback，含暂停/继续能力） */
  private static playback: SpeechPlayback | null = null;
  /** TTS 作废代次：新 speak 或 stopSpeak 递增，合成期间被停止的在途请求音频就绪后直接丢弃 */
  private static speakEpoch: number = 0;
  /** 应用上下文（bootstrap 存入）：插件 TTS 的临时音频文件落盘用 */
  private static appCtx: common.UIAbilityContext | null = null;
  /** 当前通道归属：'input' | 'result'，供调用方区分两颗按钮 */
  static activeChannel: string = '';
  /** ASR 语音识别中 */
  private static listening: boolean = false;
  /** ASR 结束回调 */
  private static asrOnEnd: ((errMsg: string) => void) | null = null;
  /** 云端识别会话（选中语音识别服务实例时使用；null = 系统识别或未在识别） */
  private static asrChannel: AsrChannel | null = null;
  /** 最近一次 startListening 的会话 id（finish/cancel 须与之一致，仅系统识别用） */
  private static activeSessionId: string = '';

  /** bootstrap 存应用上下文（插件 TTS 临时文件用） */
  static init(context: common.UIAbilityContext): void {
    SpeechService.appCtx = context;
  }

  /** 当前 TTS 服务是否支持该语言：插件/云端实例按声明（未声明=放行），系统服务仅中英 */
  static isLangSupported(code: string): boolean {
    if (code === undefined || code.length === 0) {
      return false;
    }
    const ttsEngineId = settingsStore.getTtsEngineId();
    if (ttsEngineId.startsWith('plugin-')) {
      const ref = ttsEngineId.substring('plugin-'.length);
      const normalized = code.startsWith('en') ? 'en' : (code.startsWith('zh') ? 'zh' : code);
      if (ref.indexOf('#') >= 0) {
        // Manggo 语音服务：语言支持 = 清单 language 声明（未声明放行）
        const parts = splitServiceRef(ref);
        const rec = bobPluginEngine.record(parts.pluginId);
        if (rec === undefined) {
          return true;
        }
        const svc = parseManggoServices(rec.infoJson).find((m): boolean => m.id === parts.serviceId);
        if (svc === undefined) {
          return true;
        }
        const declared = manggoServiceLangs(svc.languageJson);
        return declared.length === 0 ? true : declared.includes(normalized);
      }
      return bobPluginEngine.langsOf(ref).includes(normalized);
    }
    // 云端 TTS 实例（语音服务页添加）：按目录 ttsLangs 声明判断（未声明放行全部）
    if (ttsEngineId !== 'system') {
      const svc = settingsStore.getTtsService(ttsEngineId);
      const def = svc !== undefined ? findDef(svc.defId) : undefined;
      const langs = def !== undefined ? def.ttsLangs : undefined;
      if (langs === undefined || langs.length === 0) {
        return true;
      }
      const normalized2 = code.startsWith('en') ? 'en' : (code.startsWith('zh') ? 'zh' : code);
      return langs.includes(normalized2);
    }
    return code.startsWith('zh') || code.startsWith('en');
  }

  private static errMsg(e: Object): string {
    const be = e as BusinessError;
    if (be !== null && be !== undefined && be.code !== undefined) {
      return be.code + ' ' + (be.message ?? '');
    }
    if (e instanceof Error) {
      return e.message;
    }
    return String(e);
  }

  // ---- TTS 朗读（合成→PCM 流→AudioRenderer 播放，支持暂停/继续） ----

  /**
   * 按语种懒创建 TTS 引擎。音色按官方要求配置（CreateEngineParams.person）：
   * 中文 13=聆小珊女声（推荐），英文 8=劳拉女声（需系统内已下载该音色）。
   * 英文音色缺失时回退中文引擎朗读，保证有声音输出。
   */
  private static async ensureTts(language: string): Promise<textToSpeech.TextToSpeechEngine> {
    const cached = SpeechService.ttsEngines.get(language);
    if (cached !== undefined) {
      return cached;
    }
    const person = language.startsWith('en') ? 8 : 13;
    try {
      const engine = await textToSpeech.createEngine({
        language: language,
        person: person,
        online: 1
      });
      SpeechService.ttsEngines.set(language, engine);
      return engine;
    } catch (e) {
      // 英文音色（person 8）未下载等场景：回退中文引擎（13），朗读不中断
      if (language.startsWith('en')) {
        hilog.error(0x0001, TAG, 'tts en engine failed, fallback to zh: %{public}s',
          SpeechService.errMsg(e as Object));
        devLogStore.append('warn', 'tts', 'TTS 英文引擎创建失败，回退中文引擎：' + SpeechService.errMsg(e as Object));
        const fallback = await SpeechService.ensureTts('zh-CN');
        SpeechService.ttsEngines.set(language, fallback);
        return fallback;
      }
      devLogStore.append('error', 'tts', 'TTS 引擎创建失败：' + SpeechService.errMsg(e as Object));
      throw new Error(SpeechService.errMsg(e as Object));
    }
  }

  /**
   * 朗读文本：合成经 onData 转 AudioRenderer 播放，支持暂停/继续。
   * @param channel 'input' | 'result'（调用方按钮标识，状态互斥）
   * @param onStateChange 播放结束回调（含 stop/出错），用于复位按钮状态
   */
  static async speak(text: string, langTag: string, channel: string,
    onStateChange: () => void): Promise<void> {
    // 朗读实名门槛（法规要求：语音合成属深度合成，须先实名后服务）：
    // 系统端侧/云端/插件三条通道均从此入口发出，一处检查全覆盖；
    // 未登录时抛 TtsGateError，由页面层弹引导窗（首次）或 toast（已提示过）。
    // 放在最前：未登录不发起合成、不触发敏感词检测；内存缓存读取为纳秒级。
    const gateCtx = SpeechService.appCtx;
    if (gateCtx === null || !AccountService.isLoggedIn(gateCtx)) {
      const prompted = gateCtx === null ? true : AccountService.isTtsGatePrompted(gateCtx);
      if (gateCtx !== null && !prompted) {
        AccountService.markTtsGatePrompted(gateCtx);
      }
      throw new TtsGateError(prompted ? 'toast' : 'prompt');
    }
    // 朗读同样过敏感词检测：输入原文、历史原文不经翻译链路，须在此拦截；
    // 译文已在上游（TranslateUseCase 输出侧）拦截。放在代次递增之前：
    // 命中被拦时不动正在播放的音频，仅拒绝本次请求
    try {
      await sensitiveFilter.guard(text, SpeechService.appCtx !== null ? SpeechService.appCtx : undefined);
    } catch (e) {
      throw new Error('内容包含受限词汇，无法朗读');
    }
    // 作废代次：新 speak 或 stopSpeak（页面退出）都会递增，
    // 合成期间被停止的在途 speak 在音频就绪后直接丢弃，不再播放
    const epoch = ++SpeechService.speakEpoch;
    await SpeechService.stopSpeakInternal(false);

    // 语音服务选择为插件时走插件 TTS：
    // Bob tts(query, completion) / Manggo tts(text, language, options) → 音频数据 → AVPlayer
    const ttsEngineId = settingsStore.getTtsEngineId();
    if (ttsEngineId.startsWith('plugin-')) {
      if (SpeechService.appCtx === null) {
        throw new Error('应用尚未初始化完成');
      }
      let pb: PluginTtsPlayback;
      // 播放自然结束时清除 AI 标识态；停止路径统一在 stopSpeakInternal 清除
      const onDone = (): void => {
        AppStorage.setOrCreate(KEY_AI_TTS_CHANNEL, '');
        onStateChange();
      };
      if (ttsEngineId.indexOf('#') >= 0) {
        pb = await PluginTtsPlayback.speakManggo(SpeechService.appCtx, ttsEngineId, text, langTag,
          onDone);
      } else {
        pb = await PluginTtsPlayback.speak(SpeechService.appCtx, ttsEngineId.substring('plugin-'.length),
          text, langTag, onDone);
      }
      if (epoch !== SpeechService.speakEpoch) {
        // 合成期间被停止（页面退出等）：丢弃刚合成的音频，不进入播放
        try {
          await pb.stop();
        } catch (e) {
          // 已释放等场景忽略
        }
        onStateChange();
        return;
      }
      SpeechService.playback = pb;
      SpeechService.activeChannel = channel;
      AppStorage.setOrCreate(KEY_AI_TTS_CHANNEL, channel);
      return;
    }

    // 云端 TTS 实例（语音服务页添加）：/audio/speech 合成 → AVPlayer 播放
    if (ttsEngineId !== 'system' && settingsStore.getTtsService(ttsEngineId) !== undefined) {
      if (SpeechService.appCtx === null) {
        throw new Error('应用尚未初始化完成');
      }
      const onDone = (): void => {
        AppStorage.setOrCreate(KEY_AI_TTS_CHANNEL, '');
        onStateChange();
      };
      const cloud = await TtsEngine.speak(SpeechService.appCtx, ttsEngineId, text, onDone);
      if (epoch !== SpeechService.speakEpoch) {
        // 合成期间被停止（页面退出等）：丢弃刚合成的音频，不进入播放
        try {
          await cloud.stop();
        } catch (e) {
          // 已释放等场景忽略
        }
        onStateChange();
        return;
      }
      SpeechService.playback = cloud;
      SpeechService.activeChannel = channel;
      AppStorage.setOrCreate(KEY_AI_TTS_CHANNEL, channel);
      return;
    }

    const language = langTag.startsWith('en') ? 'en-US' : 'zh-CN';
    const engine = await SpeechService.ensureTts(language);

    // 系统 TTS 非人工智能合成，不展示 AI 标识
    AppStorage.setOrCreate(KEY_AI_TTS_CHANNEL, '');
    const pb = new TtsPlayback();
    SpeechService.playback = pb;
    SpeechService.activeChannel = channel;

    const listener: textToSpeech.SpeakListener = {
      onStart: (requestId: string, response: textToSpeech.StartResponse): void => {
      },
      onComplete: (requestId: string, response: textToSpeech.CompleteResponse): void => {
        pb.markSynthesisDone();
      },
      onStop: (requestId: string, response: textToSpeech.StopResponse): void => {
        pb.markSynthesisDone();
      },
      onData: (requestId: string, pcm: ArrayBuffer,
        response: textToSpeech.SynthesisResponse): void => {
        pb.pushAudio(response.sequence, pcm);
      },
      onError: (requestId: string, errorCode: number, errorMessage: string): void => {
        hilog.error(0x0001, TAG, 'tts onError %{public}d %{public}s', errorCode, errorMessage);
        pb.markSynthesisDone();
      }
    };
    engine.setListener(listener);

    const params: textToSpeech.SpeakParams = {
      requestId: 'th-' + Date.now().toString(),
      // playType:0 = 引擎只合成不播放（官方 speakOnData 模式），PCM 交应用 AudioRenderer 播放，
      // 这是暂停/继续能力的前提；soundChannel:1 = 左声道单声道输出
      extraParams: {
        'queueMode': 0,
        'speed': 1,
        'volume': 2,
        'pitch': 1,
        'languageContext': language,
        'audioType': 'pcm',
        'soundChannel': 1,
        'playType': 0
      } as Record<string, Object>
    };
    await pb.start(onStateChange);
    if (epoch !== SpeechService.speakEpoch) {
      // 起播准备期间被停止（页面退出等）：中断合成，不进入 engine.speak
      try {
        await pb.stop();
      } catch (e) {
        // 已停止等场景忽略
      }
      return;
    }
    engine.speak(text, params);
  }

  /** 暂停当前朗读 */
  static async pauseSpeak(): Promise<void> {
    if (SpeechService.playback !== null) {
      await SpeechService.playback.pause();
    }
  }

  /** 继续当前朗读 */
  static async resumeSpeak(): Promise<void> {
    if (SpeechService.playback !== null) {
      await SpeechService.playback.resume();
    }
  }

  /** 当前朗读是否处于暂停态 */
  static isSpeakPaused(): boolean {
    return SpeechService.playback !== null && SpeechService.playback.isPaused();
  }

  static activePlaybackChannel(): string {
    return SpeechService.activeChannel;
  }

  /** 停止朗读（对外）：递增作废代次，使合成中的在途 speak 失效 */
  static stopSpeak(): void {
    SpeechService.stopSpeakInternal(true);
  }

  private static async stopSpeakInternal(bumpEpoch: boolean): Promise<void> {
    if (bumpEpoch) {
      SpeechService.speakEpoch++;
    }
    const pb = SpeechService.playback;
    SpeechService.playback = null;
    SpeechService.activeChannel = '';
    AppStorage.setOrCreate(KEY_AI_TTS_CHANNEL, '');
    if (pb !== null) {
      await pb.stop();
    }
  }

  // ---- ASR 语音识别 ----
  //
  // 通道分派（v1.0.8）：偏好设置的语音识别服务 = 'system' 走 Core Speech Kit
  // （端侧，引擎内部录音，官方仅承诺 zh-CN）；实例 id 走 AsrEngine 云端协议
  // （AudioCapturer 录音 + 服务商 WebSocket/上传）。断网时中英自动回退系统识别。

  private static async ensureAsr(): Promise<speechRecognizer.SpeechRecognitionEngine> {
    if (SpeechService.asrEngine !== null) {
      return SpeechService.asrEngine;
    }
    try {
      SpeechService.asrEngine = await speechRecognizer.createEngine({
        language: 'zh-CN',
        online: 1
      });
      return SpeechService.asrEngine;
    } catch (e) {
      const msg = SpeechService.errMsg(e as Object);
      devLogStore.append('error', 'asr', '语音识别引擎创建失败：' + msg);
      throw new Error(msg);
    }
  }

  /** 当前所选语音识别通道是否支持该语言：系统仅中英；实例按目录 asrLangs 声明（未声明放行） */
  static isAsrLangSupported(code: string): boolean {
    const normalized = code.split('-')[0].toLowerCase();
    if (normalized === 'auto' || code.length === 0) {
      // 自动检测不拦：系统按中文识别，云端由各协议的默认语种处理
      return true;
    }
    const engineId = settingsStore.getAsrEngineId();
    if (engineId === 'system') {
      return normalized === 'zh' || normalized === 'en';
    }
    const svc = settingsStore.getAsrService(engineId);
    const def = svc !== undefined ? findDef(svc.defId) : undefined;
    const langs = def !== undefined ? def.asrLangs : undefined;
    if (langs === undefined || langs.length === 0) {
      return true;
    }
    return langs.includes(normalized);
  }

  /**
   * 开始语音识别：按偏好设置的语音识别服务分派。
   * 「暂停」即 finish 当前会话（拿到已识别文本）；再调 startAsr 开新会话即可继续。
   * @param onText 识别结果回调（含中间结果；整段云端通道结束时给一次）
   * @param onEnd 识别结束回调（errMsg 为空串表示正常结束）
   * @param langTag 源语言码（'zh'/'en'/'ja'…或 'auto'），云端通道据此选识别语言
   */
  static async startAsr(onText: (text: string) => void,
    onEnd: (errMsg: string) => void, langTag: string = 'zh'): Promise<void> {
    // 残留会话清理（系统/云端两通道）：先作废旧回调再终止，避免旧 onEnd 干扰新会话
    const staleChannel = SpeechService.asrChannel;
    SpeechService.asrChannel = null;
    SpeechService.asrOnEnd = null;
    if (staleChannel !== null) {
      try {
        staleChannel.abort();
      } catch (e) {
        // 已结束时忽略
      }
    }
    if (SpeechService.activeSessionId.length > 0) {
      try {
        SpeechService.asrEngine?.cancel(SpeechService.activeSessionId);
      } catch (e) {
        // 无残留会话时 cancel 报错，忽略
      }
      SpeechService.activeSessionId = '';
    }

    const code = langTag.split('-')[0].toLowerCase();
    const sysCapable = code === 'zh' || code === 'en' || code === 'auto' || langTag.length === 0;
    const engineId = settingsStore.getAsrEngineId();
    const svc = engineId !== 'system' ? settingsStore.getAsrService(engineId) : undefined;
    if (svc === undefined) {
      if (!sysCapable) {
        throw new Error('系统语音识别暂不支持当前语言，可在「翻译服务 → 语音识别服务」添加云端服务');
      }
      return SpeechService.startSystemAsr(onText, onEnd);
    }
    // 云端实例：断网时中英自动切到系统识别并**落到偏好保持**（有网后不自动切回，用户手动选回云端），其他语种提示不可用
    if (!connection.hasDefaultNetSync()) {
      if (!sysCapable) {
        throw new Error('网络不可用，云端语音识别无法使用');
      }
      if (settingsStore.getAsrEngineId() !== 'system') {
        await settingsStore.setAsrEngineId('system');
        devLogStore.append('info', 'asr', '断网自动切换语音识别至系统服务（已保持，恢复网络后不自动切回）');
      }
      return SpeechService.startSystemAsr(onText, onEnd);
    }
    return SpeechService.startCloudAsr(engineId, langTag, onText, onEnd);
  }

  /** 系统识别（Core Speech Kit，recognitionMode 0：引擎内部实时录音，长语音 60s） */
  private static async startSystemAsr(onText: (text: string) => void,
    onEnd: (errMsg: string) => void): Promise<void> {
    const engine = await SpeechService.ensureAsr();
    const sessionId = 'th-asr-' + util.generateRandomUUID();
    SpeechService.listening = true;
    SpeechService.asrOnEnd = onEnd;
    engine.setListener({
      onStart: (sid: string, eventMessage: string) => {
        hilog.info(0x0001, TAG, 'asr onStart');
      },
      onEvent: (sid: string, eventCode: number, eventMessage: string) => {
        hilog.info(0x0001, TAG, 'asr onEvent %{public}d', eventCode);
      },
      onResult: (sid: string, result: speechRecognizer.SpeechRecognitionResult) => {
        onText(result.result);
      },
      onComplete: (sid: string, eventMessage: string) => {
        SpeechService.activeSessionId = '';
        SpeechService.listening = false;
        const cb = SpeechService.asrOnEnd;
        SpeechService.asrOnEnd = null;
        if (cb !== null) {
          cb('');
        }
      },
      onError: (sid: string, errorCode: number, errorMessage: string) => {
        hilog.error(0x0001, TAG, 'asr onError %{public}d %{public}s', errorCode, errorMessage);
        devLogStore.append('error', 'asr', `语音识别错误 ${errorCode}：${errorMessage}`);
        SpeechService.activeSessionId = '';
        SpeechService.listening = false;
        const cb = SpeechService.asrOnEnd;
        SpeechService.asrOnEnd = null;
        if (cb !== null) {
          cb(errorMessage);
        }
      }
    });

    const audioParam: speechRecognizer.AudioInfo = {
      audioType: 'pcm',
      sampleRate: 16000,
      soundChannel: 1,
      sampleBit: 16
    };
    // 模式 0（长语音）：vadBegin/vadEnd 为不支持配置项，不传；maxAudioDuration 官方范围
    // [20000, 60000]（实测 600000 报 invalid）——系统引擎上限即 60s，云端通道无此限制
    const extraParam: Record<string, Object> = {
      'recognitionMode': 0,
      'maxAudioDuration': 60000
    };
    const params: speechRecognizer.StartParams = {
      sessionId: sessionId,
      audioInfo: audioParam,
      extraParams: extraParam
    };
    engine.startListening(params);
    SpeechService.activeSessionId = sessionId;
  }

  /** 云端识别：建立会话（握手完成即开始蹦字），onEnd 统一回页面 */
  private static async startCloudAsr(serviceId: string, langTag: string,
    onText: (text: string) => void, onEnd: (errMsg: string) => void): Promise<void> {
    const session = await AsrEngine.startSession(serviceId, langTag, {
      onText: (text: string): void => {
        onText(text);
      },
      onEnd: (errMsg: string): void => {
        SpeechService.asrChannel = null;
        SpeechService.listening = false;
        const cb = SpeechService.asrOnEnd;
        SpeechService.asrOnEnd = null;
        if (cb !== null) {
          cb(errMsg);
        }
      }
    });
    SpeechService.asrChannel = session;
    SpeechService.listening = true;
    SpeechService.asrOnEnd = onEnd;
  }

  /**
   * 暂停识别：结束当前会话（识别文本已通过 onText 给出，结束后页面自动翻译）。
   * 「继续」= 再次调 startAsr。
   */
  static pauseAsr(): void {
    const ch = SpeechService.asrChannel;
    if (ch !== null) {
      ch.finish();
      return;
    }
    if (SpeechService.activeSessionId.length > 0) {
      try {
        SpeechService.asrEngine?.finish(SpeechService.activeSessionId);
      } catch (e) {
        // 会话已结束时 finish 可能报错，忽略
      }
    }
  }

  /** 彻底取消识别（切页/切换语言等场景）：作废旧回调，两通道一并终止 */
  static cancelAsr(): void {
    const ch = SpeechService.asrChannel;
    SpeechService.asrChannel = null;
    SpeechService.asrOnEnd = null;
    if (ch !== null) {
      try {
        ch.abort();
      } catch (e) {
        // 忽略
      }
    }
    if (SpeechService.activeSessionId.length > 0) {
      try {
        SpeechService.asrEngine?.cancel(SpeechService.activeSessionId);
      } catch (e) {
        // 忽略
      }
      SpeechService.activeSessionId = '';
    }
    SpeechService.listening = false;
  }

  static isListening(): boolean {
    return SpeechService.listening;
  }
}
