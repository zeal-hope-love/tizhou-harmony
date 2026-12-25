import { socket, connection } from '@kit.NetworkKit';
import { wifiManager } from '@kit.ConnectivityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { util } from '@kit.ArkTS';
import { preferences } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';

const AGENT_PREF_NAME: string = 'tizhou_agent';
const AGENT_DEFAULT_PORT: number = 17871;
const AGENT_PORT_TRIES: number = 5;
const AGENT_BODY_LIMIT: number = 16 * 1024 * 1024;
const AGENT_CHUNK_SIZE: number = 262144;
const AGENT_ACTIVITY_WINDOW_MS: number = 120000;
const AGENT_ACTIVITY_MAX_EVENTS: number = 300;
const AGENT_ACTIVITY_MAX_AGENTS: number = 30;

export interface AgentStatusData {
  enabled: boolean;
  port: number;
  token: string;
  url: string;
  error: string;
}

export interface AgentActivityEvent {
  id: string;
  at: number;
  agentKey: string;
  agent: string;
  model?: string;
  method: string;
  path: string;
  action: string;
  ok: boolean;
  status: number;
  durationMs: number;
}

export interface AgentActivityAgent {
  key: string;
  name: string;
  userAgent?: string;
  model?: string;
  firstAt: number;
  lastAt: number;
  total: number;
  okCount: number;
  failCount: number;
  lastAction: string;
  online: boolean;
}

export interface AgentActivitySnapshot {
  supported: boolean;
  agents: AgentActivityAgent[];
  events: AgentActivityEvent[];
  activeCount: number;
  windowMs: number;
}

interface AgentActivityContext {
  request: ParsedRequest;
  path: string;
  startedAt: number;
}

interface ParsedRequest {
  method: string;
  path: string;
  query: string;
  headers: Map<string, string>;
  body: string;
}

interface QuestionsMeta {
  bankId: string;
  limit: number;
  offset: number;
}

interface DeleteMeta {
  bankId: string;
}

interface FolderNameMeta {
  name: string;
  parentId?: string;
}

interface FolderIdMeta {
  id: string;
}

interface FolderRenameMeta {
  id: string;
  name: string;
}

interface BankFolderMeta {
  bankId: string;
  folderId: string;
}

interface HistoryMeta {
  limit: number;
  offset: number;
  bankId: string;
  questionId: string;
  wrongOnly: boolean;
}

interface PracticeRecordsMeta {
  limit: number;
  offset: number;
  bankId: string;
  mode: string;
}

interface PracticeRecordIdMeta {
  id: string;
}

interface QuestionItemMeta {
  bankId: string;
  questionId: string;
}

interface QuestionDeleteMeta {
  bankId: string;
  ids: string[];
}

interface QuestionDeleteBody {
  ids?: string[];
}

interface FolderMoveMeta {
  id: string;
  parentId: string;
}

interface PingPayload {
  ok: boolean;
  app: string;
  name: string;
  platform: string;
  protocol: number;
  port: number;
}

interface RunOutcome {
  ok: boolean;
  data: string;
}

function decodeUtf8(bytes: Uint8Array): string {
  const decoder = util.TextDecoder.create('utf-8');
  return decoder.decodeToString(bytes);
}

function byteLength(text: string): number {
  if (!text) {
    return 0;
  }
  const encoder = new util.TextEncoder();
  return encoder.encodeInto(text).length;
}

function concatBytes(a: Uint8Array, b: Uint8Array): Uint8Array {
  const out = new Uint8Array(a.byteLength + b.byteLength);
  for (let i = 0; i < a.byteLength; i++) {
    out[i] = a[i];
  }
  for (let i = 0; i < b.byteLength; i++) {
    out[a.byteLength + i] = b[i];
  }
  return out;
}

function sliceBytes(bytes: Uint8Array, start: number, end: number): Uint8Array {
  if (end <= start) {
    return new Uint8Array(0);
  }
  const out = new Uint8Array(end - start);
  for (let i = start; i < end; i++) {
    out[i - start] = bytes[i];
  }
  return out;
}

function findHeaderEnd(bytes: Uint8Array): number {
  const length = bytes.byteLength;
  if (length < 4) {
    return -1;
  }
  for (let i = 0; i <= length - 4; i++) {
    if (bytes[i] === 13 && bytes[i + 1] === 10 && bytes[i + 2] === 13 && bytes[i + 3] === 10) {
      return i;
    }
  }
  return -1;
}

function emptyRequest(): ParsedRequest {
  const request: ParsedRequest = {
    method: '',
    path: '',
    query: '',
    headers: new Map<string, string>(),
    body: ''
  };
  return request;
}

