import { audio } from '@kit.AudioKit';
import { webSocket } from '@kit.NetworkKit';
import { util } from '@kit.ArkTS';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { common } from '@kit.AbilityKit';
import { postJson, NetworkError, truncate } from '../utils/HttpClient';
import { safeParse, getStr, getNum, getObj, getArr } from '../utils/JsonUtil';
import { settingsStore, ServiceItem } from './SettingsStore';
import { findDef, ProviderDef } from './ProviderCatalog';
import { utf8, hmacSha256Raw, hmacSha1Base64 } from '../utils/HashUtil';
import { devLogStore } from './DevLogStore';

/**
 * 云端语音识别执行器（语音识别服务实例，与系统 Core Speech Kit 并列的输入通道）：
 * - OpenAI/Whisper 兼容（asr-openai-compat）：录音整段加 WAV 头，multipart 上传
 *   {base}/audio/transcriptions → JSON text（非流式，无蹦字）。
 * - 讯飞语音听写（asr-xfyun）：wss 直连 iat v2，HMAC-SHA256 签名 URL，40ms 分帧推流，
 *   普通模式按句累积。
 * - 腾讯云实时识别（asr-tencent）：wss asr/v2，HMAC-SHA1 签名 URL，PCM 分帧推流，
 *   分片按 index 拼接蹦字。
 * 音频统一 16kHz/16bit/单声道 PCM（AudioCapturer 采集；系统识别引擎内部录音不经过这里）。
 * 会话无时长上限：结束只由用户 ✓/✕ 或服务端（结束帧/错误/断开）触发。
 */

const TAG = 'AsrEngine';

/** 识别会话回调（与 SpeechService 系统 ASR 的 onText/onEnd 形状一致） */
export interface AsrCallbacks {
  /** 中间/最终识别文本：流式通道为累计蹦字，整段通道结束时给一次 */
  onText: (text: string) => void;
  /** 会话结束（errMsg 空串 = 正常结束） */
  onEnd: (errMsg: string) => void;
}

/** 连通测试结果（ServiceConfigPage 用） */
export interface AsrTestResult {
  ok: boolean;
  message: string;
}

/** 腾讯云签名调试信息（连通测试排障用：devLog 输出后可在本地按官方算法对拍） */
export interface TencentSignDebug {
  signstr: string;
  signature: string;
}

/** 测试探针的识别文本收集器 */
interface ProbeTextHolder {
  text: string;
}

function trimSlash(s: string): string {
  return s.endsWith('/') ? s.substring(0, s.length - 1) : s;
}

/** 应用语言码 → 基础码（'zh-Hans'→'zh'；'auto'→''） */
function baseLang(langTag: string): string {
  if (langTag === 'auto' || langTag.length === 0) {
    return '';
  }
  return langTag.split('-')[0].toLowerCase();
}

function b64Of(bytes: Uint8Array): string {
  return new util.Base64Helper().encodeToStringSync(bytes);
}

/** Uint8Array → 独立 ArrayBuffer（send 防止底层数组越界引用） */
function arrayBufferOf(u8: Uint8Array): ArrayBuffer {
  return u8.buffer.slice(u8.byteOffset, u8.byteOffset + u8.byteLength) as ArrayBuffer;
}

/** 生成 n 秒静音 PCM（腾讯云 sendTail 收尾用） */
function silencePcm(seconds: number): Uint8Array {
  return new Uint8Array(Math.round(32000 * seconds));
}

function sleep(ms: number): Promise<void> {
  return new Promise<void>((resolve: () => void): void => {
    setTimeout(resolve, ms);
  });
}

/** 内置测试语音（rawfile，中文，16k/16bit/单声道） */
const TEST_AUDIO_RAWFILE = 'asr_test_zh.wav';

/** 测试/收音链路阶段标记（诊断用）：异常时 devLog 输出当前阶段 + 堆栈，定位 API 差异 */
let asrStage = '';

function setStage(stage: string): void {
  asrStage = stage;
}

/** WAV(RIFF) 解析：扫描块找到 data 块返回 PCM（兼容 44/46 字节头等变体） */
function wavToPcm(bytes: Uint8Array): Uint8Array {
  if (bytes.length < 12 || bytes[0] !== 0x52 || bytes[1] !== 0x49 || bytes[2] !== 0x46 || bytes[3] !== 0x46) {
    throw new Error('内置测试音频损坏（非 WAV）');
  }
  const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  let off = 12;
  while (off + 8 <= bytes.length) {
    const id = String.fromCharCode(bytes[off], bytes[off + 1], bytes[off + 2], bytes[off + 3]);
    const size = view.getUint32(off + 4, true);
    if (id === 'data') {
      const end = Math.min(off + 8 + size, bytes.length);
      return bytes.slice(off + 8, end);
    }
    off += 8 + size + (size % 2);
  }
  throw new Error('内置测试音频缺少 data 块');
}

/** 加载内置测试语音 → PCM（完整 6 秒，避免句子被截断产生怪回显） */
async function loadTestPcm(ctx: common.UIAbilityContext): Promise<Uint8Array> {
  const raw = await ctx.resourceManager.getRawFileContent(TEST_AUDIO_RAWFILE);
  return wavToPcm(raw);
}

