# QX Hybrid 三端原生能力接入

Android、iOS、HarmonyOS 共用以下 6 个插件、27 个方法和 5 个插件事件。旧页面可继续使用原来的 `QXBlePlugin`、`QXLifecyclePlugin` 和宿主方法。无需替换原来的蓝牙监听。

## H5 如何判断是否可用

在 `JDBridgeReady` 后调用 `QXBasePlugin.getSDKInfo`。本文覆盖至 `apiLevel: 5`（0.2.2），旧版本只支持相应级别的能力。逐项判断 `actions`，兼容不同版本的宿主。没有 Bridge、未实现 `getSDKInfo` 或没有目标方法时，保留页面原来的流程。不要因为新监听不可用而关闭已有蓝牙连接。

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

## 页面替换和原生导航栏（apiLevel 4）

这两项新增方法都属于 `QXContainerPlugin`。先在 `getSDKInfo().actions.QXContainerPlugin` 逐项检查是否支持。SDK 0.2.1 起使用 apiLevel 4，0.2.0 为 apiLevel 3。下文复用文档开头的 `call`，应在 `JDBridgeReady` 后调用。

| 入口 | 行为 |
|---|---|
| `QXBasePlugin.openWebView({url, navigationBar, forResult})` | 从首屏配置新页。只有显式传入 `navigationBar` 才启用新版导航。原有返回结构和取消语义不变。 |
| `QXContainerPlugin.setNavigationBar(fields)` | 更新当前页，第一次使用默认配置，以后只更新传入字段。成功返回 `{success:true}`。 |
| `QXContainerPlugin.replaceWebView({url})` | 在当前 WebView 里替换当前历史项，保留更早的历史、当前导航配置及父页等待的结果。返回 `{success:true}` 表示已发起跳转。网页加载情况由目标页确认。 |

### 打开带导航栏的页面

```js
const info = await call('QXBasePlugin', 'getSDKInfo').catch(() => null)
const actions = info?.actions?.QXContainerPlugin || []
const options = {
  url: new URL('/#/pages/orderDetail/index?orderId=123', location.href).href,
  forResult: true
}
if (actions.includes('setNavigationBar')) {
  options.navigationBar = {
    visible: true, title: '订单详情', titleColor: '#FFFFFF',
    backgroundColor: '#18654C',
    backVisible: true, backIcon: 'arrow', backText: '返回',
    backColor: '#FFFFFF', backAction: 'back'
  }
}
// 仅在原有 SDK 支持 openWebView 的宿主调用。等待子页回传，勿设置短超时。
const result = await call('QXBasePlugin', 'openWebView', options)
if (result?.cancelled !== true) console.log('子页已回传')
```

`navigationBar` 和 `setNavigationBar` 共享以下字段。对象不能为空。未知字段、类型错误和无效图片走错误码 1000，不部分应用修改。新方法错误回调沿用 `{code,message,success:false}`。

| 字段 | 默认值 | 说明 |
|---|---|---|
| `visible` | `true` | 显隐整条导航栏。仅在启用新配置时使用此默认值。 |
| `title` | 空字符串 | 居中显示，最多 128 个 UTF-16 单元。长标题截断。 |
| `titleColor` / `backgroundColor` | `#191919` / `#FFFFFF` | 只接受 `#RRGGBB`。 |
| `statusBarColor` | `follow` | 导航栏显示时状态栏区域的背景色。`follow` 跟随 `backgroundColor`，也可传 `#RRGGBB`。 |
| `statusBarStyle` | `auto` | 状态栏文字颜色。`auto` 按状态栏背景自动选深色或浅色，`dark` 为深色文字，`light` 为浅色文字。调用过 `setStatusBarStyle` 时以它为准，传 `default` 恢复。 |
| `backVisible` | `true` | 控制左侧按钮显隐。若隐藏，请确保 H5 有可用的退出入口。 |
| `backIcon` | `arrow` | `arrow`、`close`、`none`、`data:image/png;base64,...` 或 HTTP(S) 图片绝对地址。base64 图片解码后不超过 16 KiB，宽高各不超过 128 像素。图片等比缩放并保留原色，地址的要求见表格下方。 |
| `backIconSize` | `20` | 图标边长，12 到 32 的整数。单位为 dp、pt、vp。 |
| `backText` | 空字符串 | 最多 16 个 UTF-16 单元。留空只显示图标。仅用文字时传 `backIcon:'none'` 和非空文字。 |
| `backTextSize` | `16` | 文字字号，12 到 20 的整数。 |
| `backColor` | `#191919` | `#RRGGBB`，用于文字和内置图标。 |
| `backAction` | `back` | `back` 有历史先后退，到根页关闭。`close` 直接关闭当前容器。`custom` 先发出可取消的按钮事件。换图标不改变动作。 |

