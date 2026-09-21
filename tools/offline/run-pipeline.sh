#!/usr/bin/env bash
# 离线翻译流水线（一次性准备，产物不进 git）：
#   1) 便携 Python（不动系统环境）
#   2) Python 依赖（ctranslate2 / transformers / torch-cpu）
#   3) OPUS-MT 中英模型 → CTranslate2 int8 端侧格式
#   4) 原生构建第三方源预克隆（CT2 子模块 + sentencepiece 的 abseil/protobuf）
# 用法: bash run-pipeline.sh   （需网络；国内镜像优先，GitHub 走 ghfast.top 代理）
set -e
cd "$(dirname "$0")"

GH_PROXY="${GH_PROXY:-https://ghfast.top}"
TSINGHUA="https://pypi.tuna.tsinghua.edu.cn/simple"
PY=python/python.exe

log() { echo "[pipeline] $*"; }

# ---------- 1) 便携 Python ----------
if [ ! -f "$PY" ]; then
  log "解压便携 Python 3.11"
  powershell -NoProfile -Command "Expand-Archive -Force downloads/python-embed.zip python"
  # 开启 site-packages（embeddable 默认关闭）
  printf 'python311.zip\n.\nLib/site-packages\nimport site\n' > python/python311._pth
  "$PY" downloads/get-pip.py --no-warn-script-location -i "$TSINGHUA"
fi

# ---------- 2) Python 依赖 ----------
log "安装转换依赖（torch CPU 约 200MB，勿中断）"
# ctranslate2 钉 4.5.0：4.6+ 的转换器给 from_pretrained 传 dtype 参数，与 transformers 4.46 不兼容
"$PY" -m pip install -q -i "$TSINGHUA" "ctranslate2==4.5.0" "transformers==4.46.3" "numpy<2" "sentencepiece" "protobuf"
"$PY" -m pip install -q "torch==2.5.1+cpu" -f https://mirrors.aliyun.com/pytorch-wheels/cpu/ -i "$TSINGHUA" ||
  "$PY" -m pip install -q "torch==2.5.1+cpu" --index-url https://download.pytorch.org/whl/cpu

# ---------- 3) 模型转换 ----------
for pair in zh-en en-zh; do
  if [ -f "models/ct2-$pair/model.bin" ]; then
    log "跳过已转换的 ct2-$pair"
  else
    log "转换 opus-mt-$pair → ct2 int8"
    "$PY" convert-model.py "models/opus-mt-$pair" "models/ct2-$pair" int8
  fi
done

# 多语包（M2M100-418M，int8 约 450MB；覆盖日/韩/法/德/西/俄/泰/越/印尼）
if [ ! -f "models/ct2-multi/model.bin" ]; then
  if [ ! -f "models/m2m100_418M/pytorch_model.bin" ]; then
    log "下载 M2M100-418M（约 1.9GB）"
    mkdir -p models/m2m100_418M
    for f in config.json pytorch_model.bin sentencepiece.bpe.model vocab.json tokenizer_config.json special_tokens_map.json; do
      curl -sL --retry 2 -o "models/m2m100_418M/$f" "https://hf-mirror.com/facebook/m2m100_418M/resolve/main/$f"
    done
  fi
  log "转换 m2m100 → ct2 int8"
  "$PY" convert-model.py models/m2m100_418M models/ct2-multi int8
fi

# ---------- 4) 原生构建第三方源 ----------
# 4a. CTranslate2 子模块（spdlog/ruy，按 .gitmodules 钉住的 commit）
( cd src/CTranslate2
  for sm in third_party/spdlog third_party/ruy; do
    if [ ! -f "$sm/CMakeLists.txt" ] && [ ! -n "$(ls -A "$sm" 2>/dev/null)" ]; then
      url=$(git config -f .gitmodules submodule.$sm.url)
      git config submodule.$sm.url "$GH_PROXY/$url" || true
    fi
  done
  git submodule update --init --depth 1 third_party/spdlog third_party/ruy
  # ruy 内部嵌套依赖 cpuinfo（arm CPU 特性探测）
  ( cd third_party/ruy && git submodule update --init --depth 1 third_party/cpuinfo ) )
log "CT2 子模块就绪: $(ls src/CTranslate2/third_party/spdlog/include 2>/dev/null | head -1) / $(ls src/CTranslate2/third_party/ruy | head -1)"

# 4b. sentencepiece 配置期依赖（abseil/protobuf 预克隆 + host protoc）
mkdir -p src/third-party-pre downloads
clone_pin() { # dir repo tag
  local dir=$1 repo=$2 tag=$3
  if [ ! -d "src/third-party-pre/$dir/.git" ]; then
    log "预克隆 $dir@$tag"
    git clone --depth 1 --branch "$tag" "$GH_PROXY/$repo" "src/third-party-pre/$dir" 2>/dev/null ||
      git clone --depth 1 --branch "$tag" "$repo" "src/third-party-pre/$dir"
  fi
}
clone_pin abseil-cpp https://github.com/abseil/abseil-cpp.git 20240116.2
clone_pin protobuf https://github.com/protocolbuffers/protobuf.git v25.3
# 注意：sentencepiece 上游钉的 abseil 20260817/protobuf v36.1 在 DevEco clang 15.0.4 下
# 前端崩溃（ICE），必须用 clang 15 时代的版本组合；protoc 版本须与 protobuf 运行时一致
if [ ! -f downloads/protoc/bin/protoc.exe ]; then
  log "下载 host protoc v25.3"
  curl -sL --retry 2 -o downloads/protoc.zip "$GH_PROXY/https://github.com/protocolbuffers/protobuf/releases/download/v25.3/protoc-25.3-win64.zip" ||
    curl -sL --retry 2 -o downloads/protoc.zip "https://github.com/protocolbuffers/protobuf/releases/download/v25.3/protoc-25.3-win64.zip"
  powershell -NoProfile -Command "Expand-Archive -Force downloads/protoc.zip downloads/protoc"
fi

# 4c. sentencepiece 主机补丁（Windows 符号链接特权问题 → file(COPY)）
"$PY" patch-sentencepiece.py

log "全部就绪"
