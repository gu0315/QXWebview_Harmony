# QX Hybrid 三端原生能力接入

Android、iOS、HarmonyOS 共用以下 6 个插件、24 个方法和 4 个事件。旧页面可继续使用原来的 `QXBlePlugin`、`QXLifecyclePlugin` 和宿主方法。无需替换原来的蓝牙监听。

## H5 如何判断是否可用

在 `JDBridgeReady` 后调用 `QXBasePlugin.getSDKInfo`。新 SDK 返回 `apiLevel: 3`，标有「apiLevel 3」的能力在 `apiLevel: 2` 的版本中不可用。逐项判断 `actions`，兼容不同版本的宿主。没有 Bridge、未实现 `getSDKInfo` 或没有目标方法时，保留页面原来的流程。不要因为新监听不可用而关闭已有蓝牙连接。

Android 的 0.1.19 存在不同构建，不能只看版本号判断新能力。内置容器会注册全部插件。只注册部分插件的自定义容器可能返回完整的 SDK 方法清单，实际调用仍可能失败。H5 遇到插件或方法不存在时应继续原有流程。用户拒绝权限时，应尊重用户选择，避免重复申请。

```js
function call(plugin, action, params = {}) {
  return new Promise((resolve, reject) => {
    window.JDBridge.callNative(plugin, {
      action, params, success: resolve, error: reject
    })
  })
}

async function watchAppState(onState) {
  const bridge = window.JDBridge
  if (typeof bridge?.callNative !== 'function' || bridge.nativeReady?.() === false) {
    return () => {}
  }
  let timer
  const info = await Promise.race([
    call('QXBasePlugin', 'getSDKInfo').catch(() => null),
    new Promise(resolve => { timer = setTimeout(() => resolve(null), 3000) })
  ]).finally(() => clearTimeout(timer))
  const name = 'QXAppStatePlugin'
  const methods = info?.actions?.[name] ?? []
  if (!methods.includes('subscribeAppState') || !methods.includes('unsubscribeAppState')) {
    return () => {}
  }
  bridge.registerPlugin(name, (event, done) => {
    try {
      if (event.eventName === 'onAppStateChange') onState(event)
    } finally {
      if (typeof done === 'function') done()
    }
  })
  try {
    const result = await call(name, 'subscribeAppState')
    onState(result.state)
  } catch (error) {
    bridge.unregisterPlugin?.(name)
    throw error
  }
  return async () => {
    try {
      await call(name, 'unsubscribeAppState')
    } finally {
      bridge.unregisterPlugin?.(name)
    }
  }
}
```

同一 WebView 每个插件只注册一个 JS 处理函数，多个组件需要监听时在 JS 层分发。SPA 路由退出时调用返回的清理函数，完整页面导航后重新订阅。订阅立即返回快照，后续变化才推送事件。首次快照的 `isForeground: true` 只说明当前在前台。需要处理从设置或支付返回时，判断 `event.eventName === 'onAppStateChange' && event.isForeground`。

## 网络、蓝牙与前后台

| 插件 | 查询 | 订阅 / 取消 | 事件 |
|---|---|---|---|
| `QXNetworkPlugin` | `getNetworkStatus` | `subscribeNetworkStatus` / `unsubscribeNetworkStatus` | `onNetworkStatusChange` |
| `QXBluetoothStatePlugin` | 订阅时返回当前开关 | `subscribeBluetoothAdapterState` / `unsubscribeBluetoothAdapterState` | `onBluetoothAdapterStateChange` |
| `QXAppStatePlugin` | `getAppState` | `subscribeAppState` / `unsubscribeAppState` | `onAppStateChange` |

查询直接返回快照。订阅返回 `{subscribed:true, state:快照}`，重复订阅不会叠加监听。取消返回 `{subscribed:false}`。事件用对应插件名接收，直接在快照上附加 `eventName`，没有外层 `data`。

