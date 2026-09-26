// 词库下载脚本：经 GitHub blobs API 拉取两个词库源的全部 txt。
// 注意：本脚本只打印统计信息（路径/字节数），绝不回显词条内容。
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const HUB = 'https://api.github.com/repos';
const here = path.dirname(fileURLToPath(import.meta.url));

async function getJson(url) {
  const res = await fetch(url, { headers: { 'User-Agent': 'lexicon-fetch' } });
  if (!res.ok) throw new Error(`HTTP ${res.status} for ${url}`);
  return res.json();
}

async function fetchBlob(repo, sha, outFile) {
  const j = await getJson(`${HUB}/${repo}/git/blobs/${sha}`);
  if (j.encoding !== 'base64') throw new Error(`unexpected encoding: ${j.encoding}`);
  const buf = Buffer.from(j.content, 'base64');
  fs.writeFileSync(outFile, buf);
  return buf.length;
}

// 1. houbb/sensitive-word 最新全量黑名单
const hbTree = await getJson(`${HUB}/houbb/sensitive-word/git/trees/master?recursive=1`);
const hbFile = hbTree.tree.find(e => e.path === 'src/test/resources/dict_v20240407.txt');
if (!hbFile) throw new Error('houbb dict file not found in tree');
const hbBytes = await fetchBlob('houbb/sensitive-word', hbFile.sha, path.join(here, 'houbb_dict_v20240407.txt'));
console.log(`houbb dict: declared=${hbFile.size} written=${hbBytes}`);

// 2. konsheng/Sensitive-lexicon 分类词表
const kgTree = await getJson(`${HUB}/konsheng/Sensitive-lexicon/git/trees/main?recursive=1`);
const kgFiles = kgTree.tree.filter(e =>
  e.type === 'blob' && e.path.endsWith('.txt') &&
  (e.path.startsWith('Vocabulary/') || e.path.startsWith('Organized/')));
console.log(`konsheng txt files: ${kgFiles.length}`);
let ok = 0;
const fail = [];
for (const e of kgFiles) {
  const out = path.join(here, 'konsheng', e.path);
  fs.mkdirSync(path.dirname(out), { recursive: true });
  try {
    const n = await fetchBlob('konsheng/Sensitive-lexicon', e.sha, out);
    ok++;
    console.log(`  ${e.path} bytes=${n}`);
  } catch (err) {
    fail.push(`${e.path} -> ${err.message}`);
  }
}
console.log(`konsheng done: ok=${ok} fail=${fail.length}`);
if (fail.length) console.log(fail.join('\n'));