// 返回 undefined 表示报文还没收完；method 为空表示格式不合法
function parseRequest(bytes: Uint8Array): ParsedRequest | undefined {
  const headerEnd = findHeaderEnd(bytes);
  if (headerEnd < 0) {
    return undefined;
  }
  const headerText = decodeUtf8(sliceBytes(bytes, 0, headerEnd));
  const lines = headerText.split('\r\n');
  if (lines.length === 0) {
    return emptyRequest();
  }
  const requestLine = lines[0].split(' ');
  if (requestLine.length < 3) {
    return emptyRequest();
  }
  const headers = new Map<string, string>();
  let contentLength = 0;
  for (let i = 1; i < lines.length; i++) {
    const line = lines[i];
    const index = line.indexOf(':');
    if (index <= 0) {
      continue;
    }
    const name = line.slice(0, index).trim().toLowerCase();
    const value = line.slice(index + 1).trim();
    headers.set(name, value);
    if (name === 'content-length') {
      const parsed = Number.parseInt(value, 10);
      contentLength = Number.isNaN(parsed) ? 0 : parsed;
    }
  }
  const total = headerEnd + 4 + contentLength;
  if (bytes.byteLength < total) {
    return undefined;
  }
  let rawPath = requestLine[1];
  let query = '';
  const queryIndex = rawPath.indexOf('?');
  if (queryIndex >= 0) {
    query = rawPath.slice(queryIndex + 1);
    rawPath = rawPath.slice(0, queryIndex);
  }
  const body = contentLength > 0 ? decodeUtf8(sliceBytes(bytes, headerEnd + 4, total)) : '';
  const request: ParsedRequest = {
    method: requestLine[0].toUpperCase(),
    path: rawPath,
    query: query,
    headers: headers,
    body: body
  };
  return request;
}

function normalizePath(path: string): string {
  let value = path;
  while (value.length > 1 && value.endsWith('/')) {
    value = value.slice(0, value.length - 1);
  }
  return value.length ? value : '/';
}

function hasSinglePathSegment(path: string, prefix: string, suffix: string): boolean {
  if (path.length <= prefix.length + suffix.length) {
    return false;
  }
  if (path.indexOf(prefix) !== 0) {
    return false;
  }
  if (suffix.length > 0 && !path.endsWith(suffix)) {
    return false;
  }
  const middle = path.slice(prefix.length, path.length - suffix.length);
  return middle.length > 0 && middle.indexOf('/') < 0;
}

export function describeAgentAction(method: string, path: string): string {
  const m = method.toUpperCase();
  const p = path;
  const segments = p.split('/');
  if (p === '/api/agent/ping') {
    return '确认连接';
  }
  if (p === '/api/agent/help') {
    return '查看接口说明';
  }
  if (p === '/api/agent/banks') {
    return m === 'GET' ? '查看题库列表' : `${m} ${p}`;
  }
  if (p === '/api/agent/import') {
    return m === 'POST' ? '写入题库' : `${m} ${p}`;
  }
  if (p === '/api/agent/current') {
    return '查看当前题目';
  }
  if (p === '/api/agent/records' || p === '/api/agent/history' || p === '/api/agent/progress') {
    return '查看答题记录';
  }
  if (p === '/api/agent/practice-records') {
    return m === 'GET' ? '查看练习记录' : `${m} ${p}`;
  }
  if (hasSinglePathSegment(p, '/api/agent/practice-records/', '/wrong-replay')) {
    return '错题重练';
  }
  if (hasSinglePathSegment(p, '/api/agent/practice-records/', '')) {
    if (m === 'GET') {
      return '查看练习记录详情';
    }
    if (m === 'DELETE') {
      return '删除练习记录';
    }
  }
  if (hasSinglePathSegment(p, '/api/agent/banks/', '/questions')) {
    if (m === 'GET') {
      return '读取题目';
    }
    if (m === 'POST') {
      return '添加题目';
    }
    return `${m} ${p}`;
  }
  if (
    segments.length === 7 &&
    segments[1] === 'api' &&
    segments[2] === 'agent' &&
    segments[3] === 'banks' &&
    segments[5] === 'questions' &&
    segments[6] === 'delete' &&
    m === 'POST'
  ) {
    return '批量删除题目';
  }
  if (
    segments.length === 7 &&
    segments[1] === 'api' &&
    segments[2] === 'agent' &&
    segments[3] === 'banks' &&
    segments[5] === 'questions' &&
    segments[4].length > 0 &&
    segments[6].length > 0 &&
    segments[6] !== 'delete'
  ) {
    if (m === 'PATCH') {
      return '修改题目';
    }
    if (m === 'DELETE') {
      return '删除题目';
    }
  }
  if (hasSinglePathSegment(p, '/api/agent/banks/', '/folder')) {
    return '移动题库到文件夹';
  }
  if (hasSinglePathSegment(p, '/api/agent/banks/', '') && m === 'DELETE') {
    return '删除题库';
  }
  if (p === '/api/agent/folders') {
    if (m === 'GET') {
      return '查看文件夹';
    }
    if (m === 'POST') {
      return '新建文件夹';
    }
  }
  if (hasSinglePathSegment(p, '/api/agent/folders/', '/move')) {
    return '移动文件夹';
  }
  if (hasSinglePathSegment(p, '/api/agent/folders/', '')) {
    if (m === 'PATCH') {
      return '重命名文件夹';
    }
    if (m === 'DELETE') {
      return '删除文件夹';
    }
  }
  return `${m} ${p}`;
}