/** PCM → WAV 容器（16k/16bit/单声道，OpenAI 兼容通道上传用） */
function wavFromPcm(pcm: Uint8Array): Uint8Array {
  const header = new Uint8Array(44);
  const view = new DataView(header.buffer);
  const strAt = (off: number, s: string): void => {
    for (let i = 0; i < s.length; i++) {
      view.setUint8(off + i, s.charCodeAt(i));
    }
  };
  strAt(0, 'RIFF');
  view.setUint32(4, 36 + pcm.length, true);
  strAt(8, 'WAVE');
  strAt(12, 'fmt ');
  view.setUint32(16, 16, true);
  view.setUint16(20, 1, true);
  view.setUint16(22, 1, true);
  view.setUint32(24, 16000, true);
  view.setUint32(28, 32000, true);
  view.setUint16(32, 2, true);
  view.setUint16(34, 16, true);
  strAt(36, 'data');
  view.setUint32(40, pcm.length, true);
  const out = new Uint8Array(44 + pcm.length);
  out.set(header);
  out.set(pcm, 44);
  return out;
}

/** multipart/form-data 请求体（OpenAI 兼容 /audio/transcriptions） */
function multipartBody(model: string, language: string, wav: Uint8Array, boundary: string): Uint8Array {
  const enc = new util.TextEncoder();
  const parts: Uint8Array[] = [];
  const field = (name: string, value: string): void => {
    parts.push(enc.encodeInto('--' + boundary + '\r\nContent-Disposition: form-data; name="'
      + name + '"\r\n\r\n' + value + '\r\n'));
  };
  field('model', model);
  if (language.length > 0) {
    field('language', language);
  }
  parts.push(enc.encodeInto('--' + boundary
    + '\r\nContent-Disposition: form-data; name="file"; filename="audio.wav"\r\n'
    + 'Content-Type: audio/wav\r\n\r\n'));
  parts.push(wav);
  parts.push(enc.encodeInto('\r\n--' + boundary + '--\r\n'));
  let total = 0;
  for (const p of parts) {
    total += p.length;
  }
  const out = new Uint8Array(total);
  let off = 0;
  for (const p of parts) {
    out.set(p, off);
    off += p.length;
  }
  return out;
}

/** OpenAI 兼容转写请求：上传 WAV → text（会话与连通测试共用） */
async function transcribeRequest(base: string, model: string, apiKey: string,
  language: string, pcm: Uint8Array): Promise<string> {
  const boundary = 'th-asr-' + Date.now().toString();
  const body = multipartBody(model, language, wavFromPcm(pcm), boundary);
  const headers: Record<string, string> = {
    'Content-Type': 'multipart/form-data; boundary=' + boundary
  };
  if (apiKey.length > 0) {
    headers['Authorization'] = 'Bearer ' + apiKey;
  }
  const resp = await postJson({
    url: base + '/audio/transcriptions',
    headers: headers,
    body: '',
    bodyB64: b64Of(body),
    timeoutMs: 60000
  });
  const root = safeParse(resp.body);
  if (root === null) {
    throw new Error('响应解析失败: ' + truncate(resp.body, 120));
  }
  const errObj = getObj(root, 'error');
  if (errObj !== null) {
    throw new Error(getStr(errObj, 'message'));
  }
  return getStr(root, 'text');
}

/** 实例配置取值：config 优先，回退目录默认 */
function cfgOf(s: ServiceItem, key: string, fallback: string): string {
  const v = s.config[key];
  return (v !== undefined && v.length > 0) ? v : fallback;
}

/** 16kHz/16bit/单声道 PCM 采集器（云端识别录音） */
class PcmRecorder {
  private capturer: audio.AudioCapturer | null = null;
  private onChunk: ((chunk: Uint8Array) => void) | null = null;

  async start(onChunk: (chunk: Uint8Array) => void): Promise<void> {
    this.onChunk = onChunk;
    const streamInfo: audio.AudioStreamInfo = {
      samplingRate: audio.AudioSamplingRate.SAMPLE_RATE_16000,
      channels: audio.AudioChannel.CHANNEL_1,
      sampleFormat: audio.AudioSampleFormat.SAMPLE_FORMAT_S16LE,
      encodingType: audio.AudioEncodingType.ENCODING_TYPE_RAW
    };
    const capturerInfo: audio.AudioCapturerInfo = {
      source: audio.SourceType.SOURCE_TYPE_MIC,
      capturerFlags: 0
    };
    const options: audio.AudioCapturerOptions = {
      streamInfo: streamInfo,
      capturerInfo: capturerInfo
    };
    this.capturer = await audio.createAudioCapturer(options);
    this.capturer.on('readData', (buffer: ArrayBuffer): void => {
      if (buffer.byteLength === 0) {
        return;
      }
      const cb = this.onChunk;
      if (cb !== null) {
        cb(new Uint8Array(buffer.slice(0)));
      }
    });
    await this.capturer.start();
  }

  async stop(): Promise<void> {
    this.onChunk = null;
    const c = this.capturer;
    this.capturer = null;
    if (c !== null) {
      try {
        await c.stop();
        await c.release();
      } catch (e) {
        // 已释放等场景忽略
      }
    }
  }
}

/** 识别通道接口：各协议实现；start 失败抛错由 startSession 转给调用方 */
export interface AsrChannel {
  /** 建连/握手 + 开录音（云端握手完成后才开始收音） */
  start(): Promise<void>;
  /** 连通测试用：不启用录音，按流式节奏推送给定 PCM 并自动收尾 */
  startWithPcm(pcm: Uint8Array): Promise<void>;
  /** 结束当前段：停录音/发结束帧，最终文本经 onText 给出，随后 onEnd('') */
  finish(): void;
  /** 取消：丢弃当前结果直接结束（不触发 onText） */
  abort(): void;
}

