# 离线 NMT 引擎交叉构建（由 tools/offline/build-ohos.sh 调用，业务工程不引用本文件）。
# 布局：
#   src/CTranslate2、src/sentencepiece        上游源码（run-pipeline.sh 克隆）
#   src/third-party-pre/{abseil-cpp,protobuf} sentencepiece 配置期依赖（预克隆钉版本）
#   ../../entry/src/main/cpp/nmt              引擎 NAPI 源（唯一真源，业务工程与预编译共用）
# 产物：libnmt.so → entry/src/main/cpp/prebuilt/<abi>/
cmake_minimum_required(VERSION 3.16)
project(nmt_engine CXX)

# CMP0077 NEW：让 option() 尊重已设普通变量（否则 CT2 的 option(BUILD_SHARED_LIBS ON) 会覆盖静态配置）
if(POLICY CMP0077)
    cmake_policy(SET CMP0077 NEW)
endif()

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_POSITION_INDEPENDENT_CODE ON)
# 静态第三方库（CT2/sentencepiece/absl/protobuf）要链入 libnmt.so，必须位置无关：
# 部分子项目会重置目标属性，这里全局加 -fPIC 兜底
add_compile_options(-fPIC)
set(BUILD_SHARED_LIBS OFF)
set(BUILD_CLI OFF CACHE BOOL "" FORCE)   # CT2 CLI 需要 cxxopts 子模块，引擎用不到

set(CT2_SRC ${CMAKE_CURRENT_SOURCE_DIR}/src/CTranslate2)
set(SPM_SRC ${CMAKE_CURRENT_SOURCE_DIR}/src/sentencepiece)
set(APP_NMT ${CMAKE_CURRENT_SOURCE_DIR}/../../entry/src/main/cpp/nmt)
set(PRE_DIR ${CMAKE_CURRENT_SOURCE_DIR}/src/third-party-pre)

if(NMT_STUB)
    # x86_64 桩：仅依赖系统 NAPI/hilog，无需第三方源
    add_library(nmt SHARED ${APP_NMT}/nmt_stub.cpp)
    target_link_libraries(nmt PUBLIC libace_napi.z.so libhilog_ndk.z.so)
    return()
endif()

# ---- SentencePiece（静态 / Lite / 禁 tcmalloc；abseil+protobuf 用预克隆源） ----
set(SPM_ENABLE_SHARED OFF CACHE BOOL "" FORCE)
set(SPM_BUILD_TEST OFF CACHE BOOL "" FORCE)
set(SPM_ENABLE_BENCHMARK OFF CACHE BOOL "" FORCE)
set(SPM_ENABLE_TCMALLOC OFF CACHE BOOL "" FORCE)
set(SPM_ABSL_PROVIDER module CACHE STRING "" FORCE)
set(SPM_PROTOBUF_PROVIDER module CACHE STRING "" FORCE)
set(SPM_PROTOC_EXECUTABLE ${CMAKE_CURRENT_SOURCE_DIR}/downloads/protoc/bin/protoc.exe CACHE FILEPATH "" FORCE)
set(FETCHCONTENT_SOURCE_DIR_ABSEIL_CPP ${PRE_DIR}/abseil-cpp)
set(FETCHCONTENT_SOURCE_DIR_PROTOBUF ${PRE_DIR}/protobuf)
add_subdirectory(${SPM_SRC} ${CMAKE_BINARY_DIR}/spm EXCLUDE_FROM_ALL)

# ---- CTranslate2（静态 / ruy ARM int8 后端 / OpenMP 多线程） ----
set(WITH_RUY ON CACHE BOOL "" FORCE)
set(WITH_OPENBLAS OFF CACHE BOOL "" FORCE)
set(WITH_MKL OFF CACHE BOOL "" FORCE)
set(WITH_DNNL OFF CACHE BOOL "" FORCE)
set(WITH_CUDA OFF CACHE BOOL "" FORCE)
set(OPENMP_RUNTIME COMP CACHE STRING "" FORCE)
add_subdirectory(${CT2_SRC} ${CMAKE_BINARY_DIR}/ct2 EXCLUDE_FROM_ALL)

# ---- 引擎 NAPI 模块 ----
add_library(nmt SHARED ${APP_NMT}/nmt_napi.cpp)
target_include_directories(nmt PRIVATE ${CT2_SRC}/include ${SPM_SRC}/src)
target_link_libraries(nmt PRIVATE ctranslate2 sentencepiece-static libace_napi.z.so libhilog_ndk.z.so)
