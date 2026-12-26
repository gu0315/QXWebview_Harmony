import { url as webUrl } from '@kit.ArkTS';

/** 校验 http(s) 绝对地址，规则与 Android、iOS 一致。 */
export function validHttpUrl(value: string | undefined): boolean {
  if (!value || !/^https?:\/\/[^\/?#]/i.test(value) || /[\s\\]/.test(value)) return false;
  try {
    const url = webUrl.URL.parseURL(value);
    return !!url.hostname && !url.username && !url.password;
  } catch (_) {
    return false;
  }
}
