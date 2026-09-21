#!/usr/bin/env bash
# 模型包安装（开发/真机测试用）。转换产物 → 应用可用的模型目录。
#
# 用法:
#   bash install-model.sh device    # hdc 推送到已安装应用的沙箱（真机调试，免改安装包）
#   bash install-model.sh rawfile   # 拷入 rawfile/offline/（随包内置，正式形态；大文件不入 git）
set -e
cd "$(dirname "$0")"

MODE="${1:-device}"
HDC="D:/Apps/Program Files/Huawei/DevEco Studio/sdk/default/openharmony/toolchains/hdc.exe"
PKG="com.transharmony.app"
# 沙箱 files 目录（el2/100 = 主空间默认用户；若路径不符，以
# hdc shell "ls /data/app/el2/100/base/" 实际目录为准）
FILES_DIR="/data/app/el2/100/base/$PKG/haps/entry/files"
FILES="model.bin shared_vocabulary.json source.spm target.spm config.json"

# 包/方向 → 转换产物目录（快包按方向命名 ct2-<from>-<to>，多语包固定 ct2-multi）
declare -A SRC_MAP=( [zh2en]="models/ct2-zh-en" [en2zh]="models/ct2-en-zh" [any]="models/ct2-multi" )
declare -A PACK_MAP=( [zh2en]="zh-en" [en2zh]="zh-en" [any]="multi" )
for d in zh2en en2zh any; do
  SRC="${SRC_MAP[$d]}"
  PACK="${PACK_MAP[$d]}"
  if [ "$d" = "any" ] && [ ! -f "$SRC/model.bin" ]; then
    echo "跳过多语包（$SRC/model.bin 不存在；跑 run-pipeline.sh 可生成）"
    continue
  fi
  if [ "$d" != "any" ] && [ ! -f "$SRC/model.bin" ]; then
    echo "缺少 $SRC/model.bin，先跑 run-pipeline.sh"; exit 1
  fi
  case "$MODE" in
    device)
      "$HDC" shell mkdir -p "$FILES_DIR/offline/$PACK/$d"
      for f in $FILES; do
        "$HDC" file send "$SRC/$f" "$FILES_DIR/offline/$PACK/$d/$f"
      done
      ;;
    rawfile)
      DST="../../entry/src/main/resources/rawfile/offline/$PACK/$d"
      mkdir -p "$DST"
      for f in $FILES; do
        cp "$SRC/$f" "$DST/$f"
      done
      ;;
    *) echo "用法: install-model.sh [device|rawfile]"; exit 1 ;;
  esac
done
echo "模型包安装完成（$MODE）"
