/**
 * nmt: 离线翻译引擎 native 模块（CTranslate2 + SentencePiece，Marian/OPUS-MT 模型）。
 *
 * 职责边界：
 *  - 模型文件由 ArkTS 侧准备到沙箱目录后传入，本模块只负责加载与推理；
 *  - 推理在 napi 异步工作线程执行，全局互斥锁串行化（单实例），UI 线程零阻塞；
 *  - x86_64（模拟器）构建用 nmt_stub.cpp（接口一致），本文件仅参与 arm64-v8a 编译。
 *
 * 与 pluginhost 约定一致：错误不上抛异常，统一返回 {code, msg, ...} 结果对象，
 * 由 ArkTS 侧映射为 TranslateError：
 *   0 成功；2601 模型加载失败；2602 推理失败；2603 引擎未加载；2604 参数非法。
 */
#include "napi/native_api.h"
#include <hilog/log.h>

#include <chrono>
#include <memory>
#include <mutex>
#include <string>
#include <vector>

#include "ctranslate2/translator.h"
#include "sentencepiece_processor.h"

#undef LOG_DOMAIN
#undef LOG_TAG
#define LOG_DOMAIN 0x0202
#define LOG_TAG "NmtEngine"

namespace {

constexpr int CODE_OK = 0;
constexpr int CODE_INIT_FAIL = 2601;
constexpr int CODE_INFER_FAIL = 2602;
constexpr int CODE_NOT_LOADED = 2603;
constexpr int CODE_BAD_PARAM = 2604;

std::mutex g_mutex;  // 引擎状态与推理全程串行
std::unique_ptr<ctranslate2::Translator> g_translator;
std::unique_ptr<sentencepiece::SentencePieceProcessor> g_spmSource;
std::unique_ptr<sentencepiece::SentencePieceProcessor> g_spmTarget;
std::string g_loadedDir;

std::string napiToString(napi_env env, napi_value value) {
  size_t size = 0;
  napi_get_value_string_utf8(env, value, nullptr, 0, &size);
  std::string out(size, '\0');
  napi_get_value_string_utf8(env, value, out.data(), size + 1, &size);
  return out;
}

napi_value makeResult(napi_env env, int code, const std::string& msg,
                      const std::string* text = nullptr, double timeMs = -1) {
  napi_value result = nullptr;
  napi_value codeVal = nullptr;
  napi_value msgVal = nullptr;
  napi_create_object(env, &result);
  napi_create_int32(env, code, &codeVal);
  napi_set_named_property(env, result, "code", codeVal);
  napi_create_string_utf8(env, msg.c_str(), msg.size(), &msgVal);
  napi_set_named_property(env, result, "msg", msgVal);
  if (text != nullptr) {
    napi_value textVal = nullptr;
    napi_create_string_utf8(env, text->c_str(), text->size(), &textVal);
    napi_set_named_property(env, result, "text", textVal);
  }
  if (timeMs >= 0) {
    napi_value timeVal = nullptr;
    napi_create_double(env, timeMs, &timeVal);
    napi_set_named_property(env, result, "timeMs", timeVal);
  }
  return result;
}

// 同步兑现的 Promise（仅用于参数校验失败等无需进异步队列的场景）
napi_value resolvedResult(napi_env env, int code, const std::string& msg) {
  napi_value promise = nullptr;
  napi_deferred deferred = nullptr;
  napi_value result = makeResult(env, code, msg);
  napi_create_promise(env, &deferred, &promise);
  napi_resolve_deferred(env, deferred, result);
  return promise;
}

// ---------- 引擎操作（仅异步工作线程调用，互斥锁内） ----------

int engineInit(const std::string& modelDir, uint32_t intraThreads, std::string& msg) {
  std::lock_guard<std::mutex> lock(g_mutex);
  if (g_translator && g_loadedDir == modelDir) {
    return CODE_OK;  // 幂等：同目录重复 init 直接成功
  }
  g_translator.reset();
  g_spmSource.reset();
  g_spmTarget.reset();
  try {
    ctranslate2::ReplicaPoolConfig poolConfig;
    poolConfig.num_threads_per_replica = static_cast<size_t>(intraThreads);
    auto translator = std::make_unique<ctranslate2::Translator>(
        modelDir, ctranslate2::Device::CPU, ctranslate2::ComputeType::INT8,
        std::vector<int>{0} /* device_indices */, false /* tensor_parallel */, poolConfig);
    auto spmSource = std::make_unique<sentencepiece::SentencePieceProcessor>();
    auto spmTarget = std::make_unique<sentencepiece::SentencePieceProcessor>();
    const auto srcStatus = spmSource->Load(modelDir + "/source.spm");
    const auto tgtStatus = spmTarget->Load(modelDir + "/target.spm");
    if (!srcStatus.ok() || !tgtStatus.ok()) {
      msg = "spm load failed: " + srcStatus.ToString() + " / " + tgtStatus.ToString();
      return CODE_INIT_FAIL;
    }
    g_translator = std::move(translator);
    g_spmSource = std::move(spmSource);
    g_spmTarget = std::move(spmTarget);
    g_loadedDir = modelDir;
    OH_LOG_Print(LOG_APP, LOG_INFO, LOG_DOMAIN, LOG_TAG,
                 "model loaded: %{public}s (threads=%{public}u)", modelDir.c_str(), intraThreads);
    return CODE_OK;
  } catch (const std::exception& e) {
    msg = std::string("model load failed: ") + e.what();
    OH_LOG_Print(LOG_APP, LOG_ERROR, LOG_DOMAIN, LOG_TAG, "%{public}s", msg.c_str());
    return CODE_INIT_FAIL;
  }
}

int engineTranslate(const std::string& text, int beamSize, int maxDecodingLen,
                    const std::string& targetPrefix,
                    std::string& outText, double& timeMs, std::string& msg) {
  std::lock_guard<std::mutex> lock(g_mutex);
  if (!g_translator) {
    msg = "engine not loaded";
    return CODE_NOT_LOADED;
  }
  if (text.empty()) {
    outText.clear();
    return CODE_OK;
  }
  try {
    const auto start = std::chrono::steady_clock::now();
    std::vector<std::string> pieces;
    if (!g_spmSource->Encode(text, &pieces).ok()) {
      msg = "source encode failed";
      return CODE_INFER_FAIL;
    }
    pieces.push_back("</s>");  // Marian/M2M100 约定：输入以 EOS 结尾
    ctranslate2::TranslationOptions options;
    options.beam_size = static_cast<size_t>(beamSize);
    options.max_decoding_length = static_cast<size_t>(maxDecodingLen);
    options.return_scores = false;
    // 多语模型（M2M100）：目标语言码作为解码前缀（如 "__ja__"）；Marian 专用模型无前缀
    std::vector<std::vector<std::string>> targetPrefixes;
    if (!targetPrefix.empty()) {
      targetPrefixes.push_back(std::vector<std::string>{targetPrefix});
    }
    const auto results = targetPrefixes.empty()
      ? g_translator->translate_batch({pieces}, options)
      : g_translator->translate_batch({pieces}, targetPrefixes, options);
    std::vector<std::string> outTokens = results.at(0).output();
    // 多语模型输出以目标语言码开头（如 "__ja__"），剥掉后再解码
    if (!targetPrefix.empty() && !outTokens.empty() && outTokens.front() == targetPrefix) {
      outTokens.erase(outTokens.begin());
    }
    if (!outTokens.empty() && outTokens.back() == "</s>") {
      outTokens.pop_back();
    }
    std::vector<absl::string_view> outViews(outTokens.begin(), outTokens.end());
    outText = g_spmTarget->DecodePieces(outViews);
    timeMs = std::chrono::duration<double, std::milli>(
                 std::chrono::steady_clock::now() - start)
                 .count();
    return CODE_OK;
  } catch (const std::exception& e) {
    msg = std::string("translate failed: ") + e.what();
    OH_LOG_Print(LOG_APP, LOG_ERROR, LOG_DOMAIN, LOG_TAG, "%{public}s", msg.c_str());
    return CODE_INFER_FAIL;
  }
}

// ---------- NAPI 异步封装 ----------

struct AsyncCtx {
  napi_async_work work = nullptr;
  napi_deferred deferred = nullptr;
  // 入参
  bool isInit = false;
  std::string modelDir;
  uint32_t intraThreads = 4;
  std::string text;
  int beamSize = 4;
  int maxDecodingLen = 512;
  std::string targetPrefix;  // 多语模型目标语言码（如 "__ja__"）；空 = 无前缀
  // 出参
  int code = CODE_OK;
  std::string msg;
  std::string outText;
  double timeMs = -1;
};

void Execute(napi_env env, void* data) {
  auto* ctx = static_cast<AsyncCtx*>(data);
  if (ctx->isInit) {
    ctx->code = engineInit(ctx->modelDir, ctx->intraThreads, ctx->msg);
  } else {
    ctx->code = engineTranslate(ctx->text, ctx->beamSize, ctx->maxDecodingLen,
                                ctx->targetPrefix, ctx->outText, ctx->timeMs, ctx->msg);
  }
}

void Complete(napi_env env, napi_status status, void* data) {
  auto* ctx = static_cast<AsyncCtx*>(data);
  napi_value result = nullptr;
  if (ctx->isInit) {
    result = makeResult(env, ctx->code, ctx->code == CODE_OK ? "ok" : ctx->msg);
  } else {
    result = makeResult(env, ctx->code, ctx->code == CODE_OK ? "ok" : ctx->msg,
                        ctx->code == CODE_OK ? &ctx->outText : nullptr, ctx->timeMs);
  }
  napi_resolve_deferred(env, ctx->deferred, result);
  napi_delete_async_work(env, ctx->work);
  delete ctx;
}

napi_value startAsync(napi_env env, AsyncCtx* ctx) {
  napi_value promise = nullptr;
  napi_value resource = nullptr;
  napi_value resourceName = nullptr;
  napi_create_promise(env, &ctx->deferred, &promise);
  napi_create_object(env, &resource);
  napi_create_string_utf8(env, "nmtTask", NAPI_AUTO_LENGTH, &resourceName);
  napi_create_async_work(env, resource, resourceName, Execute, Complete, ctx, &ctx->work);
  napi_queue_async_work(env, ctx->work);
  return promise;
}

// nmt.init(modelDir: string, threads?: number): Promise<{code, msg}>
napi_value ExportInit(napi_env env, napi_callback_info info) {
  size_t argc = 2;
  napi_value argv[2] = {nullptr, nullptr};
  napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
  if (argc < 1) {
    return resolvedResult(env, CODE_BAD_PARAM, "modelDir required");
  }
  std::string modelDir = napiToString(env, argv[0]);
  if (modelDir.empty()) {
    return resolvedResult(env, CODE_BAD_PARAM, "modelDir empty");
  }
  auto* ctx = new AsyncCtx();
  ctx->isInit = true;
  ctx->modelDir = std::move(modelDir);
  if (argc >= 2) {
    napi_get_value_uint32(env, argv[1], &ctx->intraThreads);
    if (ctx->intraThreads == 0 || ctx->intraThreads > 8) {
      ctx->intraThreads = 4;
    }
  }
  return startAsync(env, ctx);
}

// nmt.translate(text: string, beamSize?: number, maxDecodingLen?: number, targetPrefix?: string): Promise<{code, msg, text?, timeMs?}>
napi_value ExportTranslate(napi_env env, napi_callback_info info) {
  size_t argc = 4;
  napi_value argv[4] = {nullptr, nullptr, nullptr, nullptr};
  napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr);
  if (argc < 1) {
    return resolvedResult(env, CODE_BAD_PARAM, "text required");
  }
  auto* ctx = new AsyncCtx();
  ctx->text = napiToString(env, argv[0]);
  if (argc >= 2) {
    int32_t beam = 4;
    napi_get_value_int32(env, argv[1], &beam);
    if (beam >= 1 && beam <= 8) {
      ctx->beamSize = beam;
    }
  }
  if (argc >= 3) {
    int32_t maxLen = 512;
    napi_get_value_int32(env, argv[2], &maxLen);
    if (maxLen >= 16 && maxLen <= 1024) {
      ctx->maxDecodingLen = maxLen;
    }
  }
  if (argc >= 4) {
    ctx->targetPrefix = napiToString(env, argv[3]);
  }
  return startAsync(env, ctx);
}

