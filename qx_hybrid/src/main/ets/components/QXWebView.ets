/*
 * QXWebView —— 承载 H5 的 Web 容器组件。对应 Android JDWebView / QXWebViewActivity。
 *
 * 用法(集成方):
 *   QXWebView({ url: 'https://.../index.html', delegate: myHostDelegate })
 *
 * 组件负责:
 *   1. 创建 Web 组件并配置(JS 开启、DOM 存储等);
 *   2. 通过 javaScriptProxy 把 JDBridge 以 window.XWebView 注入(方法名 _callNative);
 *   3. 注册全部插件;
 *   4. 转发页面生命周期给 QXLifecyclePlugin。
 */

import { webview } from '@kit.ArkWeb';
import { common, abilityAccessCtrl, Permissions, Want } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { BusinessError, deviceInfo } from '@kit.BasicServicesKit';
import { JDBridge } from '../bridge/JDBridge';
import { BridgeHost, BridgeCallback } from '../bridge/BridgeTypes';
import { QXHostDelegate, QXHostBridgeDelegate } from '../bridge/HostDelegate';
import { PageResultCenter } from '../bridge/PageResultCenter';
import { QXNavigationOptions, QXRightButton } from './QXNavigationOptions';
import { QXWebViewController } from './QXWebViewController';
import { StorageUtil } from '../utils/StorageUtil';
import { validHttpUrl } from '../utils/HttpUrl';
import { QXNavigationIcon } from '../utils/NavigationIcon';
import { SafeAreaHolder } from '../utils/SafeAreaHolder';
import { QXWebDebug } from '../utils/WebDebug';
import { QXUIContextHolder } from '../utils/UIContextHolder';
import { QXPortraitLock } from '../utils/PortraitLock';
import { QXBasePlugin } from '../plugins/QXBasePlugin';
import { QXNetworkPlugin } from '../plugins/QXNetworkPlugin';
import { QXPermissionPlugin } from '../plugins/QXPermissionPlugin';
import { QXAppStatePlugin } from '../plugins/QXAppStatePlugin';
import { QXSystemPlugin } from '../plugins/QXSystemPlugin';
import { QXContainerPlugin } from '../plugins/QXContainerPlugin';
import { QXBluetoothStatePlugin } from '../plugins/QXBluetoothStatePlugin';
import { QXBlePlugin } from '../plugins/QXBlePlugin';
import { QXLifecyclePlugin } from '../plugins/QXLifecyclePlugin';
import { SystemInfoPlugin } from '../plugins/SystemInfoPlugin';
import { QXHostBridgePlugin } from '../plugins/QXHostBridgePlugin';

/** BridgeHost 的类实现(ArkTS 要求带方法的接口用类实现,不能用对象字面量)。 */
class WebViewBridgeHost implements BridgeHost {
  private controller: webview.WebviewController;
  bridge: JDBridge | null = null;

  constructor(controller: webview.WebviewController) {
    this.controller = controller;
  }

  runJavaScript(script: string): void {
    try {
      this.controller.runJavaScript(script).catch(() => {
        // 页面未就绪时忽略。
      });
    } catch (e) {
      // Web 组件已销毁(controller 已解绑)时 ArkWeb 会同步抛 17100001,.catch 接不住。
      // 典型场景:宿主异步方法几分钟后才 resolve,期间用户已退出页面。
      // 吞掉异常,避免抛进宿主的回调导致崩溃;结果本就无人接收,与 Android / iOS 静默丢弃一致。
    }
  }

  getController(): webview.WebviewController {
    return this.controller;
  }

  dispatchEvent(eventName: string, detail?: Object): void {
    this.bridge?.dispatchEvent(eventName, detail);
  }

  callJS(pluginName: string, params?: Object, callback?: BridgeCallback): void {
    this.bridge?.callJS(pluginName, params, callback);
  }
}

// 只返回是否有可见内容，不读取页面数据。
// 直接打开的 PDF 等文件没有网页结构，由系统展示，视为已有内容。
const CONTENT_CHECK = "(function(){var t=document.contentType;if(t&&t.indexOf('html')<0)return true;var b=document.body;if(!b)return false;if(b.innerText.trim())return true;var a=b.querySelectorAll('img,svg,canvas,video,iframe,input,textarea,button,[role=img]');for(var i=0;i<Math.min(40,a.length);i++){if(a[i].getClientRects().length)return true}a=b.querySelectorAll('*');for(i=0;i<Math.min(200,a.length);i++){if(a[i].shadowRoot&&a[i].getClientRects().length)return true}return false})()";

interface ContainerInfo {
  navigationBarVisible: boolean;
  navigationBarHeight: number;
  statusBarHeight: number;
  immersive: boolean;
  canGoBack: boolean;
  isRootPage: boolean;
}

