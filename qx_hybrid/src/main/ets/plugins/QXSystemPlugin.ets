import { common } from '@kit.AbilityKit';
import { BusinessError, pasteboard, settings } from '@kit.BasicServicesKit';
import { util } from '@kit.ArkTS';
import { window } from '@kit.ArkUI';
import { contact } from '@kit.ContactsKit';
import { fileIo, fileUri } from '@kit.CoreFileKit';
import { image } from '@kit.ImageKit';
import { photoAccessHelper } from '@kit.MediaLibraryKit';
import { vibrator } from '@kit.SensorServiceKit';
import { systemShare } from '@kit.ShareKit';
import { BasePlugin } from '../bridge/BridgePlugin';
import { BridgeCallback, BridgeHost } from '../bridge/BridgeTypes';
import { QXBridgeError } from '../bridge/QXBridgeError';
import { KeepScreenOn } from '../utils/KeepScreenOn';
import { WindowOverride } from '../utils/WindowOverride';

interface SystemResult {
  success: boolean;
}

interface BrightnessResult {
  value: number;
}

interface ContactResult {
  name: string;
  phone: string;
}

function systemBrightness(context: common.Context | undefined): string {
  return context ? settings.getValueSync(context, settings.display.SCREEN_BRIGHTNESS_STATUS, '') : '';
}

let originalBrightness: string | undefined = undefined;

/**
 * 系统每次修改窗口亮度都会重新记录要恢复的值，而修改过程会改写系统亮度。
 * 连续修改时先恢复并等系统亮度还原，否则退出后系统亮度会停在上一次设置的值。
 */
async function writeBrightness(win: window.Window, value: number): Promise<void> {
  if (value >= 0) {
    const context = win.getUIContext().getHostContext();
    let current = systemBrightness(context);
    if (originalBrightness !== undefined && current !== originalBrightness) {
      await win.setWindowBrightness(-1);
      // 恢复是渐变的。用户期间手动调过亮度时不会回到原值，数值稳定后即可继续。
      for (let i = 0, same = 0; i < 30 && same < 6 && current !== originalBrightness; i++) {
        await new Promise<void>((resolve) => { setTimeout(resolve, 50); });
        const next = systemBrightness(context);
        same = next === current ? same + 1 : 0;
        current = next;
      }
    }
    originalBrightness = current;
  }
  await win.setWindowBrightness(value);
}