function queryValue(query: string, key: string): string {
  const parts = query.split('&');
  for (const part of parts) {
    const index = part.indexOf('=');
    if (index <= 0) {
      continue;
    }
    if (part.slice(0, index) === key) {
      return part.slice(index + 1);
    }
  }
  return '';
}

function statusText(status: number): string {
  if (status === 200) {
    return 'OK';
  }
  if (status === 204) {
    return 'No Content';
  }
  if (status === 400) {
    return 'Bad Request';
  }
  if (status === 401) {
    return 'Unauthorized';
  }
  if (status === 404) {
    return 'Not Found';
  }
  if (status === 405) {
    return 'Method Not Allowed';
  }
  if (status === 413) {
    return 'Payload Too Large';
  }
  return 'Error';
}

function isPrivateIpv4(address: string): boolean {
  if (address.startsWith('192.168.')) {
    return true;
  }
  if (address.startsWith('10.')) {
    return true;
  }
  if (address.startsWith('172.')) {
    const parts = address.split('.');
    if (parts.length === 4) {
      const second = Number.parseInt(parts[1], 10);
      return second >= 16 && second <= 31;
    }
  }
  return false;
}

export class AgentServer {
  private context: common.UIAbilityContext;
  private runScript: (script: string) => Promise<string>;
  private server: socket.TCPSocketServer | undefined = undefined;
  private port: number = 0;
  private token: string = '';
  private enabled: boolean = true;
  private lastError: string = '';
  private activityAgents: Map<string, AgentActivityAgent> = new Map<string, AgentActivityAgent>();
  private activityEvents: AgentActivityEvent[] = [];
  private activityContexts: Map<socket.TCPSocketConnection, AgentActivityContext> =
    new Map<socket.TCPSocketConnection, AgentActivityContext>();

  constructor(context: common.UIAbilityContext, runScript: (script: string) => Promise<string>) {
    this.context = context;
    this.runScript = runScript;
  }

  async initialize(): Promise<void> {
    try {
      const store = await preferences.getPreferences(this.context, AGENT_PREF_NAME);
      const savedToken = store.getSync('token', '');
      this.token = typeof savedToken === 'string' ? savedToken : '';
      if (!this.token) {
        this.token = util.generateRandomUUID(false);
        store.putSync('token', this.token);
      }
      const savedEnabled = store.getSync('enabled', true);
      this.enabled = typeof savedEnabled === 'boolean' ? savedEnabled : true;
      await store.flush();
    } catch (error) {
      this.lastError = '读取 Agent 配置失败';
      return;
    }
    if (this.enabled) {
      await this.start();
    }
  }

  async start(): Promise<AgentStatusData> {
    if (this.server) {
      return await this.getStatus();
    }
    this.lastError = '';
    for (let i = 0; i < AGENT_PORT_TRIES; i++) {
      const candidate = AGENT_DEFAULT_PORT + i;
      const next = socket.constructTCPSocketServerInstance();
      const address: socket.NetAddress = {
        address: '0.0.0.0',
        port: candidate,
        family: 1
      };
      try {
        await next.listen(address);
        this.server = next;
        this.port = candidate;
        next.on('connect', (client: socket.TCPSocketConnection) => {
          this.handleConnection(client);
        });
        next.on('error', (error: BusinessError) => {
          this.lastError = `网络错误 ${error.code}`;
        });
        console.info(`[tizhou] agent server listening on ${candidate}`);
        return await this.getStatus();
      } catch (error) {
        try {
          await next.close();
        } catch (closeError) {
          // ignore
        }
      }
    }
    this.server = undefined;
    this.port = 0;
    if (!this.lastError) {
      this.lastError = '局域网接口启动失败，请确认网络已连接';
    }
    return await this.getStatus();
  }

  async stop(): Promise<AgentStatusData> {
    const current = this.server;
    this.server = undefined;
    this.port = 0;
    this.lastError = '';
    if (current) {
      try {
        current.off('connect');
      } catch (error) {
        // ignore
      }
      try {
        await current.close();
      } catch (error) {
        // ignore
      }
    }
    return await this.getStatus();
  }

  async setEnabled(enabled: boolean): Promise<AgentStatusData> {
    this.enabled = enabled;
    await this.persist();
    if (enabled) {
      return await this.start();
    }
    return await this.stop();
  }

  async resetToken(): Promise<AgentStatusData> {
    this.token = util.generateRandomUUID(false);
    await this.persist();
    return await this.getStatus();
  }

