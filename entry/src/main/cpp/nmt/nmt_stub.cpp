/**
 * nmt 桩实现（x86_64 模拟器等非 arm64 ABI）：接口与 nmt_napi.cpp 一致，
 * 调用统一返回 2605（当前设备 ABI 不支持离线翻译），保证 ArkTS 侧代码同一套。
 */
#include "napi/native_api.h"
#include <hilog/log.h>

#undef LOG_DOMAIN
#undef LOG_TAG
#define LOG_DOMAIN 0x0202
#define LOG_TAG "NmtEngine"

namespace {

constexpr int CODE_UNSUPPORTED_ABI = 2605;

napi_value makeResult(napi_env env, int code, const char* msg) {
  napi_value result = nullptr;
  napi_value codeVal = nullptr;
  napi_value msgVal = nullptr;
  napi_create_object(env, &result);
  napi_create_int32(env, code, &codeVal);
  napi_set_named_property(env, result, "code", codeVal);
  napi_create_string_utf8(env, msg, NAPI_AUTO_LENGTH, &msgVal);
  napi_set_named_property(env, result, "msg", msgVal);
  return result;
}

napi_value resolvedResult(napi_env env, int code, const char* msg) {
  napi_value promise = nullptr;
  napi_value deferredResult = makeResult(env, code, msg);
  napi_deferred deferred = nullptr;
  napi_create_promise(env, &deferred, &promise);
  napi_resolve_deferred(env, deferred, deferredResult);
  return promise;
}

napi_value ExportInit(napi_env env, napi_callback_info info) {
  return resolvedResult(env, CODE_UNSUPPORTED_ABI, "offline NMT is arm64-only (emulator)");
}

napi_value ExportTranslate(napi_env env, napi_callback_info info) {
  return resolvedResult(env, CODE_UNSUPPORTED_ABI, "offline NMT is arm64-only (emulator)");
}

napi_value ExportDestroy(napi_env env, napi_callback_info info) {
  napi_value undefinedValue = nullptr;
  napi_get_undefined(env, &undefinedValue);
  return undefinedValue;
}

napi_value ExportIsLoaded(napi_env env, napi_callback_info info) {
  napi_value result = nullptr;
  napi_get_boolean(env, false, &result);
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