@Component
export struct QXWebView {
  /** 要加载的 H5 地址。 */
  url: string = '';
  /** 宿主页面代理(关闭/打开新页/导航栏/首屏渲染)。可选。 */
  delegate: QXHostDelegate | null = null;
  /** 宿主桥代理(处理 H5 的自定义方法,如 getUserInfo 返回 phone/vin/mac)。可选。 */
  hostBridgeDelegate: QXHostBridgeDelegate | null = null;
  /** 扫码实现(需 Scan Kit,真机),可选注入。 */
  scanHandler?: (cb: BridgeCallback) => void;
  /**
   * 本页的回传 id。由打开方 openWebView({forResult:true}) 生成并经
   * QXHostDelegate.onOpenWebView(options.pageId) 传下来,原样赋给本属性即可:
   * 本页 closeWithResult 时 SDK 会把数据回给打开方,被返回时自动回 {cancelled:true}。
   */
  pageId?: string;
  isChild: boolean = false;
  /** 是否显示加载失败、白屏和超时提示，默认显示。 */
  showReloadButton: boolean = true;
  navigationBar?: object;
  @State private topInset: number = 0;
  private navigationClick: number = 0;
  @State private loadNotice: string = '';
  @State private noticeInset: number = 0;
  private loadEpoch: number = 0;
  private loadTarget: string = '';
  private waitingForBegin: boolean = false;
  /** 页面内跳转在 onPageBegin 前只记录地址。下载链接不会触发 onPageBegin，不能当成新页面计时。 */
  private pendingTarget: string = '';
  /** 提示期间仍在等内容，内容出现后自动收起。加载失败的提示不自动收起。 */
  private waitsForContent: boolean = false;
  private probeTimeout: number = -1;
  private loadTimeout: number = -1;
  private navigationTimeout: number = -1;
  private cancelPageDialog: () => void = () => {};
  @State private actions: QXRightButton[] = [];
  @State private actionVersion: number = 0;
  private loadingIcon: string = '';
  @State private bar: QXNavigationOptions | undefined = undefined;
  /**
   * 生命周期控制器。ArkUI 的 onPageShow/onPageHide 只在 @Entry 上触发,嵌套组件收不到,
   * 需承载页面持有一个 QXWebViewController 传进来并在自己的生命周期里转调,
   * H5 才能收到 pageWillShow/pageShow/pageWillHide/pageHide 事件。
   */
  webController: QXWebViewController | null = null;
  /**
   * 沉浸式布局。默认 true,与 iOS / Android 一致:
   * 窗口铺满全屏,Web 内容区顶到状态栏下,状态栏占位由 H5 自己按 statusBarHeight 垫。
   * 关掉则由系统避让状态栏 —— 此时 H5 若仍垫占位,顶部会多出一个状态栏高度的空白。
   */
  immersive: boolean = true;
  /** 沉浸式下的状态栏前景色。H5 头部多为浅色底,默认用深色文字。 */
  statusBarContentColor: string = '#000000';

  private controller: webview.WebviewController = new webview.WebviewController();
  private bridge: JDBridge | null = null;
  private basePlugin: QXBasePlugin | null = null;
  private networkPlugin: QXNetworkPlugin = new QXNetworkPlugin();
  private permissionPlugin: QXPermissionPlugin | null = null;
  private appStatePlugin: QXAppStatePlugin | null = null;
  private systemPlugin: QXSystemPlugin | null = null;
  private containerPlugin: QXContainerPlugin | null = null;
  private bluetoothStatePlugin: QXBluetoothStatePlugin | null = null;
  private lifecyclePlugin: QXLifecyclePlugin = new QXLifecyclePlugin();
  private storage: StorageUtil = new StorageUtil();
  private abilityContext: common.UIAbilityContext | null = null;
  /** 沉浸式下持有的窗口,用于注册/注销安全区变化监听。 */
  private immersiveWindow: window.Window | null = null;
  /** avoidAreaChange 回调引用,aboutToDisappear 时 off 掉。 */
  private avoidAreaListener: ((data: window.AvoidAreaOptions) => void) | null = null;
  /** 本组件所在的 UIContext,登记到 QXUIContextHolder 供工具类弹窗用。 */
  private uiContext: UIContext | null = null;
  /** H5 显示期间把窗口锁为竖屏,隐藏 / 销毁后恢复宿主方向。 */
  private portraitLock: QXPortraitLock = new QXPortraitLock();

