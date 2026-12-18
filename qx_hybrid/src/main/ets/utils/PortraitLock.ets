/*
 * H5 容器只允许竖屏,与 Android QXWebViewActivity / iOS QXWebViewController 一致。
 * 显示时把所在窗口设为竖屏,隐藏或销毁后恢复宿主原来的方向,宿主无需写任何代码。
 */

import { window } from '@kit.ArkUI';
import { BusinessError } from '@kit.BasicServicesKit';

// 同一窗口内的多个 WebView 共用方向设置,最后一个隐藏后才恢复宿主方向。
class WindowPortraitLock {
  private static locks: Map<string, WindowPortraitLock> = new Map();
  private count: number = 0;
  private previous?: window.Orientation;
  private pending: Promise<void> = Promise.resolve();

  static update(name: string, visible: boolean): void {
    const lock = WindowPortraitLock.locks.get(name) ?? new WindowPortraitLock();
    WindowPortraitLock.locks.set(name, lock);
    lock.count += visible ? 1 : -1;
    if (visible ? lock.count !== 1 : lock.count !== 0) {
      return;
    }
    // 串行处理快速进出页面,防止异步恢复覆盖下一页的竖屏设置。
    const request = lock.pending.then(async (): Promise<void> => {
      const win = window.findWindow(name);
      if (visible) {
        const previous = win.getPreferredOrientation();
        await win.setPreferredOrientation(window.Orientation.PORTRAIT);
        lock.previous = previous;
      } else if (lock.previous !== undefined) {
        await win.setPreferredOrientation(lock.previous);
        lock.previous = undefined;
      }
    }).catch((err: BusinessError): void => {
      console.warn('QXWebView 设置窗口方向失败: ' + err.message);
    });
    lock.pending = request;
    request.then((): void => {
      if (lock.pending === request && lock.count === 0) {
        WindowPortraitLock.locks.delete(name);
      }
    });
  }
}

/** 单个 QXWebView 持有的竖屏锁,重复加锁 / 解锁都是空操作。 */
export class QXPortraitLock {
  private uiContext: UIContext | null = null;
  private lockedWindow?: string;

  bind(uiContext: UIContext): void {
    this.uiContext = uiContext;
  }

  acquire(): void {
    if (this.lockedWindow || !this.uiContext) {
      return;
    }
    const name = this.uiContext.getWindowName();
    if (name) {
      this.lockedWindow = name;
      WindowPortraitLock.update(name, true);
    }
  }

  release(): void {
    if (this.lockedWindow) {
      WindowPortraitLock.update(this.lockedWindow, false);
      this.lockedWindow = undefined;
    }
  }
}
