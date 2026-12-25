import { window } from '@kit.ArkUI';
import { BusinessError } from '@kit.BasicServicesKit';

class OverrideState<T> {
  original: T;
  values: Map<object, T> = new Map();

  constructor(original: T) {
    this.original = original;
  }
}

/** 串行修改窗口的临时设置。多个页面共用窗口时后设置的优先，全部释放后恢复宿主原值。 */
export class WindowOverride<T> {
  private windows: Map<string, OverrideState<T>> = new Map();
  private pending: Promise<void> = Promise.resolve();
  private latest: Map<object, number> = new Map();
  private sequence: number = 0;
  private read: (win: window.Window) => T;
  private write: (win: window.Window, value: T) => Promise<void>;

  constructor(read: (win: window.Window) => T, write: (win: window.Window, value: T) => Promise<void>) {
    this.read = read;
    this.write = write;
  }

  /** value 为 undefined 时释放 owner 的设置。 */
  update(name: string, owner: object, value: T | undefined): Promise<void> {
    const id = ++this.sequence;
    this.latest.set(owner, id);
    const task = this.pending.then(async (): Promise<void> => {
      // 排队期间同一页面又有新的设置，只执行最后一次。
      const replaced = this.latest.get(owner) !== id;
      if (!replaced) this.latest.delete(owner);
      if (replaced && value !== undefined) return;
      let state = this.windows.get(name);
      if (value === undefined) {
        if (!state || !state.values.delete(owner)) return;
        if (state.values.size === 0) this.windows.delete(name);
        const rest: T[] = Array.from(state.values.values());
        await this.write(window.findWindow(name), rest.length > 0 ? rest[rest.length - 1] : state.original);
        return;
      }
      const win = window.findWindow(name);
      if (!state) state = new OverrideState<T>(this.read(win));
      await this.write(win, value);
      state.values.delete(owner);
      state.values.set(owner, value);
      this.windows.set(name, state);
    });
    this.pending = task.catch((error: BusinessError): void => {
      console.warn('QXWebView 修改窗口设置失败: ' + error.message);
    });
    return task;
  }
}
