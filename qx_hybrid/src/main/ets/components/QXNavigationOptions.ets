import { util } from '@kit.ArkTS';
import { image } from '@kit.ImageKit';
import { validHttpUrl } from '../utils/HttpUrl';
import { QXNavigationIcon } from '../utils/NavigationIcon';

function decodeIcon(value: string): image.PixelMap | undefined {
  const prefix = 'data:image/png;base64,';
  if (!value.startsWith(prefix) || value.length > prefix.length + 21848) return undefined;
  const raw = value.substring(prefix.length);
  if (raw.length % 4 !== 0 || !/^[A-Za-z0-9+/]+={0,2}$/.test(raw)) return undefined;
  try {
    const bytes = new util.Base64Helper().decodeSync(raw);
    if (!bytes.byteLength || bytes.byteLength > 16384) return undefined;
    const source = image.createImageSource(bytes.buffer as ArrayBuffer);
    try {
      const info = source.getImageInfoSync();
      if (info.mimeType !== 'image/png' || info.size.width > 128 || info.size.height > 128) return undefined;
      return source.createPixelMapSync();
    } finally {
      source.release().catch(() => {});
    }
  } catch (_) {
    return undefined;
  }
}

/** 配置按页面保存。校验通过后整体替换，避免无效的增量修改部分样式。 */
export class QXNavigationOptions {
  rightButtons: QXRightButton[] = [];
  visible: boolean = true;
  title: string = '';
  titleColor: string = '#191919';
  backgroundColor: string = '#FFFFFF';
  statusBarColor: string = 'follow';
  statusBarStyle: string = 'auto';

  resolvedStatusColor(): string {
    return this.statusBarColor === 'follow' ? this.backgroundColor : this.statusBarColor;
  }

  private linear(value: number): number {
    const c = value / 255;
    return c <= 0.04045 ? c / 12.92 : Math.pow((c + 0.055) / 1.055, 2.4);
  }

  darkStatusText(): boolean {
    if (this.statusBarStyle !== 'auto') return this.statusBarStyle === 'dark';
    const rgb = parseInt(this.resolvedStatusColor().substring(1), 16);
    const luminance = 0.2126 * this.linear(rgb >> 16) + 0.7152 * this.linear((rgb >> 8) & 255) +
      0.0722 * this.linear(rgb & 255);
    return luminance > 0.17912878475;
  }

  backIconSize: number = 20;
  backTextSize: number = 16;
  backText: string = '';
  backIcon: string = 'arrow';
  backVisible: boolean = true;
  backAction: string = 'back';
  icon?: image.PixelMap;
  backColor: string = '#191919';

  /** 还没下载好的远程图标地址。此时先显示默认箭头。 */
  pendingIcon(): string | undefined {
    return this.icon || ['arrow', 'close', 'none'].includes(this.backIcon) ? undefined : this.backIcon;
  }

