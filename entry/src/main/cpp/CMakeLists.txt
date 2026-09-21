cmake_minimum_required(VERSION 3.5.0)
project(pluginhost)

set(NATIVERENDER_ROOT_PATH ${CMAKE_CURRENT_SOURCE_DIR})

if(DEFINED PACKAGE_FIND_FILE)
    include(${PACKAGE_FIND_FILE})
endif()

include_directories(${NATIVERENDER_ROOT_PATH})

add_library(pluginhost SHARED pluginhost.cpp jsvm_runtime.cpp)

target_link_libraries(pluginhost PUBLIC libace_napi.z.so libhilog_ndk.z.so libjsvm.so)

# ==================== 离线 NMT 引擎（libnmt.so，独立于 pluginhost） ====================
# arm64-v8a：加载 tools/offline/build-ohos.sh 交叉编译的预编译产物。
# 产物位于 entry/libs/<abi>/libnmt.so：libs 目录随 HAP 自动打包（IMPORTED 目标本身不参与打包）；
# 其余 ABI（x86_64 模拟器等）：现场编译桩实现（nmt_stub.cpp），接口一致、调用返回明确错误码。
# 与 pluginhost 零耦合：不共享源文件、不共享依赖，任一侧异常互不影响。
if(OHOS_ARCH STREQUAL "arm64-v8a")
    add_library(nmt SHARED IMPORTED)
    set_target_properties(nmt PROPERTIES IMPORTED_LOCATION
            ${CMAKE_CURRENT_SOURCE_DIR}/../../../libs/${OHOS_ARCH}/libnmt.so)
else()
    add_library(nmt SHARED nmt/nmt_stub.cpp)
    target_link_libraries(nmt PUBLIC libace_napi.z.so libhilog_ndk.z.so)
endif()
