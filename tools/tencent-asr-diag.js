/**
 * 腾讯云实时语音识别签名诊断脚本（排 4002 用，Node 22+，用内置 WebSocket）。
 *
 * 用法：
 *   node tencent-asr-diag.js <APPID> <SecretId> <SecretKey> [引擎模型，默认 16k_zh]
 *
 * 原理：构造真实签名 URL 并 wss 连接 asr.cloud.tencent.com，自动逐个测试 4 种
 * 签名/参数变体，报告服务端接受哪一种：
 *   A = App 当前实现（nonce 随机 / expired=+1h / signature=encodeURIComponent）
 *   B = 官方 Python SDK 对齐（nonce==timestamp / expired=+24h / result_mod 等默认参数 / quote 风格编码）
 *   C = A 的参数 + signature 不编码
 *   D = B 的参数 + signature=encodeURIComponent
 * 判定：服务端推 code!=0 错误帧 = FAIL；3 秒静默后推 0.5s 静音能收到 code=0 结果帧 = PASS。
 * 输出不含密钥。
 */
const crypto = require('crypto');

const [, , appId, secretId, secretKey, engineModelArg] = process.argv;
if (!appId || !secretId || !secretKey) {
  console.log('用法: node tencent-asr-diag.js <APPID> <SecretId> <SecretKey> [引擎模型，默认 16k_zh]');
  process.exit(1);
}
const engineModel = engineModelArg || '16k_zh';

function buildVariants() {
  const now = Math.floor(Date.now() / 1000);
  const voiceId = crypto.randomUUID().replaceAll('-', '');
  const encQuote = (s) => s.replace(/\+/g, '%2B').replace(/=/g, '%3D'); // Python quote(safe='/') 风格
  const baseA = {
    appid: appId,
    engine_model_type: engineModel,
    expired: now + 3600,
    nonce: Math.floor(Math.random() * 1000000000),
    secretid: secretId,
    timestamp: now,
    voice_format: 1,
    voice_id: voiceId,
    word_info: 0
  };
  const baseB = {
    appid: appId,
    convert_num_mode: 1,
    engine_model_type: engineModel,
    expired: now + 86400,
    needvad: 1,
    nonce: now,
    result_mod: 1,
    secretid: secretId,
    timestamp: now,
    voice_format: 1,
    voice_id: voiceId,
    word_info: 0
  };
  return [
    { name: 'A: App 当前实现（nonce随机/expired+1h/signature=encodeURIComponent）', params: baseA, sigEnc: encodeURIComponent },
    { name: 'B: 官方SDK对齐（nonce==timestamp/expired+24h/官方默认参数/quote风格编码）', params: baseB, sigEnc: encQuote },
    { name: 'C: A 的参数 + signature 不编码', params: baseA, sigEnc: (s) => s },
    { name: 'D: B 的参数 + signature=encodeURIComponent', params: baseB, sigEnc: encodeURIComponent }
  ];
}

function buildUrl(params, sigEnc) {
  const keys = Object.keys(params).sort();
  const query = keys.map((k) => `${k}=${params[k]}`).join('&');
  const signstr = `asr.cloud.tencent.com/asr/v2/${appId}?${query}`;
  const signature = crypto.createHmac('sha1', secretKey).update(signstr, 'utf8').digest('base64');
  return { url: `wss://${signstr}&signature=${sigEnc(signature)}`, signstr, signature };
}

function testVariant(v) {
  return new Promise((resolve) => {
    const { url } = buildUrl(v.params, v.sigEnc);
    let done = false;
    let ws = null;
    const timers = [];
    const finish = (r) => {
      if (done) return;
      done = true;
      timers.forEach(clearTimeout);
      try { if (ws) ws.close(); } catch (e) { /* 忽略 */ }
      resolve(r);
    };
    const later = (ms, fn) => timers.push(setTimeout(fn, ms));

    ws = new WebSocket(url);
    ws.onopen = () => {
      // 3 秒静默期：验签失败服务端会立刻推错误帧
      later(3000, () => {
        // 未被拒绝 → 推 0.5s 静音触发结果帧，确认全链路
        try {
          ws.send(Buffer.alloc(16000));
        } catch (e) {
          finish('FAIL: 发送音频失败 ' + e.message);
          return;
        }
        later(6000, () => finish('PASS: 服务端未拒绝（未等到结果帧）'));
      });
    };
    ws.onmessage = (ev) => {
      const text = typeof ev.data === 'string' ? ev.data : '[binary]';
      let obj = null;
      try { obj = JSON.parse(text); } catch (e) { /* 忽略 */ }
      if (obj && typeof obj.code === 'number' && obj.code !== 0) {
        finish(`FAIL: ${obj.message}（${obj.code}）`);
        return;
      }
      if (obj && obj.result) {
        finish(`PASS: code=0 · 识别结果「${String(obj.result.voice_text_str ?? '').slice(0, 40)}」`);
      }
      // 其余帧（code=0 无 result）继续等
    };
    ws.onerror = () => finish('FAIL: WebSocket 连接失败');
    ws.onclose = (ev) => { if (!done) finish(`FAIL: 连接被关闭（code=${ev.code ?? '?'}）`); };
    later(8000, () => finish('FAIL: 连接超时'));
  });
}

(async () => {
  console.log(`诊断开始：APPID=${appId} engine=${engineModel}\n`);
  for (const v of buildVariants()) {
    process.stdout.write(`测试 ${v.name}\n  → `);
    const r = await testVariant(v);
    console.log(r + '\n');
    if (r.startsWith('PASS')) {
      const { signstr, signature } = buildUrl(v.params, v.sigEnc);
      console.log('✅ 该变体可用。App 端应对齐为：');
      console.log('  signstr  : ' + signstr);
      console.log('  signature: ' + signature);
      return;
    }
  }
  console.log('❌ 全部变体被拒。可能的残留原因：');
  console.log('  1) APPID 与 SecretId 不属于同一账号（APPID 要用「账号信息」页标注 APPID 的数字，不是账号ID/UIN）');
  console.log('  2) SecretKey 有误（建议在「访问管理→API密钥管理」新建一对重试）');
  console.log('  3) 账号未开通「语音识别」服务（console.cloud.tencent.com/asr）');
})();
