import { abilityAccessCtrl, common, Permissions } from '@kit.AbilityKit';
import { access } from '@kit.ConnectivityKit';
import { geoLocationManager } from '@kit.LocationKit';
import deviceInfo from '@ohos.deviceInfo';
import { BasePlugin } from '../bridge/BridgePlugin';
import { BridgeCallback, BridgeHost } from '../bridge/BridgeTypes';
import { QXBridgeError } from '../bridge/QXBridgeError';

interface PermissionState {
  permission: string;
  status: string;
  granted: boolean;
  serviceStatus: string;
}

function permissionsFor(name: string): Permissions[] | undefined {
  switch (name) {
    case 'camera': return ['ohos.permission.CAMERA'];
    case 'location': return ['ohos.permission.APPROXIMATELY_LOCATION', 'ohos.permission.LOCATION'];
    case 'bluetooth': return ['ohos.permission.ACCESS_BLUETOOTH'];
    case 'album': return []; // 系统选图器只授权选中的照片。
    default: return undefined;
  }
}

function service(name: string): string {
  try {
    if (name === 'location') return geoLocationManager.isLocationEnabled() ? 'enabled' : 'disabled';
    if (name === 'bluetooth') {
      const state = access.getState();
      if (state === access.BluetoothState.STATE_ON) return 'enabled';
      if (state === access.BluetoothState.STATE_OFF || state === access.BluetoothState.STATE_BLE_ON) return 'disabled';
      return 'unknown';
    }
    return 'notApplicable';
  } catch (_) {
    return 'unknown';
  }
}

export class QXPermissionPlugin extends BasePlugin {
  readonly name: string = 'QXPermissionPlugin';
  private context: common.UIAbilityContext;
  private pending: BridgeCallback | null = null;
  private timeout: number = -1;
  // API 12~19 查询结果只有授权与否，另记本次进程已完成的申请，不改旧蓝牙记录。
  private static asked: Set<Permissions> = new Set();

  constructor(context: common.UIAbilityContext) {
    super();
    this.context = context;
  }

  static recordRequest(perms: Permissions[]): void {
    perms.forEach((perm: Permissions) => { QXPermissionPlugin.asked.add(perm); });
  }

  private state(name: string, perms: Permissions[]): PermissionState {
    let status: string = 'notRequired';
    if (perms.length > 0) {
      const manager = abilityAccessCtrl.createAtManager();
      const token = this.context.applicationInfo.accessTokenId;
      const granted = (p: Permissions): boolean =>
        manager.checkAccessTokenSync(token, p) === abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED;
      if (perms.every(granted)) {
        status = 'authorized';
      } else if (name === 'location' && perms.some(granted)) {
        status = 'limited';
      } else {
        status = QXPermissionPlugin.asked.has(perms[0]) ? 'denied' : 'notDetermined';
        if (deviceInfo.sdkApiVersion >= 20) {
          try {
            switch (manager.getSelfPermissionStatus(perms[0])) {
              case abilityAccessCtrl.PermissionStatus.RESTRICTED: status = 'restricted'; break;
              case abilityAccessCtrl.PermissionStatus.INVALID: status = 'unsupported'; break;
              case abilityAccessCtrl.PermissionStatus.NOT_DETERMINED: status = 'notDetermined'; break;
              default: status = 'denied'; break;
            }
          } catch (_) {
            // 查询服务暂不可用时沿用 checkAccessTokenSync 和本进程的申请记录。
          }
        }
      }
    }
    const result: PermissionState = {
      permission: name, status: status, serviceStatus: service(name),
      granted: status === 'authorized' || status === 'limited' || status === 'notRequired'
    };
    return result;
  }

  execute(host: BridgeHost, action: string | undefined, params: object | undefined,
    callback: BridgeCallback): boolean {
    if (action !== 'requestPermission' && action !== 'checkPermission') {
      return false;
    }
    const name = this.str(params, 'permission') ?? '';
    const perms = permissionsFor(name);
    if (!perms) {
      callback.onError(QXBridgeError.invalidParams('无效的 permission'));
      return true;
    }
    try {
      const state = this.state(name, perms);
      if (action === 'checkPermission' || state.granted || state.status === 'restricted' || state.status === 'unsupported') {
        callback.onSuccess(state);
      } else if (this.pending) {
        callback.onError(QXBridgeError.failure('已有权限申请进行中'));
      } else {
        this.pending = callback;
        this.timeout = setTimeout(() => {
          if (this.pending !== callback) return;
          this.onDestroy();
          callback.onError(QXBridgeError.timeout('权限申请超时'));
        }, 120000);
        abilityAccessCtrl.createAtManager().requestPermissionsFromUser(this.context, perms)
          .then(() => {
            QXPermissionPlugin.recordRequest(perms);
            if (this.pending !== callback) return;
            const updated = this.state(name, perms);
            this.onDestroy();
            callback.onSuccess(updated);
          })
          .catch(() => {
            if (this.pending !== callback) return;
            this.onDestroy();
            callback.onError(QXBridgeError.failure('系统调用失败'));
          });
      }
    } catch (_) {
      if (this.pending === callback) this.onDestroy();
      callback.onError(QXBridgeError.failure('系统调用失败'));
    }
    return true;
  }

  onDestroy(): void {
    this.pending = null;
    clearTimeout(this.timeout);
  }
}