  async getStatus(): Promise<AgentStatusData> {
    const ip = await this.localIp();
    const running = this.server !== undefined;
    const url = running && ip ? `http://${ip}:${this.port}/api/agent` : '';
    const status: AgentStatusData = {
      enabled: running,
      port: this.port,
      token: this.token,
      url: url,
      error: this.lastError
    };
    return status;
  }

  getActivity(limit: number = 200): AgentActivitySnapshot {
    const now = Date.now();
    let max = Math.floor(limit);
    if (!Number.isFinite(max)) {
      max = 200;
    }
    if (max < 0) {
      max = 0;
    }
    if (max > AGENT_ACTIVITY_MAX_EVENTS) {
      max = AGENT_ACTIVITY_MAX_EVENTS;
    }
    const agents: AgentActivityAgent[] = [];
    this.activityAgents.forEach((item: AgentActivityAgent) => {
      const copy: AgentActivityAgent = {
        key: item.key,
        name: item.name,
        firstAt: item.firstAt,
        lastAt: item.lastAt,
        total: item.total,
        okCount: item.okCount,
        failCount: item.failCount,
        lastAction: item.lastAction,
        online: now - item.lastAt <= AGENT_ACTIVITY_WINDOW_MS
      };
      if (item.userAgent) {
        copy.userAgent = item.userAgent;
      }
      if (item.model) {
        copy.model = item.model;
      }
      agents.push(copy);
    });
    agents.sort((a: AgentActivityAgent, b: AgentActivityAgent) => b.lastAt - a.lastAt);
    let events: AgentActivityEvent[] = [];
    if (max > 0) {
      const start = Math.max(0, this.activityEvents.length - max);
      events = this.activityEvents.slice(start).reverse();
    }
    let activeCount = 0;
    for (let i = 0; i < agents.length; i++) {
      if (agents[i].online) {
        activeCount += 1;
      }
    }
    const snapshot: AgentActivitySnapshot = {
      supported: true,
      agents: agents,
      events: events,
      activeCount: activeCount,
      windowMs: AGENT_ACTIVITY_WINDOW_MS
    };
    return snapshot;
  }

  clearActivity(): AgentActivitySnapshot {
    this.activityAgents.clear();
    this.activityEvents = [];
    return this.getActivity(0);
  }

  private async persist(): Promise<void> {
    try {
      const store = await preferences.getPreferences(this.context, AGENT_PREF_NAME);
      store.putSync('token', this.token);
      store.putSync('enabled', this.enabled);
      await store.flush();
    } catch (error) {
      // 持久化失败不影响本次运行
    }
  }

  private async localIp(): Promise<string> {
    let fallback = '';
    try {
      const nets = await connection.getAllNets();
      for (const net of nets) {
        try {
          // 只使用 Wi-Fi / 以太网地址，避免把蜂窝网 IP 暴露给电脑
          const caps = await connection.getNetCapabilities(net);
          const wifi = caps.bearerTypes.indexOf(connection.NetBearType.BEARER_WIFI) >= 0;
          const ethernet = caps.bearerTypes.indexOf(connection.NetBearType.BEARER_ETHERNET) >= 0;
          if (!wifi && !ethernet) {
            continue;
          }
          const props = await connection.getConnectionProperties(net);
          for (const link of props.linkAddresses) {
            const address = link.address.address;
            const family = link.address.family;
            const isIpv4 = family === 1 || (family !== 2 && address.indexOf('.') > 0);
            if (!isIpv4 || address.startsWith('127.') || address === '0.0.0.0') {
              continue;
            }
            if (isPrivateIpv4(address)) {
              return address;
            }
            if (!fallback) {
              fallback = address;
            }
          }
        } catch (error) {
          // 单个网络读取失败不影响其他网卡
        }
      }
    } catch (error) {
      // 网络列表读取失败时返回空地址
    }
    if (!fallback) {
      // 开热点时系统不会把热点网卡暴露给应用，按 HarmonyOS 热点默认网关兜底
      try {
        if (wifiManager.isHotspotActive()) {
          console.info('[tizhou] hotspot active, fallback ip 192.168.43.1');
          return '192.168.43.1';
        }
      } catch (error) {
        // 权限缺失或接口不支持时保持空地址
      }
    }
    return fallback;
  }

  private handleConnection(client: socket.TCPSocketConnection): void {
    let buffer = new Uint8Array(0);
    let busy = false;
    client.on('error', (error: BusinessError) => {
      console.error(`[tizhou] agent client error: ${error.code}`);
    });
    client.on('close', () => {
      buffer = new Uint8Array(0);
    });
    client.on('message', (info: socket.SocketMessageInfo) => {
      if (busy) {
        return;
      }
      buffer = concatBytes(buffer, new Uint8Array(info.message));
      if (buffer.byteLength > AGENT_BODY_LIMIT + 65536) {
        busy = true;
        this.respond(client, 413, '{"ok":false,"error":"请求体过大"}');
        return;
      }
      const request = parseRequest(buffer);
      if (!request) {
        return;
      }
      busy = true;
      this.process(client, request).catch((error: BusinessError) => {
        this.respond(client, 500, '{"ok":false,"error":"服务端处理失败"}');
      });
    });
  }

