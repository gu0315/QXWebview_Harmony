import { image } from '@kit.ImageKit';
import { http } from '@kit.NetworkKit';

const MAX_BYTES: number = 512 * 1024;
const MAX_SIDE: number = 1024;
const TARGET_SIDE: number = 128;
const MAX_CACHE: number = 8;

/** 下载远程返回图标。失败时返回 undefined，页面继续显示默认箭头。 */
export class QXNavigationIcon {
  private static cache: Map<string, image.PixelMap> = new Map();

  static cached(url: string): image.PixelMap | undefined {
    return QXNavigationIcon.cache.get(url);
  }

  static async load(url: string): Promise<image.PixelMap | undefined> {
    const request: http.HttpRequest = http.createHttp();
    const timer = setTimeout(() => request.destroy(), 15000);
    try {
      // 中文等字符先编码，已编码的 % 保持不变。
      const address = url.replace(/[^\x21-\x7e]+/g, (part: string) => encodeURIComponent(part));
      const response = await request.request(address, {
        method: http.RequestMethod.GET,
        header: { 'Accept': 'image/png,image/jpeg' } as Record<string, string>,
        expectDataType: http.HttpDataType.ARRAY_BUFFER,
        connectTimeout: 10000,
        readTimeout: 10000,
        maxLimit: MAX_BYTES
      });
      if (response.responseCode !== 200) return undefined;
      const icon = await QXNavigationIcon.decode(response.result as ArrayBuffer);
      if (icon) {
        if (QXNavigationIcon.cache.size >= MAX_CACHE) {
          QXNavigationIcon.cache.delete(Array.from(QXNavigationIcon.cache.keys())[0]);
        }
        QXNavigationIcon.cache.set(url, icon);
      }
      return icon;
    } catch (_) {
      return undefined;
    } finally {
      clearTimeout(timer);
      request.destroy();
    }
  }

  private static async decode(bytes: ArrayBuffer): Promise<image.PixelMap | undefined> {
    if (!bytes.byteLength || bytes.byteLength > MAX_BYTES) return undefined;
    const source = image.createImageSource(bytes);
    try {
      const info = await source.getImageInfo();
      const width = info.size.width;
      const height = info.size.height;
      if (!['image/png', 'image/jpeg'].includes(info.mimeType) || width < 1 || height < 1 ||
        width > MAX_SIDE || height > MAX_SIDE) return undefined;
      const scale = Math.min(1, TARGET_SIDE / Math.max(width, height));
      return await source.createPixelMap({
        desiredSize: { width: Math.max(1, Math.round(width * scale)), height: Math.max(1, Math.round(height * scale)) }
      });
    } finally {
      source.release().catch(() => {});
    }
  }
}