// nmt.destroy(): void —— 释放模型内存（后台/低内存时由 ArkTS 侧调用）
napi_value ExportDestroy(napi_env env, napi_callback_info info) {
  std::lock_guard<std::mutex> lock(g_mutex);
  g_translator.reset();
  g_spmSource.reset();
  g_spmTarget.reset();
  g_loadedDir.clear();
  napi_value undefinedValue = nullptr;
  napi_get_undefined(env, &undefinedValue);
  return undefinedValue;
}

// nmt.isLoaded(): boolean
napi_value ExportIsLoaded(napi_env env, napi_callback_info info) {
  std::lock_guard<std::mutex> lock(g_mutex);
  napi_value result = nullptr;
  napi_get_boolean(env, static_cast<bool>(g_translator), &result);
  return result;
}

EXTERN_C_START
static napi_value NmtModuleInit(napi_env env, napi_value exports) {
  napi_property_descriptor desc[] = {
      {"init", nullptr, ExportInit, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"translate", nullptr, ExportTranslate, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"destroy", nullptr, ExportDestroy, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"isLoaded", nullptr, ExportIsLoaded, nullptr, nullptr, nullptr, napi_default, nullptr},
  };
  napi_define_properties(env, exports, sizeof(desc) / sizeof(desc[0]), desc);
  return exports;
}
EXTERN_C_END

static napi_module g_nmtModule = {
    .nm_version = 1,
    .nm_flags = 0,
    .nm_filename = nullptr,
    .nm_register_func = NmtModuleInit,
    .nm_modname = "nmt",
    .nm_priv = nullptr,
    .reserved = {0},
};

extern "C" __attribute__((constructor)) void NmtModuleRegister(void) {
  napi_module_register(&g_nmtModule);
}

}  // namespace