/** WebSocket 流式通道公共部分：录音分帧、结束/取消状态 */
abstract class WsChannelBase implements AsrChannel {
  protected readonly lang: string;
  protected readonly cb: AsrCallbacks;
  protected ws: webSocket.WebSocket | null = null;
  private recorder: PcmRecorder = new PcmRecorder();
  protected done: boolean = false;
  private endNotified: boolean = false;

  constructor(lang: string, cb: AsrCallbacks) {
    this.lang = lang;
    this.cb = cb;
  }

  async start(): Promise<void> {
    await this.connect();
    await this.recorder.start((chunk: Uint8Array): void => {
      this.onPcm(chunk);
    });
  }

  async startWithPcm(pcm: Uint8Array): Promise<void> {
    await this.connect();
    // 按流式节奏（1280B/40ms）推送测试音频，推送完自动收尾
    setStage('推音频帧');
    for (let off = 0; off < pcm.length && !this.done; off += 1280) {
      this.onPcm(pcm.slice(off, Math.min(off + 1280, pcm.length)));
      await sleep(40);
    }
    this.finish();
  }

  finish(): void {
    if (this.done) {
      return;
    }
    this.done = true;
    this.sendTail();
    this.recorder.stop();
  }

  abort(): void {
    if (this.done) {
      return;
    }
    this.done = true;
    this.recorder.stop();
    this.closeWs();
    this.notifyEnd('');
  }

  /** 建连 + 协议握手（失败抛错；握手完成即开始收音） */
  protected abstract connect(): Promise<void>;

  /** 发送一段 PCM 音频 */
  protected abstract sendAudio(chunk: Uint8Array): void;

  /** 用户结束：发协议结束帧/收尾帧（done 已置位） */
  protected abstract sendTail(): void;

  protected notifyEnd(errMsg: string): void {
    if (this.endNotified) {
      return;
    }
    this.endNotified = true;
    this.cb.onEnd(errMsg);
  }

  protected closeWs(): void {
    const ws = this.ws;
    this.ws = null;
    if (ws !== null) {
      try {
        ws.off('message');
        ws.off('open');
        ws.off('close');
        ws.off('error');
        ws.close().catch((): void => {
        });
      } catch (e) {
        // 已关闭等场景忽略
      }
    }
  }

  /** 服务端关闭/协议收尾统一出口：结果已随 onText 给出，正常收尾 */
  protected handleEnd(errMsg: string): void {
    this.closeWs();
    this.notifyEnd(errMsg);
  }

  /** 录音分片入口：转发给子类发送（无时长上限，结束只由用户 ✓/✕ 或服务端触发） */
  protected onPcm(chunk: Uint8Array): void {
    if (this.done) {
      return;
    }
    this.sendAudio(chunk);
  }
}

/** 讯飞语音听写通道：iat v2，1280B/40ms 分帧，dwa=wpgs 动态修正蹦字 */
class XfyunChannel extends WsChannelBase {
  private readonly appId: string;
  private readonly apiKey: string;
  private readonly apiSecret: string;
  /** 鉴权形态（API 26 netstack 兼容矩阵）：0=请求头 1=query-date 不编码 2=query-省略 date 8=明文 ws 诊断 */
  private readonly variant: number;
  /** 已发缓冲（凑 1280B 帧） */
  private buffer: Uint8Array = new Uint8Array(0);
  private timer: number = -1;
  private text: string = '';

  constructor(appId: string, apiKey: string, apiSecret: string, lang: string, cb: AsrCallbacks,
    variant: number = 0) {
    super(lang, cb);
    this.appId = appId;
    this.apiKey = apiKey;
    this.apiSecret = apiSecret;
    this.variant = variant;
  }

  protected async connect(): Promise<void> {
    setStage('讯飞 V' + this.variant + '：构造签名');
    const target = await xfyunAuthTarget(this.apiKey, this.apiSecret, this.variant === 8 ? 0 : this.variant);
    let url = target.url;
    if (this.variant === 8) {
      // 诊断变体：明文 ws（若成功而 wss 失败 → TLS 层问题实锤）
      url = 'ws://' + url.substring('wss://'.length);
    }
    setStage('讯飞 V' + this.variant + '：WS 建连');
    const ws = webSocket.createWebSocket();
    this.ws = ws;
    let opts: webSocket.WebSocketRequestOptions | undefined = undefined;
    if (this.variant === 6) {
      // API 26 新增的 TLS 下限控制（无上限控制能力）
      opts = {
        minSupportTlsProtocol: webSocket.TlsProtocol.TLS_V_1_1
      };
    } else if (this.variant === 0 || this.variant === 8 || this.variant === 7) {
      // API 26 netstack 对讯飞长 base64 query 解析有内部 bug：鉴权改走请求头，URL 干净无 query
      opts = {
        header: target.headers
      };
    }
    await new Promise<void>((resolve, reject): void => {
      let settled = false;
      const settle = (fn: () => void): void => {
        if (settled) {
          return;
        }
        settled = true;
        fn();
      };
      ws.on('open', (): void => {
        setStage('讯飞 V' + this.variant + '：发起始帧');
        // 起始帧：status 0 + 业务参数（普通模式：每句完成返回一次该句最终文本，逐句累积）
        const commonObj: Record<string, string> = { 'app_id': this.appId };
        const businessObj: Record<string, Object> = {
          'language': xfyunLang(this.lang),
          'domain': 'iat',
          'accent': 'mandarin',
          'vad_eos': 800
        };
        const dataObj: Record<string, Object> = {
          'status': 0,
          'format': 'audio/L16;rate=16000',
          'encoding': 'raw',
          'audio': ''
        };
        const frame: Record<string, Object> = {
          'common': commonObj as Object,
          'business': businessObj as Object,
          'data': dataObj as Object
        };
        ws.send(JSON.stringify(frame)).catch((): void => {
        });
        settle(resolve);
      });
      ws.on('message', (err: BusinessError, value: string | ArrayBuffer): void => {
        if (typeof value !== 'string') {
          return;
        }
        this.onFrame(value);
      });
      ws.on('close', (): void => {
        // 服务端收尾（结束帧后的正常关闭）：结果已随 onText 给出
        settle((): void => {
          this.handleEnd('');
        });
      });
      ws.on('error', (err: BusinessError): void => {
        settle((): void => {
          this.handleEnd(err.message);
        });
      });
      // 无 opts 时不传第二个参：部分手机 netstack 会把显式 undefined 判为 401 参数错误
      // （对照：腾讯通道 ws.connect(url) 单参形态在同类手机上可用）
      const conn: Promise<boolean> = opts === undefined ? ws.connect(url) : ws.connect(url, opts);
      conn.then((ok: boolean): void => {
        if (!ok) {
          settle((): void => {
            ws.close().catch((): void => {
            });
            reject(new Error('讯飞连接失败'));
          });
        }
      }).catch((e: BusinessError): void => {
        settle((): void => {
          ws.close().catch((): void => {
          });
          const code = typeof e.code === 'number' ? '(' + e.code + ') ' : '';
          reject(new Error('讯飞连接失败：' + code + e.message));
        });
      });
    });
  }