  aboutToAppear(): void {
    const context: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
    this.abilityContext = context;

    // 存下本组件的 UIContext,供 SDK 内需要弹系统对话框的工具类使用。
    // 不能让它们去 getLastWindow 反查 —— 宿主 App 多窗口时会拿错窗口,
    // 弹窗挂到看不见的地方,表现为「点了没反应」且无任何报错。
    this.uiContext = this.getUIContext();
    QXUIContextHolder.set(this.uiContext);
    // 承载页没有转调 onPageShow 时也能锁竖屏;转调了则由控制器在遮挡 / 返回时释放和重新加锁。
    this.portraitLock.bind(this.uiContext);
    this.portraitLock.acquire();

    // H5 调试开关。必须赶在下面 build() 创建 Web 组件之前,所以放在 aboutToAppear 最前面。
    // 默认 debug 包开、release 包关,集成方不用在自己的 UIAbility 里写任何代码。
    QXWebDebug.applyOnce(context);

    // 运行时申请 user_grant 权限(定位/蓝牙/相机)。HAR 声明的权限不会自动生效,
    // 必须在运行时向用户申请,否则 H5 调 location/BLE/扫码会失败。
    this.requestRuntimePermissions(context);

    // 登记沉浸式状态:SystemInfoPlugin 只在沉浸式下才对「测不到状态栏高度」做兜底垫高,
    // 非沉浸式时系统已自动避让,statusBarHeight=0 是正确值,兜底反而会多垫一条空白。
    SafeAreaHolder.setImmersive(this.immersive);
    if (this.immersive) {
      this.applyImmersiveLayout(context);
    }

    // BridgeHost:插件通过它执行 JS。ArkTS 不允许对象字面量实现带方法的接口,故用类。
    const host: WebViewBridgeHost = new WebViewBridgeHost(this.controller);
    const bridge: JDBridge = new JDBridge(host);
    host.bridge = bridge;
    this.bridge = bridge;
    this.lifecyclePlugin.attachHost(host);
    this.lifecyclePlugin.setUrl(this.url);
    // 把生命周期插件和桥宿主一起交给控制器:承载页 onPageShow/onPageHide 转调生命周期,
    // onBackPress 通过 host 拿到 WebviewController 做 H5 逐级后退。
    this.webController?.attach(this.lifecyclePlugin, host, this.portraitLock);

    // 注册插件(与 Android QXBridgePluginRegister.registerAllPlugins 对齐)。
    const basePlugin: QXBasePlugin =
      new QXBasePlugin(context, this.storage, this.delegate, this.pageId);
    this.basePlugin = basePlugin;
    basePlugin.firstRender = () => this.clearLoadNotice();
    basePlugin.navigationVisible = (): boolean => this.bar?.visible === true;
    if (this.scanHandler) {
      basePlugin.setScanHandler(this.scanHandler);
    }
    bridge.registerPlugin(basePlugin);
    bridge.registerPlugin(this.networkPlugin);
    this.permissionPlugin = new QXPermissionPlugin(context);
    bridge.registerPlugin(this.permissionPlugin);
    this.appStatePlugin = new QXAppStatePlugin(context);
    bridge.registerPlugin(this.appStatePlugin);
    this.systemPlugin = new QXSystemPlugin(context, this.getUIContext());
    bridge.registerPlugin(this.systemPlugin);
    this.bar = QXNavigationOptions.parse(this.navigationBar);
    this.containerPlugin = new QXContainerPlugin(this.getUIContext(), (fields: object | undefined): boolean => {
      const next = QXNavigationOptions.parse(fields, this.bar);
      if (!next) return false;
      this.bar = next;
      this.syncNavigationStatus();
      this.loadBackIcon();
      return true;
    });
    this.syncNavigationStatus();
    this.loadBackIcon();
    this.containerPlugin.containerInfo = (canGoBack: boolean): ContainerInfo => {
      const visible = this.bar?.visible === true;
      let status = this.topInset;
      try {
        const win = window.findWindow(this.getUIContext().getWindowName() ?? '');
        status = this.getUIContext().px2vp(win.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM).topRect.height);
      } catch (_) {}
      return { navigationBarVisible: visible, navigationBarHeight: visible ? 48 : 0,
        statusBarHeight: Math.round(status), immersive: this.immersive, canGoBack: canGoBack,
        isRootPage: !this.isChild && !this.pageId };
    };
    bridge.registerPlugin(this.containerPlugin);
    this.webController?.setVisibilityHandler((visible: boolean) => {
      if (!visible) this.navigationClick++;
      this.systemPlugin?.setVisible(visible);
      this.containerPlugin?.setVisible(visible);
    });
    this.bluetoothStatePlugin = new QXBluetoothStatePlugin(context);
    bridge.registerPlugin(this.bluetoothStatePlugin);
    bridge.registerPlugin(new QXBlePlugin(context, this.storage));
    bridge.registerPlugin(this.lifecyclePlugin);
    bridge.registerPlugin(new SystemInfoPlugin(context));
    bridge.registerPlugin(new QXHostBridgePlugin(this.hostBridgeDelegate));

    // 初始化本地存储。
    this.storage.init(context);

