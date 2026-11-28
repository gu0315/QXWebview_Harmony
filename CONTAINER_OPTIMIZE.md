# qx_hybrid 容器能力优化(feat/container-optimize)

> 三端(chery_iOS / chery_android / chery_harmony)同一份说明。
> **兼容原则**:已有 action 的入参 / 返回 / 行为一律不动,只新增 action 与配置;新配置的默认值 = 原有行为。
> 已接入的宿主 App 与线上 H5(fr-charge-h5、fr-home-charge-h5 等)不改任何代码直接升级,行为不变。

## 1. 新增 action(均在 `QXBasePlugin`)

| action | 入参 | 返回 | 说明 |
|---|---|---|---|
| `getSDKInfo` | — | `{ platform, sdkVersion, apiLevel, actions }` | `platform`:`ios` / `android` / `harmony`;`sdkVersion`:iOS 取 framework 版本(podspec),Android 取 `QX_HYBRID_VERSION`,鸿蒙取 `HAR_VERSION`;`apiLevel` 本次为 `1`;`actions`:各插件支持的 action 列表。**旧版 SDK 没有该 action,调用失败即视为 `apiLevel 0`** |
| `getSafeAreaInsets` | — | `{ top, bottom, left, right, statusBarHeight }`(CSS px) | 系统 UI(状态栏 / 刘海 / 底部导航条)与 **WebView 实际重叠**的部分:沉浸式下为真实遮挡,非沉浸式(容器已避让)时为 0,H5 不会重复避让。不改 `getDeviceInfo` 原有字段 |
| `canOpenUrl` | `{ url }` | `{ canOpen }` | 能否打开某 URL / scheme(如 `alipays://`)。需宿主声明可查询的 scheme:iOS `LSApplicationQueriesSchemes`、Android `<queries>`(SDK 已声明 weixin / http 等)、鸿蒙入口模块 `querySchemes`;未声明的返回 `false`。缺 `url` 返回参数错误 |
| `closeWebView` | — | `{ success: true }`(iOS) | **仅 iOS 新增**(Android / 鸿蒙原本就有),三端对齐。只关闭当前容器,不回传结果;打开方若在等结果,走容器原有的返回兜底 |

H5 能力探测示例:

```js
const info = await call('QXBasePlugin', 'getSDKInfo').catch(() => null);
const apiLevel = info?.apiLevel ?? 0; // 旧版 SDK → 0
const canClose = info?.actions?.QXBasePlugin?.includes('closeWebView');
```

## 2. 新增配置(默认值 = 原有行为)

### 2.1 可信域名(限制哪些页面能调用桥接)

默认空 = 不限制。非空时,发起调用的页面 host 不在列表内的调用被拒绝,返回错误码 **1006**(`{code:1006, message:"页面 xxx 不在可信域名内", success:false}`)。支持子域名(`cheryge.com` 匹配 `a.cheryge.com`,也可写 `*.cheryge.com`);本地 `file://`(鸿蒙另含 `resource://`)页面始终放行;内部 `_jdbridge` 通道不受影响。建议在创建任何 WebView 之前设置。

| 端 | API |
|---|---|
| iOS | `JDBridgeManager.qx_trustedHosts = ["cheryge.com"]` |
| Android | `JDBridgeManager.trustedHosts = listOf("cheryge.com")` |
| 鸿蒙 | `JDBridge.trustedHosts = ['cheryge.com']` |

- 判断依据:iOS 用发起调用的 **frame** 的 URL(可区分 iframe);Android / 鸿蒙的注入接口无法区分 frame,按**主框架** URL 判断。
- iOS 额外:`JDBridgeManager.qx_blockSubFrameCalls = true` 可拒绝所有 iframe 发起的调用(默认 `false`)。
- Android 实现说明:`@JavascriptInterface` 跑在 JavaBridge 线程,读 URL 需切主线程;**只有配置了可信域名时**才会切线程读取,默认配置下不读 URL、不切线程。

### 2.2 桥接调用日志

