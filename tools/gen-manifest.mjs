/**
 * 生成服务器模型清单 manifest.json（上传服务器前在本仓库跑一次）。
 *
 * 用法：node tools/gen-manifest.mjs
 * 输入：server-models/offline/<packId>/<direction>/ 下 5 个模型文件
 * 输出：server-models/manifest.json（含每个文件的 size + SHA-256，客户端下载后校验）
 *
 * 换模型流程：更新 server-models/offline/ 下的文件 → 重跑本脚本 → 整体重新上传。
 * 版本升级（让客户端全量重下）：手动改输出里的 packVersion / packs[].version 后再上传。
 */
import { createHash } from 'node:crypto';
import { readFile, readdir, stat, writeFile } from 'node:fs/promises';
import path from 'node:path';
import process from 'node:process';

const ROOT = path.resolve(import.meta.dirname, '..');
const OFFLINE_DIR = path.join(ROOT, 'server-models', 'offline');
const OUT_FILE = path.join(ROOT, 'server-models', 'manifest.json');

/** 文件顺序与客户端 NmtBridge.MODEL_FILES 对齐（model.bin 在前，config.json 为 CT2 加载必需） */
const MODEL_FILES = ['model.bin', 'shared_vocabulary.json', 'source.spm', 'target.spm', 'config.json'];

const PACK_DIRECTIONS = [
  { id: 'zh-en', direction: 'zh2en' },
  { id: 'zh-en', direction: 'en2zh' },
  { id: 'multi', direction: 'any' },
];

async function sha256Of(file) {
  const buf = await readFile(file);
  return createHash('sha256').update(buf).digest('hex');
}

async function main() {
  const packs = [];
  for (const { id, direction } of PACK_DIRECTIONS) {
    const dir = path.join(OFFLINE_DIR, id, direction);
    const files = [];
    for (const name of MODEL_FILES) {
      const file = path.join(dir, name);
      const st = await stat(file); // 缺失直接抛错，防止清单漏文件
      files.push({
        name,
        size: st.size,
        sha256: await sha256Of(file),
        path: `offline/${id}/${direction}/${name}`,
      });
    }
    const totalSize = files.reduce((sum, f) => sum + f.size, 0);
    packs.push({ id, direction, version: 1, totalSize, files });
    console.log(`${id}/${direction}: ${(totalSize / 1024 / 1024).toFixed(1)} MB, ${files.length} files`);
  }

  const manifest = {
    schemaVersion: 1,
    packVersion: 1,
    updatedAt: new Date().toISOString().slice(0, 10),
    packs,
  };
  await writeFile(OUT_FILE, JSON.stringify(manifest, null, 2) + '\n');
  console.log(`written: ${OUT_FILE}`);
}

main().catch((e) => {
  console.error(e);
  process.exitCode = 1;
});
