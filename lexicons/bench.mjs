// 性能测量：复现 SensitiveFilter 的构建与查询逻辑，对比「嵌套 Map 字典树」与「Set 子串扫描」两种实现。
// 只输出耗时/内存/词条长度分布等统计，不回显词条内容。
import fs from 'node:fs';

const raw = fs.readFileSync('entry/src/main/resources/rawfile/sensitive_words.json', 'utf8');
const t0 = performance.now();
const parsed = JSON.parse(raw);
const t1 = performance.now();
console.log(`JSON.parse: ${(t1 - t0).toFixed(0)} ms, file ${(raw.length / 1024 / 1024).toFixed(2)} MB`);

function normalize(s) {
  let out = '';
  for (const ch of s) {
    const code = ch.codePointAt(0) ?? 0;
    let c = ch;
    if (code === 0x3000) c = ' ';
    else if (code >= 0xff01 && code <= 0xff5e) c = String.fromCharCode(code - 0xfee0);
    if (c === ' ') continue;
    const cc = c.codePointAt(0) ?? 0;
    if (cc <= 0x20 || (cc >= 0x200b && cc <= 0x200f) || cc === 0xfeff
      || (cc >= 0x202a && cc <= 0x202e) || cc === 0x2060) continue;
    out += c.toLowerCase();
  }
  return out;
}

const words = [];
for (const cat of Object.keys(parsed.categories)) {
  for (const w of parsed.categories[cat]) {
    const norm = normalize(w);
    if (norm.length > 0) words.push(norm);
  }
}
const maxLen = Math.max(...words.map(w => w.length));
console.log(`words=${words.length} maxLen=${maxLen}`);

// --- 方案A：现有嵌套 Map 字典树 ---
function buildTrie(list) {
  const LEAF = '\u0000';
  const root = new Map();
  for (const w of list) {
    let node = root;
    for (let i = 0; i < w.length; i++) {
      const ch = w.charAt(i);
      const next = node.get(ch);
      if (next === undefined || !(next instanceof Map)) {
        const fresh = new Map();
        node.set(ch, fresh);
        node = fresh;
      } else {
        node = next;
      }
    }
    node.set(LEAF, 'x');
  }
  return root;
}
global.gc?.();
const memA0 = process.memoryUsage().heapUsed;
const tA0 = performance.now();
const trie = buildTrie(words);
const tA1 = performance.now();
const memA1 = process.memoryUsage().heapUsed;
console.log(`trie build: ${(tA1 - tA0).toFixed(0)} ms, heap +${((memA1 - memA0) / 1024 / 1024).toFixed(1)} MB`);

// --- 方案B：Set + 子串扫描 ---
global.gc?.();
const memB0 = process.memoryUsage().heapUsed;
const tB0 = performance.now();
const set = new Set(words);
const tB1 = performance.now();
const memB1 = process.memoryUsage().heapUsed;
console.log(`set build: ${(tB1 - tB0).toFixed(0)} ms, heap +${((memB1 - memB0) / 1024 / 1024).toFixed(1)} MB`);

// --- 查询性能对比（模拟 300 字输入，未命中场景=最坏全扫描）---
const probe = '这是一段用于测试查询性能的正常文本。'.repeat(30); // ~300 chars
function checkTrie(root, text) {
  const LEAF = '\u0000';
  const norm = normalize(text);
  for (let i = 0; i < norm.length; i++) {
    let node = root.get(norm.charAt(i));
    let j = i + 1;
    while (node !== undefined && node instanceof Map) {
      if (node.get(LEAF) !== undefined) return true;
      if (j >= norm.length) break;
      node = node.get(norm.charAt(j));
      j++;
    }
  }
  return false;
}
function checkSet(s, text) {
  const norm = normalize(text);
  const n = norm.length;
  for (let i = 0; i < n; i++) {
    const maxL = Math.min(maxLen, n - i);
    for (let l = 2; l <= maxL; l++) {
      if (s.has(norm.substring(i, i + l))) return true;
    }
  }
  return false;
}
const tC0 = performance.now();
for (let k = 0; k < 100; k++) checkTrie(trie, probe);
const tC1 = performance.now();
for (let k = 0; k < 100; k++) checkSet(set, probe);
const tD1 = performance.now();
console.log(`check 300-char text ×100: trie ${(tC1 - tC0).toFixed(1)} ms, set ${(tD1 - tC1).toFixed(1)} ms`);