| 快照 | 取值与含义 |
|---|---|
| `{isConnected:boolean, networkType:string}` | 系统默认网络为 `wifi`、`cellular`、`ethernet`、`other` 或 `none`。只有 `none` 对应 false。业务服务是否可访问仍由请求结果决定。 |
| `{available:boolean, state:string}` | 蓝牙开关为 `on`、`off`、`unsupported` 或 `unknown`。只有 `on` 对应 true。缺权限时订阅返回错误 1001，可在用户授权后重新订阅。 |
| `{isForeground:boolean, state:string}` | 应用前台 `foreground` 或后台 `background`。宿主内部页面显隐继续使用原来的 `onPageLifecycle`。Android 会合并短暂 Activity 切换。 |

蓝牙开关监听只读系统状态，不初始化旧 BLE 适配器，不主动扫描、断连或重连。设备发现、连接状态、特征值事件仍由 `QXBlePlugin` 接收。旧的 `getBluetoothAdapterState` 保留其初始化条件、错误码和回包格式。

## 权限管理

```js
const params = { permission: 'location' }
const current = await call('QXPermissionPlugin', 'checkPermission', params)
// 仅在用户点击授权时调用
const updated = await call('QXPermissionPlugin', 'requestPermission', params)
```

两者都返回 `{permission:string, status:string, granted:boolean, serviceStatus:string}`。查询不会发起授权。拒绝授权也返回状态对象，调用方应检查 `granted`。一次申请一类权限。

- `permission` 支持 `camera`、`location`、`album`、`bluetooth`。
- `authorized`、`limited`、`notRequired` 对应 `granted:true`。`limited` 可能只允许粗略定位或访问部分照片。`notRequired` 表示系统选图器无需申请全相册读取权限。
- `notDetermined`、`denied`、`restricted`、`unsupported`、`unknown` 对应 `granted:false`。Android 和较早的鸿蒙系统只能结合已有申请记录区分未申请与拒绝。
- `serviceStatus` 取 `enabled`、`disabled`、`unknown`、`notApplicable`。定位和蓝牙需要分别判断授权及系统开关。

## 系统交互

以下方法均属于 `QXSystemPlugin`，未另行说明时成功返回 `{success:true}`。请在用户明确操作后调用。

| 方法 | 参数 | 行为 |
|---|---|---|
| `setClipboardData` | `{data:string}` | 复制非空文本，不读取剪贴板。 |
| `share` | `{text:string, title?:string}` | 调起系统文本分享面板，成功仅表示已发起分享。 |
| `saveImageToAlbum` | `{base64:string}` | 接受 JPEG、PNG 的纯 Base64 或 `data:image/png;base64,...`、`data:image/jpeg;base64,...`，解码后上限 5 MiB。 |
| `setKeepScreenOn` | `{keepScreenOn:boolean}` | 当前页面可见时保持亮屏。传 false 或离开页面释放。SPA 应在离开需要亮屏的路由时主动传 false。 |
| `setScreenBrightness`（apiLevel 3） | `{value:number}` | 0 到 1 调整亮度，-1 恢复原值。离开页面或 H5 完整跳转时自动恢复。 |
| `getScreenBrightness`（apiLevel 3） | 无 | 返回 `{value:number}`，0 到 1，保留两位小数。 |
| `vibrate`（apiLevel 3） | `{type:'short' \| 'long'}` | 短震约 30 毫秒，长震约 400 毫秒。没有振动马达的设备返回 1005。用户关闭系统震动时可能没有震感，仍返回成功。 |
| `shareImage`（apiLevel 3） | `{base64:string, title?:string}` | 调起系统图片分享面板。图片格式和大小限制与 `saveImageToAlbum` 相同，成功仅表示已发起分享。 |
| `chooseContact`（apiLevel 3） | 无 | 打开系统联系人选择器，返回 `{name:string, phone:string}`。用户取消返回 1002。无需通讯录权限，SDK 只能拿到用户选中的这一个。 |

`chooseContact` 的 `phone` 是通讯录里保存的原文，可能带空格、短横线或国家码，提交前由 H5 整理。

亮度的作用范围因系统而异。Android 只影响当前应用窗口，不改系统设置。HarmonyOS 也只在当前应用窗口生效，连续调整时 SDK 会先恢复再设置新值，屏幕可能短暂回到原亮度，不建议用滑块连续拖动。iOS 只能修改整机亮度，SDK 会在页面被遮挡、应用切到后台或页面关闭时恢复。

