/**
 * 腾讯云实时语音识别签名对拍脚本（排 4002 签名错误用）。
 *
 * 用法：
 *   node asr-tencent-sign.js "<signstr>" "<secretKey>"
 *
 * signstr 来源：应用「连通测试」失败后，开发者日志（关于页连点图标开启开发者模式
 * → 开发者日志）里搜「腾讯云签名调试」，复制 signstr= 与 signature= 的值。
 * 本脚本按官方文档算法（HMAC-SHA1 + base64，https://cloud.tencent.com/document/product/1093/48982）
 * 用同一 signstr + SecretKey 重算签名：
 *   - 与日志 signature 一致 → App 端 HMAC 计算无误，问题在密钥本身或 URL 传输环节；
 *   - 不一致 → App 端签名实现有 bug，反馈 signstr 给开发者。
 */
const crypto = require('crypto');

const signstr = process.argv[2];
const secretKey = process.argv[3];
if (!signstr || !secretKey) {
  console.log('用法: node asr-tencent-sign.js "<signstr>" "<secretKey>"');
  process.exit(1);
}
const signature = crypto.createHmac('sha1', secretKey).update(signstr, 'utf8').digest('base64');
console.log('signstr   :', signstr);
console.log('signature :', signature);
console.log('urlencoded:', encodeURIComponent(signature));
console.log('最终 URL 应为: wss://' + signstr + '&signature=' + encodeURIComponent(signature));
