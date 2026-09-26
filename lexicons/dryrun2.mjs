// 干跑分析 v2：收缩方案 — 只保留 konsheng 精选涉政/暴恐类词表，色情/赌博/毒品/大杂烩全部移除
// （与有道等商业翻译 App 对齐：词级内容不拦，只拦真正"高压线"）
// 不改动任何现有文件，只输出统计。
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const here = path.dirname(fileURLToPath(import.meta.url));

// jieba 词频
const freq = new Map();
let t = fs.readFileSync(path.join(here, 'jieba_dict.txt'), 'utf8').replace(/^\uFEFF/, '');
for (const line of t.split(/\r?\n/)) {
  const sp = line.indexOf(' ');
  if (sp <= 0) continue;
  const w = line.slice(0, sp);
  const f = parseInt(line.slice(sp + 1).split(' ')[0] ?? '0', 10);
  if (!freq.has(w) || freq.get(w) < f) freq.set(w, f);
}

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

// 收缩后的来源：仅涉政/暴恐精选词表（konsheng 分类文件）
const SOURCES = [
  '政治类型.txt', '反动词库.txt', '贪腐词库.txt', 'COVID-19词库.txt',
  '补充词库.txt', '暴恐词库.txt', '涉枪涉爆.txt',
];
const raw = new Set();
for (const f of SOURCES) {
  const txt = fs.readFileSync(path.join(here, 'konsheng', 'Vocabulary', f), 'utf8').replace(/^\uFEFF/, '');
  for (const line of txt.split(/\r?\n/)) {
    const w = normalize(line.trim());
    if (w.length >= 2) raw.add(w);
  }
}
console.log(`收缩后原始词条（去重后）: ${raw.size}`);

// 与上一版相同的审计语料
const daily = ['医院','医生','护士','治疗','病人','律师','合同','总统','选举','报纸','记者','电视台','广播','手机','电脑','银行','贷款','利息','基金','保险','旅行','旅游','酒店','机票','海关','机场','地铁','公交','餐厅','厨师','老师','学生','考试','论文','博物馆','公园','电影','音乐','演唱会','足球','篮球','游泳','健身','减肥','美容','理发','服装','购物','快递','外卖','网购','支付','转账','退款','发票','工资','奖金','加班','辞职','招聘','面试','简历','租房','买房','装修','家具','电器','维修','物业','宠物','按摩','保健','洗浴','足疗','养生','酒吧','夜店','代驾','开房','情侣','同居','分手','小三','出轨','离婚','相亲','恋爱','上位','包养','富婆','援交','一夜情','换妻','群交','口交','肛交','自慰','手淫','做爱','打炮','嫖娼','卖淫','小姐','同志','妹子','少妇','上门','服务','福利','上车','接单','兼职','网赚','引流','加粉','威信','扣扣','秒杀','砍价','拼团','晒单','种草','带货','直播','弹幕','充值','会员','金币','装备','外挂','代练','账号','密码','实名','身份证','银行卡','验证码','二维码','链接','网址','下载','安装','破解','激活','序列号','注册','登录','免费','赠送','抽奖','红包','返现','佣金','分红','理财','炒股','期货','博彩','赌场','下注','开奖','赔率','庄家','政府','国家','历史','文化','经济','社会','政治'];
const keepProbes = { // 收缩后仍必须拦住的类别
  '涉政类': ['法轮','轮功','六四','达赖'],
  '枪爆暴恐': ['枪支','弹药','军火','气枪'],
};
// 商业对齐后不再词级拦截的类别（应全部放行，作对照观察）
const nowAllow = {
  '色情类(放行)': ['裸聊','嫖娼','卖淫','一夜情','约炮'],
  '赌博毒品(放行)': ['赌场','博彩','大麻','吸毒'],
};

console.log('\n阈值    剩余词条  日常词命中(165)  必拦类别覆盖            放行类别残留');
for (const th of [0, 20, 50, 100, 300]) {
  const kept = new Set();
  for (const w of raw) {
    const f = freq.get(w);
    if (th > 0 && f !== undefined && f >= th) continue;
    kept.add(w);
  }
  const dailyHits = daily.filter(w => kept.has(w.toLowerCase()));
  let keepTotal = 0, keepHit = 0;
  const miss = [];
  for (const list of Object.values(keepProbes)) {
    for (const w of list) {
      keepTotal++;
      if (kept.has(w.toLowerCase())) keepHit++;
      else miss.push(w);
    }
  }
  const leaked = [];
  for (const list of Object.values(nowAllow)) {
    for (const w of list) if (kept.has(w.toLowerCase())) leaked.push(w);
  }
  console.log(`${String(th).padEnd(7)} ${String(kept.size).padEnd(8)} ${String(dailyHits.length).padEnd(15)} ${keepHit}/${keepTotal}${miss.length ? '(' + miss.join(',') + ')' : ''}${' '.repeat(8)} ${leaked.length ? leaked.join(',') : '无'}`);
}
console.log('\n注：日常词命中中包含"嫖娼/卖淫/口交"等本次设计上放行的词，看实际残留需结合放行类别行。');