  private async process(client: socket.TCPSocketConnection, request: ParsedRequest): Promise<void> {
    if (!request.method) {
      this.respond(client, 400, '{"ok":false,"error":"请求格式不正确"}');
      return;
    }
    if (request.method === 'OPTIONS') {
      this.respond(client, 204, '');
      return;
    }
    const path = normalizePath(request.path);
    this.activityContexts.set(client, {
      request: request,
      path: path,
      startedAt: Date.now()
    });
    if (!this.authenticated(request.headers)) {
      this.respond(
        client,
        401,
        '{"ok":false,"error":"Token 不正确，请在题舟「设置 → Agent 接口」里查看或重置"}'
      );
      return;
    }
    if (request.body.length > AGENT_BODY_LIMIT) {
      this.respond(client, 413, '{"ok":false,"error":"请求体过大"}');
      return;
    }

    if (request.method === 'GET' && path === '/api/agent/ping') {
      const payload: PingPayload = {
        ok: true,
        app: 'tizhou',
        name: '题舟',
        platform: 'harmony',
        protocol: 1,
        port: this.port
      };
      this.respond(client, 200, JSON.stringify(payload));
      return;
    }

    if (request.method === 'GET' && path === '/api/agent/help') {
      await this.relay(client, 'help.get', '{}', '');
      return;
    }

    if (request.method === 'GET' && path === '/api/agent/banks') {
      await this.relay(client, 'banks.list', '{}', '');
      return;
    }

    if (request.method === 'GET' && path === '/api/agent/current') {
      await this.relay(client, 'practice.current', '{}', '');
      return;
    }

    if (request.method === 'GET' && path === '/api/agent/progress') {
      await this.relay(client, 'progress.list', '{}', '');
      return;
    }

    if (request.method === 'GET' && (path === '/api/agent/history' || path === '/api/agent/records')) {
      const limitRaw = Number.parseInt(queryValue(request.query, 'limit'), 10);
      const offsetRaw = Number.parseInt(queryValue(request.query, 'offset'), 10);
      let limit = Number.isNaN(limitRaw) ? 200 : limitRaw;
      if (limit < 1) {
        limit = 1;
      }
      if (limit > 2000) {
        limit = 2000;
      }
      let offset = Number.isNaN(offsetRaw) ? 0 : offsetRaw;
      if (offset < 0) {
        offset = 0;
      }
      const wrongRaw = queryValue(request.query, 'wrong');
      const historyMeta: HistoryMeta = {
        limit: limit,
        offset: offset,
        bankId: queryValue(request.query, 'bankId'),
        questionId: queryValue(request.query, 'questionId'),
        wrongOnly: wrongRaw === '1' || wrongRaw === 'true'
      };
      await this.relay(client, path === '/api/agent/records' ? 'records.list' : 'history.list', JSON.stringify(historyMeta), '');
      return;
    }

    if (request.method === 'GET' && path === '/api/agent/practice-records') {
      const limitRaw = Number.parseInt(queryValue(request.query, 'limit'), 10);
      const offsetRaw = Number.parseInt(queryValue(request.query, 'offset'), 10);
      let limit = Number.isNaN(limitRaw) ? 200 : limitRaw;
      if (limit < 1) {
        limit = 1;
      }
      if (limit > 2000) {
        limit = 2000;
      }
      let offset = Number.isNaN(offsetRaw) ? 0 : offsetRaw;
      if (offset < 0) {
        offset = 0;
      }
      const practiceMeta: PracticeRecordsMeta = {
        limit: limit,
        offset: offset,
        bankId: queryValue(request.query, 'bankId'),
        mode: queryValue(request.query, 'mode')
      };
      await this.relay(client, 'practiceRecords.list', JSON.stringify(practiceMeta), '');
      return;
    }

    const segments = path.split('/');

    if (
      segments.length === 5 &&
      segments[1] === 'api' &&
      segments[2] === 'agent' &&
      segments[3] === 'practice-records' &&
      segments[4].length > 0
    ) {
      const recordMeta: PracticeRecordIdMeta = { id: segments[4] };
      if (request.method === 'GET') {
        await this.relay(client, 'practiceRecords.get', JSON.stringify(recordMeta), '');
        return;
      }
      if (request.method === 'DELETE') {
        await this.relay(client, 'practiceRecords.delete', JSON.stringify(recordMeta), '');
        return;
      }
    }

    if (
      request.method === 'POST' &&
      segments.length === 6 &&
      segments[1] === 'api' &&
      segments[2] === 'agent' &&
      segments[3] === 'practice-records' &&
      segments[5] === 'wrong-replay' &&
      segments[4].length > 0
    ) {
      const replayMeta: PracticeRecordIdMeta = { id: segments[4] };
      await this.relay(client, 'practiceRecords.wrongReplay', JSON.stringify(replayMeta), '');
      return;
    }
    if (
      request.method === 'GET' &&
      segments.length === 6 &&
      segments[1] === 'api' &&
      segments[2] === 'agent' &&
      segments[3] === 'banks' &&
      segments[5] === 'questions' &&
      segments[4].length > 0
    ) {
      const limitRaw = Number.parseInt(queryValue(request.query, 'limit'), 10);
      const offsetRaw = Number.parseInt(queryValue(request.query, 'offset'), 10);
      let limit = Number.isNaN(limitRaw) ? 500 : limitRaw;
      if (limit < 1) {
        limit = 1;
      }
      if (limit > 2000) {
        limit = 2000;
      }
      let offset = Number.isNaN(offsetRaw) ? 0 : offsetRaw;
      if (offset < 0) {
        offset = 0;
      }
      const meta: QuestionsMeta = {
        bankId: segments[4],
        limit: limit,
        offset: offset
      };
      await this.relay(client, 'questions.list', JSON.stringify(meta), '');
      return;
    }

    if (
      request.method === 'POST' &&
      segments.length === 6 &&
      segments[1] === 'api' &&
      segments[2] === 'agent' &&
      segments[3] === 'banks' &&
      segments[5] === 'questions' &&
      segments[4].length > 0
    ) {
      const addMeta: DeleteMeta = { bankId: segments[4] };
      await this.relay(client, 'question.add', JSON.stringify(addMeta), request.body);
      return;
    }

    if (
      request.method === 'POST' &&
      segments.length === 7 &&
      segments[1] === 'api' &&
      segments[2] === 'agent' &&
      segments[3] === 'banks' &&
      segments[5] === 'questions' &&
      segments[6] === 'delete' &&
      segments[4].length > 0
    ) {
      let ids: string[] = [];
      try {
        const body: QuestionDeleteBody = JSON.parse(request.body || '{}') as QuestionDeleteBody;
        const rawIds = body.ids;
        if (rawIds && Array.isArray(rawIds)) {
          ids = rawIds.map((item: string) => `${item}`);
        }
      } catch (error) {
        ids = [];
      }
      if (ids.length === 0) {
        this.respond(client, 400, '{"ok":false,"error":"请求体需要 ids 数组（要删除的题目 id）"}');
        return;
      }
      const batchMeta: QuestionDeleteMeta = { bankId: segments[4], ids: ids };
      await this.relay(client, 'question.delete', JSON.stringify(batchMeta), '');
      return;
    }

    if (
      segments.length === 7 &&
      segments[1] === 'api' &&
      segments[2] === 'agent' &&
      segments[3] === 'banks' &&
      segments[5] === 'questions' &&
      segments[4].length > 0 &&
      segments[6].length > 0 &&
      segments[6] !== 'delete'
    ) {
      if (request.method === 'PATCH') {
        const itemMeta: QuestionItemMeta = { bankId: segments[4], questionId: segments[6] };
        await this.relay(client, 'question.update', JSON.stringify(itemMeta), request.body);
        return;
      }
      if (request.method === 'DELETE') {
        const delMeta: QuestionDeleteMeta = { bankId: segments[4], ids: [segments[6]] };
        await this.relay(client, 'question.delete', JSON.stringify(delMeta), '');
        return;
      }
    }

    if (
      request.method === 'DELETE' &&
      segments.length === 5 &&
      segments[1] === 'api' &&
      segments[2] === 'agent' &&
      segments[3] === 'banks' &&
      segments[4].length > 0
    ) {
      const deleteMeta: DeleteMeta = { bankId: segments[4] };
      await this.relay(client, 'bank.delete', JSON.stringify(deleteMeta), '');
      return;
    }

    if (path === '/api/agent/folders') {
      if (request.method === 'GET') {
        await this.relay(client, 'folders.list', '{}', '');
        return;
      }
      if (request.method === 'POST') {
        let name = '';
        let parentId = '';
        try {
          const body: FolderNameMeta = JSON.parse(request.body || '{}') as FolderNameMeta;
          name = body.name || '';
          parentId = body.parentId || '';
        } catch (error) {
          name = '';
          parentId = '';
        }
        const meta: FolderNameMeta = { name: name };
        if (parentId) {
          meta.parentId = parentId;
        }
        await this.relay(client, 'folder.create', JSON.stringify(meta), '');
        return;
      }
    }

    if (
      segments.length === 5 &&
      segments[1] === 'api' &&
      segments[2] === 'agent' &&
      segments[3] === 'folders' &&
      segments[4].length > 0
    ) {
      if (request.method === 'PATCH') {
        let name = '';
        try {
          const body: FolderNameMeta = JSON.parse(request.body || '{}') as FolderNameMeta;
          name = body.name || '';
        } catch (error) {
          name = '';
        }
        const meta: FolderRenameMeta = { id: segments[4], name: name };
        await this.relay(client, 'folder.rename', JSON.stringify(meta), '');
        return;
      }
      if (request.method === 'DELETE') {
        const meta: FolderIdMeta = { id: segments[4] };
        await this.relay(client, 'folder.delete', JSON.stringify(meta), '');
        return;
      }
    }

    if (
      request.method === 'POST' &&
      segments.length === 6 &&
      segments[1] === 'api' &&
      segments[2] === 'agent' &&
      segments[3] === 'folders' &&
      segments[5] === 'move' &&
      segments[4].length > 0
    ) {
      let parentId = '';
      try {
        const body: FolderMoveMeta = JSON.parse(request.body || '{}') as FolderMoveMeta;
        parentId = body.parentId || '';
      } catch (error) {
        parentId = '';
      }
      const moveMeta: FolderMoveMeta = { id: segments[4], parentId: parentId };
      await this.relay(client, 'folder.move', JSON.stringify(moveMeta), '');
      return;
    }

    if (
      request.method === 'POST' &&
      segments.length === 6 &&
      segments[1] === 'api' &&
      segments[2] === 'agent' &&
      segments[3] === 'banks' &&
      segments[5] === 'folder' &&
      segments[4].length > 0
    ) {
      let folderId = '';
      try {
        const body: BankFolderMeta = JSON.parse(request.body || '{}') as BankFolderMeta;
        folderId = body.folderId || '';
      } catch (error) {
        folderId = '';
      }
      const meta: BankFolderMeta = { bankId: segments[4], folderId: folderId };
      await this.relay(client, 'bank.moveFolder', JSON.stringify(meta), '');
      return;
    }

    if (path === '/api/agent/import') {
      if (request.method !== 'POST') {
        this.respond(client, 405, '{"ok":false,"error":"导入请使用 POST"}');
        return;
      }
      if (!request.body.trim()) {
        this.respond(client, 400, '{"ok":false,"error":"请求体为空，请提交题库 JSON"}');
        return;
      }
      await this.relay(client, 'bank.import', '{}', request.body);
      return;
    }

    this.respond(
      client,
      404,
      '{"ok":false,"error":"接口不存在","endpoints":["GET /api/agent/ping","GET /api/agent/help","GET /api/agent/banks","GET /api/agent/current","GET /api/agent/progress","GET /api/agent/records","GET /api/agent/history","GET /api/agent/practice-records","GET /api/agent/practice-records/:id","POST /api/agent/practice-records/:id/wrong-replay","DELETE /api/agent/practice-records/:id","GET /api/agent/banks/:id/questions","POST /api/agent/banks/:id/questions","PATCH /api/agent/banks/:id/questions/:questionId","DELETE /api/agent/banks/:id/questions/:questionId","POST /api/agent/banks/:id/questions/delete","DELETE /api/agent/banks/:id","GET /api/agent/folders","POST /api/agent/folders","PATCH /api/agent/folders/:id","DELETE /api/agent/folders/:id","POST /api/agent/folders/:id/move","POST /api/agent/banks/:id/folder","POST /api/agent/import"]}'
    );
  }

