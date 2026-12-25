import { common } from '@kit.AbilityKit';
import { BusinessError, pasteboard } from '@kit.BasicServicesKit';
import { util } from '@kit.ArkTS';
import { fileIo, fileUri } from '@kit.CoreFileKit';
import { image } from '@kit.ImageKit';
import { photoAccessHelper } from '@kit.MediaLibraryKit';
import { systemShare } from '@kit.ShareKit';
import { BasePlugin } from '../bridge/BridgePlugin';
import { BridgeCallback, BridgeHost } from '../bridge/BridgeTypes';
import { QXBridgeError } from '../bridge/QXBridgeError';
import { KeepScreenOn } from '../utils/KeepScreenOn';

interface SystemResult {
  success: boolean;
}

class Photo {
  bytes: ArrayBuffer;
  format: string;

  constructor(bytes: ArrayBuffer, format: string) {
    this.bytes = bytes;
    this.format = format;
  }
}

async function decode(data: string): Promise<Photo | undefined> {
  if (!data || data.length > 6990540) return undefined;
  try {
    const raw = data.replace(/^data:image\/(jpeg|png);base64,/, '');
    const decoded = await new util.Base64Helper().decode(raw);
    if (decoded.byteLength === 0 || decoded.byteLength > 5 * 1024 * 1024) return undefined;
    const bytes = decoded.buffer as ArrayBuffer;
    const source = image.createImageSource(bytes);
    try {
      const info = await source.getImageInfo();
      if (info.mimeType === 'image/png') return new Photo(bytes, 'png');
      if (info.mimeType === 'image/jpeg') return new Photo(bytes, 'jpg');
    } finally {
      await source.release();
    }
  } catch (_) {
    return undefined;
  }
  return undefined;
}

function systemError(error: BusinessError): string {
  if (error.code === 201) return QXBridgeError.noPermission();
  if (error.code === 801) return QXBridgeError.unsupported();
  return QXBridgeError.failure('系统调用失败');
}

async function writeFile(uri: string, bytes: ArrayBuffer, create: boolean): Promise<string | undefined> {
  try {
    const file = await fileIo.open(uri, create ? fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY :
      fileIo.OpenMode.WRITE_ONLY);
    try {
      const size = await fileIo.write(file.fd, bytes);
      if (size !== bytes.byteLength) return QXBridgeError.failure('图片写入不完整');
    } finally {
      await fileIo.close(file);
    }
    return undefined;
  } catch (error) {
    return systemError(error as BusinessError);
  }
}

export class QXSystemPlugin extends BasePlugin {
  readonly name: string = 'QXSystemPlugin';
  private context: common.UIAbilityContext;
  private screen: KeepScreenOn;
  private visible: boolean = true;
  private keep: boolean = false;
  private saving: boolean = false;
  private page: number = 0;

  constructor(context: common.UIAbilityContext, ui: UIContext) {
    super();
    this.context = context;
    this.screen = new KeepScreenOn(ui);
  }

  execute(host: BridgeHost, action: string | undefined, params: object | undefined,
    callback: BridgeCallback): boolean {
    if (action !== 'setClipboardData' && action !== 'share' &&
      action !== 'setKeepScreenOn' && action !== 'saveImageToAlbum') return false;
    this.run(action, params, callback);
    return true;
  }

  private async run(action: string | undefined, params: object | undefined, callback: BridgeCallback): Promise<void> {
    const page = this.page;
    try {
      if (action === 'setClipboardData' || action === 'share') {
        const text = this.str(params, action === 'share' ? 'text' : 'data');
        if (!text || text.trim().length === 0 || text.length > 65536) {
          callback.onError(QXBridgeError.invalidParams());
          return;
        }
        if (action === 'setClipboardData') {
          const data = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text);
          await pasteboard.getSystemPasteboard().setData(data);
        } else {
          const data = new systemShare.SharedData({
            utd: 'general.plain-text', content: text, title: this.str(params, 'title') ?? ''
          });
          await new systemShare.ShareController(data).show(this.context, {});
        }
      } else if (action === 'setKeepScreenOn') {
        const keep = this.bool(params, 'keepScreenOn');
        if (keep === undefined) {
          callback.onError(QXBridgeError.invalidParams());
          return;
        }
        this.keep = keep;
        await this.screen.update(keep && this.visible);
      } else if (action === 'saveImageToAlbum') {
        if (this.saving) {
          callback.onError(QXBridgeError.failure('已有图片正在保存'));
          return;
        }
        this.saving = true;
        try {
          const failure = await this.save(this.str(params, 'base64') ?? '', page);
          if (page !== this.page) return;
          if (failure) {
            callback.onError(failure);
            return;
          }
        } finally {
          if (page === this.page) this.saving = false;
        }
      } else {
        callback.onError(QXBridgeError.unsupported());
        return;
      }
      const ok: SystemResult = { success: true };
      if (page === this.page) callback.onSuccess(ok);
    } catch (err) {
      if (page !== this.page) return;
      callback.onError(systemError(err as BusinessError));
    }
  }

  private async save(data: string, page: number): Promise<string | undefined> {
    const photo = await decode(data);
    if (!photo) return QXBridgeError.invalidParams('图片无效或超过 5 MB');
    if (page !== this.page) return undefined;
    const name = 'QX_' + util.generateRandomUUID();
    const path = this.context.cacheDir + '/' + name + '.' + photo.format;
    try {
      const failure = await writeFile(path, photo.bytes, true);
      if (failure || page !== this.page) return failure;
      const config: photoAccessHelper.PhotoCreationConfig = {
        title: name, fileNameExtension: photo.format, photoType: photoAccessHelper.PhotoType.IMAGE
      };
      const helper = photoAccessHelper.getPhotoAccessHelper(this.context);
      const uris = await helper.showAssetsCreationDialog([fileUri.getUriFromPath(path)], [config]);
      if (!uris || !uris[0]) return QXBridgeError.cancelled('已取消保存');
      return await writeFile(uris[0], photo.bytes, false);
    } catch (error) {
      return systemError(error as BusinessError);
    } finally {
      try {
        await fileIo.unlink(path);
      } catch (_) {
        // 写入尚未创建文件。
      }
    }
  }

  setVisible(visible: boolean): void {
    this.visible = visible;
    if (this.keep) this.screen.update(visible);
  }

  onDestroy(): void {
    this.page++;
    this.saving = false;
    if (this.keep) {
      this.keep = false;
      this.screen.update(false);
    }
  }
}
