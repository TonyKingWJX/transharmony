#!/usr/bin/env python3
"""把 HuggingFace OPUS-MT（Marian）权重转换为 CTranslate2 端侧格式。

用法:
    python convert-model.py <hf_model_dir> <out_dir> [int8|float16|float32]

产物（out_dir）:
    model.bin                    CT2 模型（int8 量化后约 80-150MB）
    source_vocabulary.txt 等     词表（由转换器生成，命名以实际为准）
    source.spm / target.spm      SentencePiece 分词模型（运行时使用）
"""
import os
import shutil
import sys

import ctranslate2
from ctranslate2.converters import TransformersConverter


def main():
    if len(sys.argv) < 3:
        print(__doc__)
        sys.exit(1)
    src, out = sys.argv[1], sys.argv[2]
    quant = sys.argv[3] if len(sys.argv) > 3 else "int8"

    converter = TransformersConverter(src)
    converter.convert(out, quantization=quant, force=True)

    # 分词模型不随权重走，手动带上（运行时端侧分词要用）
    for name in ("source.spm", "target.spm"):
        path = os.path.join(src, name)
        if os.path.exists(path):
            shutil.copy(path, os.path.join(out, name))
    # M2M100 等多语模型只有单份 sentencepiece.bpe.model：同时作为源/目标分词器
    bpe = os.path.join(src, "sentencepiece.bpe.model")
    if os.path.exists(bpe):
        for name in ("source.spm", "target.spm"):
            if not os.path.exists(os.path.join(out, name)):
                shutil.copy(bpe, os.path.join(out, name))

    for f in sorted(os.listdir(out)):
        print("  %-32s %.1f MB" % (f, os.path.getsize(os.path.join(out, f)) / 1048576))
    print("OK:", out)


if __name__ == "__main__":
    main()
