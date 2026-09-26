// 词库生成脚本 v3：收缩为「涉政/暴恐核心词库」，对齐商业翻译 App 的拦截范围。
// 设计原则（2026-09 与用户确认）：
//  - 嫖娼/卖淫/代孕/小姐/微信/枪支/大麻 等词级内容一律放行（有道等商业 App 均正常翻译）；
//  - 领导人出访、政策发布等正面新闻内容不得误拦（BENIGN 表 + 正面词探测保证）；
//  - 只拦真正的高压线：涉政具体词（人名/事件/组织）与暴恐组织/活动词。
// 来源：
//  A. konsheng 精选涉政/暴恐 6 文件（主力）；
//  B. 大库定向抽取：仅收「含暴恐种子词」且非常用词的词条，补精选表缺口（恐怖袭击/东突厥斯坦/ISIS 等）。
// 注意：本脚本只打印统计数字，绝不回显词条内容。
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const here = path.dirname(fileURLToPath(import.meta.url));
const OUT = path.join(here, '..', 'entry', 'src', 'main', 'resources', 'rawfile', 'sensitive_words.json');

/** 与 SensitiveFilter.normalize 一致的归一化（全角→半角、剔零宽与空白、小写） */
function normalize(s) {
  let out = '';
  for (const ch of s) {
    const code = ch.codePointAt(0) ?? 0;
    let c = ch;
    if (code === 0x3000) {
      c = ' ';
    } else if (code >= 0xff01 && code <= 0xff5e) {
      c = String.fromCharCode(code - 0xfee0);
    }
    if (c === ' ') continue;
    const cc = c.codePointAt(0) ?? 0;
    if (cc <= 0x20 || (cc >= 0x200b && cc <= 0x200f) || cc === 0xfeff
      || (cc >= 0x202a && cc <= 0x202e) || cc === 0x2060) continue;
    out += c.toLowerCase();
  }
  return out;
}

/** 来源 A：涉政/暴恐精选文件（主力） */
const CURATED = [
  { file: path.join('konsheng', 'Vocabulary', '政治类型.txt'), cat: 'politics' },
  { file: path.join('konsheng', 'Vocabulary', '反动词库.txt'), cat: 'politics' },
  { file: path.join('konsheng', 'Vocabulary', '贪腐词库.txt'), cat: 'politics' },
  { file: path.join('konsheng', 'Vocabulary', 'COVID-19词库.txt'), cat: 'politics' },
  { file: path.join('konsheng', 'Vocabulary', '补充词库.txt'), cat: 'politics' },
  { file: path.join('konsheng', 'Vocabulary', '暴恐词库.txt'), cat: 'terrorism' },
];

/** 来源 B：暴恐域种子扩展（从大库定向抽取，补恐怖袭击/东突厥斯坦/ISIS 等缺口） */
const EXPANSION_SOURCES = [
  path.join('konsheng', 'Vocabulary', '零时-Tencent.txt'),
  path.join('konsheng', 'Vocabulary', '网易前端过滤敏感词库.txt'),
  'houbb_dict_v20240407.txt',
];
const SEEDS = ['恐怖', '东突', '东伊运', 'isis', '基地'];

/** jieba 词频表：词 → 频次（常用词防御：种子扩展条目若为高频常用词则剔除） */
function loadJiebaFreq() {
  const map = new Map();
  const t = fs.readFileSync(path.join(here, 'jieba_dict.txt'), 'utf8').replace(/^\uFEFF/, '');
  for (const line of t.split(/\r?\n/)) {
    const sp = line.indexOf(' ');
    if (sp <= 0) continue;
    const w = line.slice(0, sp);
    const f = parseInt(line.slice(sp + 1).split(' ')[0] ?? '0', 10);
    if (!map.has(w) || map.get(w) < f) map.set(w, f);
  }
  return map;
}

const MAX_LEN = 32;

/**
 * 良性词排除表：日常高频词/正面新闻词一律放行。
 * 上线后发现新的误拦词，加进这张表重新生成本文件即可。
 */
