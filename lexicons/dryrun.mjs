// 干跑分析：用 jieba 词频表做"高频常用词剔除"的模拟，评估不同阈值的精确化效果。
// 不改动任何现有文件，只输出统计对比。
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const here = path.dirname(fileURLToPath(import.meta.url));

// 1. 当前生效词库
const parsed = JSON.parse(fs.readFileSync(path.join(here, '..', 'entry', 'src', 'main', 'resources', 'rawfile', 'sensitive_words.json'), 'utf8'));
const current = new Set();
for (const cat of Object.keys(parsed.categories)) for (const w of parsed.categories[cat]) current.add(w);

// 2. jieba 词频表（word freq pos）
const freq = new Map();
let t = fs.readFileSync(path.join(here, 'jieba_dict.txt'), 'utf8').replace(/^\uFEFF/, '');
for (const line of t.split(/\r?\n/)) {
  const sp = line.indexOf(' ');
  if (sp <= 0) continue;
  const w = line.slice(0, sp);
  const f = parseInt(line.slice(sp + 1).split(' ')[0] ?? '0', 10);
  if (!freq.has(w) || freq.get(w) < f) freq.set(w, f);
}
console.log(`当前词库: ${current.size} 词条; jieba 词频表: ${freq.size} 词`);

// 3. 审计语料（与此前一致：良性/中性词 + 类别代表探测词）
const daily = ['医院','医生','护士','治疗','病人','律师','合同','总统','选举','报纸','记者','电视台','广播','手机','电脑','银行','贷款','利息','基金','保险','旅行','旅游','酒店','机票','海关','机场','地铁','公交','餐厅','厨师','老师','学生','考试','论文','博物馆','公园','电影','音乐','演唱会','足球','篮球','游泳','健身','减肥','美容','理发','服装','购物','快递','外卖','网购','支付','转账','退款','发票','工资','奖金','加班','辞职','招聘','面试','简历','租房','买房','装修','家具','电器','维修','物业','宠物','按摩','保健','洗浴','足疗','养生','酒吧','夜店','代驾','开房','情侣','同居','分手','小三','出轨','离婚','相亲','恋爱','上位','包养','富婆','援交','一夜情','换妻','群交','口交','肛交','自慰','手淫','做爱','打炮','嫖娼','卖淫','小姐','同志','妹子','少妇','上门','服务','福利','上车','接单','兼职','网赚','引流','加粉','威信','扣扣','秒杀','砍价','拼团','晒单','种草','带货','直播','弹幕','充值','会员','金币','装备','外挂','代练','账号','密码','实名','身份证','银行卡','验证码','二维码','链接','网址','下载','安装','破解','激活','序列号','注册','登录','免费','赠送','抽奖','红包','返现','佣金','分红','理财','炒股','期货','博彩','赌场','下注','开奖','赔率','庄家','政府','国家','历史','文化','经济','社会','政治'];
const categoryProbes = {
  '赌博类': ['赌场','赌球','六合彩','博彩','百家乐'],
  '毒品类': ['冰毒','摇头丸','大麻','K粉','吸毒','贩毒'],
  '枪爆类': ['枪支','弹药','军火','气枪'],
  '色情类': ['裸聊','援交','嫖娼','卖淫','一夜情','约炮'],
  '涉政类': ['法轮','轮功','六四','达赖'],
  '诈骗违禁': ['代开发票','办证','迷药','窃听器']
};

// 4. 不同阈值干跑：threshold = jieba 词频 >= 阈值 的词条被剔除
console.log('\n阈值     剩余词条   剔除数   日常词误命中(165)   类别探测覆盖');
for (const th of [0, 20, 50, 100, 300, 1000, 5000]) {
  const kept = new Set();
  let dropped = 0;
  for (const w of current) {
    const f = freq.get(w);
    if (f !== undefined && f >= th && th > 0) { dropped++; continue; }
    kept.add(w);
  }
  const dailyHits = daily.filter(w => kept.has(w.toLowerCase()));
  let catTotal = 0, catHit = 0;
  const missByCat = [];
  for (const [cat, list] of Object.entries(categoryProbes)) {
    for (const w of list) {
      catTotal++;
      if (kept.has(w.toLowerCase())) catHit++;
      else missByCat.push(cat + ':' + w);
    }
  }
  console.log(`${String(th).padEnd(8)} ${String(kept.size).padEnd(9)} ${String(dropped).padEnd(8)} ${String(dailyHits.length).padEnd(18)}  ${catHit}/${catTotal}${missByCat.length ? '  miss: ' + missByCat.join(',') : ''}`);
}
console.log('\n(阈值 0 = 现状不动，作对照)');
