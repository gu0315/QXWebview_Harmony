import { inputMethod } from '@kit.IMEKit';
import { window } from '@kit.ArkUI';
import { BusinessError } from '@kit.BasicServicesKit';
import { BasePlugin } from '../bridge/BridgePlugin';
import { BridgeCallback, BridgeHost } from '../bridge/BridgeTypes';
import { QXBridgeError } from '../bridge/QXBridgeError';
import { WindowOverride } from '../utils/WindowOverride';

interface KeyboardState {
  isVisible: boolean;
  height: number;
  eventName?: string;
}

interface KeyboardSubscription {
  subscribed: boolean;
  state?: KeyboardState;
}

interface BackState {
  canGoBack: boolean;
}

interface ContainerResult {
  success: boolean;
}

const statusBarColor: WindowOverride<string> = new WindowOverride<string>(
  (win: window.Window): string => win.getWindowSystemBarProperties().statusBarContentColor ?? '#000000',
  (win: window.Window, value: string): Promise<void> =>
    win.setWindowSystemBarProperties({ statusBarContentColor: value })
);

function snapshot(height: number): KeyboardState {
  return { isVisible: height > 0, height: height };
}

/** 容器能力：返回历史、状态栏文字颜色和键盘。 */
export class QXContainerPlugin extends BasePlugin {
  readonly name: string = 'QXContainerPlugin';
  private ui: UIContext;
  private visible: boolean = true;
  private color: string | undefined = undefined;
  private host: BridgeHost | null = null;
  private win: window.Window | null = null;
  private listener: ((height: number) => void) | null = null;
  private height: number = 0;
  private last: number = 0;
  private page: number = 0;

  constructor(ui: UIContext) {
    super();
    this.ui = ui;
  }

  execute(host: BridgeHost, action: string | undefined, params: object | undefined,
    callback: BridgeCallback): boolean {
    if (action === 'canGoBack') {
      const back: BackState = { canGoBack: this.canGoBack(host) };
      callback.onSuccess(back);
    } else if (action === 'setStatusBarStyle') {
      this.setStatusBar(this.str(params, 'style'), callback);
    } else if (action === 'hideKeyboard') {
      this.hideKeyboard(callback);
    } else if (action === 'subscribeKeyboardHeight') {
      this.subscribe(host, callback);
    } else if (action === 'unsubscribeKeyboardHeight') {
      this.stop();
      const off: KeyboardSubscription = { subscribed: false };
      callback.onSuccess(off);
    } else {
      return false;
    }
    return true;
  }

  private canGoBack(host: BridgeHost): boolean {
    try {
      return host.getController()?.accessBackward() ?? false;
    } catch (_) {
      // 页面尚未加载完成时没有返回历史。
      return false;
    }
  }

  private async setStatusBar(style: string | undefined, callback: BridgeCallback): Promise<void> {
    if (style !== 'dark' && style !== 'light' && style !== 'default') {
      callback.onError(QXBridgeError.invalidParams());
      return;
    }
    const page = this.page;
    try {
      this.color = style === 'default' ? undefined : (style === 'dark' ? '#000000' : '#FFFFFF');
      await this.updateStatusBar();
      const ok: ContainerResult = { success: true };
      if (page === this.page) callback.onSuccess(ok);
    } catch (_) {
      if (page === this.page) callback.onError(QXBridgeError.failure('系统调用失败'));
    }
  }

  private updateStatusBar(): Promise<void> {
    return statusBarColor.update(this.ui.getWindowName() ?? '', this, this.visible ? this.color : undefined);
  }

  private async hideKeyboard(callback: BridgeCallback): Promise<void> {
    const page = this.page;
    try {
      await inputMethod.getController().stopInputSession();
    } catch (error) {
      // 12800003 表示当前没有输入会话，键盘本来就是收起的。
      if ((error as BusinessError).code !== 12800003) {
        if (page === this.page) callback.onError(QXBridgeError.failure('系统调用失败'));
        return;
      }
    }
    const ok: ContainerResult = { success: true };
    if (page === this.page) callback.onSuccess(ok);
  }

  private subscribe(host: BridgeHost, callback: BridgeCallback): void {
    try {
      if (!this.listener) {
        const win = window.findWindow(this.ui.getWindowName() ?? '');
        const listener = (px: number): void => {
          if (this.listener !== listener) return;
          this.height = this.toVp(px);
          this.notify();
        };
        win.on('keyboardHeightChange', listener);
        this.win = win;
        this.listener = listener;
        this.height = this.toVp(win.getWindowAvoidArea(window.AvoidAreaType.TYPE_KEYBOARD).bottomRect.height);
      }
      this.host = host;
      this.last = this.visible ? this.height : 0;
      const result: KeyboardSubscription = { subscribed: true, state: snapshot(this.last) };
      callback.onSuccess(result);
    } catch (_) {
      this.stop();
      callback.onError(QXBridgeError.failure('系统调用失败'));
    }
  }

  private toVp(px: number): number {
    return Math.round(this.ui.px2vp(px));
  }

  // 被其他页面遮住时，键盘不属于本页。
  private notify(): void {
    const current = this.visible ? this.height : 0;
    if (!this.listener || current === this.last) return;
    this.last = current;
    const event = snapshot(current);
    event.eventName = 'onKeyboardHeightChange';
    this.host?.callJS(this.name, event);
  }

  setVisible(visible: boolean): void {
    this.visible = visible;
    if (this.color) this.updateStatusBar();
    this.notify();
  }

  private stop(): void {
    const listener = this.listener;
    this.listener = null;
    if (listener) {
      try {
        this.win?.off('keyboardHeightChange', listener);
      } catch (_) {
        // 窗口已销毁。
      }
    }
    this.win = null;
    this.host = null;
  }

  onDestroy(): void {
    this.page++;
    this.stop();
    if (this.color) {
      this.color = undefined;
      this.updateStatusBar();
    }
  }
}
