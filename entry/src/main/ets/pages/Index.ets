import { webview } from '@kit.ArkWeb';
import { BusinessError } from '@kit.BasicServicesKit';
import { picker, fileUri } from '@kit.CoreFileKit';
import { display, window } from '@kit.ArkUI';
import { http } from '@kit.NetworkKit';
import { common } from '@kit.AbilityKit';

const VERSION_URL = 'https://37p8rybltiub2vleof7.traesite.cn/version.json';

interface UpdatePayload {
  id: string;
  ok: boolean;
  body: string;
  error: string;
}

class HarmonyBridge {
  private themeHandler: (theme: string) => void;
  private updateHandler: (requestId: string) => void;
  private externalHandler: (url: string) => void;

  constructor(
    themeHandler: (theme: string) => void,
    updateHandler: (requestId: string) => void,
    externalHandler: (url: string) => void
  ) {
    this.themeHandler = themeHandler;
    this.updateHandler = updateHandler;
    this.externalHandler = externalHandler;
  }

  setTheme(theme: string): void {
    this.themeHandler(theme);
  }

  // 网页源自本地 rawfile，跨域 fetch 会被拦截，这里由原生代取版本清单
  checkUpdate(requestId: string): void {
    this.updateHandler(requestId);
  }

  // WebView 内 target="_blank" 不会开新窗口，交给系统浏览器处理
  openExternal(url: string): void {
    this.externalHandler(url);
  }
}

@Entry
@Component
struct Index {
  controller: webview.WebviewController = new webview.WebviewController();
  delegate: webview.WebDownloadDelegate = new webview.WebDownloadDelegate();
  private mainWindow: window.Window | undefined = undefined;
  private safeTop: number = 0;
  private safeBottom: number = 0;
  private bridge: HarmonyBridge = new HarmonyBridge(
    (theme: string) => {
      this.applyBarTheme(theme);
    },
    (requestId: string) => {
      this.requestVersion(requestId);
    },
    (url: string) => {
      this.openInBrowser(url);
    }
  );

  // 用系统浏览器打开外链
  private openInBrowser(url: string): void {
    if (!url.startsWith('http://') && !url.startsWith('https://')) {
      return;
    }
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    if (!context) {
      return;
    }
    context.startAbility({
      action: 'ohos.want.action.viewData',
      uri: url
    }).catch((error: BusinessError) => {
      console.error(`[tizhou] openExternal failed: ${error.code}`);
    });
  }

  // 请求版本清单，结果通过 runJavaScript 回传给网页
  private requestVersion(requestId: string): void {
    const request = http.createHttp();
    request.request(
      `${VERSION_URL}?t=${Date.now()}`,
      {
        method: http.RequestMethod.GET,
        connectTimeout: 8000,
        readTimeout: 8000,
        header: { 'Cache-Control': 'no-cache' }
      },
      (err: BusinessError, data: http.HttpResponse) => {
        const ok: boolean = !err && data.responseCode === http.ResponseCode.OK;
        let body: string = '';
        if (ok) {
          body = typeof data.result === 'string' ? data.result : JSON.stringify(data.result);
        }
        const payload: UpdatePayload = {
          id: requestId,
          ok: ok,
          body: body,
          error: err ? `network ${err.code}` : `http ${data.responseCode}`
        };
        const js = `window.__tizhouUpdateResult&&window.__tizhouUpdateResult(${JSON.stringify(payload)});`;
        this.controller.runJavaScript(js).catch(() => {
          // 页面已退出时忽略
        });
        request.destroy();
      }
    );
  }

  aboutToAppear(): void {
    window.getLastWindow(getContext(this)).then((win: window.Window) => {
      this.mainWindow = win;
      this.refreshInsets(win);
    }).catch((error: BusinessError) => {
      console.error(`[tizhou] getLastWindow failed: ${error.code}`);
    });
  }