  /** 解析识别帧：错误码/动态修正（pgs=apd 追加，rpl 按 rg 区间替换）/最终帧 */
  private onFrame(raw: string): void {
    const root = safeParse(raw);
    if (root === null) {
      return;
    }
    const code = getNum(root, 'code');
    if (code !== 0) {
      this.handleEnd('讯飞：' + getStr(root, 'message') + '（' + code + '）');
      return;
    }
    const data = getObj(root, 'data');
    if (data === null) {
      return;
    }
    const result = getObj(data, 'result');
    if (result !== null) {
      let seg = '';
      const wsArr = getArr(result, 'ws');
      for (const wb of wsArr) {
        const cwArr = getArr(wb, 'cw');
        for (const cw of cwArr) {
          seg += getStr(cw, 'w');
        }
      }
      // 普通模式（未开 dwa 动态修正）：每帧即一句的最终文本，逐句追加，无重复
      this.text += seg;
      this.cb.onText(this.text);
    }
    if (getNum(data, 'status') === 2) {
      this.handleEnd('');
    }
  }

  protected sendAudio(chunk: Uint8Array): void {
    const merged = new Uint8Array(this.buffer.length + chunk.length);
    merged.set(this.buffer);
    merged.set(chunk, this.buffer.length);
    this.buffer = merged;
    this.ensureTimer();
  }

  private ensureTimer(): void {
    if (this.timer < 0) {
      // 讯飞要求 1280B/40ms 节奏推流
      this.timer = setInterval((): void => {
        this.drain();
      }, 40);
    }
  }

  private drain(): void {
    if (this.ws === null) {
      return;
    }
    while (this.buffer.length >= 1280) {
      const frame = this.buffer.slice(0, 1280);
      this.buffer = this.buffer.slice(1280);
      this.sendFrame(1, frame);
    }
    if (this.done) {
      if (this.buffer.length > 0) {
        this.sendFrame(1, this.buffer);
        this.buffer = new Uint8Array(0);
      }
      this.sendFrame(2, new Uint8Array(0));
      if (this.timer >= 0) {
        clearInterval(this.timer);
        this.timer = -1;
      }
      // 结束帧已发：3s 内等最终帧/关闭，超时按正常结束兜底
      setTimeout((): void => {
        this.handleEnd('');
      }, 3000);
    }
  }

  private sendFrame(status: number, audioBytes: Uint8Array): void {
    const ws = this.ws;
    if (ws === null) {
      return;
    }
    const dataObj: Record<string, Object> = {
      'status': status,
      'format': 'audio/L16;rate=16000',
      'encoding': 'raw',
      'audio': status === 1 ? b64Of(audioBytes) : ''
    };
    const frame: Record<string, Object> = { 'data': dataObj as Object };
    ws.send(JSON.stringify(frame)).catch((): void => {
    });
  }

  protected sendTail(): void {
    // done 已置位：确认节流器存在，由 drain 发送尾巴与结束帧
    this.ensureTimer();
  }
}

/** 讯飞语言码 → iat language 参数 */
function xfyunLang(lang: string): string {
  if (lang === 'en') {
    return 'en_us';
  }
  if (lang === 'ja') {
    return 'ja_jp';
  }
  if (lang === 'ko') {
    return 'ko_kr';
  }
  if (lang === 'ru') {
    return 'ru_ru';
  }
  if (lang === 'fr') {
    return 'fr_fr';
  }
  if (lang === 'es') {
    return 'es_es';
  }
  return 'zh_cn';
}

/** 讯飞 iat v2 鉴权 URL（HMAC-SHA256 签名，见讯飞官方文档）。
 *  variant 兼容/诊断矩阵：0=标准全编码；1=date 不编码；2=省略 date；
 *  3=裸路径（无 query，诊断：netstack 是否对主机 TLS 握手过敏）；
 *  4=仅 host 参数；5=对照组（连腾讯主机裸路径，排除设备网络因素）。 */
