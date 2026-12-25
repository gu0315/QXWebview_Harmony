import { window } from '@kit.ArkUI';
import { BusinessError } from '@kit.BasicServicesKit';

// 串行修改同一窗口，最后一页释放时恢复宿主原有的亮屏设置。
class ScreenState {
  count: number = 0;
  original: boolean = false;
}

export class KeepScreenOn {
  private static windows: Map<string, ScreenState> = new Map();
  private static pending: Promise<void> = Promise.resolve();
  private ui: UIContext;
  private held?: string;

  constructor(ui: UIContext) {
    this.ui = ui;
  }

  update(keep: boolean): Promise<void> {
    const task = KeepScreenOn.pending.then(async (): Promise<void> => {
      if (keep && !this.held) {
        const name = this.ui.getWindowName();
        if (!name) throw new Error('窗口尚未就绪');
        const state = KeepScreenOn.windows.get(name) ?? new ScreenState();
        if (state.count === 0) {
          const win = window.findWindow(name);
          state.original = win.getWindowProperties().isKeepScreenOn;
          if (!state.original) await win.setWindowKeepScreenOn(true);
          KeepScreenOn.windows.set(name, state);
        }
        state.count++;
        this.held = name;
      } else if (!keep && this.held) {
        const name = this.held;
        this.held = undefined;
        const state = KeepScreenOn.windows.get(name);
        if (state && --state.count === 0) {
          KeepScreenOn.windows.delete(name);
          if (!state.original) await window.findWindow(name).setWindowKeepScreenOn(false);
        }
      }
    });
    KeepScreenOn.pending = task.catch((error: BusinessError): void => {
      console.warn('QXWebView 设置亮屏失败: ' + error.message);
    });
    return task;
  }
}