`backIcon` 使用图片地址时：

- 支持 PNG 和 JPG，不支持 SVG、GIF、WebP。文件不超过 512 KiB，宽高各不超过 1024 像素，地址不超过 2048 个字符且不带用户名、密码。建议使用 HTTPS，HTTP 地址受宿主的系统网络设置限制。
- 下载完成前显示默认箭头，颜色为 `backColor`。地址格式不对返回 1000。下载失败、15 秒左右未完成或图片不符合要求时继续显示箭头，方法仍返回成功。
- 下载时不携带网页的 Cookie 和登录信息，图片需能直接访问。
- 同一地址在 App 运行期间只下载一次。更换图片时请同时更换地址，例如加上版本号 `?v=2`。
- 固定不变的图标建议用 base64，打开页面时不会先显示箭头。

### 在子页更新标题、拦截本次点击

```js
// 仅在支持 setNavigationBar 的子页执行
await call('QXContainerPlugin', 'setNavigationBar', { title: '编辑订单' })
function confirmLeave(event) {
  // 先同步取消，之后可以用自己的异步确认框
  event.preventDefault()
  if (window.confirm('放弃未保存的内容？')) {
    call('QXBasePlugin', 'closeWebView').catch(console.error)
  }
}
window.addEventListener('qxNavigationBack', confirmLeave)
await call('QXContainerPlugin', 'setNavigationBar', {
  backAction: 'custom', backText: '放弃', backIcon: 'arrow'
})
// SPA 路由退出时移除监听并将 backAction 恢复为 back
// window.removeEventListener('qxNavigationBack', confirmLeave)
```

只有点原生左侧按钮才会触发 `window` 上的 `qxNavigationBack`。未调用 `preventDefault()` 时沿用普通返回。若原生端 1 秒内收不到 JS 执行结果也会回退到普通返回。请在异步处理之前取消默认动作。

- 可以在监听里直接使用 `window.confirm`、`alert`。弹窗显示期间不计时，页面会等用户操作完。`prompt` 在鸿蒙上不显示输入框，请改用 H5 自己的弹窗。
- 鸿蒙只在启用了新版导航栏的页面显示 `confirm`、`alert`。其他页面与旧版相同，不显示弹窗，`confirm` 直接返回 `false`。
- 此事件不接管系统返回键和侧滑。iOS 在 `back`、`close` 时支持侧滑返回，侧滑会直接关闭当前容器。`custom` 或隐藏左侧按钮时停用侧滑，避免绕过确认。Android、鸿蒙的系统返回仍按原来的规则执行，重要表单应另行保存草稿。

### 替换当前网页

```js
const next = new URL('/#/pages/orderList/index', location.href).href
if (actions.includes('replaceWebView')) {
  await call('QXContainerPlugin', 'replaceWebView', { url: next })
} else {
  window.location.replace(next)
}
```