/** 讯飞鉴权目标：URL + 请求头（头部形态仅 variant 0 使用） */
interface XfyunAuthTarget {
  url: string;
  headers: Record<string, string>;
}

/** 讯飞鉴权形态：0=鉴权放请求头（API 26 netstack 对长 base64 query 解析有内部 bug），
 *  其余变体走 URL query（旧 netstack 兼容/诊断形态，签名原文不变） */
async function xfyunAuthTarget(apiKey: string, apiSecret: string, variant: number): Promise<XfyunAuthTarget> {
  if (variant === 7) {
    // 诊断变体：短占位 query + 头部鉴权——区分 netstack 是嫌长 base64 query 还是嫌 query 存在
    const std = await xfyunAuthTarget(apiKey, apiSecret, 0);
    return { url: std.url + '?foo=bar', headers: std.headers };
  }
  if (variant !== 0) {
    return { url: await xfyunAuthUrl(apiKey, apiSecret, variant), headers: {} };
  }
  const host = 'iat-api.xfyun.cn';
  const path = '/v2/iat';
  const date = new Date().toUTCString();
  const origin = 'host: ' + host + '\ndate: ' + date + '\nGET ' + path + ' HTTP/1.1';
  const signature = b64Of(await hmacSha256Raw(utf8(apiSecret), origin));
  const authOrigin = 'api_key="' + apiKey + '", algorithm="hmac-sha256", headers="host date request-line", signature="'
    + signature + '"';
  const headers: Record<string, string> = {
    'authorization': b64Of(utf8(authOrigin)),
    'date': date,
    'host': host
  };
  return { url: 'wss://' + host + path, headers: headers };
}

async function xfyunAuthUrl(apiKey: string, apiSecret: string, variant: number): Promise<string> {
  const host = 'iat-api.xfyun.cn';
  const path = '/v2/iat';
  if (variant === 3) {
    return 'wss://' + host + path;
  }
  if (variant === 4) {
    return 'wss://' + host + path + '?host=' + encodeURIComponent(host);
  }
  if (variant === 5) {
    // 对照组：同一设备上已被证实可用的另一家 WS 主机（裸路径）
    return 'wss://asr.cloud.tencent.com/';
  }
  const date = new Date().toUTCString();
  const origin = 'host: ' + host + '\ndate: ' + date + '\nGET ' + path + ' HTTP/1.1';
  const signature = b64Of(await hmacSha256Raw(utf8(apiSecret), origin));
  const authOrigin = 'api_key="' + apiKey + '", algorithm="hmac-sha256", headers="host date request-line", signature="'
    + signature + '"';
  const authorization = b64Of(utf8(authOrigin));
  if (variant === 1) {
    return 'wss://' + host + path + '?authorization=' + encodeURIComponent(authorization)
      + '&date=' + date + '&host=' + encodeURIComponent(host);
  }
  if (variant === 2) {
    return 'wss://' + host + path + '?authorization=' + encodeURIComponent(authorization)
      + '&host=' + encodeURIComponent(host);
  }
  return 'wss://' + host + path + '?authorization=' + encodeURIComponent(authorization)
    + '&date=' + encodeURIComponent(date) + '&host=' + encodeURIComponent(host);
}

/** 腾讯云实时语音识别通道：asr/v2 签名 URL，PCM 直推，分片按 index 拼接 */
class TencentChannel extends WsChannelBase {
  private readonly appId: string;
  private readonly secretId: string;
  private readonly secretKey: string;
  private readonly engineModel: string;
  private readonly debug: TencentSignDebug | undefined;
  private slices: Map<number, string> = new Map();

  constructor(appId: string, secretId: string, secretKey: string, engineModel: string,
    lang: string, cb: AsrCallbacks, debug?: TencentSignDebug) {
    super(lang, cb);
    this.appId = appId;
    this.secretId = secretId;
    this.secretKey = secretKey;
    this.engineModel = engineModel;
    this.debug = debug;
  }

  protected async connect(): Promise<void> {
    const voiceId = util.generateRandomUUID().replaceAll('-', '');
    const url = await tencentAuthUrl(this.appId, this.secretId, this.secretKey, this.engineModel, voiceId,
      this.debug);
    const ws = webSocket.createWebSocket();
    this.ws = ws;
    await new Promise<void>((resolve, reject): void => {
      let settled = false;
      const settle = (fn: () => void): void => {
        if (settled) {
          return;
        }
        settled = true;
        fn();
      };
      ws.on('open', (): void => {
        settle(resolve);
      });
      ws.on('message', (err: BusinessError, value: string | ArrayBuffer): void => {
        if (typeof value !== 'string') {
          return;
        }
        const root = safeParse(value);
        if (root === null) {
          return;
        }
        const code = getNum(root, 'code');
        if (code !== 0) {
          this.handleEnd('腾讯云：' + getStr(root, 'message') + '（' + code + '）');
          return;
        }
        const result = getObj(root, 'result');
        if (result !== null) {
          this.slices.set(getNum(result, 'index'), getStr(result, 'voice_text_str'));
          const idx: number[] = Array.from(this.slices.keys()).sort((a: number, b: number): number => a - b);
          let joined = '';
          for (const i of idx) {
            const t = this.slices.get(i);
            if (t !== undefined) {
              joined += t;
            }
          }
          this.cb.onText(joined);
          // 收尾中等到最后分片立即结束（3s 兜底见 sendTail）
          if (this.done && getNum(result, 'slice_type') === 2) {
            this.handleEnd('');
            return;
          }
        }
      });
      ws.on('close', (): void => {
        settle((): void => {
          this.handleEnd('');
        });
      });
      ws.on('error', (err: BusinessError): void => {
        settle((): void => {
          this.handleEnd(err.message);
        });
      });
      ws.connect(url).then((ok: boolean): void => {
        if (!ok) {
          settle((): void => {
            reject(new Error('腾讯云连接失败'));
          });
        }
      }).catch((e: BusinessError): void => {
        settle((): void => {
          reject(new Error('腾讯云连接失败：' + e.message));
        });
      });
    });
  }