复制和分享正文上限为 65536 个 UTF-16 单元。新方法错误回调统一为 `{code:number, message:string, success:false}`。常见错误码有 1000 参数错误、1001 未授权、1002 取消、1004 超时、1005 不支持或缺少必要配置、1 系统调用失败。按错误码处理，提示文案可能因平台不同而变化。

## 容器能力（apiLevel 3）

以下方法均属于 `QXContainerPlugin`。

| 方法 | 参数 | 返回与行为 |
|---|---|---|
| `canGoBack` | 无 | 返回 `{canGoBack:boolean}`，表示当前 WebView 是否有可返回的历史。 |
| `setStatusBarStyle` | `{style:'dark' \| 'light' \| 'default'}` | 返回 `{success:true}`。`dark` 为深色文字，`light` 为浅色文字，`default` 恢复原样。只改文字颜色，不影响布局。离开页面或 H5 完整跳转时自动恢复。 |
| `hideKeyboard` | 无 | 返回 `{success:true}`。键盘未弹出时同样返回成功。 |
| `subscribeKeyboardHeight` / `unsubscribeKeyboardHeight` | 无 | 订阅返回 `{subscribed:true, state:快照}`，取消返回 `{subscribed:false}`。事件为 `onKeyboardHeightChange`。 |

键盘快照为 `{isVisible:boolean, height:number}`。`height` 是键盘顶端到窗口底部的高度，单位为 CSS 像素，已包含底部安全区，收起时为 0。键盘弹出时系统可能已经压缩了网页高度，H5 应结合 `window.innerHeight` 判断还需要避让多少，避免重复垫高。

## 宿主与测试

使用内置容器时由 SDK 处理页面清理。Android 自定义 `JDWebView` 的宿主需在 `WebViewClient.onPageStarted` 调用 `webView.resetPageCapabilities()` 以覆盖 H5 内部导航，销毁时调用 `webView.destroy()`。新版权限申请使用 SDK 内部的透明 Activity，旧蓝牙、扫码和定位仍走各自原有的权限申请路径。

- Android 库声明普通权限 `ACCESS_NETWORK_STATE`。Android 10 及以上写入系统媒体库，旧系统弹出保存位置选择器。未增加存储权限。Android 示例默认使用 Maven 包。在 `chery_android` 下用 `./gradlew -I gradle/local-sdk.init.gradle :qx_hybrid:testDebugUnitTest :app:assembleDebug` 临时使用本地库。
- iOS 按功能在宿主 Info.plist 配置 `NSCameraUsageDescription`、`NSLocationWhenInUseUsageDescription`、`NSBluetoothAlwaysUsageDescription`、`NSPhotoLibraryUsageDescription`。保存图片另需 `NSPhotoLibraryAddUsageDescription`，缺少时返回 1005，图片分享面板也不会出现「存储图像」。宿主把 `UIViewControllerBasedStatusBarAppearance` 设为 NO 时，`setStatusBarStyle` 返回 1005。相册查询检查读写授权，新增图片单独申请写入。
- HarmonyOS 宿主入口 module.json5 需声明 `ohos.permission.GET_NETWORK_INFO`。震动使用普通权限 `ohos.permission.VIBRATE`，已在 SDK 中声明并随编译合并，不会弹窗。保留原容器启动时请求定位、蓝牙、相机的行为。保存图片通过系统弹窗确认。自定义承载页按原接入方式向 `QXWebViewController` 转发 `onPageShow` 和 `onPageHide`，使页面被遮挡时释放亮屏、恢复亮度和状态栏文字颜色。
- 三端的 `bridge_test.html` 有相同的新版接口检查和手动操作按钮。自动检查只验证无副作用的系统参数错误，以及可恢复的亮屏、亮度和状态栏设置。分享、复制、图片保存、震动、选联系人和键盘需分别操作。前后台、网络、蓝牙开关可在开启监听后切换，再取消监听并重复切换。
- 发版前在真机上用原 H5 和充电桩验证扫描、连接、服务发现、订阅通知、读写、断线与重连。保持连接期间启用和取消新监听，检查原连接和特征值通知。切换蓝牙开关会影响实际连接，需和原 SDK 在相同条件下对比。