默认关。开启后每次调用打印「插件.方法」与拒绝原因(iOS 另含来源 host 与是否主框架)。

| 端 | API | 输出 |
|---|---|---|
| iOS | `JDBridgeManager.qx_logEnabled = true` | `NSLog`,前缀 `[QXBridge]` |
| Android | `JDBridgeManager.bridgeLogEnabled = true` | Logcat,TAG `QXBridge` |
| 鸿蒙 | `JDBridge.bridgeLogEnabled = true` | hilog,前缀 `[QXBridge]` |

### 2.3 iOS 远程调试开关

`QXWebViewController.webInspectable`(iOS 16.4+ `isInspectable`)。默认 `true`(原有行为,原来是写死开启),**建议宿主正式包设为 `false`**。需在创建 `QXWebViewController` 之前设置。Android 原本由宿主 `JDWebView.webDebug` 控制(默认关),未改。

### 2.4 Android 网页能力开关(`QXWebViewActivity`)

默认均为 `false`(原有行为:无反应);新宿主按需开启,需在打开容器前设置。

| 开关 | 作用 |
|---|---|
| `enableWebFileChooser` | 网页 `<input type=file>` 弹系统文件选择器(`onShowFileChooser`,API 21+) |
| `enableWebGeolocation` | 网页 `navigator.geolocation`:已有定位权限直接授权,否则申请定位权限后按结果授权 |
| `enableWebDownload` | 网页下载链接交给系统(浏览器 / 下载器)处理 |

实现说明:开关关闭时新加的回调直接走父类默认实现,与未重写时一致;`onRequestPermissionsResult` 只追加处理容器专用 requestCode,原有转发 `ClosureRegistry` 不变;`onActivityResult` 先调 `super`,只处理容器专用 requestCode。

iOS 的 WKWebView 系统已支持文件选择与网页定位授权,无需开关。**鸿蒙 ArkWeb 对应回调(`onShowFileSelector` / `onGeolocationShow` / 下载)本次未改**:未处理时的默认行为需真机确认后再定。

## 3. 新增错误码

`1006 FORBIDDEN`:页面未授权调用(可信域名 / iframe 限制)。三端枚举均为追加,不影响已有错误码。

## 4. 本次不改(会影响已接入 H5,只记录)

以下为三端不一致或设计瑕疵,直接修改会破坏已接入 H5 的兼容,H5 侧已做兼容处理;若要统一,应以「新增字段 / 新 action」方式进行,旧的不动:

- 错误格式三端不同:iOS 对象、Android JSON 字符串、鸿蒙 JSON 串放在 `message`。
- Android 部分失败走 success 回调:`chooseImage` 取消 `{cancelled:true}` / 失败 `{error}`、`downloadAndOpenFile` 用 `code` 区分、`location` 失败 `locationType:'failure'`;iOS `chooseImage` 取消走 fail `1002`。
- iOS 未知 action 返回 `1001`(与 `NO_PERMISSION` 同码),应为 `1005`。
- `getDeviceInfo.navBarHeight` 含义不同:Android 为底部虚拟导航栏,iOS 为「状态栏 + 44」。需要安全区请用新增的 `getSafeAreaInsets`。
- `goBack`:WebView 有历史先后退,没有才关闭。要明确关闭容器用 `closeWithResult` / `closeWebView`。

## 5. 回归范围

线上 H5 用到的能力,升级后需保持一致:

- `QXBasePlugin`:`scanQRCode` / `location` / `openMap` / `openUrl` / `getDeviceInfo` / `goBack` / `notifyFirstRender`
- `QXHostBridgePlugin`:`getUserInfo` / `openPage`
- `QXLifecyclePlugin`:`subscribePageLifecycle` / `unsubscribePageLifecycle` / `getPageLifecycleState`
- `QXBlePlugin`:全部
- 其它宿主可能用到:`chooseImage` / `downloadAndOpenFile` / `openWebView` / `closeWithResult` / `setNavigationBarStyle` / 存储类

改动点均为「`switch` 新增分支 + 分发层在默认配置下为空操作的检查」,已有 action 的代码路径未改。
