#!/usr/bin/env bash
# 交叉编译 libnmt.so：arm64-v8a 真实现 + x86_64 桩；arm64 产物拷入 entry/libs/arm64-v8a/（随 HAP 自动打包）。
# 前置：run-pipeline.sh 已完成（CT2/SentencePiece/abseil/protobuf 源就绪）。
# 说明：OpenMP 用缓存变量直接钉死（-fopenmp + 静态 libomp.a），绕开 FindOpenMP 在交叉编译下的
# try_compile 探测；静态链接保证 libnmt.so 无 libomp 运行时依赖，无需额外打包 .so。
set -e
cd "$(dirname "$0")"

SDK="D:/Apps/Program Files/Huawei/DevEco Studio/sdk/default/openharmony/native"
CMAKE_EXE="$SDK/build-tools/cmake/bin/cmake.exe"
NINJA="$SDK/build-tools/cmake/bin/ninja.exe"
TC="$SDK/build/cmake/ohos.toolchain.cmake"
LIBOMP="$SDK/llvm/lib/aarch64-linux-ohos/libomp.a"
PREBUILT="$(cd ../.. && pwd)/entry/libs"

log() { echo "[build-ohos] $*"; }

# ---------- arm64-v8a：真实现（CT2 + SentencePiece） ----------
log "配置 arm64-v8a（首次含 protobuf/absl/ruy 编译，耗时较长）"
"$CMAKE_EXE" -G Ninja -S . -B build/arm64-v8a \
    -DCMAKE_TOOLCHAIN_FILE="$TC" \
    -DOHOS_ARCH=arm64-v8a \
    -DOHOS_STL=c++_static \
    -DOHOS_PLATFORM=OHOS \
    -DCMAKE_MAKE_PROGRAM="$NINJA" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_POLICY_DEFAULT_CMP0077=NEW \
    -DBUILD_SHARED_LIBS:BOOL=OFF \
    -DOpenMP_C_FOUND=TRUE -DOpenMP_C_FLAGS=-fopenmp -DOpenMP_C_LIB_NAMES=omp -DOpenMP_omp_LIBRARY="$LIBOMP" \
    -DOpenMP_CXX_FOUND=TRUE -DOpenMP_CXX_FLAGS=-fopenmp -DOpenMP_CXX_LIB_NAMES=omp -DOpenMP_omp_LIBRARY="$LIBOMP"

log "编译 nmt（arm64-v8a）"
"$CMAKE_EXE" --build build/arm64-v8a --target nmt -j 8

mkdir -p "$PREBUILT/arm64-v8a"
cp build/arm64-v8a/libnmt.so "$PREBUILT/arm64-v8a/libnmt.so"
log "产物: $(ls -la "$PREBUILT/arm64-v8a/libnmt.so")"

# ---------- x86_64：桩（仅验证桩可编译；应用构建时 hvigor 会用同一 CMake 现场编译并打包） ----------
log "配置 + 编译 x86_64 桩"
"$CMAKE_EXE" -G Ninja -S . -B build/x86_64 \
    -DCMAKE_TOOLCHAIN_FILE="$TC" \
    -DOHOS_ARCH=x86_64 \
    -DOHOS_STL=c++_static \
    -DOHOS_PLATFORM=OHOS \
    -DCMAKE_MAKE_PROGRAM="$NINJA" \
    -DCMAKE_BUILD_TYPE=Release \
    -DNMT_STUB=ON
"$CMAKE_EXE" --build build/x86_64 --target nmt -j 8

# ---------- 依赖体检：libnmt.so 的 DT_NEEDED（应只有系统库） ----------
READELF="$SDK/llvm/bin/llvm-readelf.exe"
if [ -f "$READELF" ]; then
  log "arm64 libnmt.so DT_NEEDED："
  "$READELF" -d "$PREBUILT/arm64-v8a/libnmt.so" | grep NEEDED || true
fi

log "全部完成"
