import { socket } from '@kit.NetworkKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { util } from '@kit.ArkTS';

// 局域网同步的网页端 HTTP 接口：独立端口，和 Agent 接口（17871）分开
const SYNC_DEFAULT_PORT: number = 17872;
const SYNC_PORT_TRIES: number = 3;
const SYNC_BODY_LIMIT: number = 2 * 1024 * 1024;

interface ParsedSyncRequest {
  method: string;
  path: string;
  query: string;
  body: string;
  address: string;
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

function emptyRequest(): ParsedSyncRequest {
  const request: ParsedSyncRequest = { method: '', path: '', query: '', body: '', address: '' };
  return request;
}

// 返回 undefined 表示报文还没收完；method 为空表示格式不合法
function parseRequest(bytes: Uint8Array): ParsedSyncRequest | undefined {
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
  let contentLength = 0;
  for (let i = 1; i < lines.length; i++) {
    const line = lines[i];
    const index = line.indexOf(':');
    if (index <= 0) {
      continue;
    }
    const name = line.slice(0, index).trim().toLowerCase();
    if (name === 'content-length') {
      const parsed = Number.parseInt(line.slice(index + 1).trim(), 10);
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
  const request: ParsedSyncRequest = {
    method: requestLine[0].toUpperCase(),
    path: rawPath,
    query: query,
    body: body,
    address: ''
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
  if (status === 413) {
    return 'Payload Too Large';
  }
  return 'Error';
}

export class SyncHttpServer {
  private server: socket.TCPSocketServer | undefined = undefined;
  private port: number = 0;
  private runScript: (script: string) => Promise<string>;

  constructor(runScript: (script: string) => Promise<string>) {
    this.runScript = runScript;
  }

  async start(): Promise<void> {
    if (this.server) {
      return;
    }
    for (let i = 0; i < SYNC_PORT_TRIES; i++) {
      const candidate = SYNC_DEFAULT_PORT + i;
      const next = socket.constructTCPSocketServerInstance();
      const address: socket.NetAddress = { address: '0.0.0.0', port: candidate, family: 1 };
      try {
        await next.listen(address);
        this.server = next;
        this.port = candidate;
        next.on('connect', (client: socket.TCPSocketConnection) => {
          this.handleConnection(client);
        });
        next.on('error', (error: BusinessError) => {
          console.error(`[tizhou] sync http error: ${error.code}`);
        });
        console.info(`[tizhou] sync http listening on ${candidate}`);
        return;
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
    console.error('[tizhou] sync http listen failed');
  }

  async stop(): Promise<void> {
    const current = this.server;
    this.server = undefined;
    this.port = 0;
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
  }

  private handleConnection(client: socket.TCPSocketConnection): void {
    let buffer = new Uint8Array(0);
    let busy = false;
    client.on('error', (error: BusinessError) => {
      console.error(`[tizhou] sync client error: ${error.code}`);
    });
    client.on('close', () => {
      buffer = new Uint8Array(0);
    });
    client.on('message', (info: socket.SocketMessageInfo) => {
      if (busy) {
        return;
      }
      buffer = concatBytes(buffer, new Uint8Array(info.message));
      if (buffer.byteLength > SYNC_BODY_LIMIT + 65536) {
        busy = true;
        this.respond(client, 413, '{"ok":false,"error":"请求体过大"}');
        return;
      }
      const request = parseRequest(buffer);
      if (!request) {
        return;
      }
      if (info.remoteInfo && info.remoteInfo.address) {
        request.address = info.remoteInfo.address;
      }
      busy = true;
      this.process(client, request).catch((error: BusinessError) => {
        this.respond(client, 500, '{"ok":false,"error":"服务端处理失败"}');
      });
    });
  }

  private async process(client: socket.TCPSocketConnection, request: ParsedSyncRequest): Promise<void> {
    if (!request.method) {
      this.respond(client, 400, '{"ok":false,"error":"请求格式不正确"}');
      return;
    }
    if (request.method === 'OPTIONS') {
      this.respond(client, 204, '');
      return;
    }
    const path = normalizePath(request.path);
    if (!path.startsWith('/api/sync/')) {
      this.respond(client, 404, '{"ok":false,"error":"接口不存在"}');
      return;
    }
    const payload = JSON.stringify({
      path: path,
      query: request.query,
      method: request.method,
      body: request.body,
      address: request.address
    });
    let text = '{"ok":false,"error":"页面未就绪"}';
    try {
      const script = "window.__tizhouSyncHttp ? window.__tizhouSyncHttp(" + JSON.stringify(payload) + ") : '{\"ok\":false,\"error\":\"页面未就绪\"}'";
      const raw = await this.runScript(script);
      let value = typeof raw === 'string' ? raw : '';
      if (value.length >= 2 && value.startsWith('"') && value.endsWith('"')) {
        try {
          const decoded: Object = JSON.parse(value);
          if (typeof decoded === 'string') {
            value = decoded as string;
          }
        } catch (error) {
          // ignore
        }
      }
      if (value) {
        text = value;
      }
    } catch (error) {
      text = '{"ok":false,"error":"页面未返回结果"}';
    }
    this.respond(client, 200, text);
  }

  private respond(client: socket.TCPSocketConnection, status: number, body: string): void {
    const header = `HTTP/1.1 ${status} ${statusText(status)}\r\n` +
      'Content-Type: application/json; charset=utf-8\r\n' +
      `Content-Length: ${byteLength(body)}\r\n` +
      'Access-Control-Allow-Origin: *\r\n' +
      'Access-Control-Allow-Headers: Content-Type\r\n' +
      'Access-Control-Allow-Private-Network: true\r\n' +
      'Access-Control-Allow-Methods: GET, POST, OPTIONS\r\n' +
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
