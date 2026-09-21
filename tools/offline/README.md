# tools/offline — 离线翻译引擎构建流水线

离线翻译 = **CTranslate2 int8（纯 CPU）+ SentencePiece + OPUS-MT 中英模型**，
native 引擎为 `entry/src/main/cpp/nmt/nmt_napi.cpp`（编译为 `libnmt.so`），
模型随包内置（rawfile）或真机调试时 hdc 直推沙箱。

## 目录约定

| 路径 | 说明 | 入库 |
|---|---|---|
| `nmt_napi.cpp` / `nmt_stub.cpp` 位于 `entry/src/main/cpp/nmt/` | 引擎 NAPI 源（唯一真源） | ✅ |
| `entry/libs/arm64-v8a/libnmt.so` | 交叉编译产物（libs 目录随 HAP 自动打包） | ✅（本目录脚本重建） |
| `run-pipeline.sh` / `convert-model.py` / `patch-sentencepiece.py` / `build-ohos.sh` / `install-model.sh` | 流水线脚本 | ✅ |
| `src/`（CTranslate2、sentencepiece、abseil/protobuf 预克隆） | 上游源码 | ❌ 重新克隆 |
| `models/`（HF 权重 + CT2 int8 产物） | 模型 | ❌ hf-mirror 下载 |
| `downloads/`、`python/`、`build/` | 便携 Python、中间产物 | ❌ |

## 一键重建（新机器 / 换模型）

```bash
# 0) 依赖：Git Bash、DevEco Studio（默认路径 D:\Apps\Program Files\Huawei\DevEco Studio）
# 1) 环境 + 模型：克隆上游源码、便携 Python、HF 权重下载、CT2 int8 转换（约 20-40 分钟）
bash run-pipeline.sh
# 2) 交叉编译 libnmt.so（arm64 真实现 → entry/libs/arm64-v8a/；x86_64 桩仅本机验证）
bash build-ohos.sh
# 3) 模型安装（二选一）
bash install-model.sh device    # 真机调试：hdc 推沙箱
bash install-model.sh rawfile   # 正式形态：随包内置
# 4) 业务开关：OfflineTranslator.ets 的 OFFLINE_FEATURE_ENABLED（真机基准验收后置 true）
```

## 模型说明

- 来源：`Helsinki-NLP/opus-mt-zh-en`、`opus-mt-en-zh`（Marian 架构，CC-BY-4.0，**可商用需署名**——关于页需加模型来源声明）
- 转换：`TransformersConverter → int8`，单方向 `model.bin` 约 76MB + 词表/分词器约 2MB，两个方向合计约 156MB
- 词表为 `shared_vocabulary.json`（CT2 原生支持），分词为 `source.spm`/`target.spm`（SentencePiece 运行时加载）
- 方向扩展：新增语言对 = 下载对应 HF 权重 → `convert-model.py` → 扩展 `OfflineTranslator` 语言对校验与 `NmtBridge` 目录约定

## 踩坑记录（重建时避免重复排查）

1. **ctranslate2 钉 4.5.0**：4.6+ 转换器给 `from_pretrained` 传 `dtype` 参数，transformers 4.46.3 不识别。
2. **CMP0077**：CT2 的 `option(BUILD_SHARED_LIBS ON)` 会覆盖上层设置——用命令行 `-DCMAKE_POLICY_DEFAULT_CMP0077=NEW -DBUILD_SHARED_LIBS=OFF` 钉死（子项目 `cmake_minimum_required` 会重置 policy，CMakeLists 内设置无效）。
3. **sentencepiece 符号链接**：配置期 `file(CREATE_LINK SYMBOLIC)` 在 Windows 需特权——`patch-sentencepiece.py` 改为 `file(COPY)`。
4. **CT2 子模块**：只需 `spdlog` + `ruy`（`cpu_features` 仅 x86 分支使用）；ruy 内部还嵌套 `cpuinfo` 子模块。
5. **OpenMP**：用缓存变量直接钉 `-fopenmp` + `llvm/lib/aarch64-linux-ohos/libomp.a` 静态链接，
   绕开 FindOpenMP 交叉编译探测；产物无 libomp 运行时依赖（`llvm-readelf -d` 可验证 DT_NEEDED）。
6. **GitHub 网络**：主仓库直连，子模块偶发失败——run-pipeline.sh 默认走 `ghfast.top` 代理（`GH_PROXY=` 置空可关）。
7. **HAP 打包**：CMake 的 IMPORTED 库目标**不会**被打包进 HAP——arm64 产物必须放模块 `entry/libs/arm64-v8a/`
   （hvigor 自动打包该目录）；CMake 里 IMPORTED_LOCATION 指向同一文件仅供 ets-loader 解析 `libnmt.so` 导入。