- 传入不带用户名、密码的 HTTP(S) 绝对地址。查询参数和 hash 直接写入地址，可以包含中文和 `{`、`|` 等字符，空格、换行和反斜杠需先编码。拒绝 `javascript:`、`file:` 等地址。
- A 打开 B 等待结果，B 替换为 C。C 仍可用 `closeWithResult({data})` 将结果回传给 A。直接关闭时 A 收到 `{cancelled:true}`。整页替换会重建网页，目标页若使用自定义按钮需重新绑定监听。
- 旧 H5 不传 `navigationBar` 时原有布局不变。新配置优先于旧的 `navHidden`、`navTitle`，同一页应避免与旧版 `setNavigationBarStyle` 混用。启用原生导航栏时，H5 不应再画第二条导航栏或重复垫高状态栏。
- 旧版 `navHidden:false` 页面在 iOS 上由导航栏样式决定状态栏文字颜色，`setStatusBarStyle` 不生效。需要改色时请使用 `navigationBar`。
- iOS 须由导航控制器直接打开 SDK 页面，嵌在宿主自己的容器里时返回不支持。Android 使用 SDK 自带的 `QXWebViewActivity`。鸿蒙自带的 `QXWebPage` 和示例已透传配置，自定义承载页需把 `options.navigationBar` 与原来的 `pageId` 一起传给新页的 `QXWebView`。
- 回归页在各端仓库的 `tests/webview-contract.html`。将它和既有的 `JDBridge.js` 放在同一目录，通过本地 HTTP 服务在测试容器打开。加 `?manual=1` 后先点击右侧「编辑」，再依次点击左侧「放弃」「完成」，父页显示 `PASS` 表示所有断言通过。

## 容器信息与右侧按钮（apiLevel 5，0.2.2）

版本 0.2.1 只支持 apiLevel 4。给旧版传未知字段会报 1000。先探测，再决定是否使用右侧按钮。旧页面不需要改动。

```js
const sdk = await call('QXBasePlugin', 'getSDKInfo').catch(() => null)
const container = 'QXContainerPlugin'
const methods = sdk?.actions?.[container] || []
if (sdk?.apiLevel >= 5 && methods.includes('getContainerInfo') && methods.includes('setNavigationBar')) {
  const state = await call(container, 'getContainerInfo').catch(() => null)
  if (state) {
    const rightButtons = [
      { id: 'help', icon: 'help', badge: 'dot', color: '#FFFFFF' },
      { id: 'edit', text: '编辑', badge: '3', color: '#FFFFFF' }
    ]
    const onAction = e => console.log('用户点击', e.detail.id)
    window.addEventListener('qxNavigationAction', onAction)
    try {
      await call(container, 'setNavigationBar', {
        title: '充电桩管理', backgroundColor: '#18654C',
        titleColor: '#FFFFFF', backColor: '#FFFFFF', rightButtons
      })
    } catch (err) {
      window.removeEventListener('qxNavigationAction', onAction)
      console.warn('保留 H5 操作区', err)
    }
    // SPA 离开该路由时移除 onAction 并发送 {rightButtons: []} 清空按钮。
  }
}
```

### getContainerInfo

无入参，返回当前容器快照。以下六个字段直接位于结果对象。高度为整数逻辑单位（Android dp、iOS pt、鸿蒙 vp）。页面实际避让仍以 `getSafeAreaInsets` 为准。

| 字段 | 含义 |
|---|---|
| `navigationBarVisible` | 布尔值，是否显示 SDK 原生导航栏。 |
| `navigationBarHeight` | 导航栏高度，不含状态栏，隐藏时为 0。 |
| `statusBarHeight` | 系统状态栏高度，隐藏或尚未取得时可能是 0。 |
| `immersive` | 当前容器沉浸配置。显示原生导航栏时由 SDK 处理顶部避让。 |
| `canGoBack` | 当前 WebView 是否有可后退的网页历史。 |
| `isRootPage` | 宿主直接进入的容器为 true，openWebView 创建的子容器为 false。替换网页不改变容器身份。鸿蒙自定义路由请向子页 QXWebView 传 `isChild: true`，包括无需回传的页面。 |

### rightButtons

