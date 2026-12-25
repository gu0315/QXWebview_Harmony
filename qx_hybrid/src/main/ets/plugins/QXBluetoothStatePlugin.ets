import { access } from '@kit.ConnectivityKit';
import { abilityAccessCtrl, common } from '@kit.AbilityKit';
import { BasePlugin } from '../bridge/BridgePlugin';
import { BridgeCallback, BridgeHost } from '../bridge/BridgeTypes';
import { QXBridgeError } from '../bridge/QXBridgeError';

interface AdapterState {
  available: boolean;
  state: string;
  eventName?: string;
}

interface AdapterSubscription {
  subscribed: boolean;
  state?: AdapterState;
}

function snapshot(value: access.BluetoothState): AdapterState {
  let state: string = 'unknown';
  if (value === access.BluetoothState.STATE_ON) state = 'on';
  if (value === access.BluetoothState.STATE_OFF || value === access.BluetoothState.STATE_BLE_ON) state = 'off';
  const result: AdapterState = { available: state === 'on', state: state };
  return result;
}

/** 与旧 BLE 插件分离，只移除本页面的回调。 */
export class QXBluetoothStatePlugin extends BasePlugin {
  readonly name: string = 'QXBluetoothStatePlugin';
  private listener: ((value: access.BluetoothState) => void) | null = null;
  private last: string = '';
  private context: common.UIAbilityContext;

  constructor(context: common.UIAbilityContext) {
    super();
    this.context = context;
  }

  execute(host: BridgeHost, action: string | undefined, params: object | undefined,
    callback: BridgeCallback): boolean {
    if (action === 'unsubscribeBluetoothAdapterState') {
      this.onDestroy();
      const result: AdapterSubscription = { subscribed: false };
      callback.onSuccess(result);
      return true;
    }
    if (action !== 'subscribeBluetoothAdapterState') {
      return false;
    }
    try {
      const granted = abilityAccessCtrl.createAtManager().checkAccessTokenSync(
        this.context.applicationInfo.accessTokenId, 'ohos.permission.ACCESS_BLUETOOTH');
      if (granted !== abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED) {
        this.onDestroy();
        callback.onError(QXBridgeError.noPermission('缺少系统权限'));
        return true;
      }
      if (!this.listener) {
        const listener = (value: access.BluetoothState): void => {
          if (this.listener !== listener) return;
          const current = snapshot(value);
          if (current.state === 'unknown' || this.last === current.state) return;
          this.last = current.state;
          current.eventName = 'onBluetoothAdapterStateChange';
          host.callJS(this.name, current);
        };
        this.listener = listener;
        access.on('stateChange', listener);
      }
      const initial = snapshot(access.getState());
      this.last = initial.state;
      const result: AdapterSubscription = { subscribed: true, state: initial };
      callback.onSuccess(result);
    } catch (_) {
      this.onDestroy();
      callback.onError(QXBridgeError.failure('系统调用失败'));
    }
    return true;
  }

  onDestroy(): void {
    const listener = this.listener;
    this.listener = null;
    this.last = '';
    if (listener) {
      try {
        access.off('stateChange', listener);
      } catch (_) {
        // 权限被收回时系统可能已经注销该回调。
      }
    }
  }
}