  // 读取状态栏/导航条高度，注入给网页做安全区留白
  private refreshInsets(win: window.Window): void {
    try {
      const area = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM);
      const density = display.getDefaultDisplaySync().densityPixels;
      this.safeTop = area.topRect.height / density;
      this.safeBottom = area.bottomRect.height / density;
      this.applyInsets();
    } catch (error) {
      console.error(`[tizhou] getWindowAvoidArea failed: ${JSON.stringify(error)}`);
    }
  }

  private applyInsets(): void {
    const js = `(function(){var r=document.documentElement;if(!r){return;}` +
      `r.style.setProperty('--safe-top','${this.safeTop.toFixed(1)}px');` +
      `r.style.setProperty('--safe-bottom','${this.safeBottom.toFixed(1)}px');})()`;
    try {
      this.controller.runJavaScript(js).catch(() => {
        // 页面未就绪时忽略，onPageEnd 会再同步一次
      });
    } catch (error) {
      // ignore
    }
  }

  private applyBarTheme(theme: string): void {
    const win = this.mainWindow;
    if (!win) {
      return;
    }
    const dark = theme === 'dark';
    win.setWindowSystemBarProperties({
      statusBarColor: '#00000000',
      navigationBarColor: '#00000000',
      statusBarContentColor: dark ? '#E9ECF3' : '#1A2233',
      navigationBarContentColor: dark ? '#E9ECF3' : '#1A2233'
    }).catch(() => {
      // ignore
    });
  }

  private setupDownload(): void {
    this.delegate.onBeforeDownload((item: webview.WebDownloadItem) => {
      this.saveDownload(item);
    });
    this.delegate.onDownloadFailed((item: webview.WebDownloadItem) => {
      console.error(`[tizhou] download failed: ${item.getLastErrorCode()}`);
    });
    this.delegate.onDownloadFinish((item: webview.WebDownloadItem) => {
      console.info(`[tizhou] download finished: ${item.getSuggestedFileName()}`);
    });
    try {
      this.controller.setDownloadDelegate(this.delegate);
    } catch (error) {
      const err = error as BusinessError;
      console.error(`[tizhou] setDownloadDelegate failed: ${err.code} ${err.message}`);
    }
  }

  private async saveDownload(item: webview.WebDownloadItem): Promise<void> {
    try {
      const options = new picker.DocumentSaveOptions();
      options.newFileNames = [item.getSuggestedFileName()];
      const hostContext = this.getUIContext().getHostContext();
      const documentPicker = hostContext
        ? new picker.DocumentViewPicker(hostContext)
        : new picker.DocumentViewPicker();
      const result = await documentPicker.save(options);
      if (!result || result.length === 0) {
        item.cancel();
        return;
      }
      const path = new fileUri.FileUri(result[0]).path;
      item.start(path);
    } catch (error) {
      item.cancel();
    }
  }

  onBackPress(): boolean {
    try {
      if (this.controller.accessBackward()) {
        this.controller.backward();
        return true;
      }
    } catch (error) {
      // Web 尚未就绪时直接退出应用
    }
    return false;
  }

  build() {
    Column() {
      Web({ src: $rawfile('index.html'), controller: this.controller })
        .javaScriptAccess(true)
        .domStorageAccess(true)
        .fileAccess(true)
        .imageAccess(true)
        .onlineImageAccess(true)
        .mixedMode(MixedMode.All)
        .zoomAccess(false)
        .verticalScrollBarAccess(false)
        .horizontalScrollBarAccess(false)
        .darkMode(WebDarkMode.Auto)
        .backgroundColor('#f2f4f9')
        .javaScriptProxy({
          object: this.bridge,
          name: 'tizhouHarmony',
          methodList: ['setTheme', 'checkUpdate', 'openExternal'],
          controller: this.controller
        })
        .onControllerAttached(() => {
          this.setupDownload();
        })
        .onPageEnd(() => {
          if (this.mainWindow) {
            this.refreshInsets(this.mainWindow);
          } else {
            this.applyInsets();
          }
        })
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#f2f4f9')
  }
}