`openWebView` 的 `navigationBar` 和 `setNavigationBar` 都接受该字段。传数组整体替换，从左到右最多两个，传空数组清除，省略则保留。参数错时整次修改被拒绝，错误码 1000。点击仅通知当前文档的 `window`，事件名 `qxNavigationAction`，详情为 `{id: string}`，不执行默认跳转。完整跳转后需重新监听。

| 字段 | 规则 |
|---|---|
| `id` | 必须唯一。1～32 个英文字母、数字、下划线或短横线。 |
| `text`、`icon` | 至少提供一项。文字最多 16 个 UTF-16 单元，超出显示宽度省略。图标可用 help、more、refresh、PNG data URL 或 HTTP(S) 地址，图片限制与 backIcon 相同。远程图片未就绪时显示省略号。 |
| `color` | 文字与内置图标颜色，默认 #191919。自定义图片保留原色。 |
| `iconSize`、`textSize` | 图标 12～32，默认 20。文字 12～20，默认 16。只接受整数。 |
| `enabled`、`visible`、`loading` | 布尔值，依次默认为 true、true、false。禁用或加载时不响应点击。 |
| `badge` | 可选字符串。dot 为红点，也可传 1～2 位数字或带 + 的数字，例如 99+。 |

## 首屏显示与恢复

从 0.2.2（apiLevel 5）起，父页可在打开子页时设置 `showReloadButton`。仅接受布尔值，类型错误返回 1000，不打开页面。省略或传 true 时默认显示原生恢复提示。传 false 时，整个子容器不显示 SDK 的失败、白屏、超时和渲染进程退出提示，包含后续替换的页面，不影响父页和其他容器。系统或服务器自己的错误页仍可能出现。请保留原生返回入口，避免无网络时无路可退。鸿蒙自定义路由需将此字段透传到 `QXWebView`。

```js
const child = { url: 'https://example.com/orders', navHidden: false }
const sdkInfo = await call('QXBasePlugin', 'getSDKInfo').catch(() => null)
if (sdkInfo?.apiLevel >= 5) child.showReloadButton = false
await call('QXBasePlugin', 'openWebView', child)
```

提示显示在网页下方单独的一条区域，含「重新打开」「关闭提示」两个文字按钮。显示期间网页高度相应减小，不会遮挡页面底部的按钮，收起后恢复。「关闭提示」只收起本次提示。失败页的 JS 可能无法运行。页面正常绘制后可以调用 `notifyFirstRender` 停止本次白屏检测并收起提示，这不会修改下次导航的设置。

「页面暂无内容」「页面加载较慢」会继续检测，内容出现后自动收起。「页面加载失败」不会自动收起。服务器用 404 等错误状态返回正常页面时（例如 history 路由未配置回退），也会显示该提示，请让服务器返回 200，或在页面绘制后调用 `notifyFirstRender`。

宿主直接打开的首页同样默认显示。Android 在启动 `QXWebViewActivity` 的 Intent 中传 `EXTRA_SHOW_RELOAD = false`，iOS 在加载前设置 `QXWebViewController.showReloadButton = false`，鸿蒙给 `QXWebView` 传 `showReloadButton: false`，可以关闭。

0.2.2 于 2026-12-26 修复后以同一版本号重新发布，本节以新包为准。新旧两个包的 `getSDKInfo` 返回相同，H5 无法区分。之前取过 0.2.2 的工程需要重新获取，否则仍会使用旧包。Android 执行 `./gradlew --refresh-dependencies`。iOS 依次执行 `pod cache clean QXWebView --all` 和 `pod update QXWebView`，只执行 `pod install` 或 `pod update` 仍是旧代码。鸿蒙替换 HAR 文件后执行 `ohpm install`。