  private authenticated(headers: Map<string, string>): boolean {
    if (!this.token) {
      return false;
    }
    const auth = headers.get('authorization');
    let supplied = '';
    if (auth) {
      if (auth.toLowerCase().startsWith('bearer ')) {
        supplied = auth.slice(7).trim();
      }
    }
    if (!supplied) {
      const alt = headers.get('x-tizhou-token');
      supplied = alt ? alt.trim() : '';
    }
    return supplied === this.token;
  }

  private recordActivity(client: socket.TCPSocketConnection, status: number, body: string): void {
    const context = this.activityContexts.get(client);
    if (!context) {
      return;
    }
    this.activityContexts.delete(client);
    try {
      const now = Date.now();
      const rawHeader = context.request.headers.get('x-tizhou-agent');
      const headerName = rawHeader ? rawHeader.trim().slice(0, 60) : '';
      const rawModelHeader = context.request.headers.get('x-tizhou-model');
      const headerModel = rawModelHeader ? rawModelHeader.trim().slice(0, 60) : '';
      const rawUserAgent = context.request.headers.get('user-agent');
      const userAgent = rawUserAgent ? rawUserAgent.trim() : '';
      const name = headerName || userAgent || '未知 Agent';
      const key = headerName ? 'name:' + headerName.toLowerCase() : 'ua:' + userAgent;
      const method = context.request.method ? context.request.method.toUpperCase() : 'GET';
      const ok = status < 400 && body.indexOf('"ok":false') < 0;
      const event: AgentActivityEvent = {
        id: now.toString(36) + '-' + Math.random().toString(36).slice(2, 8),
        at: now,
        agentKey: key,
        agent: name,
        model: headerModel ? headerModel : undefined,
        method: method,
        path: context.path,
        action: describeAgentAction(method, context.path),
        ok: ok,
        status: status,
        durationMs: Math.max(0, Date.now() - context.startedAt)
      };
      this.activityEvents.push(event);
      if (this.activityEvents.length > AGENT_ACTIVITY_MAX_EVENTS) {
        this.activityEvents.splice(0, this.activityEvents.length - AGENT_ACTIVITY_MAX_EVENTS);
      }
      const existing = this.activityAgents.get(key);
      let agent: AgentActivityAgent;
      if (existing) {
        agent = existing;
      } else {
        agent = {
          key: key,
          name: name,
          firstAt: now,
          lastAt: now,
          total: 0,
          okCount: 0,
          failCount: 0,
          lastAction: '',
          online: false
        };
        this.activityAgents.set(key, agent);
      }
      if (userAgent) {
        agent.userAgent = userAgent;
      }
      if (headerModel) {
        agent.model = headerModel;
      }
      agent.name = name;
      agent.lastAt = now;
      agent.total += 1;
      if (ok) {
        agent.okCount += 1;
      } else {
        agent.failCount += 1;
      }
      agent.lastAction = event.action;
      if (this.activityAgents.size > AGENT_ACTIVITY_MAX_AGENTS) {
        const sorted: AgentActivityAgent[] = [];
        this.activityAgents.forEach((item: AgentActivityAgent) => {
          sorted.push(item);
        });
        sorted.sort((a: AgentActivityAgent, b: AgentActivityAgent) => a.lastAt - b.lastAt);
        const overflow = sorted.length - AGENT_ACTIVITY_MAX_AGENTS;
        for (let i = 0; i < overflow; i++) {
          this.activityAgents.delete(sorted[i].key);
        }
      }
    } catch (error) {
      // 活动记录失败不影响接口返回
    }
  }