  protected sendAudio(chunk: Uint8Array): void {
    const ws = this.ws;
    if (ws !== null) {
      ws.send(arrayBufferOf(chunk)).catch((): void => {
      });
    }
  }

  protected sendTail(): void {
    // 追加半秒静音促出最后分片；尾分片（slice_type=2）到达即结束（见 onFrame），
    // 3s 兜底防止服务端不回尾分片时悬挂（此前 600ms 会截丢尾句导致"说完没输出"）
    this.sendAudio(silencePcm(0.5));
    setTimeout((): void => {
      this.handleEnd('');
    }, 3000);
  }
}

/** 腾讯云 asr/v2 签名 URL（HMAC-SHA1，参数按字典序，见腾讯云官方文档）。
 *  注意：appid 只出现在 URL 路径里，**不能放进 query**（官方 SDK 的签名原文不含 appid 参数，
 *  query 里带 appid 会导致服务端验签必然失败 → 4002，此为实测定位结论）。 */
async function tencentAuthUrl(appId: string, secretId: string, secretKey: string,
  engineModel: string, voiceId: string, debug?: TencentSignDebug): Promise<string> {
  const now = Math.floor(Date.now() / 1000);
  // 下列参数已按字典序排列（engine_model_type < expired < nonce < secretid
  //   < timestamp < voice_format < voice_id < word_info），签名要求不可乱序；
  //   与官方 SDK 一致，appid 不在 query 中
  const query = 'engine_model_type=' + encodeURIComponent(engineModel)
    + '&expired=' + (now + 3600)
    + '&nonce=' + Math.floor(Math.random() * 1000000000)
    + '&secretid=' + encodeURIComponent(secretId)
    + '&timestamp=' + now
    + '&voice_format=1'
    + '&voice_id=' + encodeURIComponent(voiceId)
    + '&word_info=0';
  const origin = 'asr.cloud.tencent.com/asr/v2/' + appId + '?' + query;
  const signature = await hmacSha1Base64(utf8(secretKey), origin);
  if (debug !== undefined) {
    debug.signstr = origin;
    debug.signature = signature;
  }
  return 'wss://' + origin + '&signature=' + encodeURIComponent(signature);
}
/**
 * 云端语音识别引擎：会话创建（凭证校验 + 建连握手）与连通测试。
 * 调用方（SpeechService）按 asr_engine_id 分派；系统识别不经过本类。
 */
export class AsrEngine {
  /** 创建云端识别会话（校验凭证 → 建连握手；失败抛错，成功返回可 finish/abort 的会话） */
  static async startSession(serviceId: string, langTag: string, cb: AsrCallbacks): Promise<AsrChannel> {
    const s = settingsStore.getAsrService(serviceId);
    if (s === undefined) {
      throw new Error('未找到该语音识别服务实例');
    }
    if (!s.enabled) {
      throw new Error('「' + s.name + '」已停用，请在偏好设置中重新选择');
    }
    const def = findDef(s.defId);
    if (def === undefined) {
      throw new Error('未找到该语音识别服务定义');
    }
    const lang = baseLang(langTag);
    const channel = AsrEngine.createChannel(def, s, lang, cb);
    try {
      await channel.start();
    } catch (e) {
      const msg = (e instanceof Error) ? e.message : String(e);
      devLogStore.append('error', 'asr', '云端识别会话建立失败：' + msg);
      // 握手失败：静默清理半开连接（abort 的 onEnd 会被 SpeechService 侧空回调吸收）
      try {
        channel.abort();
      } catch (err) {
        // 忽略
      }
      throw new Error(msg);
    }
    devLogStore.append('info', 'asr', '云端识别会话建立：' + s.name);
    return channel;
  }

  private static createChannel(def: ProviderDef, s: ServiceItem, lang: string, cb: AsrCallbacks,
    tencentDebug?: TencentSignDebug, xfyunVariant?: number): AsrChannel {
    if (def.id === 'asr-openai-compat') {
      const base = trimSlash(cfgOf(s, 'baseUrl', def.baseUrl));
      if (base.length === 0) {
        throw new Error('请先在配置页填写 API 地址');
      }
      const model = cfgOf(s, 'model', def.defaultModel);
      if (model.length === 0) {
        throw new Error('请先在配置页填写模型名');
      }
      return new TranscribeChannel(base, model, cfgOf(s, 'apiKey', ''), lang, cb);
    }
    if (def.id === 'asr-xfyun') {
      // 探针显式指定优先；实际识别会话用连通测试时记住的可用形态（未测过=标准形态）
      const persisted = parseInt(cfgOf(s, 'xfyunVariant', '0'), 10);
      const variant = xfyunVariant !== undefined ? xfyunVariant : (isNaN(persisted) ? 0 : persisted);
      return new XfyunChannel(cfgOf(s, 'appId', ''), cfgOf(s, 'apiKey', ''), cfgOf(s, 'apiSecret', ''), lang, cb,
        variant);
    }
    if (def.id === 'asr-tencent') {
      return new TencentChannel(cfgOf(s, 'appId', ''), cfgOf(s, 'secretId', ''), cfgOf(s, 'secretKey', ''),
        AsrEngine.tencentModel(s, lang), lang, cb, tencentDebug);
    }
    throw new Error('未知的语音识别服务商');
  }