- Android 与 iOS 在主文档提交后短时探测可见内容，提前撤下加载层。已有 `notifyFirstRender` 仍然优先。鸿蒙保留 Web 组件直接绘制。未修改缓存、Cookie、证书或用户授权。
- 对 HTTP(S) 主文档失败提供原生提示。网页进程退出时，iOS 自动刷新，Android 自动重新打开，10 秒内再次退出才停下并提示。鸿蒙直接提示。白屏检测只取内容是否存在的布尔值，约 8 秒和 10 秒均未发现内容才提示。脚本未响应时约 15 秒提示。已识别 Web Component（开放的 Shadow DOM）。纯背景或长期空白的页面仍可能误判，提示可关闭。不能判断所有视觉白屏，也不替代业务接口的错误处理。
- 直接打开的 PDF、图片、文本等文件视为已有内容，不提示“页面暂无内容”。Android 系统网页组件不支持直接显示 PDF，页面为空白并显示“页面加载较慢”，请改用 `downloadAndOpenFile`。
- 除上述网页进程退出外，只在用户点击「重新打开」后按文档地址发起新 GET，不重放 POST 或桥指令。网页脚本会重新执行，未保存数据可能丢失。业务仍应保证支付和充电操作幂等。不会因单张图片加载失败而提示重试。
- 可选预热由宿主在隐私授权、WebView 配置完成后，首个原生页面空闲时调用。Android 调 `QXWebViewActivity.warmUp(context)` 初始化 WebView 提供程序，iOS 调 `QXWebViewController.warmUp()` 预备一个从未加载页面的容器，30 秒未用释放，鸿蒙在 UI 线程调 `QXWebRegistry.warmUp()` 初始化 ArkWeb。预热不访问业务地址。启动直接进入 H5 的宿主无需额外预热。

## 宿主与测试

使用内置容器时由 SDK 处理页面清理。Android 自定义 `JDWebView` 的宿主需在 `WebViewClient.onPageStarted` 调用 `webView.resetPageCapabilities()` 以覆盖 H5 内部导航，销毁时调用 `webView.destroy()`。新版权限申请使用 SDK 内部的透明 Activity，旧蓝牙、扫码和定位仍走各自原有的权限申请路径。

- Android 库声明普通权限 `ACCESS_NETWORK_STATE`。Android 10 及以上写入系统媒体库，旧系统弹出保存位置选择器。未增加存储权限。Android 示例默认使用 Maven 包。在 `chery_android` 下用 `./gradlew -I gradle/local-sdk.init.gradle :qx_hybrid:testDebugUnitTest :app:assembleDebug` 临时使用本地库。
- iOS 按功能在宿主 Info.plist 配置 `NSCameraUsageDescription`、`NSLocationWhenInUseUsageDescription`、`NSBluetoothAlwaysUsageDescription`、`NSPhotoLibraryUsageDescription`。保存图片另需 `NSPhotoLibraryAddUsageDescription`，缺少时返回 1005，图片分享面板也不会出现「存储图像」。宿主把 `UIViewControllerBasedStatusBarAppearance` 设为 NO 时，`setStatusBarStyle` 返回 1005。相册查询检查读写授权，新增图片单独申请写入。
- HarmonyOS 宿主入口 module.json5 需声明 `ohos.permission.GET_NETWORK_INFO`。震动使用普通权限 `ohos.permission.VIBRATE`，已在 SDK 中声明并随编译合并，不会弹窗。保留原容器启动时请求定位、蓝牙、相机的行为。保存图片通过系统弹窗确认。自定义承载页按原接入方式向 `QXWebViewController` 转发 `onPageShow` 和 `onPageHide`，使页面被遮挡时释放亮屏、恢复亮度和状态栏文字颜色。
- 三端的 `bridge_test.html` 有相同的新版接口检查和手动操作按钮。自动检查只验证无副作用的系统参数错误，以及可恢复的亮屏、亮度和状态栏设置。分享、复制、图片保存、震动、选联系人和键盘需分别操作。前后台、网络、蓝牙开关可在开启监听后切换，再取消监听并重复切换。
- 发版前在真机上用原 H5 和充电桩验证扫描、连接、服务发现、订阅通知、读写、断线与重连。保持连接期间启用和取消新监听，检查原连接和特征值通知。切换蓝牙开关会影响实际连接，需和原 SDK 在相同条件下对比。
