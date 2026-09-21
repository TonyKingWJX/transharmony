#!/usr/bin/env python3
"""上游源码主机/平台补丁（幂等，run-pipeline.sh 在克隆后调用）。

1) sentencepiece：Windows 主机无法创建符号链接（file CREATE_LINK SYMBOLIC 需要特权），
   改为 file(COPY) 目录拷贝。
2) cpuinfo（ruy 的嵌套依赖）：平台判断只认 Linux/Android，OHOS 目标会排除 arm/linux
   源文件导致链接期 undefined symbol（cpuinfo_isa / cpuinfo_arm_linux_init）。
   把 OHOS 加进 Linux 家族判断。
"""
import re
import sys

# ---------- 1) sentencepiece 符号链接 ----------
SPM_PATH = "src/sentencepiece/CMakeLists.txt"
SPM_MARKER = "# PATCHED-OFFLINE-NMT"

with open(SPM_PATH, encoding="utf-8") as f:
    s = f.read()

if SPM_MARKER not in s:
    s = re.sub(
        r"file\(CREATE_LINK\s*\$\{abseil_SOURCE_DIR\}/absl\s*\$\{CMAKE_CURRENT_SOURCE_DIR\}/third_party/absl\s*SYMBOLIC\)",
        "file(COPY ${abseil_SOURCE_DIR}/absl DESTINATION ${CMAKE_CURRENT_SOURCE_DIR}/third_party) " + SPM_MARKER,
        s,
    )
    s = re.sub(
        r"file\(CREATE_LINK\s*\$\{ABSL_INCLUDE_DIRS\}/absl\s*\$\{CMAKE_CURRENT_SOURCE_DIR\}/third_party/absl\s*SYMBOLIC\)",
        "file(COPY ${ABSL_INCLUDE_DIRS}/absl DESTINATION ${CMAKE_CURRENT_SOURCE_DIR}/third_party) " + SPM_MARKER,
        s,
    )
    with open(SPM_PATH, "w", encoding="utf-8", newline="") as f:
        f.write(s)
    print("sentencepiece: patched")
else:
    print("sentencepiece: already patched")

# ---------- 2) cpuinfo OHOS 平台 ----------
CI_PATH = "src/CTranslate2/third_party/ruy/third_party/cpuinfo/CMakeLists.txt"

with open(CI_PATH, encoding="utf-8") as f:
    s = f.read()

if "OHOS" not in s:
    s = s.replace(
        '"^(Windows|CYGWIN|MSYS|Darwin|Linux|Android)$"',
        '"^(Windows|CYGWIN|MSYS|Darwin|Linux|Android|OHOS)$"',
    )
    s = s.replace(
        'IF(CMAKE_SYSTEM_NAME STREQUAL "Linux" OR CMAKE_SYSTEM_NAME STREQUAL "Android")',
        'IF(CMAKE_SYSTEM_NAME STREQUAL "Linux" OR CMAKE_SYSTEM_NAME STREQUAL "Android" OR CMAKE_SYSTEM_NAME STREQUAL "OHOS")',
    )
    with open(CI_PATH, "w", encoding="utf-8", newline="") as f:
        f.write(s)
    print("cpuinfo: patched")
else:
    print("cpuinfo: already patched")
