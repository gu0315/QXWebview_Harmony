import { appManager, ApplicationStateChangeCallback, common } from '@kit.AbilityKit';
import { BasePlugin } from '../bridge/BridgePlugin';
import { BridgeCallback, BridgeHost } from '../bridge/BridgeTypes';
import { QXBridgeError } from '../bridge/QXBridgeError';

interface AppState {
  state: string;
  isForeground: boolean;
  eventName?: string;
}

interface AppSubscription {
  subscribed: boolean;
  state?: AppState;
}

function snapshot(active: boolean): AppState {
  return { state: active ? 'foreground' : 'background', isForeground: active };
}

export class QXAppStatePlugin extends BasePlugin {
  readonly name: string = 'QXAppStatePlugin';
  private context: common.UIAbilityContext;
  private listener: ApplicationStateChangeCallback | null = null;
  private active: boolean | undefined = undefined;
  private ready: boolean = false;
  private page: number = 0;
  private revision: number = 0;

  constructor(context: common.UIAbilityContext) {
    super();
    this.context = context;
  }

  execute(host: BridgeHost, action: string | undefined, params: object | undefined,
    callback: BridgeCallback): boolean {
    if (action === 'unsubscribeAppState') {
      this.stop();
      const off: AppSubscription = { subscribed: false };
      callback.onSuccess(off);
    } else if (action === 'getAppState' || action === 'subscribeAppState') {
      this.read(host, action === 'subscribeAppState', callback);
    } else {
      return false;
    }
    return true;
  }

  private listen(host: BridgeHost): void {
    const revision = this.revision;
    const changed = (current: boolean): void => {
      if (revision !== this.revision || current === this.active) return;
      const initial = this.active === undefined;
      this.active = current;
      // 进程查询期间的变化并入首次快照，不推送两个相同的状态。
      if (initial || !this.ready) return;
      const event = snapshot(current);
      event.eventName = 'onAppStateChange';
      host.callJS(this.name, event);
    };
    const listener: ApplicationStateChangeCallback = {
      onApplicationForeground: () => changed(true),
      onApplicationBackground: () => changed(false)
    };
    this.context.getApplicationContext().on('applicationStateChange', listener);
    this.listener = listener;
  }

  private async read(host: BridgeHost, subscribe: boolean, callback: BridgeCallback): Promise<void> {
    const page = this.page;
    const revision = this.revision;
    try {
      if (subscribe && !this.listener) this.listen(host);
      let active = this.active;
      if (active === undefined) {
        const processes = await appManager.getRunningProcessInformation();
        if (page !== this.page) return;
        if (subscribe && revision !== this.revision) {
          callback.onError(QXBridgeError.cancelled('订阅已取消'));
          return;
        }
        // 获得焦点后进程会从 FOREGROUND 进入 ACTIVE，此时应用仍在前台。
        active = this.active ?? processes.some(p => p.state === appManager.ProcessState.STATE_FOREGROUND ||
          p.state === appManager.ProcessState.STATE_ACTIVE);
      }
      if (!subscribe) {
        callback.onSuccess(snapshot(active));
        return;
      }
      this.active = active;
      this.ready = true;
      const result: AppSubscription = { subscribed: true, state: snapshot(active) };
      callback.onSuccess(result);
    } catch (_) {
      if (subscribe && revision === this.revision && !this.ready) this.stop();
      if (page === this.page) callback.onError(QXBridgeError.failure('获取应用状态失败'));
    }
  }

  private stop(): void {
    this.revision++;
    if (this.listener) {
      try {
        this.context.getApplicationContext().off('applicationStateChange', this.listener);
      } catch (_) {
        // 已由系统释放。
      }
      this.listener = null;
    }
    this.active = undefined;
    this.ready = false;
  }

  onDestroy(): void {
    this.page++;
    this.stop();
  }
}
