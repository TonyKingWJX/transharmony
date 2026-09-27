import { deviceInfo } from '@kit.BasicServicesKit';

/**
 * 设备标识（备份来源标注用）：
 * - deviceDisplayName：取市场名称 marketName（如 HUAWEI MatePad Pro），空则回退
 *   productModelAlias / productModel；用户自改的「设备名称」无免权限 API 可读，
 *   同型号多设备以备份时间区分。获取失败兜底「未知设备」。
 * - sanitizeFileTag：文件名安全化（去除文件系统非法字符、限长），用于拼接进云备份文件名。
 * - deviceTagFromFileName：从云备份文件名反向解析设备标识（列表不解密即可显示来源）。
 */

/** 当前设备展示名（如 HUAWEI MatePad Pro）；获取失败返回「未知设备」 */
export function deviceDisplayName(): string {
  const candidates: string[] = [deviceInfo.marketName, deviceInfo.productModelAlias, deviceInfo.productModel];
  for (const c of candidates) {
    const name = c.trim();
    if (name.length > 0) {
      return name;
    }
  }
  return '未知设备';
}

/** 文件名安全化：去除文件系统非法字符与首尾空白，限长 24（云备份文件名拼接设备标识用） */
export function sanitizeFileTag(name: string): string {
  const cleaned = name.replace(/[\\/:*?"<>|]/g, '').trim();
  return cleaned.substring(0, 24);
}

function allDigits(s: string): boolean {
  if (s.length === 0) {
    return false;
  }
  for (let i = 0; i < s.length; i++) {
    const c = s.charAt(i);
    if (c < '0' || c > '9') {
      return false;
    }
  }
  return true;
}

/**
 * 从云备份文件名解析设备标识；无法识别（旧格式/非云备份命名）返回空串。
 * 新格式：鸿译云备份_<设备标识>_yyyyMMdd_HHmmss.htrans（设备名本身可能含下划线，从尾部剥离时间戳）；
 * 旧格式：鸿译云备份_yyyyMMdd_HHmmss.htrans（v1.0.9 初版，无设备标识）。
 */
export function deviceTagFromFileName(fileName: string): string {
  const prefix = '鸿译云备份_';
  const suffix = '.htrans';
  if (!fileName.startsWith(prefix) || !fileName.endsWith(suffix)) {
    return '';
  }
  const core = fileName.substring(prefix.length, fileName.length - suffix.length);
  // 旧格式：整段即时间戳 yyyyMMdd_HHmmss
  if (core.length === 15 && allDigits(core.substring(0, 8)) && core.charAt(8) === '_'
    && allDigits(core.substring(9))) {
    return '';
  }
  // 新格式：尾部 16 字符为 _yyyyMMdd_HHmmss
  if (core.length >= 17) {
    const ts = core.substring(core.length - 16);
    if (ts.charAt(0) === '_' && allDigits(ts.substring(1, 9)) && ts.charAt(9) === '_'
      && allDigits(ts.substring(10))) {
      return core.substring(0, core.length - 16);
    }
  }
  return '';
}