  static parse(raw: object | undefined, current?: QXNavigationOptions): QXNavigationOptions | undefined {
    if (!raw || typeof raw !== 'object' || Array.isArray(raw) || Object.keys(raw).length === 0) return undefined;
    const fields = raw as Record<string, Object>;
    const next = new QXNavigationOptions();
    if (current) {
      next.rightButtons = current.rightButtons;
      next.visible = current.visible;
      next.title = current.title;
      next.titleColor = current.titleColor;
      next.backgroundColor = current.backgroundColor;
      next.statusBarColor = current.statusBarColor;
      next.statusBarStyle = current.statusBarStyle;
      next.backIconSize = current.backIconSize;
      next.backTextSize = current.backTextSize;
      next.backText = current.backText;
      next.backIcon = current.backIcon;
      next.backVisible = current.backVisible;
      next.backAction = current.backAction;
      next.icon = current.icon;
      next.backColor = current.backColor;
    }
    for (const key of Object.keys(fields)) {
      const value = fields[key];
      if (key === 'rightButtons') {
        if (!Array.isArray(value) || value.length > 2) return undefined;
        const buttons: QXRightButton[] = [];
        for (let i = 0; i < value.length; i++) {
          const button = QXRightButton.parse(value[i] as object);
          if (!button || buttons.some((b: QXRightButton) => b.id === button.id)) return undefined;
          buttons.push(button);
        }
        next.rightButtons = buttons;
        continue;
      }
      if ((key === 'visible' || key === 'backVisible') && typeof value === 'boolean') {
        if (key === 'visible') next.visible = value as boolean;
        else next.backVisible = value as boolean;
        continue;
      }
      if (key === 'backIconSize' || key === 'backTextSize') {
        if (typeof value !== 'number' || !Number.isInteger(value) || value < 12 ||
          value > (key === 'backIconSize' ? 32 : 20)) return undefined;
        if (key === 'backIconSize') next.backIconSize = value;
        else next.backTextSize = value;
        continue;
      }
      if (typeof value !== 'string') return undefined;
      const text = value as string;
      if (key === 'title' && text.length <= 128) next.title = text;
      else if (key === 'statusBarStyle' && ['auto', 'light', 'dark'].includes(text)) next.statusBarStyle = text;
      else if (key === 'statusBarColor' && text === 'follow') next.statusBarColor = text;
      else if (key === 'backText' && text.length <= 16) next.backText = text;
      else if (key === 'backAction' && ['back', 'close', 'custom'].includes(text)) next.backAction = text;
      else if (key === 'backIcon') {
        const changed = text !== next.backIcon;
        next.backIcon = text;
        if (['arrow', 'close', 'none'].includes(text)) next.icon = undefined;
        else if (text.length <= 2048 && validHttpUrl(text)) {
          if (changed) next.icon = QXNavigationIcon.cached(text);
        } else {
          next.icon = decodeIcon(text);
          if (!next.icon) return undefined;
        }
      } else if (/^#[0-9a-fA-F]{6}$/.test(text) && text.length === 7) {
        if (key === 'backgroundColor') next.backgroundColor = text;
        else if (key === 'statusBarColor') next.statusBarColor = text;
        else if (key === 'titleColor') next.titleColor = text;
        else if (key === 'backColor') next.backColor = text;
        else return undefined;
      } else return undefined;
    }
    if (next.backVisible && next.backIcon === 'none' && !next.backText.trim()) return undefined;
    return next;
  }
}

export class QXRightButton {
  id: string = '';
  icon: string = '';
  enabled: boolean = true;
  loading: boolean = false;
  badge: string = '';
  style: QXNavigationOptions = new QXNavigationOptions();

  static parse(raw: object): QXRightButton | undefined {
    if (!raw || typeof raw !== 'object' || Array.isArray(raw)) return undefined;
    const fields = raw as Record<string, Object>;
    const button = new QXRightButton();
    const opts: Record<string, Object> = { 'backVisible': false };
    for (const key of Object.keys(fields)) {
      const value = fields[key];
      if (key === 'id' && typeof value === 'string' && /^[A-Za-z0-9_-]{1,32}$/.test(value)) button.id = value;
      else if (key === 'enabled' && typeof value === 'boolean') button.enabled = value;
      else if (key === 'loading' && typeof value === 'boolean') button.loading = value;
      else if (key === 'badge' && typeof value === 'string' && /^(dot|[0-9]{1,2}[+]?)$/.test(value)) button.badge = value;
      else if (key === 'text') opts['backText'] = value;
      else if (key === 'color') opts['backColor'] = value;
      else if (key === 'textSize') opts['backTextSize'] = value;
      else if (key === 'iconSize') opts['backIconSize'] = value;
      else if (key === 'visible') opts['visible'] = value;
      else if (key === 'icon' && typeof value === 'string' && !['arrow', 'close', 'none'].includes(value)) {
        button.icon = value;
        if (!['help', 'more', 'refresh'].includes(value)) opts['backIcon'] = value;
      } else return undefined;
    }
    const style = QXNavigationOptions.parse(opts);
    if (!button.id || !style || (!button.icon && !style.backText.trim())) return undefined;
    button.style = style;
    return button;
  }
}