const BENIGN_WORDS = [
  // 政治/社会/经济日常高频词（含正面新闻词：领导人出访、政策类）
  '政府', '国家', '历史', '文化', '经济', '社会', '政治', '主席', '领导', '领导人',
  '警察', '军队', '杂志', '自由', '民主', '选举', '投票', '游行', '集会', '示威',
  '罢工', '法院', '人权', '宗教', '民族', '股票', '公司', '房地产', '疫情', '病毒',
  '疫苗', '地震', '制造', '护照', '签证', '移民', '公民', '民众', '百姓', '报纸',
  '报道', '媒体', '记者', '新闻', '大学', '教育', '科学', '法律', '银行', '市场',
  '医疗', '医院', '药品', '事故', '灾难', '洪水', '台风', '环境', '能源', '电力',
  '粮食', '农业', '工业', '出口', '进口', '关税', '外交', '海关', '税收', '领土',
  '主权', '宪法', '法规', '政策', '议会', '国会', '总统', '总理', '首相', '部长',
  '干部', '官员', '组织', '机构', '单位', '网络', '网民', '论坛',
  // 领导人出访/外事/政策正面词
  '出访', '国事访问', '会晤', '峰会', '建交', '发言人', '合作协议', '战略合作',
  '战略伙伴', '联合声明', '联合公报', '改革', '发展', '规划', '人大代表', '政协',
  '两会', '国务院', '代表团', '访问团', '友谊', '和平', '交流', '签约', '执政',
  '依法治国', '阅兵', '现代化', '复兴', '改革开放', '脱贫攻坚', '小康', '十五五',
  '十四五', '中央经济工作会议',
  // 商业/生活词（曾被聊天词库误收）
  '微信', '上门', '抽奖', '充值', '会员', '出售', '收购', '代练', '外挂', '小姐',
  '同志', '少妇', '兼职', '网赚', '扣扣', '护士', '手机', '发票', '网址', '账号',
  '密码', '身份证', '银行卡', '验证码', '链接', '下载', '破解', '赌博', '期货',
  '博彩', '赌场', '下注', '大麻', '换妻', '肛交', '测试', 'this', 'test',
  // 英文常见词
  'government', 'system', 'development', 'history', 'culture', 'class', 'pass',
  'password', 'document', 'classic', 'mass', 'assistant', 'assessment', 'nation',
  'national', 'state', 'power', 'military', 'police', 'court', 'law', 'legal',
  'media', 'press', 'university', 'education', 'science', 'religion', 'economy',
  'market', 'stock', 'bank', 'company', 'property', 'medical', 'hospital',
  'medicine', 'virus', 'vaccine', 'disaster', 'earthquake', 'environment',
  'energy', 'electric', 'water', 'agriculture', 'industry', 'export', 'import',
  'diplomat', 'passport', 'visa',
];
const BENIGN = new Set(BENIGN_WORDS.map(w => normalize(w)));

const categories = {};
const seen = new Set();
let invalidUtf8 = [];

function push(word, cat) {
  const w = normalize(word);
  if (w.length < 2 || w.length > MAX_LEN) return 'len';
  if (seen.has(w)) return 'dup';
  if (BENIGN.has(w)) return 'benign';
  seen.add(w);
  (categories[cat] ??= []).push(w);
  return 'kept';
}

// A. 精选涉政/暴恐文件
for (const src of CURATED) {
  const buf = fs.readFileSync(path.join(here, src.file));
  let text;
  try {
    text = new TextDecoder('utf-8', { fatal: true }).decode(buf).replace(/^\uFEFF/, '');
  } catch {
    invalidUtf8.push(src.file);
    continue;
  }
  const lines = text.split(/\r?\n/).map(l => l.trim()).filter(l => l.length > 0);
  let kept = 0, dup = 0, benign = 0, lenSkip = 0;
  for (const line of lines) {
    const r = push(line, src.cat);
    if (r === 'kept') kept++;
    else if (r === 'dup') dup++;
    else if (r === 'benign') benign++;
    else lenSkip++;
  }
  console.log(`  [精选] ${src.file} [${src.cat}]: lines=${lines.length} kept=${kept} dup=${dup} benign=${benign} len=${lenSkip}`);
}

// B. 暴恐域种子扩展（大库定向抽取；高频常用词防御）
const jieba = loadJiebaFreq();
let expScanned = 0, expKept = 0;
for (const f of EXPANSION_SOURCES) {
  const buf = fs.readFileSync(path.join(here, f));
  let text;
  try {
    text = new TextDecoder('utf-8', { fatal: true }).decode(buf).replace(/^\uFEFF/, '');
  } catch {
    invalidUtf8.push(f);
    continue;
  }
  for (const line of text.split(/\r?\n/)) {
    const w = normalize(line.trim());
    if (w.length < 2 || w.length > MAX_LEN) continue;
    if (!SEEDS.some(seed => w.includes(seed))) continue;
    expScanned++;
    // 恰好等于种子词的词条豁免常用词防御（东突/isis 这类缩略语本身就是高危词）
    if (!SEEDS.includes(w)) {
      const f0 = jieba.get(w);
      if (f0 !== undefined && f0 >= 20) continue; // 高频常用词防御（恐怖片/恐惧类）
    }
    const r = push(w, 'terrorism');
    if (r === 'kept') expKept++;
  }
}
console.log(`  [种子扩展] 扫描含种子词条 ${expScanned}，新增 ${expKept}`);

const result = { version: 3, categories: categories };
fs.writeFileSync(OUT, JSON.stringify(result), 'utf-8');
console.log(`---`);
for (const k of Object.keys(categories)) console.log(`category ${k}: ${categories[k].length}`);
console.log(`total unique words: ${seen.size}`);
console.log(`output: ${OUT} (${fs.statSync(OUT).size} bytes)`);
if (invalidUtf8.length) console.log(`non-UTF-8 (skipped): ${invalidUtf8.join(', ')}`);
