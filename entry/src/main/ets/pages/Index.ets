import { webview } from '@kit.ArkWeb';
import { BusinessError } from '@kit.BasicServicesKit';
import { picker, fileUri, fileIo } from '@kit.CoreFileKit';
import { display, window, promptAction } from '@kit.ArkUI';
import { socket, connection } from '@kit.NetworkKit';
import { wifiManager } from '@kit.ConnectivityKit';
import { vibrator } from '@kit.SensorServiceKit';
import { scanBarcode, scanCore } from '@kit.ScanKit';
import { common, ConfigurationConstant } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { util } from '@kit.ArkTS';
import { AgentServer, AgentActivitySnapshot, AgentStatusData } from '../agent/AgentServer';
import { SyncHttpServer } from '../agent/SyncServer';

// 局域网配对：与桌面版、网页端约定一致的 UDP 端口
const UDP_PORT = 47833;
const UDP_BROADCAST = '255.255.255.255';
const THEME_PREF_NAME: string = 'tizhou_ui';

// 系统返回键：问网页是否已按页面层级回退（"1" 已处理 / "0" 已到 1 级页面）
const BACK_SCRIPT: string =
  '(function(){try{return window.__tizhouBack && window.__tizhouBack() ? "1" : "0"}' +
  'catch(e){return "0"}})()';

