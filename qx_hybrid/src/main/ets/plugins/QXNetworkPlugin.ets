import { connection } from '@kit.NetworkKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { BasePlugin } from '../bridge/BridgePlugin';
import { BridgeCallback, BridgeHost } from '../bridge/BridgeTypes';
import { QXBridgeError } from '../bridge/QXBridgeError';

interface NetworkState {
  isConnected: boolean;
  networkType: string;
  eventName?: string;
}

interface NetworkSubscription {
  subscribed: boolean;
  state?: NetworkState;
}

/** lostNetId 是已收到 netLost 的网络。系统可能先发通知、后更新默认网络，期间仍会查到它。 */
function snapshot(lostNetId: number): NetworkState {
  let type = 'none';
  try {
    if (connection.hasDefaultNetSync()) {
      const network = connection.getDefaultNetSync();
      if (network.netId > 0 && network.netId !== lostNetId) {
        const bearers = connection.getNetCapabilitiesSync(network).bearerTypes;
        if (bearers.includes(connection.NetBearType.BEARER_WIFI)) {
          type = 'wifi';
        } else if (bearers.includes(connection.NetBearType.BEARER_CELLULAR)) {
          type = 'cellular';
        } else if (bearers.includes(connection.NetBearType.BEARER_ETHERNET)) {
          type = 'ethernet';
        } else {
          type = 'other';
        }
      }
    }
  } catch (error) {
    // 切网期间网络句柄可能刚刚失效。只有系统确认没有默认网络时才回报离线。
    let offline = false;
    try {
      offline = !connection.hasDefaultNetSync();
    } catch (_) {
      // 网络服务不可用时保留原错误码。
    }
    if (!offline || (error as BusinessError).code === 201) throw error as Error;
  }
  const state: NetworkState = { isConnected: type !== 'none', networkType: type };
  return state;
}

function release(observer: connection.NetConnection): void {
  try {
    observer.unregister(() => {});
  } catch (_) {
    // 监听可能已经被系统释放。
  }
}

export class QXNetworkPlugin extends BasePlugin {
  readonly name: string = 'QXNetworkPlugin';
  private observer: connection.NetConnection | null = null;
  private lastType: string = '';
  private lostNetId: number = -1;
  private waiting: BridgeCallback[] = [];
  private timeout: number = -1;

  execute(host: BridgeHost, action: string | undefined, params: object | undefined,
    callback: BridgeCallback): boolean {
    try {
      switch (action) {
        case 'getNetworkStatus':
          callback.onSuccess(snapshot(this.lostNetId));
          break;
        case 'subscribeNetworkStatus':
          this.subscribe(host, callback);
          break;
        case 'unsubscribeNetworkStatus': {
          this.stop(QXBridgeError.cancelled('订阅已取消'));
          const result: NetworkSubscription = { subscribed: false };
          callback.onSuccess(result);
          break;
        }
        default:
          return false;
      }
    } catch (error) {
      callback.onError(this.error(error as BusinessError));
    }
    return true;
  }

  private error(err: BusinessError): string {
    return err.code === 201 ? QXBridgeError.noPermission('缺少系统权限') : QXBridgeError.failure('系统调用失败');
  }

  private subscribe(host: BridgeHost, callback: BridgeCallback): void {
    if (this.observer !== null) {
      if (this.lastType.length === 0) {
        this.waiting.push(callback);
      } else {
        const state = snapshot(this.lostNetId);
        this.lastType = state.networkType;
        const result: NetworkSubscription = { subscribed: true, state: state };
        callback.onSuccess(result);
      }
      return;
    }
    const observer = connection.createNetConnection();
    const changed = (): void => {
      if (this.observer !== observer || this.lastType.length === 0) return;
      try {
        const state = snapshot(this.lostNetId);
        if (state.networkType === this.lastType) return;
        this.lastType = state.networkType;
        state.eventName = 'onNetworkStatusChange';
        host.callJS(this.name, state);
      } catch (_) {
        // 切网间隙默认网络可能已经消失，等下一次系统通知。
      }
    };
    observer.on('netAvailable', () => {
      if (this.observer === observer) this.lostNetId = -1;
      changed();
    });
    observer.on('netLost', (network: connection.NetHandle) => {
      if (this.observer === observer) this.lostNetId = network.netId;
      changed();
    });
    observer.on('netCapabilitiesChange', changed);
    observer.on('netUnavailable', changed);
    this.observer = observer;
    this.waiting.push(callback);
    this.timeout = setTimeout(() => {
      if (this.observer === observer) this.stop(QXBridgeError.timeout('网络状态查询超时'));
    }, 5000);
    try {
      observer.register((error: BusinessError) => {
        if (this.observer !== observer) {
          if (!error) release(observer);
          return;
        }
        clearTimeout(this.timeout);
        if (error) {
          this.stop(this.error(error));
          return;
        }
        try {
          const state = snapshot(this.lostNetId);
          this.lastType = state.networkType;
          const result: NetworkSubscription = { subscribed: true, state: state };
          const pending = this.waiting;
          this.waiting = [];
          pending.forEach((cb: BridgeCallback) => cb.onSuccess(result));
        } catch (err) {
          release(observer);
          this.stop(this.error(err as BusinessError));
        }
      });
    } catch (err) {
      this.stop(this.error(err as BusinessError));
    }
  }

  private stop(reason?: string): void {
    clearTimeout(this.timeout);
    const observer = this.observer;
    this.observer = null;
    if (observer && this.lastType.length > 0) release(observer);
    this.lastType = '';
    this.lostNetId = -1;
    const pending = this.waiting;
    this.waiting = [];
    if (reason) pending.forEach((cb: BridgeCallback) => cb.onError(reason));
  }

  onDestroy(): void {
    this.stop();
  }
}