  /** 腾讯云引擎模型：实例配置优先；中文与「自动检测」默认 16k_zh（实测 multi_lang 会把
   *  中文音节输出成多语种混合文本），外语源语言才按语种选择 */
  private static tencentModel(s: ServiceItem, lang: string): string {
    const cfg = cfgOf(s, 'engineModel', '');
    if (cfg.length > 0) {
      return cfg;
    }
    if (lang === 'en') {
      return '16k_en';
    }
    if (lang === 'yue') {
      return '16k_yue';
    }
    if (lang.length > 0 && lang !== 'zh' && lang !== 'auto') {
      return '16k_multi_lang';
    }
    return '16k_zh';
  }

  /**
   * 连通测试：加载内置中文测试语音，走真实识别链路推给所选服务商，
   * 结果回显识别出的文字（比静音探测更可信）。腾讯云附带签名调试日志（排 4002 用）。
   */
  static async testService(serviceId: string, ctx: common.UIAbilityContext): Promise<AsrTestResult> {
    const started = Date.now();
    try {
      setStage('查实例与定义');
      const s = settingsStore.getAsrService(serviceId);
      if (s === undefined) {
        throw new Error('未找到该语音识别服务实例');
      }
      const def = findDef(s.defId);
      if (def === undefined) {
        throw new Error('未找到该语音识别服务定义');
      }
      setStage('读测试音频');
      const pcm = await loadTestPcm(ctx);
      let message = '';
      if (def.id === 'asr-openai-compat') {
        setStage('OpenAI 兼容：转写请求');
        const base = trimSlash(cfgOf(s, 'baseUrl', def.baseUrl));
        if (base.length === 0) {
          throw new Error('请先填写 API 地址');
        }
        const model = cfgOf(s, 'model', def.defaultModel);
        if (model.length === 0) {
          throw new Error('请先填写模型名');
        }
        message = await AsrEngine.runProbe(def, s, pcm, started);
      } else if (def.id === 'asr-xfyun') {
        setStage('讯飞：探针');
        if (cfgOf(s, 'appId', '').length === 0 || cfgOf(s, 'apiKey', '').length === 0
          || cfgOf(s, 'apiSecret', '').length === 0) {
          throw new Error('请先填写 APPID / APIKey / APISecret');
        }
        // API 26 netstack 兼容/诊断矩阵：请求头鉴权 → 明文 ws → query 旧形态变体 → 短 query 诊断
        // （V6 强制 TLS 变体已移除：实测设备 netstack 报 MIN_SUPPORT_TLS_PROTOCOL not found）
        const variants: number[] = [0, 8, 1, 2, 7];
        const labels: string[] = ['V0 头部鉴权', 'V8 ws明文头鉴权', 'V1 query旧形态', 'V2 query省date', 'V7 短query诊断'];
        const outcomes: string[] = [];
        let okVariant = -1;
        let lastMessage = '';
        for (let i = 0; i < variants.length; i++) {
          const v = variants[i];
          try {
            message = await AsrEngine.runProbe(def, s, pcm, started, undefined, v);
            okVariant = v;
            break;
          } catch (err) {
            const m = err instanceof Error ? err.message : String(err);
            lastMessage = m;
            outcomes.push(labels[i] + '：' + (m.includes('Cannot read') ? '系统网络栈内部错误' : m.substring(0, 36)));
          }
        }
        if (okVariant < 0) {
          // 对照组（V5）：同一台设备上已被证实可用的腾讯 WS 主机——若它也报「连接失败」，
          // 是系统 netstack 拒绝建连；若它能建连（协议层才失败），则问题锁定在讯飞 URL/参数形态
          let v5 = '';
          try {
            await AsrEngine.runProbe(def, s, pcm, started, undefined, 5);
            v5 = '建连通（netstack 正常，问题在讯飞 URL/参数形态）';
          } catch (e5) {
            const m5 = e5 instanceof Error ? e5.message : String(e5);
            const short5 = m5.includes('Cannot read') ? '系统网络栈内部错误' : m5.substring(0, 36);
            v5 = m5.includes('连接失败') ? '也建连失败：' + short5 : '建连通（后续协议层失败：' + short5 + '）';
          }
          throw new Error('兼容矩阵：' + outcomes.join(' ｜ ') + ' ｜ 对照V5 腾讯WS主机：' + v5);
        }
        if (okVariant > 0) {
          const list = settingsStore.getAsrServices();
          const hit = list.find((it: ServiceItem): boolean => it.id === s.id);
          if (hit !== undefined) {
            hit.config['xfyunVariant'] = String(okVariant);
            await settingsStore.setAsrServices(list);
          }
        }
      } else if (def.id === 'asr-tencent') {
        if (cfgOf(s, 'appId', '').length === 0 || cfgOf(s, 'secretId', '').length === 0
          || cfgOf(s, 'secretKey', '').length === 0) {
          throw new Error('请先填写 APPID / SecretId / SecretKey');
        }
        const debug: TencentSignDebug = { signstr: '', signature: '' };
        message = await AsrEngine.runProbe(def, s, pcm, started, debug);
        // 签名调试：开发者日志页复制 signstr，用 tools/asr-tencent-sign.js 按官方算法对拍
        devLogStore.append('info', 'asr',
          '腾讯云签名调试 signstr=' + debug.signstr + ' signature=' + debug.signature);
      } else {
        throw new Error('未知的语音识别服务商');
      }
      devLogStore.append('info', 'asr', '连通测试通过：' + s.name + ' ' + message);
      return { ok: true, message: message };
    } catch (e) {
      const msg = (e instanceof NetworkError || e instanceof Error) ? e.message : String(e);
      const stack = e instanceof Error && typeof e.stack === 'string' ? '\nstack: ' + e.stack : '';
      devLogStore.append('error', 'asr',
        '连通测试失败（阶段：' + asrStage + '）：' + msg + stack);
      return { ok: false, message: msg };
    }
  }