// runJavaScript 的返回值在真机上可能带引号或其它格式（例如 "\"1\""），规范化后再判断
function isBackHandledResult(result: string): boolean {
  const normalized = result.replace(/["']/g, '').trim().toLowerCase();
  return normalized === '1' || normalized === 'true';
}

// 计算网卡广播地址：手机开热点时默认路由走蜂窝网络，255.255.255.255 可能发不到热点侧
function ipv4ToNumber(ip: string): number {
  const parts = ip.split('.');
  if (parts.length !== 4) {
    return 0;
  }
  let value = 0;
  for (let i = 0; i < 4; i++) {
    const n = Number.parseInt(parts[i], 10);
    if (Number.isNaN(n) || n < 0 || n > 255) {
      return 0;
    }
    value = value * 256 + n;
  }
  return value;
}

function numberToIpv4(value: number): string {
  const v = value >>> 0;
  return `${(v >>> 24) & 255}.${(v >>> 16) & 255}.${(v >>> 8) & 255}.${v & 255}`;
}

interface UdpOutgoing {
  address: string;
  payload: string;
}

// 备份读取结果：ok 为 true 时通过分片回传正文，canceled 表示用户取消选择
interface BackupPayload {
  ok: boolean;
  text: string;
  canceled: boolean;
  error: string;
}

// 系统扫码结果：取消或失败也要回传，页面才能给出提示
interface ScanPayload {
  ok: boolean;
  text: string;
  error: string;
}

// Agent 接口状态：网页设置页通过 window.__tizhouAgentStatus 接收
interface AgentStatusMessage {
  requestId: string;
  ok: boolean;
  enabled: boolean;
  port: number;
  token: string;
  url: string;
  error: string;
}

// Agent 活动快照：网页设置页通过 window.__tizhouAgentActivity 接收
interface AgentActivityMessage {
  requestId: string;
  ok: boolean;
  data?: AgentActivitySnapshot;
  error: string;
}

const BACKUP_CHUNK_SIZE = 262144;

class HarmonyBridge {
  private themeHandler: (theme: string) => void;
  private externalHandler: (url: string) => void;
  private vibrateHandler: (duration: number) => void;
  private saveHandler: (content: string, fileName: string) => void;
  private pickHandler: () => void;
  private scanHandler: () => void;
  private udpStartHandler: () => void;
  private udpStopHandler: () => void;
  private udpAdvertiseHandler: (payloadsJson: string) => void;
  private udpSendHandler: (address: string, payload: string) => void;
  private agentStatusHandler: (requestId: string) => void;
  private agentConfigureHandler: (requestId: string, enabled: string) => void;
  private agentResetTokenHandler: (requestId: string) => void;
  private agentActivityHandler: (requestId: string) => void;
  private lanAddressesHandler: () => string;
  private backAvailable: boolean = false;

  constructor(
    themeHandler: (theme: string) => void,
    externalHandler: (url: string) => void,
    vibrateHandler: (duration: number) => void,
    saveHandler: (content: string, fileName: string) => void,
    pickHandler: () => void,
    scanHandler: () => void,
    udpStartHandler: () => void,
    udpStopHandler: () => void,
    udpAdvertiseHandler: (payloadsJson: string) => void,
    udpSendHandler: (address: string, payload: string) => void,
    agentStatusHandler: (requestId: string) => void,
    agentConfigureHandler: (requestId: string, enabled: string) => void,
    agentResetTokenHandler: (requestId: string) => void,
    agentActivityHandler: (requestId: string) => void,
    lanAddressesHandler: () => string
  ) {
    this.themeHandler = themeHandler;
    this.externalHandler = externalHandler;
    this.vibrateHandler = vibrateHandler;
    this.saveHandler = saveHandler;
    this.pickHandler = pickHandler;
    this.scanHandler = scanHandler;
    this.udpStartHandler = udpStartHandler;
    this.udpStopHandler = udpStopHandler;
    this.udpAdvertiseHandler = udpAdvertiseHandler;
    this.udpSendHandler = udpSendHandler;
    this.agentStatusHandler = agentStatusHandler;
    this.agentConfigureHandler = agentConfigureHandler;
    this.agentResetTokenHandler = agentResetTokenHandler;
    this.agentActivityHandler = agentActivityHandler;
    this.lanAddressesHandler = lanAddressesHandler;
  }

  // 页面同步“当前页面是否有上一级”：系统返回键据此决定层级回退还是双击退出
  setBackAvailable(value: string): void {
    this.backAvailable = value === '1';
  }

  isBackAvailable(): boolean {
    return this.backAvailable;
  }

  setTheme(theme: string): void {
    this.themeHandler(theme);
  }

  // WebView 内 target="_blank" 不会开新窗口，交给系统浏览器处理
  openExternal(url: string): void {
    this.externalHandler(url);
  }

  // 答题选择时的轻触震动
  vibrate(duration?: number): void {
    this.vibrateHandler(typeof duration === 'number' ? duration : 10);
  }

  // 备份导出：WebView 的 blob 下载会得到 0 字节文件，改由原生写入
  saveBackup(content: string, fileName: string): void {
    this.saveHandler(content, fileName);
  }

  // 备份导入：WebView 的 file input 依赖系统默认行为，改由原生选择并读取文件
  pickBackup(): void {
    this.pickHandler();
  }

  // 调用系统扫码，结果通过 window.__tizhouScanResult 回传网页
  startScan(): void {
    this.scanHandler();
  }

  // 局域网配对：监听 UDP 广播
  startUdp(): void {
    this.udpStartHandler();
  }

  stopUdp(): void {
    this.udpStopHandler();
  }

  // 广播本机的配对信息（连接信息按分片循环发送）
  udpAdvertise(payloadsJson: string): void {
    this.udpAdvertiseHandler(payloadsJson);
  }

  // 向发现的设备单播应答
  udpSend(address: string, payload: string): void {
    this.udpSendHandler(address, payload);
  }

  // 本机局域网 IPv4（JSON 数组），写进连接二维码供扫码方单播回传
  getLanAddresses(): string {
    return this.lanAddressesHandler();
  }

  // 局域网 Agent 接口：查询状态、启停、重置 Token，结果通过 window.__tizhouAgentStatus 回传
  agentStatus(requestId: string): void {
    this.agentStatusHandler(requestId);
  }

  agentConfigure(requestId: string, enabled: string): void {
    this.agentConfigureHandler(requestId, enabled);
  }

  agentResetToken(requestId: string): void {
    this.agentResetTokenHandler(requestId);
  }

  // 局域网 Agent 活动快照，结果通过 window.__tizhouAgentActivity 回传
  agentActivity(requestId: string): void {
    this.agentActivityHandler(requestId);
  }
}

@Entry
@Component
struct Index {
  controller: webview.WebviewController = new webview.WebviewController();
  delegate: webview.WebDownloadDelegate = new webview.WebDownloadDelegate();
  private mainWindow: window.Window | undefined = undefined;
  private udp: socket.UDPSocket | undefined = undefined;
  private udpReady: boolean = false;
  private udpBroadcasts: string[] = [UDP_BROADCAST];
  private udpQueue: UdpOutgoing[] = [];
  private udpLocalAddresses: string[] = [];
  private udpDecoder: util.TextDecoder = util.TextDecoder.create('utf-8');
  private agent: AgentServer | undefined = undefined;
  private agentReady: boolean = false;
  private syncHttp: SyncHttpServer | undefined = undefined;
  private safeTop: number = 0;
  private safeBottom: number = 0;
  private backPending: boolean = false;
  private lastBackTime: number = 0;
  @State private scrimHeight: number = 0;
  @State private isDark: boolean = false;
  private bridge: HarmonyBridge = new HarmonyBridge(
    (theme: string) => {
      this.applyBarTheme(theme);
      this.persistTheme(theme);
    },
    (url: string) => {
      this.openInBrowser(url);
    },
    (duration: number) => {
      this.tapVibrate(duration);
    },
    (content: string, fileName: string) => {
      this.saveBackupFile(content, fileName);
    },
    () => {
      this.pickBackupFile();
    },
    () => {
      this.startScanCode();
    },
    () => {
      this.startLanUdp();
    },
    () => {
      this.releaseLanUdp();
    },
    (payloadsJson: string) => {
      this.sendLanBroadcast(payloadsJson);
    },
    (address: string, payload: string) => {
      this.sendLanUnicast(address, payload);
    },
    (requestId: string) => {
      this.reportAgentStatus(requestId);
    },
    (requestId: string, enabled: string) => {
      this.configureAgent(requestId, enabled === '1');
    },
    (requestId: string) => {
      this.resetAgentToken(requestId);
    },
    (requestId: string) => {
      this.reportAgentActivity(requestId);
    },
    () => this.lanAddressesJson()
  );

  // 局域网配对：绑定 UDP 47833，收到广播后回传网页
  private startLanUdp(): void {
    if (this.udp) {
      return;
    }
    const udp = socket.constructUDPSocketInstance();
    this.udp = udp;
    this.udpReady = false;
    udp.on('message', (value: socket.SocketMessageInfo) => {
      try {
        const text = this.udpDecoder.decodeToString(new Uint8Array(value.message));
        const address = value.remoteInfo ? value.remoteInfo.address : '';
        console.info(`[tizhou] udp recv ${text.length}B from ${address}`);
        const payload = JSON.stringify({ data: text, address: address });
        // 回调不在 UI 线程时直接 runJavaScript 可能失败，交给定时器回到主线程
        setTimeout(() => {
          this.controller
            .runJavaScript(`window.__tizhouUdpMessage && window.__tizhouUdpMessage(${payload})`)
            .catch(() => {});
        }, 0);
      } catch (error) {
        // 忽略无法解析的广播包
      }
    });
    udp.on('error', (error: BusinessError) => {
      // 端口被占用或网络切换时释放，下次操作会重新创建
      console.error(`[tizhou] udp error: ${error.code} ${error.message}`);
      this.releaseLanUdp();
    });
    udp.bind({ address: '0.0.0.0', port: UDP_PORT, family: 1 })
      .then(() => udp.setExtraOptions({ broadcast: true }))
      .then(() => {
        this.udpReady = true;
        console.info('[tizhou] udp bound on 47833');
        this.refreshLanInterfaces();
        // 补发绑定前积压的单播包（例如刚点下配对码连接）
        const queued = this.udpQueue;
        this.udpQueue = [];
        queued.forEach((item: UdpOutgoing) => {
          udp.send({
            data: item.payload,
            address: { address: item.address, port: UDP_PORT, family: 1 }
          }).catch(() => {});
        });
      })
      .catch((error: BusinessError) => {
        console.error(`[tizhou] udp bind failed: ${error.code} ${error.message}`);
        this.releaseLanUdp();
        promptAction.showToast({ message: '局域网配对启动失败，请检查网络' });
      });
  }

  // 页面每次读取都会重新扫描当前网卡：打开热点或切换 Wi-Fi 后立即拿到新的局域网 IP
  private lanAddressesJson(): string {
    this.refreshLanInterfaces();
    return JSON.stringify(this.udpLocalAddresses);
  }

  private isLoopbackOrLinkLocal(address: string): boolean {
    return address.startsWith('127.') || address.startsWith('169.254.') || address.startsWith('0.');
  }

  // 同步读取当前所有有效网络的 IPv4 与广播地址（跳过纯蜂窝网络，保留 Wi-Fi / 热点 / 有线）
  private refreshLanInterfaces(): void {
    const targets = new Set<string>();
    targets.add(UDP_BROADCAST);
    const localAddresses = new Set<string>();
    try {
      const nets = connection.getAllNetsSync();
      for (const net of nets) {
        try {
          let cellularOnly = false;
          try {
            const caps = connection.getNetCapabilitiesSync(net);
            const bearers = caps.bearerTypes;
            if (bearers && bearers.length > 0) {
              cellularOnly = true;
              for (const bearer of bearers) {
                if (bearer !== connection.NetBearType.BEARER_CELLULAR) {
                  cellularOnly = false;
                  break;
                }
              }
            }
          } catch (error) {
            // 读不到承载类型时保留该网络
          }
          if (cellularOnly) {
            continue;
          }
          const props = connection.getConnectionPropertiesSync(net);
          const iface = props.interfaceName || '';
          // 蜂窝网卡（rmnet / ccmni）的地址不能给局域网设备访问；p2p 为直连虚拟网卡
          if (iface.startsWith('rmnet') || iface.startsWith('ccmni') || iface.startsWith('p2p')) {
            continue;
          }
          for (const link of props.linkAddresses) {
            const address = link.address.address;
            const ip = ipv4ToNumber(address);
            if (!ip || this.isLoopbackOrLinkLocal(address)) {
              continue;
            }
            localAddresses.add(address);
            const prefix = link.prefixLength;
            let mask = 0;
            if (prefix > 0 && prefix < 32) {
              mask = (0xffffffff << (32 - prefix)) >>> 0;
            } else if (prefix === 32) {
              mask = 0xffffffff;
            }
            if (!mask) {
              continue;
            }
            const broadcast = ((ip & mask) | ((~mask) >>> 0)) >>> 0;
            targets.add(numberToIpv4(broadcast));
          }
        } catch (error) {
          // 单个网络读取失败不影响其他网卡
        }
      }
    } catch (error) {
      // 读取网络列表失败时只保留 255.255.255.255
    }
    // 热点 AP 不一定出现在 getAllNetsSync 中：补充读取 Wi-Fi 当前 IP（开启热点时部分机型为 AP 地址）
    try {
      const info = wifiManager.getIpInfo();
      if (info && info.ipAddress) {
        const wifiIp = numberToIpv4(info.ipAddress);
        if (wifiIp && wifiIp !== '0.0.0.0' && !this.isLoopbackOrLinkLocal(wifiIp)) {
          localAddresses.add(wifiIp);
        }
      }
    } catch (error) {
      // 未连接 Wi-Fi 或系统不提供该信息时忽略
    }
    // 华为 / 荣耀手机开启个人热点时 AP 地址固定为 192.168.43.1，但不会出现在 getAllNetsSync 中
    try {
      if (wifiManager.isHotspotActive()) {
        localAddresses.add('192.168.43.1');
        targets.add('192.168.43.255');
      }
    } catch (error) {
      // 读取热点状态失败时忽略
    }
    this.udpBroadcasts = Array.from(targets);
    this.udpLocalAddresses = Array.from(localAddresses);
    console.info(`[tizhou] lan targets: ${this.udpBroadcasts.join(',')}`);
    console.info(`[tizhou] lan local addresses: ${this.udpLocalAddresses.join(',')}`);
  }

  private releaseLanUdp(): void {
    const udp = this.udp;
    this.udp = undefined;
    this.udpReady = false;
    this.udpBroadcasts = [UDP_BROADCAST];
    this.udpQueue = [];
    if (!udp) {
      return;
    }
    try {
      udp.off('message');
      udp.off('error');
    } catch (error) {
      // ignore
    }
    try {
      udp.close().catch(() => {});
    } catch (error) {
      // ignore
    }
  }

  // 广播：一次把本轮分片全部发出去，网页侧按固定间隔重复调用
  private sendLanBroadcast(payloadsJson: string): void {
    if (!this.udp) {
      // 应用从后台回来时 socket 可能已被系统回收，收到广播请求时自动重建
      this.startLanUdp();
      return;
    }
    const udp = this.udp;
    if (!this.udpReady) {
      return;
    }
    try {
      const payloads = JSON.parse(payloadsJson) as string[];
      if (!Array.isArray(payloads)) {
        return;
      }
      payloads.forEach((payload: string) => {
        if (!payload) {
          return;
        }
        this.udpBroadcasts.forEach((target: string) => {
          udp.send({
            data: payload,
            address: { address: target, port: UDP_PORT, family: 1 }
          }).catch((error: BusinessError) => {
            console.error(`[tizhou] udp broadcast failed: ${target} ${error.code}`);
          });
        });
      });
    } catch (error) {
      // 广播失败时等待下一轮重试
    }
  }

  // 单播：把应答信息直接发给发起配对的设备
  private sendLanUnicast(address: string, payload: string): void {
    if (!address || !payload) {
      return;
    }
    const udp = this.udp;
    if (!udp || !this.udpReady) {
      // socket 尚未就绪时先排队，绑定完成后补发
      this.udpQueue.push({ address: address, payload: payload });
      if (this.udpQueue.length > 64) {
        this.udpQueue.shift();
      }
      this.startLanUdp();
      return;
    }
    udp.send({
      data: payload,
      address: { address: address, port: UDP_PORT, family: 1 }
    }).catch((error: BusinessError) => {
      console.error(`[tizhou] udp unicast failed: ${address} ${error.code}`);
    });
  }

  // 页面加载完成后再启动 Agent 接口，确保 runJavaScript 可用
  private ensureAgent(): void {
    if (this.agentReady) {
      return;
    }
    this.agentReady = true;
    // 局域网同步的网页端 HTTP 接口：独立端口 17872，和 Agent 接口（17871）互不影响
    if (!this.syncHttp) {
      const syncHttp = new SyncHttpServer((script: string) => this.runPageScript(script));
      this.syncHttp = syncHttp;
      syncHttp.start().catch((error: BusinessError) => {
        console.error(`[tizhou] sync http init failed: ${error.code}`);
      });
    }
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    if (!context) {
      return;
    }
    const agent = new AgentServer(
      context,
      (script: string) => this.runPageScript(script)
    );
    this.agent = agent;
    agent.initialize().catch((error: BusinessError) => {
      console.error(`[tizhou] agent init failed: ${error.code}`);
    });
  }

  // TCP 回调不在 UI 线程，runJavaScript 交给定时器回到主线程执行
  private runPageScript(script: string): Promise<string> {
    return new Promise<string>((resolve, reject) => {
      setTimeout(() => {
        this.controller.runJavaScript(script)
          .then((result: string) => {
            resolve(result);
          })
          .catch((error: BusinessError) => {
            reject(error);
          });
      }, 0);
    });
  }

  private emptyAgentStatus(error: string): AgentStatusData {
    const status: AgentStatusData = {
      enabled: false,
      port: 0,
      token: '',
      url: '',
      error: error
    };
    return status;
  }

  private reportAgentStatus(requestId: string): void {
    const agent = this.agent;
    if (!agent) {
      this.deliverAgentStatus(requestId, this.emptyAgentStatus('Agent 接口未初始化'));
      return;
    }
    agent.getStatus()
      .then((status: AgentStatusData) => {
        this.deliverAgentStatus(requestId, status);
      })
      .catch((error: BusinessError) => {
        this.deliverAgentStatus(requestId, this.emptyAgentStatus('读取接口状态失败'));
      });
  }

  private configureAgent(requestId: string, enabled: boolean): void {
    const agent = this.agent;
    if (!agent) {
      this.deliverAgentStatus(requestId, this.emptyAgentStatus('Agent 接口未初始化'));
      return;
    }
    agent.setEnabled(enabled)
      .then((status: AgentStatusData) => {
        this.deliverAgentStatus(requestId, status);
      })
      .catch((error: BusinessError) => {
        this.deliverAgentStatus(requestId, this.emptyAgentStatus('切换接口状态失败'));
      });
  }

  private resetAgentToken(requestId: string): void {
    const agent = this.agent;
    if (!agent) {
      this.deliverAgentStatus(requestId, this.emptyAgentStatus('Agent 接口未初始化'));
      return;
    }
    agent.resetToken()
      .then((status: AgentStatusData) => {
        this.deliverAgentStatus(requestId, status);
      })
      .catch((error: BusinessError) => {
        this.deliverAgentStatus(requestId, this.emptyAgentStatus('重置 Token 失败'));
      });
  }

  private deliverAgentStatus(requestId: string, status: AgentStatusData): void {
    const payload: AgentStatusMessage = {
      requestId: requestId,
      ok: status.error.length === 0,
      enabled: status.enabled,
      port: status.port,
      token: status.token,
      url: status.url,
      error: status.error
    };
    const script =
      `window.__tizhouAgentStatus&&window.__tizhouAgentStatus(${JSON.stringify(payload)});`;
    setTimeout(() => {
      this.controller.runJavaScript(script).catch(() => {
        // 页面已退出时忽略
      });
    }, 0);
  }

  private reportAgentActivity(requestId: string): void {
    const agent = this.agent;
    if (!agent) {
      this.deliverAgentActivity(requestId, undefined, 'Agent 接口未初始化');
      return;
    }
    const snapshot = agent.getActivity(200);
    this.deliverAgentActivity(requestId, snapshot, '');
  }

  private deliverAgentActivity(
    requestId: string,
    snapshot: AgentActivitySnapshot | undefined,
    error: string
  ): void {
    const payload: AgentActivityMessage = {
      requestId: requestId,
      ok: snapshot !== undefined,
      error: error
    };
    if (snapshot !== undefined) {
      payload.data = snapshot;
    }
    const script =
      `window.__tizhouAgentActivity&&window.__tizhouAgentActivity(${JSON.stringify(payload)});`;
    setTimeout(() => {
      this.controller.runJavaScript(script).catch(() => {
        // 页面已退出时忽略
      });
    }, 0);
  }

  // 系统扫码：用于同步时扫描另一台设备的连接二维码
  private startScanCode(): void {
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    if (!context) {
      return;
    }
    scanBarcode.startScanForResult(context, {
      scanTypes: [scanCore.ScanType.ALL],
      enableMultiMode: false,
      enableAlbum: false
    })
      .then((result: scanBarcode.ScanResult) => {
        const payload: ScanPayload = {
          ok: true,
          text: result.originalValue ?? '',
          error: ''
        };
        const value = JSON.stringify(payload);
        this.controller
          .runJavaScript(`window.__tizhouScanResult && window.__tizhouScanResult(${value})`)
          .catch(() => {});
      })
      .catch(() => {
        const payload: ScanPayload = {
          ok: false,
          text: '',
          error: '扫码已取消或失败，可以改用粘贴连接码'
        };
        const value = JSON.stringify(payload);
        this.controller
          .runJavaScript(`window.__tizhouScanResult && window.__tizhouScanResult(${value})`)
          .catch(() => {});
      });
  }

  // 备份导出：先让用户选保存位置，再由原生写入 JSON 内容，避免 WebView blob 下载产生空文件
  private async saveBackupFile(content: string, fileName: string): Promise<void> {
    try {
      const options = new picker.DocumentSaveOptions();
      options.newFileNames = [fileName];
      const hostContext = this.getUIContext().getHostContext();
      const documentPicker = hostContext
        ? new picker.DocumentViewPicker(hostContext)
        : new picker.DocumentViewPicker();
      const uris = await documentPicker.save(options);
      if (!uris || uris.length === 0) {
        return;
      }
      const file = fileIo.openSync(
        uris[0],
        fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC
      );
      try {
        fileIo.writeSync(file.fd, content);
      } finally {
        fileIo.closeSync(file);
      }
      promptAction.showToast({ message: '备份已保存' });
    } catch (error) {
      promptAction.showToast({ message: '备份保存失败，请重试' });
    }
  }

  // 备份导入：原生拉起系统文件选择器，读取 JSON 后分片回传给网页
  private async pickBackupFile(): Promise<void> {
    try {
      const options = new picker.DocumentSelectOptions();
      options.maxSelectNumber = 1;
      options.fileSuffixFilters = ['.json'];
      const hostContext = this.getUIContext().getHostContext();
      const documentPicker = hostContext
        ? new picker.DocumentViewPicker(hostContext)
        : new picker.DocumentViewPicker();
      const uris = await documentPicker.select(options);
      if (!uris || uris.length === 0) {
        await this.deliverBackup({
          ok: false,
          text: '',
          canceled: true,
          error: ''
        });
        return;
      }
      const path = new fileUri.FileUri(uris[0]).path;
      const text = fileIo.readTextSync(path);
      await this.deliverBackup({
        ok: true,
        text: text,
        canceled: false,
        error: ''
      });
    } catch (error) {
      await this.deliverBackup({
        ok: false,
        text: '',
        canceled: false,
        error: '读取备份文件失败，请重试'
      });
    }
  }

  // 备份正文可能较大，按分片注入，避免单次脚本过长
  private async deliverBackup(payload: BackupPayload): Promise<void> {
    if (!payload.ok) {
      await this.runBackupScript(
        `window.__tizhouBackupText&&window.__tizhouBackupText(${JSON.stringify(payload)});`
      );
      return;
    }
    await this.runBackupScript('window.__tizhouBackupStart&&window.__tizhouBackupStart();');
    const total = payload.text.length;
    for (let offset = 0; offset < total; offset += BACKUP_CHUNK_SIZE) {
      const chunk = payload.text.slice(offset, offset + BACKUP_CHUNK_SIZE);
      await this.runBackupScript(
        `window.__tizhouBackupChunk&&window.__tizhouBackupChunk(${JSON.stringify(chunk)});`
      );
    }
    const done: BackupPayload = {
      ok: true,
      text: '',
      canceled: false,
      error: ''
    };
    await this.runBackupScript(
      `window.__tizhouBackupText&&window.__tizhouBackupText(${JSON.stringify(done)});`
    );
  }

  private async runBackupScript(script: string): Promise<void> {
    try {
      await this.controller.runJavaScript(script);
    } catch (error) {
      // 页面已退出时忽略
    }
  }

  // 轻触震动：答题选择时的轻微反馈，失败时静默忽略
  private tapVibrate(duration: number): void {
    try {
      vibrator.startVibration(
        { type: 'time', duration: Math.max(5, Math.min(duration, 30)) },
        { id: 0, usage: 'touch' }
      ).catch(() => {});
    } catch (err) {
      // 设备不支持震动时忽略
    }
  }

  // 用系统浏览器 / 应用市场打开外链
  private openInBrowser(url: string): void {
    const allowed =
      url.startsWith('http://') ||
      url.startsWith('https://') ||
      url.startsWith('store://') ||
      url.startsWith('appmarket://') ||
      url.startsWith('hiapp://') ||
      url.startsWith('agmarket://');
    if (!allowed) {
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

  aboutToDisappear(): void {
    this.releaseLanUdp();
    const agent = this.agent;
    this.agent = undefined;
    this.agentReady = false;
    if (agent) {
      agent.stop().catch((error: BusinessError) => {
        console.error(`[tizhou] agent stop failed: ${error.code}`);
      });
    }
  }

  aboutToAppear(): void {
    this.isDark = this.loadInitialTheme();
    window.getLastWindow(getContext(this)).then((win: window.Window) => {
      this.mainWindow = win;
      this.applyBarTheme(this.isDark ? 'dark' : 'light');
      this.refreshInsets(win);
      // 折叠屏展开/折叠、旋转时状态栏高度会变化，需要重新注入安全区
      try {
        win.on('avoidAreaChange', () => {
          this.refreshInsets(win);
        });
      } catch (error) {
        console.error(`[tizhou] avoidAreaChange listen failed`);
      }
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
      this.scrimHeight = this.safeTop;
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
    const dark = theme === 'dark';
    this.isDark = dark;
    if (!win) {
      return;
    }
    win.setWindowSystemBarProperties({
      statusBarColor: '#00000000',
      navigationBarColor: '#00000000',
      statusBarContentColor: dark ? '#E9ECF3' : '#1A2233',
      navigationBarContentColor: dark ? '#E9ECF3' : '#1A2233'
    }).catch(() => {
      // ignore
    });
  }

  private loadInitialTheme(): boolean {
    try {
      const store = preferences.getPreferencesSync(getContext(this), { name: THEME_PREF_NAME });
      const saved = store.getSync('theme', '');
      if (saved === 'dark') {
        return true;
      }
      if (saved === 'light') {
        return false;
      }
    } catch (error) {
      // ignore
    }
    try {
      const context = getContext(this) as common.UIAbilityContext;
      return context.config.colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
    } catch (error) {
      return false;
    }
  }

  private persistTheme(theme: string): void {
    try {
      const store = preferences.getPreferencesSync(getContext(this), { name: THEME_PREF_NAME });
      store.putSync('theme', theme);
      store.flush().catch(() => {
        // ignore
      });
    } catch (error) {
      // ignore
    }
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

  // 系统返回键：网页通过 setBackAvailable 把“当前页面是否有上一级”同步给原生。
  // 有上一级时直接让网页按层级回退（不看 runJavaScript 返回值），否则走双击退出。
  onBackPress(): boolean {
    if (this.bridge.isBackAvailable()) {
      this.lastBackTime = 0;
      try {
        this.controller
          .runJavaScript('window.__tizhouBack && window.__tizhouBack()')
          .catch(() => {
            // 页面已退出时忽略
          });
      } catch (error) {
        // WebView 未就绪时忽略，等待下一次返回键
      }
      return true;
    }
    if (this.backPending) {
      return true;
    }
    // 兜底：原生标记尚未同步时，仍用脚本返回值判断（兼容旧页面）。
    // 真机返回值可能带引号（例如 "\"1\""），规范化后再比较。
    this.backPending = true;
    try {
      this.controller.runJavaScript(BACK_SCRIPT)
        .then((result: string) => {
          this.backPending = false;
          if (isBackHandledResult(result)) {
            this.lastBackTime = 0;
            return;
          }
          this.handleRootBack();
        })
        .catch(() => {
          // WebView 未就绪或脚本执行失败：按 1 级页面处理，避免返回键被吞掉
          this.backPending = false;
          this.handleRootBack();
        });
    } catch (error) {
      this.backPending = false;
      this.handleRootBack();
    }
    return true;
  }

  // 1 级页面：2 秒内再按一次返回键才退出应用
  private handleRootBack(): void {
    const now = Date.now();
    if (this.lastBackTime > 0 && now - this.lastBackTime < 2000) {
      this.lastBackTime = 0;
      try {
        const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
        if (context) {
          context.terminateSelf().catch((error: BusinessError) => {
            console.error(`[tizhou] terminateSelf failed: ${error.code}`);
          });
        }
      } catch (error) {
        console.error('[tizhou] terminateSelf failed');
      }
      return;
    }
    this.lastBackTime = now;
    promptAction.showToast({ message: '再按一次返回退出题舟' });
  }

  build() {
    Stack({ alignContent: Alignment.Top }) {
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
            .backgroundColor(this.isDark ? '#0d0f14' : '#f2f4f9')
            .javaScriptProxy({
              object: this.bridge,
              name: 'tizhouHarmony',
              methodList: ['setTheme', 'openExternal', 'vibrate', 'saveBackup', 'pickBackup',
                'startScan', 'startUdp', 'stopUdp', 'udpAdvertise', 'udpSend', 'getLanAddresses',
                'agentStatus', 'agentConfigure', 'agentResetToken', 'agentActivity', 'setBackAvailable'],
              controller: this.controller
            })
            .onControllerAttached(() => {
              this.setupDownload();
            })
            .onPageEnd(() => {
              this.ensureAgent();
              if (this.mainWindow) {
                this.refreshInsets(this.mainWindow);
              } else {
                this.applyInsets();
              }
            })
        }
        .width('100%')
        .height('100%')
        .backgroundColor(this.isDark ? '#0d0f14' : '#f2f4f9')


        // 状态栏毛玻璃兜底：只做背景模糊，不叠加任何底色
        if (this.scrimHeight > 0) {
          Column()
            .width('100%')
            .height(this.scrimHeight + 6)
            .backdropBlur(24)
            .hitTestBehavior(HitTestMode.Transparent)
        }
    }
    .width('100%')
    .height('100%')
  }
}