  private async relay(
    client: socket.TCPSocketConnection,
    action: string,
    meta: string,
    body: string
  ): Promise<void> {
    const outcome = await this.runPage(action, meta, body);
    this.respond(client, outcome.ok ? 200 : 400, outcome.data);
  }

  private async runPage(action: string, meta: string, body: string): Promise<RunOutcome> {
    try {
      const beginScript =
        `window.__tizhouAgentBegin&&window.__tizhouAgentBegin(${JSON.stringify(action)},${JSON.stringify(meta)});`;
      await this.runScript(beginScript);
      for (let offset = 0; offset < body.length; offset += AGENT_CHUNK_SIZE) {
        const part = body.slice(offset, offset + AGENT_CHUNK_SIZE);
        const chunkScript = `window.__tizhouAgentChunk&&window.__tizhouAgentChunk(${JSON.stringify(part)});`;
        await this.runScript(chunkScript);
      }
      const raw = await this.runScript('window.__tizhouAgentRun&&window.__tizhouAgentRun();');
      let text = typeof raw === 'string' ? raw : '';
      // ArkWeb 可能把字符串结果再做一次 JSON 序列化，这里先还原
      if (text.length >= 2 && text.startsWith('"') && text.endsWith('"')) {
        try {
          const decoded: Object = JSON.parse(text);
          if (typeof decoded === 'string') {
            text = decoded as string;
          }
        } catch (error) {
          // 解析失败时保持原样
        }
      }
      if (!text) {
        const failed: RunOutcome = {
          ok: false,
          data: '{"ok":false,"error":"页面未返回结果，请确认题舟页面已加载"}'
        };
        return failed;
      }
      const outcome: RunOutcome = {
        ok: text.indexOf('"ok":true') >= 0,
        data: text
      };
      return outcome;
    } catch (error) {
      const failed: RunOutcome = {
        ok: false,
        data: '{"ok":false,"error":"页面执行失败，请确认应用处于前台"}'
      };
      return failed;
    }
  }

  private respond(client: socket.TCPSocketConnection, status: number, body: string): void {
    this.recordActivity(client, status, body);
    const header = `HTTP/1.1 ${status} ${statusText(status)}\r\n` +
      'Content-Type: application/json; charset=utf-8\r\n' +
      `Content-Length: ${byteLength(body)}\r\n` +
      'Access-Control-Allow-Origin: *\r\n' +
      'Access-Control-Allow-Headers: Authorization, Content-Type, X-Tizhou-Token, X-Tizhou-Agent, X-Tizhou-Model\r\n' +
      'Access-Control-Allow-Private-Network: true\r\n' +
      'Access-Control-Allow-Methods: GET, POST, PATCH, DELETE, OPTIONS\r\n' +
      'Connection: close\r\n\r\n';
    client.send({ data: header + body })
      .then(() => {
        client.close().catch(() => {
          // ignore
        });
      })
      .catch((error: BusinessError) => {
        client.close().catch(() => {
          // ignore
        });
      });
  }
}