    this.beginLoad(this.url, true);
    this.lifecyclePlugin.notifyState('pageLoad', 'aboutToAppear');
  }

  /**
   * 开启沉浸式布局。窗口层面铺满全屏,配合 build 里 Web 的 expandSafeArea 生效。
   * 只影响窗口属性,不改宿主的原生页面 —— 原生页未声明 expandSafeArea,仍由系统自动避让。
   */
  private applyImmersiveLayout(context: common.UIAbilityContext): void {
    // 取本组件所在的窗口。不能用 getLastWindow:宿主挂了悬浮窗时它返回的是悬浮窗,
    // 沉浸式会设到那个小窗上,页面这边毫无变化,安全区也跟着量错。
    QXUIContextHolder.getWindow(context).then((win: window.Window): void => {
      this.immersiveWindow = win;
      win.setWindowLayoutFullScreen(true).then((): void => {
        // 全屏生效后避让区才稳定:立即把状态栏 / 导航条高度写入缓存,
        // 让随后(哪怕深链首屏)的 getSystemInfo 一定能拿到非 0 的 statusBarHeight。
        console.info('[QXSafeArea] 沉浸式全屏已生效');
        this.cacheSafeArea(win);
      }).catch((e: BusinessError): void => {
        // 全屏失败 = 窗口一直不铺到状态栏下 = 避让区会恒为 0,状态栏高度只能走兜底。
        console.error('[QXSafeArea] setWindowLayoutFullScreen 失败(避让区将恒为 0): ' + e?.message);
      });
      if (!this.bar?.visible) {
        win.setWindowSystemBarProperties({
          statusBarContentColor: this.statusBarContentColor
        }).catch((e: BusinessError): void => {
          console.error('QXWebView setWindowSystemBarProperties failed: ' + e?.message);
        });
      }
      // 旋转 / 状态栏显隐等会改变避让区,持续刷新缓存。
      this.avoidAreaListener = (): void => this.cacheSafeArea(win);
      try {
        win.on('avoidAreaChange', this.avoidAreaListener);
      } catch (e) {
        // 个别版本不支持该事件时忽略,已有全屏后的一次性缓存兜底。
      }
    }).catch((e: BusinessError): void => {
      console.error('QXWebView 取窗口失败: ' + e?.message);
    });
  }

  /** 读取当前窗口的状态栏 / 底部导航条避让高度(px),写入进程内缓存。 */
  private cacheSafeArea(win: window.Window): void {
    try {
      const sysArea: window.AvoidArea = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM);
      console.info(`[QXSafeArea] 采集到状态栏避让高度 ${sysArea.topRect.height}px`);
      SafeAreaHolder.updateStatusBarHeightPx(sysArea.topRect.height);
      this.topInset = this.uiContext?.px2vp(sysArea.topRect.height) ?? 0;
      const navArea: window.AvoidArea =
        win.getWindowAvoidArea(window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR);
      SafeAreaHolder.updateNavBarHeightPx(navArea.bottomRect.height);
    } catch (e) {
      // 窗口尚未就绪,跳过本次采集。
    }
  }

  /** 运行时申请定位/蓝牙/相机权限。首次加载时弹窗;已授权则静默返回。 */
  private requestRuntimePermissions(context: common.UIAbilityContext): void {
    const perms: Array<Permissions> = [
      'ohos.permission.APPROXIMATELY_LOCATION',
      'ohos.permission.LOCATION',
      'ohos.permission.ACCESS_BLUETOOTH',
      'ohos.permission.CAMERA'
    ];
    try {
      const atManager: abilityAccessCtrl.AtManager = abilityAccessCtrl.createAtManager();
      atManager.requestPermissionsFromUser(context, perms).then(() => {
        QXPermissionPlugin.recordRequest(perms);
      }).catch(() => {
        // 用户拒绝或申请异常:忽略,由各功能被调用时再自行处理失败。
      });
    } catch (e) {
      // 忽略
    }
  }

  aboutToDisappear(): void {
    this.clearLoadNotice();
    this.navigationClick++;
    this.webController?.setVisibilityHandler(null);
    // 注销安全区监听,避免页面销毁后回调悬挂。
    if (this.immersiveWindow && this.avoidAreaListener) {
      try {
        this.immersiveWindow.off('avoidAreaChange', this.avoidAreaListener);
      } catch (e) {
        // 忽略注销异常。
      }
    }
    this.avoidAreaListener = null;
    this.immersiveWindow = null;

    this.portraitLock.release();

    // 只清掉自己登记的那份,若期间已有新的 QXWebView 登记则不动。
    QXUIContextHolder.clear(this.uiContext);
    this.uiContext = null;

    if (this.basePlugin) {
      this.basePlugin.pageClosed = true;
    }
    this.cancelPageDialog();
    this.lifecyclePlugin.notifyState('pageDestroy', 'aboutToDisappear');
    // 本页是被 forResult 打开的、且没主动 closeWithResult:回 {cancelled:true} 兜底,
    // 对应 Android QXWebViewActivity.onDestroy 里的 PageResultCenter.cancel。
    // PageResultCenter.resolve 已把回调摘走,这里的 cancel 对已回传过的页面是空操作。
    if (this.pageId) {
      PageResultCenter.cancel(this.pageId);
    }
    this.bridge?.destroyLater();
  }

  /**
   * 拦截非 http/https 跳转。Web 组件只认 http(s),H5 直接 location.href 到 weixin://
   * 这类三方 scheme 会加载失败,必须在这里转成 startAbility 唤起。
   * 返回 true 表示本次加载已被拦截,Web 组件不再处理。
   */
  private handleUrlLoad(url: string): boolean {
    if (!url) {
      return false;
    }
    const lower: string = url.toLowerCase();
    // 宿主显式指定的本地 rawfile 入口交由 ArkWeb 加载，其他自定义 scheme 仍走原有处理。
    if (lower.startsWith('resource://rawfile/') && url.split('#')[0] === this.url.split('#')[0]) {
      return false;
    }
    if (lower.startsWith('http://') || lower.startsWith('https://') ||
      lower.startsWith('about:') || lower.startsWith('data:') ||
      lower.startsWith('blob:') || lower.startsWith('javascript:')) {
      return false;
    }
    // intent:// 是 Android 专有写法,鸿蒙不识别,先还原成三方 scheme。
    const target: string = lower.startsWith('intent://') ? this.convertIntentUri(url) : url;
    const targetLower: string = target.toLowerCase();
    // 还原结果是 browser_fallback_url 这类网页地址时,交回 Web 组件加载。
    if (targetLower.startsWith('http://') || targetLower.startsWith('https://')) {
      // 避免在拦截回调里同步重入 controller,放到下一个事件循环再加载。
      setTimeout(() => {
        try {
          this.controller.loadUrl(target);
        } catch (e) {
          console.error(`QXWebView 加载回退地址失败: ${target}`);
        }
      }, 0);
      return true;
    }
    const want: Want = { action: 'ohos.want.action.viewData', uri: target };
    this.abilityContext?.startAbility(want).catch((e: BusinessError) => {
      console.error(`QXWebView 唤起外部应用失败: ${target}, ${e.message}`);
    });
    return true;
  }

  /**
   * intent://host/path?query#Intent;scheme=weixin;package=com.tencent.mm;end
   *   → weixin://host/path?query
   * 取不到 scheme 时退回 S.browser_fallback_url,再取不到则返回原串。
   */
  private convertIntentUri(url: string): string {
    const markIndex: number = url.toLowerCase().indexOf('#intent;');
    if (markIndex < 0) {
      return url;
    }
    const body: string = url.substring('intent://'.length, markIndex);
    const extras: string[] = url.substring(markIndex + '#intent;'.length).split(';');
    let scheme: string = '';
    let fallback: string = '';
    for (const item of extras) {
      if (item.startsWith('scheme=')) {
        scheme = item.substring('scheme='.length);
      } else if (item.startsWith('S.browser_fallback_url=')) {
        fallback = decodeURIComponent(item.substring('S.browser_fallback_url='.length));
      }
    }
    if (scheme.length > 0) {
      return `${scheme}://${body}`;
    }
    return fallback.length > 0 ? fallback : url;
  }

  private onNavigationClick(): void {
    if (this.bar?.backAction !== 'custom') {
      this.navigateBack(this.bar?.backAction === 'close');
      return;
    }
    clearTimeout(this.navigationTimeout);
    const click = ++this.navigationClick;
    const finish = (proceed: boolean): void => {
      if (this.navigationClick !== click) return;
      this.navigationClick++;
      if (proceed) this.navigateBack(false);
    };
    this.navigationTimeout = setTimeout(() => finish(true), 1000);
    try {
      this.controller.runJavaScript("window.dispatchEvent(new CustomEvent('qxNavigationBack',{cancelable:true}))")
        .then((result: string) => finish(result !== 'false')).catch(() => finish(true));
    } catch (_) {
      finish(true);
    }
  }

  // 网页弹出 alert、confirm 说明仍在处理本次点击，改为等用户操作完再决定是否返回。
  // 只在使用新版导航栏的页面显示，其他页面保持系统原来的处理。
  private showPageDialog(message: string, result: JsResult, cancellable: boolean): boolean {
    // 关页后弹窗没人能点,网页会一直等结果并卡住其他 H5 页面。
    if (this.basePlugin?.pageClosed) {
      result.handleCancel();
      return true;
    }
    if (!this.bar) return false;
    clearTimeout(this.navigationTimeout);
    let answered = false;
    const answer = (confirmed: boolean): void => {
      if (answered) return;
      answered = true;
      if (confirmed) result.handleConfirm();
      else result.handleCancel();
    };
    // 弹窗还开着时页面被宿主关掉,网页会停在 alert 上,收不到 pageDestroy。
    this.cancelPageDialog = () => answer(false);
    // 弹窗跟随本页一起消失,不留在露出来的上一页上面。取值为 LevelMode.EMBEDDED,API 15 之前没有这个枚举,不能直接引用。
    const level: LevelMode | undefined = deviceInfo.sdkApiVersion >= 15 ? 1 : undefined;
    // 自定义组件的编号在界面树里没有对应节点,要换成它的根节点编号,否则会退回全局弹窗。
    const pageNode = this.getUIContext().getFrameNodeByUniqueId(this.getUniqueId())?.getUniqueId();
    const confirm: AlertDialogButtonBaseOptions = { value: '确定', action: () => answer(true) };
    const cancel: AlertDialogButtonBaseOptions = { value: '取消', action: () => answer(false) };
    if (cancellable) {
      this.getUIContext().showAlertDialog({ message: message, autoCancel: false, primaryButton: cancel,
        secondaryButton: confirm, cancel: () => answer(false), levelMode: level, levelUniqueId: pageNode });
    } else {
      this.getUIContext().showAlertDialog({ message: message, autoCancel: false, confirm: confirm,
        cancel: () => answer(false), levelMode: level, levelUniqueId: pageNode });
    }
    return true;
  }

  private navigateBack(close: boolean): void {
    if (!close) {
      try {
        if (this.controller.accessBackward()) {
          this.controller.backward();
          return;
        }
      } catch (_) {
        // Web 未就绪时仍允许关闭承载页。
      }
    }
    this.delegate?.onCloseWebView();
  }

  // 下载期间先显示默认箭头。完成时只换图标，不影响正在处理的点击。
  private async loadActionIcon(button: QXRightButton): Promise<void> {
    const url = button.style.pendingIcon();
    if (!url) return;
    const icon = await QXNavigationIcon.load(url);
    if (icon && this.uiContext && this.actions.includes(button)) {
      button.style.icon = icon;
      this.actionVersion++;
    }
  }

  private async loadBackIcon(): Promise<void> {
    const url = this.bar?.pendingIcon();
    if (!url || url === this.loadingIcon) return;
    this.loadingIcon = url;
    const icon = await QXNavigationIcon.load(url);
    if (this.loadingIcon === url) this.loadingIcon = '';
    if (icon && this.bar?.pendingIcon() === url) this.bar.icon = icon;
  }

  private syncNavigationStatus(): void {
    this.actions = this.bar?.rightButtons.filter((b: QXRightButton) => b.style.visible) ?? [];
    this.actionVersion++;
    this.actions.forEach((button: QXRightButton) => this.loadActionIcon(button));
    if (!this.bar?.visible) {
      this.containerPlugin?.setNavigationStatus();
      return;
    }
    this.containerPlugin?.setNavigationStatus(this.immersive ? '#00000000' : this.bar.resolvedStatusColor(),
      this.bar.darkStatusText() ? '#000000' : '#FFFFFF');
  }

  private titleMargin(): number {
    const left = !this.bar?.backVisible ? 12 : (this.bar.backText ? 108 : Math.max(48, 20 + this.bar.backIconSize));
    return Math.max(left, this.actions.length === 1 ? 96 : this.actions.length * 56);
  }

  @Builder
  private rightButton(button: QXRightButton) {
    Stack({ alignContent: Alignment.TopEnd }) {
      Row({ space: 2 }) {
        if (button.loading) {
          LoadingProgress().width(18).height(18).color(button.style.backColor)
        } else {
          if (button.style.icon) {
            Image(button.style.icon).width(button.style.backIconSize).height(button.style.backIconSize)
              .objectFit(ImageFit.Contain)
          } else if (button.icon) {
            Text(button.icon === 'help' ? '?' : (button.icon === 'refresh' ? '↻' : '•••'))
              .fontSize(button.style.backIconSize * (button.icon === 'help' || button.icon === 'refresh' ? 0.8 : 0.5))
              .width(button.style.backIconSize).height(button.style.backIconSize).textAlign(TextAlign.Center)
              .border({ width: button.icon === 'help' ? 1 : 0, radius: 20, color: button.style.backColor })
              .fontColor(button.style.backColor)
          }
          if (button.style.backText) {
            Text(button.style.backText).fontSize(button.style.backTextSize).fontColor(button.style.backColor)
              .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).flexShrink(1)
          }
        }
      }.width('100%').height(48).padding({left:4, right:4}).justifyContent(FlexAlign.Center)
      if (button.badge && !button.loading) {
        Text(button.badge === 'dot' ? '' : button.badge).fontSize(10).fontColor(Color.White)
          .height(button.badge === 'dot' ? 7 : 15).constraintSize({ minWidth: button.badge === 'dot' ? 7 : 15 })
          .textAlign(TextAlign.Center).padding({left:2,right:2}).backgroundColor('#DA2434').borderRadius(9)
          .margin({top:2})
      }
    }.width(this.actions.length === 1 ? 96 : 56).height(48).enabled(button.enabled && !button.loading)
      .opacity(button.enabled ? 1 : 0.45).accessibilityText(button.style.backText || button.id)
      .onClick(() => {
        if (!button.enabled || button.loading) return;
        if (!this.uiContext) return;
        new WebViewBridgeHost(this.controller).runJavaScript("window.dispatchEvent(new CustomEvent('qxNavigationAction',{detail:{id:'" +
          button.id + "'}}))");
      })
  }

  // 直接读取 @State，按值传参会让同一页面后续的标题和图标停留在初始值。
  @Builder
  private navigation() {
    Stack({ alignContent: Alignment.Start }) {
      Text(this.bar!.title).fontSize(17).fontWeight(FontWeight.Medium).fontColor(this.bar!.titleColor)
        .textAlign(TextAlign.Center).width('100%').maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
        .padding({ left: this.titleMargin(), right: this.titleMargin() })
      Row({ space: 4 }) {
        if (this.bar!.icon) {
          Image(this.bar!.icon).width(this.bar!.backIconSize).height(this.bar!.backIconSize)
            .objectFit(ImageFit.Contain)
        } else if (this.bar!.backIcon !== 'none') {
          Image(this.bar!.backIcon === 'close' ? $r('app.media.qx_nav_close') : $r('app.media.qx_nav_arrow'))
            .width(this.bar!.backIconSize).height(this.bar!.backIconSize).fillColor(this.bar!.backColor)
        }
        if (this.bar!.backText) {
          Text(this.bar!.backText).fontSize(this.bar!.backTextSize).fontColor(this.bar!.backColor)
            .constraintSize({ maxWidth: this.bar!.backIcon === 'none' ? 88 : 84 - this.bar!.backIconSize }).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
        }
      }
      .height(48).constraintSize({ minWidth: 48, maxWidth: 108 }).padding({ left: 12, right: 8 })
      .visibility(this.bar!.backVisible ? Visibility.Visible : Visibility.None)
      .accessibilityText(this.bar!.backText || (this.bar!.backAction === 'close' ? '关闭' : '返回'))
      .onClick(() => this.onNavigationClick())
      if (this.actions.length > 0) {
        Row() {
          ForEach(this.actions, (action: QXRightButton) => {
            this.rightButton(action)
          }, (action: QXRightButton) => action.id + '-' + this.actionVersion.toString())
        }.align(Alignment.End).position({right:0, top:0})
      }
    }
    .width('100%').height(48).backgroundColor(this.bar!.backgroundColor)
  }

  private clearLoadNotice(): void {
    this.loadEpoch++;
    clearTimeout(this.probeTimeout);
    clearTimeout(this.loadTimeout);
    this.waitsForContent = false;
    this.loadNotice = '';
  }

  private beginLoad(url: string, pending: boolean = false): void {
    // 无正文的 HTTP 失败可能先于 onPageBegin，不能被同一次导航清掉。
    const preserveError = this.waitingForBegin && !pending && !!this.loadNotice && !this.waitsForContent &&
      this.loadTarget.split('#')[0] === url.split('#')[0];
    this.waitingForBegin = pending;
    this.pendingTarget = '';
    if (preserveError) return;
    this.clearLoadNotice();
    this.loadTarget = this.showReloadButton && validHttpUrl(url) ? url : '';
    if (!this.loadTarget) return;
    const epoch = this.loadEpoch;
    if (!pending) this.probeTimeout = setTimeout(() => this.checkPage(epoch, false), 8000);
    this.loadTimeout = setTimeout(() => {
      if (this.loadEpoch === epoch) this.offerReopen('页面加载较慢', true);
    }, 15000);
  }

  private checkPage(epoch: number, second: boolean): void {
    if (epoch !== this.loadEpoch) return;
    try {
      this.controller.runJavaScript(CONTENT_CHECK).then((value: string) => {
        if (epoch !== this.loadEpoch) return;
        if (value === 'true') this.clearLoadNotice();
        else if (this.waitsForContent) this.waitForContent(epoch);
        else if (second) this.offerReopen('页面暂无内容', true);
        else this.probeTimeout = setTimeout(() => this.checkPage(epoch, true), 2000);
      }).catch(() => {});
    } catch (_) {
      // 控制器解绑时停止检测。
    }
  }

  private waitForContent(epoch: number): void {
    this.probeTimeout = setTimeout(() => this.checkPage(epoch, true), 2000);
  }

  private offerReopen(message: string, untilContent: boolean = false): void {
    if (!this.loadTarget || !this.uiContext) return;
    this.clearLoadNotice();
    this.noticeInset = this.navigationBarInset();
    this.loadNotice = message;
    this.waitsForContent = untilContent;
    // 还没进入 onPageBegin 时由它重新计时。
    if (untilContent && !this.waitingForBegin) this.waitForContent(this.loadEpoch);
  }

  // 窗口全屏时内容会铺到系统导航条下，按钮必须让开，否则点击会被系统接走。
  private navigationBarInset(): number {
    try {
      const win = window.findWindow(this.getUIContext().getWindowName() ?? '');
      if (!win.getWindowProperties().isLayoutFullScreen) return 0;
      return this.getUIContext().px2vp(
        win.getWindowAvoidArea(window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR).bottomRect.height);
    } catch (_) {
      return 0;
    }
  }

  private mainError(request: WebResourceRequest): void {
    if (!request.isMainFrame()) return;
    const failed = request.getRequestUrl().split('#')[0];
    if (this.pendingTarget && failed === this.pendingTarget.split('#')[0]) {
      this.loadTarget = this.pendingTarget;
      this.waitingForBegin = true;
    }
    if (failed === this.loadTarget.split('#')[0]) {
      this.offerReopen('页面加载失败');
    }
  }

  build() {
    Column() {
      if (this.bar?.visible) {
        if (this.immersive && this.topInset > 0) {
          Row().height(this.topInset).width('100%').backgroundColor(this.bar!.resolvedStatusColor())
        }
        this.navigation()
      }
      this.webContent()
      // 提示占用网页下方的独立区域，不遮挡页面底部的按钮。
      if (this.loadNotice) {
        Row({ space: 14 }) {
          Text(this.loadNotice).fontSize(15).fontColor('#222222')
          Button('重新打开').fontSize(15).fontWeight(FontWeight.Normal).height(44).padding(0)
            .backgroundColor(Color.Transparent).fontColor('#007AFF').onClick(() => {
            this.beginLoad(this.loadTarget, true);
            try {
              this.controller.loadUrl(this.loadTarget);
            } catch (_) {
              this.offerReopen('页面加载失败');
            }
          })
          Button('关闭提示').fontSize(15).fontWeight(FontWeight.Normal).height(44).padding(0)
            .backgroundColor(Color.Transparent).fontColor('#007AFF').onClick(() => this.clearLoadNotice())
        }.justifyContent(FlexAlign.Center).width('100%').height(52 + this.noticeInset)
        .padding({ bottom: this.noticeInset }).backgroundColor(Color.White)
        .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.BOTTOM])
      }
    }.width('100%').height('100%')
  }

  @Builder
  private webContent() {
    Web({ src: this.url, controller: this.controller })
      .onLoadIntercept((event: OnLoadInterceptEvent) => {
        const url = event.data.getRequestUrl();
        const intercepted = this.handleUrlLoad(url);
        if (!intercepted && this.showReloadButton && event.data.isMainFrame() && validHttpUrl(url) &&
          url.split('#')[0] !== this.loadTarget.split('#')[0]) this.pendingTarget = url;
        return intercepted;
      })
      .onAlert((event: OnAlertEvent) => this.showPageDialog(event.message, event.result, false))
      .onConfirm((event: OnConfirmEvent) => this.showPageDialog(event.message, event.result, true))
      .onErrorReceive((event: OnErrorReceiveEvent) => {
        if (event.error.getErrorCode() !== -3) this.mainError(event.request);
      })
      .onHttpErrorReceive((event: OnHttpErrorReceiveEvent) => {
        if (event.response.getResponseCode() >= 400) this.mainError(event.request);
      })
      .onRenderExited(() => this.offerReopen('页面已停止运行'))
      .onPageBegin((event: OnPageBeginEvent) => {
        this.beginLoad(event.url);
        // 新页面开始加载:H5 侧 JDBridge 还没就绪,重新开启 callJS 入队,
        // 收到 _jsInit 后统一补发。对应 Android JDBridgeInstaller.loadUrl -> startQueueRequest。
        this.navigationClick++;
        this.networkPlugin.onDestroy();
        this.permissionPlugin?.onDestroy();
        this.appStatePlugin?.onDestroy();
        this.systemPlugin?.onDestroy();
        this.containerPlugin?.resetDocument();
        this.bluetoothStatePlugin?.onDestroy();
        this.bridge?.startQueueRequest();
        this.lifecyclePlugin.setUrl(event.url);
      })
      .javaScriptAccess(true)
      .domStorageAccess(true)
      .fileAccess(true)
      .mixedMode(MixedMode.All)
      .javaScriptProxy({
        object: {
          // 暴露给 JS 的方法。JS 调用:window.XWebView._callNative(jsonStr)
          _callNative: (objStr: string): void => {
            this.bridge?._callNative(objStr);
          }
        },
        name: JDBridge.JS_NAME,
        methodList: ['_callNative'],
        controller: this.controller
      })
      .width('100%')
      .layoutWeight(1)
      // 仅开窗口全屏不够:ArkUI 组件默认避让安全区,需显式扩展才能顶到状态栏下。
      .expandSafeArea(
        this.immersive ? [SafeAreaType.SYSTEM] : [],
        this.immersive ? (this.bar?.visible ? [SafeAreaEdge.BOTTOM] : [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM]) : []
      )
  }
}
