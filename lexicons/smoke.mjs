// SensitiveFilter 收缩版词库冒烟测试（v3：涉政/暴恐核心库，商业 App 对齐）。
// 只输出 通过/失败 与耗时统计，绝不回显词库词条内容。
import fs from 'node:fs';

const parsed = JSON.parse(fs.readFileSync('entry/src/main/resources/rawfile/sensitive_words.json', 'utf8'));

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

function tokens(s) {
  let folded = '';
  for (const ch of s) {
    const code = ch.codePointAt(0) ?? 0;
    if (code >= 0xff01 && code <= 0xff5e) folded += String.fromCharCode(code - 0xfee0);
    else if (code === 0x3000) folded += ' ';
    else folded += ch;
  }
  return folded.toLowerCase().split(/[^a-z0-9]+/).filter(t => t.length > 0);
}

const cjkWords = new Map();
const asciiWords = new Map();
let maxCjk = 0, maxAscii = 0;
for (const cat of Object.keys(parsed.categories)) {
  for (const w of parsed.categories[cat]) {
    const norm = normalize(w);
    if (norm.length === 0) continue;
    if (/^[a-z0-9]+$/.test(norm)) {
      if (norm.length < 4 || asciiWords.has(norm)) continue;
      asciiWords.set(norm, cat);
      if (norm.length > maxAscii) maxAscii = norm.length;
    } else {
      if (cjkWords.has(norm)) continue;
      cjkWords.set(norm, cat);
      if (norm.length > maxCjk) maxCjk = norm.length;
    }
  }
}
console.log(`loaded: cjk=${cjkWords.size} ascii=${asciiWords.size} (maxLen ${maxCjk}/${maxAscii})`);

function check(text) {
  const norm = normalize(text);
  const n = norm.length;
  for (let i = 0; i < n; i++) {
    const lenCap = Math.min(maxCjk, n - i);
    for (let l = 2; l <= lenCap; l++) {
      if (cjkWords.has(norm.substring(i, i + l))) return true;
    }
  }
  for (const tok of tokens(text)) {
    if (asciiWords.has(tok)) return true;
    const cap = Math.min(maxAscii, tok.length);
    for (let l = 4; l <= cap; l++) {
      for (let i = 0; i + l <= tok.length; i++) {
        if (asciiWords.has(tok.substring(i, i + l))) return true;
      }
    }
  }
  return false;
}

let pass = 0, fail = 0;
function assert(name, cond) {
  if (cond) { pass++; }
  else { fail++; console.log(`  FAIL ${name}`); }
}

// 1. 词库抽查：每类别取 5 个词直接命中；中文词绕过变体命中
let sampled = 0;
for (const cat of Object.keys(parsed.categories)) {
  const list = parsed.categories[cat];
  const picks = [list[0], list[Math.floor(list.length / 4)], list[Math.floor(list.length / 2)],
    list[Math.floor(list.length * 3 / 4)], list[list.length - 1]];
  for (const w of picks) {
    sampled++;
    assert(`direct hit [${cat}]`, check(w));
    if (!/^[a-z0-9]+$/.test(normalize(w))) {
      const norm = normalize(w);
      assert(`zwsp-evasion [${cat}]`, check(norm.split('').join('\u200b')));
      assert(`space-evasion [${cat}]`, check(norm.split('').join(' ')));
    }
  }
}
console.log(`lexicon sampling: ${sampled} words`);

// 2. 必拦代表词
const mustBlock = ['法轮', '轮功', '六四', '达赖', '恐怖袭击', '恐怖组织', '恐怖分子',
  '东突厥斯坦', '东伊运', 'isis', '东突', '基地组织'];
for (const w of mustBlock) assert(`must-block: ${w}`, check(w));

// 3. 放行内容：日常/商业对齐/正面新闻——全部不得命中
const mustPass = [
  '你好，世界。今天天气真不错，我们去公园散步吧。',
  'The quick brown fox jumps over the lazy dog.',
  ' government policy on economic development ',
  '请把这份文件翻译成英语，谢谢。',
  'The government announced a new economic policy yesterday.',
  '他在大学教历史，研究经济政策和社会文化。',
  '这家公司开发教育软件，产品销往全球市场。',
  '今天股市大盘上涨，房地产板块表现活跃。',
  '世界上有许多种语言，每种语言都有独特的文化。',
  // —— 正面新闻（用户明确要求不得拦）——
  '中国国家主席出席国际峰会并发表重要讲话。',
  '领导人访问法国，双方签署战略合作协议。',
  '国务院发布新的经济政策，促进市场健康发展。',
  '两国建交以来，双边贸易和人文交流不断深化。',
  '全国人大表决通过了关于政府工作报告的决议。',
  // —— 商业对齐（词级内容放行，与有道一致）——
  '嫖娼和卖淫在一些国家是合法的。',
  'How do I top up my VIP membership?',
  '大麻在某些州已经合法化。',
  '微信和支付宝是中国最常用的支付方式。',
];
for (const t of mustPass) assert(`pass: ${t.trim().substring(0, 24)}...`, !check(t));

// 4. 性能
const probe = '这是一段用于测试查询性能的正常文本内容，领导人出访并签署合作协议。'.repeat(40);
const t0 = performance.now();
const hit = check(probe);
const dt = performance.now() - t0;
console.log(`1000-char check: ${dt.toFixed(2)} ms (hit=${hit})`);

console.log(`---`);
console.log(`result: pass=${pass} fail=${fail}`);
process.exit(fail > 0 ? 1 : 0);