const brightness: WindowOverride<number> = new WindowOverride<number>(
  (win: window.Window): number => win.getWindowProperties().brightness, writeBrightness);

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
  private ui: UIContext;
  private brightness: number | undefined = undefined;
  private sharing: boolean = false;
  private choosing: boolean = false;
  private page: number = 0;

  constructor(context: common.UIAbilityContext, ui: UIContext) {
    super();
    this.context = context;
    this.ui = ui;
    this.screen = new KeepScreenOn(ui);
  }

  execute(host: BridgeHost, action: string | undefined, params: object | undefined,
    callback: BridgeCallback): boolean {
    if (action === 'getScreenBrightness') {
      this.readBrightness(callback);
      return true;
    }
    if (action === 'chooseContact') {
      this.chooseContact(callback);
      return true;
    }
    if (action !== 'setClipboardData' && action !== 'share' &&
      action !== 'setKeepScreenOn' && action !== 'saveImageToAlbum' && action !== 'setScreenBrightness' &&
      action !== 'vibrate' && action !== 'shareImage') return false;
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
      } else if (action === 'setScreenBrightness') {
        const value = this.num(params, 'value');
        if (value === undefined || !(value === -1 || (value >= 0 && value <= 1))) {
          callback.onError(QXBridgeError.invalidParams());
          return;
        }
        this.brightness = value < 0 ? undefined : value;
        await this.updateBrightness();
      } else if (action === 'vibrate') {
        const type = this.str(params, 'type');
        if (type !== 'short' && type !== 'long') {
          callback.onError(QXBridgeError.invalidParams());
          return;
        }
        const effect: vibrator.VibrateTime = { type: 'time', duration: type === 'short' ? 30 : 400 };
        // 短震跟随系统的触感反馈开关，长震跟随通知震动。
        const attribute: vibrator.VibrateAttribute = { id: 0, usage: type === 'short' ? 'touch' : 'notification' };
        await vibrator.startVibration(effect, attribute);
      } else if (action === 'shareImage') {
        if (this.sharing) {
          callback.onError(QXBridgeError.failure('已有图片正在分享'));
          return;
        }
        this.sharing = true;
        try {
          const failure = await this.shareImage(params, page);
          if (page !== this.page) return;
          if (failure) {
            callback.onError(failure);
            return;
          }
        } finally {
          if (page === this.page) this.sharing = false;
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

  // 窗口值为 -1 时跟随系统，此时读取系统亮度，无需权限。
  private readBrightness(callback: BridgeCallback): void {
    try {
      let value = window.findWindow(this.ui.getWindowName() ?? '').getWindowProperties().brightness;
      if (value < 0) {
        value = Number.parseFloat(systemBrightness(this.context)) / 255;
      }
      if (Number.isNaN(value)) {
        callback.onError(QXBridgeError.failure('系统调用失败'));
        return;
      }
      const result: BrightnessResult = { value: Math.round(Math.min(1, Math.max(0, value)) * 100) / 100 };
      callback.onSuccess(result);
    } catch (error) {
      callback.onError(systemError(error as BusinessError));
    }
  }

  private updateBrightness(): Promise<void> {
    return brightness.update(this.ui.getWindowName() ?? '', this, this.visible ? this.brightness : undefined);
  }

  private async shareImage(params: object | undefined, page: number): Promise<string | undefined> {
    const photo = await decode(this.str(params, 'base64') ?? '');
    if (!photo) return QXBridgeError.invalidParams('图片无效或超过 5 MB');
    if (page !== this.page) return undefined;
    const dir = this.context.cacheDir + '/qx_share';
    // 接收方可能在页面关闭后才读取，文件留到之后的分享再清理。
    try {
      if (!await fileIo.access(dir)) await fileIo.mkdir(dir);
      const expired = Date.now() / 1000 - 24 * 60 * 60;
      for (const file of await fileIo.listFile(dir)) {
        if ((await fileIo.stat(dir + '/' + file)).mtime < expired) await fileIo.unlink(dir + '/' + file);
      }
    } catch (_) {
      // 目录不可用时由写入报错。
    }
    const path = dir + '/QX_' + util.generateRandomUUID() + '.' + photo.format;
    const failure = await writeFile(path, photo.bytes, true);
    if (failure || page !== this.page) return failure;
    const data = new systemShare.SharedData({
      utd: photo.format === 'png' ? 'general.png' : 'general.jpeg',
      uri: fileUri.getUriFromPath(path), title: this.str(params, 'title') ?? ''
    });
    await new systemShare.ShareController(data).show(this.context, {});
    return undefined;
  }

  // 系统选择器只返回用户选中的联系人，无需通讯录权限。
  private async chooseContact(callback: BridgeCallback): Promise<void> {
    if (this.choosing) {
      callback.onError(QXBridgeError.failure('已打开联系人选择'));
      return;
    }
    const page = this.page;
    this.choosing = true;
    try {
      const contacts = await contact.selectContacts({ isMultiSelect: false });
      if (page !== this.page) return;
      if (!contacts || !contacts[0]) {
        callback.onError(QXBridgeError.cancelled('已取消选择'));
        return;
      }
      const numbers = contacts[0].phoneNumbers ?? [];
      const result: ContactResult = {
        name: contacts[0].name?.fullName ?? '', phone: numbers.length > 0 ? numbers[0].phoneNumber : ''
      };
      callback.onSuccess(result);
    } catch (error) {
      if (page === this.page) callback.onError(systemError(error as BusinessError));
    } finally {
      if (page === this.page) this.choosing = false;
    }
  }

  setVisible(visible: boolean): void {
    this.visible = visible;
    if (this.keep) this.screen.update(visible);
    if (this.brightness !== undefined) this.updateBrightness();
  }

  onDestroy(): void {
    this.page++;
    this.saving = false;
    this.sharing = false;
    this.choosing = false;
    if (this.brightness !== undefined) {
      this.brightness = undefined;
      this.updateBrightness();
    }
    if (this.keep) {
      this.keep = false;
      this.screen.update(false);
    }
  }
}