  /** 测试探针：真实通道 + 内置语音全链路转写；onEnd('') 成功并回显识别文字，其余抛错 */
  private static async runProbe(def: ProviderDef, s: ServiceItem, pcm: Uint8Array, started: number,
    tencentDebug?: TencentSignDebug, xfyunVariant?: number): Promise<string> {
    const holder: ProbeTextHolder = { text: '' };
    const result = await new Promise<string>((resolve: (err: string) => void): void => {
      const timer = setTimeout((): void => {
        resolve('测试超时（20s），请检查网络与凭证');
      }, 20000);
      const cb: AsrCallbacks = {
        onText: (text: string): void => {
          holder.text = text;
        },
        onEnd: (errMsg: string): void => {
          clearTimeout(timer);
          resolve(errMsg);
        }
      };
      const channel = AsrEngine.createChannel(def, s, 'zh', cb, tencentDebug, xfyunVariant);
      channel.startWithPcm(pcm).catch((e: Object): void => {
        clearTimeout(timer);
        const stack = e instanceof Error && typeof e.stack === 'string' ? '\nstack: ' + e.stack : '';
        devLogStore.append('error', 'asr', '探针异常（阶段：' + asrStage + '）：' + stack);
        resolve((e instanceof Error) ? e.message : String(e));
      });
    });
    if (result.length > 0) {
      throw new Error(result);
    }
    const text = holder.text.trim();
    const ms = Date.now() - started;
    if (text.length === 0) {
      return '连通正常 · ' + ms + 'ms · 未识别到文字（检查模型/语种是否匹配）';
    }
    return '识别正常 · ' + ms + 'ms · 识别出：' + truncate(text, 40);
  }
}

/** OpenAI/Whisper 兼容通道：录音整段 → WAV → multipart 上传 → text（非流式）。
 *  无时长上限、无 VAD 自动收尾：录音持续缓存，只由用户 ✓ 结束后整段上传转写。 */
class TranscribeChannel implements AsrChannel {
  private readonly base: string;
  private readonly model: string;
  private readonly apiKey: string;
  private readonly lang: string;
  private readonly cb: AsrCallbacks;
  private recorder: PcmRecorder = new PcmRecorder();
  private pcm: Uint8Array = new Uint8Array(0);
  private done: boolean = false;

  constructor(base: string, model: string, apiKey: string, lang: string, cb: AsrCallbacks) {
    this.base = base;
    this.model = model;
    this.apiKey = apiKey;
    this.lang = lang;
    this.cb = cb;
  }

  async start(): Promise<void> {
    await this.recorder.start((chunk: Uint8Array): void => {
      if (this.done) {
        return;
      }
      // 无时长上限、无 VAD 自动收尾：结束只由用户 ✓（finish 触发上传转写）
      const merged = new Uint8Array(this.pcm.length + chunk.length);
      merged.set(this.pcm);
      merged.set(chunk, this.pcm.length);
      this.pcm = merged;
    });
  }

  async startWithPcm(pcm: Uint8Array): Promise<void> {
    if (this.done) {
      return;
    }
    this.pcm = pcm;
    this.finish();
  }

  finish(): void {
    if (this.done) {
      return;
    }
    this.done = true;
    void this.run();
  }

  abort(): void {
    if (this.done) {
      return;
    }
    this.done = true;
    this.recorder.stop();
    this.cb.onEnd('');
  }

  private async run(): Promise<void> {
    const pcm = this.pcm;
    await this.recorder.stop();
    const cb = this.cb;
    try {
      if (pcm.length < 3200) {
        // 不足 0.1s 视为无语音输入（日志便于排查「录音器无数据」类问题）
        devLogStore.append('warn', 'asr', '录音过短（' + Math.round(pcm.length / 32) + 'ms），未转写');
        cb.onEnd('');
        return;
      }
      devLogStore.append('info', 'asr', '录音 ' + Math.round(pcm.length / 32) + 'ms，开始转写');
      const started = Date.now();
      const text = await transcribeRequest(this.base, this.model, this.apiKey, this.lang, pcm);
      cb.onText(text);
      devLogStore.append('info', 'asr',
        '云端转写完成：' + Math.round(pcm.length / 32) + 'ms 音频，耗时 ' + (Date.now() - started) + 'ms');
      cb.onEnd('');
    } catch (e) {
      const msg = (e instanceof NetworkError || e instanceof Error) ? e.message : String(e);
      devLogStore.append('error', 'asr', '云端转写失败：' + msg);
      cb.onEnd(msg);
    }
  }
}
