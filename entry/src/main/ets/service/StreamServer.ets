import { socket } from '@kit.NetworkKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { SmbService } from './SmbService';
import { MediaUtil } from './MediaUtil';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN = 0x0000;
const TAG = 'StreamServer';
const STREAM_BLOCK = 1048576;
const SEND_TIMEOUT_MS = 5000;
const PREFETCH_TAIL = 4 * 1048576;
const PREFETCH_HEAD = 1048576;
const CACHE_LIMIT = 32 * 1048576;
/** 后台（相邻视频）预取在流式请求空闲这么久之后才继续，避免挤占正在播放的带宽 */
const STREAM_IDLE_MS = 4000;
const PREFETCH_WAIT_IDLE_MAX_MS = 15000;

interface HttpRequest {
  method: string;
  path: string;
  rangeStart: number | undefined;
  rangeEnd: number | undefined;
  suffixLength: number | undefined;
}

interface ConnectionState {
  closed: boolean;
}

interface CacheBlock {
  start: number;
  data: Uint8Array;
}

class ClientSendError extends Error {
  constructor(message: string) {
    super(message);
  }
}

export class StreamServer {
  private static instance: StreamServer = new StreamServer();
  private server: socket.TCPSocketServer | undefined = undefined;
  private port: number = 0;
  private running: boolean = false;
  private connections: socket.TCPSocketConnection[] = [];
  private lastServeError: string = '';
  private sizeCache: Map<string, number> = new Map<string, number>();
  private connSeq: number = 0;
  private rangeCache: Map<string, CacheBlock[]> = new Map<string, CacheBlock[]>();
  private cacheQueue: string[] = [];
  private cacheBytes: number = 0;
  private headPrefetched: Map<string, boolean> = new Map<string, boolean>();
  private tailPrefetched: Map<string, boolean> = new Map<string, boolean>();
  /** 同一文件同一 1MB 块的在途 SMB 读取：预取与流请求共享，避免重复读慢链路 */
  private inflightBlocks: Map<string, Promise<void>> = new Map<string, Promise<void>>();
  private cacheEpoch: number = 0;
  private activeStreams: number = 0;
  private lastStreamActiveAt: number = 0;
  private prefetchQueue: string[] = [];
  private prefetchTail: Map<string, boolean> = new Map<string, boolean>();
  private prefetchBusy: boolean = false;
  /** 最近一次被请求流式播放的路径：缓存淘汰时优先保留它 */
  private activePath: string = '';

  static getInstance(): StreamServer {
    return StreamServer.instance;
  }

  get isRunning(): boolean {
    return this.running;
  }

  getLastServeError(): string {
    return this.lastServeError;
  }

  clearLastServeError(): void {
    this.lastServeError = '';
  }

  getPort(): number {
    return this.port;
  }

  urlFor(path: string): string {
    // URL 路径带上真实文件名（含扩展名）：AVPlayer 才会把该媒体源当作可寻址资源并发送
    // Range 请求。否则它对没有扩展名的本地流只做顺序下载，遇到 moov 在文件末尾的非
    // faststart MP4（如 m3u8 合并/转存的文件）就无法取得索引，prepare 会一直卡住。
    const slash = path.lastIndexOf('\\');
    const base = slash >= 0 ? path.substring(slash + 1) : path;
    return 'http://127.0.0.1:' + this.port + '/stream/' + encodeURIComponent(base) +
      '?f=' + encodeURIComponent(path);
  }

  async start(): Promise<void> {
    if (this.running) {
      return;
    }
    const server = socket.constructTCPSocketServerInstance();
    let bound = false;
    for (let attempt = 0; attempt < 60 && !bound; attempt++) {
      const port = 20000 + Math.floor(Math.random() * 40000);
      const addr: socket.NetAddress = { address: '127.0.0.1', port: port, family: 1 };
      try {
        await server.listen(addr);
        this.port = port;
        bound = true;
      } catch (e) {
        hilog.debug(DOMAIN, TAG, 'bind %{public}d failed, retry', port);
      }
    }
    if (!bound) {
      throw new Error('无法启动本地流服务');
    }
    server.on('connect', (conn: socket.TCPSocketConnection) => {
      this.handleConnection(conn);
    });
    server.on('error', (err: BusinessError) => {
      hilog.error(DOMAIN, TAG, 'server error: %{public}s', JSON.stringify(err));
    });
    this.server = server;
    this.running = true;
    hilog.info(DOMAIN, TAG, 'stream server listening on %{public}d', this.port);
  }

  async restart(): Promise<void> {
    if (this.running) {
      this.running = false;
      const s = this.server;
      this.server = undefined;
      if (s !== undefined) {
        try {
          await s.close();
        } catch (e) {
          hilog.debug(DOMAIN, TAG, 'restart close old failed: %{public}s', JSON.stringify(e));
        }
      }
      const conns = this.connections;
      this.connections = [];
      for (let i = 0; i < conns.length; i++) {
        try {
          await conns[i].close();
        } catch (e) {
          hilog.debug(DOMAIN, TAG, 'restart close conn failed');
        }
      }
      this.sizeCache.clear();
      this.clearRangeCache();
      // 等待 NETSTACK 释放旧 accept 循环，避免 accept fail (errno 22)
      await new Promise<void>((r) => {
        setTimeout(() => {
          r();
        }, 500);
      });
    }
    await this.start();
  }

  /** 预热：只等文件大小（一次 CREATE，很快），头/尾预取转后台，不再阻塞起播。
   *  waitHeadMs 表示最多为“头部就绪”等多久：快链路通常能命中缓存，慢链路上宁可先起播、
   *  缺的数据由 streamRange 的 cache miss 分支按需读 SMB，避免把几 MB 预取压在切换路径上。
   *  withTail=false 用于音频（没有 moov 尾部，预取尾部纯属浪费带宽）。 */
  async warmup(relPath: string, waitHeadMs: number = 0, withTail: boolean = true): Promise<number> {
    const size = await this.ensureSize(relPath);
    const task = this.ensurePrefetch(relPath, size, withTail, false);
    if (waitHeadMs > 0) {
      await StreamServer.raceTimeout(task, waitHeadMs);
    }
    return size;
  }

  /** 外部已读到的文件头直接塞进缓存（图片/音频元数据解析读的就是头部），让首包无需二次读 SMB */
  cacheHead(relPath: string, data: Uint8Array): void {
    if (data.length === 0 || this.rangeCache.get(relPath) !== undefined) {
      return;
    }
    this.cachePut(relPath, 0, data);
  }

  /**
   * 重建预取窗口：丢弃已不在窗口内的待办，再按传入顺序（由近到远）重新排队。
   * 每次切歌都调用一次，这样快速连滑时预取始终跟着当前位置走，不会去补早被划过的条目。
   */
  setPrefetchWindow(paths: string[], withTail: boolean = false): void {
    this.prefetchQueue = [];
    this.prefetchTail.clear();
    let queued = false;
    for (let i = 0; i < paths.length; i++) {
      if (this.enqueuePrefetch(paths[i], withTail)) {
        queued = true;
      }
    }
    if (queued) {
      this.drainPrefetchQueue();
    }
  }

  /** 入队（去重 + 跳过已预取过的）：返回是否真的入队 */
  private enqueuePrefetch(relPath: string, withTail: boolean): boolean {
    if (relPath.length === 0) {
      return false;
    }
    const headDone = this.headPrefetched.get(relPath) === true;
    const tailDone = this.tailPrefetched.get(relPath) === true;
    if (headDone && (!withTail || tailDone)) {
      return false;
    }
    if (this.prefetchQueue.indexOf(relPath) >= 0) {
      return false;
    }
    this.prefetchQueue.push(relPath);
    this.prefetchTail.set(relPath, withTail);
    return true;
  }

  private drainPrefetchQueue(): void {
    if (this.prefetchBusy) {
      return;
    }
    const next = this.prefetchQueue.shift();
    if (next === undefined) {
      return;
    }
    const tail = this.prefetchTail.get(next) !== false;
    this.prefetchTail.delete(next);
    this.prefetchBusy = true;
    this.prefetchFull(next, tail).then(() => {
      this.prefetchBusy = false;
      this.drainPrefetchQueue();
    }).catch((e: Error) => {
      hilog.debug(DOMAIN, TAG, 'prefetch failed path=%{public}s err=%{public}s', next, e.message);
      this.prefetchBusy = false;
      this.drainPrefetchQueue();
    });
  }

  private async prefetchFull(relPath: string, withTail: boolean): Promise<void> {
    const size = await this.ensureSize(relPath);
    await this.ensurePrefetch(relPath, size, withTail, true);
  }

  private async ensureSize(relPath: string): Promise<number> {
    const cached = this.sizeCache.get(relPath);
    if (cached !== undefined) {
      return cached;
    }
    const size = await SmbService.getInstance().getSize(relPath);
    this.sizeCache.set(relPath, size);
    return size;
  }

  /** 按 1MB 块预取：头块与尾部块（从文件末尾往前，moov 在尾部时最先就绪）。
   *  块级在途去重由 loadBlock 保证，预取与流请求命中同一块时共享同一次 SMB 读取。
   *  成功后置位；失败不置位，后续 warmup/重试可再次触发。 */
  private ensurePrefetch(relPath: string, size: number, withTail: boolean,
    bg: boolean): Promise<void> {
    const needHead = this.headPrefetched.get(relPath) !== true;
    const needTail = withTail && this.tailPrefetched.get(relPath) !== true;
    if (!needHead && !needTail) {
      return Promise.resolve();
    }
    return this.prefetchSegments(relPath, size, needHead, needTail, bg);
  }

  private async prefetchSegments(relPath: string, size: number, head: boolean, tail: boolean,
    bg: boolean): Promise<void> {
    if (head) {
      try {
        const headEnd = Math.min(PREFETCH_HEAD, size);
        let pos = 0;
        while (pos < headEnd) {
          if (bg) {
            await this.waitStreamIdle();
          }
          const len = Math.min(STREAM_BLOCK, size - pos);
          await this.loadBlock(relPath, pos, len);
          pos += STREAM_BLOCK;
        }
        this.headPrefetched.set(relPath, true);
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'prefetch head failed path=%{public}s: %{public}s',
          relPath, JSON.stringify(e));
      }
    }
    if (!tail) {
      return;
    }
    try {
      let remaining = Math.min(PREFETCH_TAIL, size);
      let blockStart = Math.floor((size - 1) / STREAM_BLOCK) * STREAM_BLOCK;
      while (remaining > 0 && blockStart >= 0) {
        if (bg) {
          await this.waitStreamIdle();
        }
        const len = Math.min(STREAM_BLOCK, size - blockStart);
        await this.loadBlock(relPath, blockStart, len);
        remaining -= len;
        blockStart -= STREAM_BLOCK;
      }
      this.tailPrefetched.set(relPath, true);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'prefetch tail failed path=%{public}s: %{public}s',
        relPath, JSON.stringify(e));
    }
  }

  /** 读取一个对齐块：已有缓存直接返回；同块已在读则复用同一 Promise；读完写入缓存 */
  private loadBlock(relPath: string, blockStart: number, blockLen: number): Promise<void> {
    if (blockLen <= 0) {
      return Promise.resolve();
    }
    if (this.cacheSlice(relPath, blockStart, blockLen).length >= blockLen) {
      return Promise.resolve();
    }
    const key = relPath + '#' + String(blockStart);
    const existing = this.inflightBlocks.get(key);
    if (existing !== undefined) {
      return existing;
    }
    const epoch = this.cacheEpoch;
    const task = this.runBlock(relPath, blockStart, blockLen, key, epoch);
    this.inflightBlocks.set(key, task);
    return task;
  }

  private async runBlock(relPath: string, blockStart: number, blockLen: number, key: string,
    epoch: number): Promise<void> {
    const startedAt = Date.now();
    try {
      const data = await SmbService.getInstance().readRange(relPath, blockStart, blockLen);
      if (data.length > 0 && epoch === this.cacheEpoch) {
        this.cachePut(relPath, blockStart, data);
        hilog.info(DOMAIN, TAG, 'block off=%{public}d len=%{public}d cost=%{public}dms path=%{public}s',
          blockStart, data.length, Date.now() - startedAt, relPath);
      }
    } finally {
      if (this.cacheEpoch === epoch) {
        this.inflightBlocks.delete(key);
      }
    }
  }

  /** 后台预取让路：有流请求在传输或最近刚有传输时暂停，最多等一小会儿再继续 */
  private async waitStreamIdle(): Promise<void> {
    let waited = 0;
    while (this.activeStreams > 0 || Date.now() - this.lastStreamActiveAt < STREAM_IDLE_MS) {
      if (waited >= PREFETCH_WAIT_IDLE_MAX_MS) {
        return;
      }
      await new Promise<void>((r) => {
        setTimeout(() => {
          r();
        }, 500);
      });
      waited += 500;
    }
  }

  /** 到点就放行：慢链路上不为预取干等 */
  private static raceTimeout(task: Promise<void>, ms: number): Promise<void> {
    return Promise.race([task, new Promise<void>((resolve) => {
      setTimeout(() => {
        resolve();
      }, ms);
    })]);
  }

  private cachePut(relPath: string, start: number, data: Uint8Array): void {
    let blocks = this.rangeCache.get(relPath);
    if (blocks === undefined) {
      blocks = [];
      this.rangeCache.set(relPath, blocks);
    }
    for (let i = 0; i < blocks.length; i++) {
      const b = blocks[i];
      if (b.start <= start && start + data.length <= b.start + b.data.length) {
        return;
      }
    }
    blocks.push({ start: start, data: data });
    this.cacheBytes += data.length;
    if (this.cacheQueue.indexOf(relPath) < 0) {
      this.cacheQueue.push(relPath);
    }
    this.trimCache();
  }

  /** 缓存超限按块淘汰：优先淘汰非当前播放文件；只剩当前文件时淘汰其最旧的块 */
  private trimCache(): void {
    while (this.cacheBytes > CACHE_LIMIT && this.cacheQueue.length > 0) {
      let victim = '';
      for (let i = 0; i < this.cacheQueue.length; i++) {
        if (this.cacheQueue[i] !== this.activePath) {
          victim = this.cacheQueue[i];
          break;
        }
      }
      if (victim.length === 0) {
        victim = this.cacheQueue[0];
      }
      const blocks = this.rangeCache.get(victim);
      if (blocks === undefined || blocks.length === 0) {
        this.rangeCache.delete(victim);
        const qi = this.cacheQueue.indexOf(victim);
        if (qi >= 0) {
          this.cacheQueue.splice(qi, 1);
        }
        continue;
      }
      if (victim === this.activePath && blocks.length <= 1) {
        break;
      }
      const oldest = blocks[0];
      blocks.splice(0, 1);
      this.cacheBytes -= oldest.data.length;
      if (blocks.length === 0) {
        this.rangeCache.delete(victim);
        const qi = this.cacheQueue.indexOf(victim);
        if (qi >= 0) {
          this.cacheQueue.splice(qi, 1);
        }
      }
    }
  }

  /** 返回缓存中从 pos 开始连续可用的数据（可能短于 want，也可能为空） */
  private cacheSlice(relPath: string, pos: number, want: number): Uint8Array {
    const blocks = this.rangeCache.get(relPath);
    if (blocks === undefined) {
      return new Uint8Array(0);
    }
    for (let i = 0; i < blocks.length; i++) {
      const b = blocks[i];
      if (pos >= b.start && pos < b.start + b.data.length) {
        const from = pos - b.start;
        const n = Math.min(b.data.length - from, want);
        return b.data.slice(from, from + n);
      }
    }
    return new Uint8Array(0);
  }

  private clearRangeCache(): void {
    this.cacheEpoch += 1;
    this.rangeCache.clear();
    this.inflightBlocks.clear();
    this.cacheQueue = [];
    this.cacheBytes = 0;
    this.headPrefetched.clear();
    this.tailPrefetched.clear();
    this.prefetchQueue = [];
    this.prefetchTail.clear();
    this.prefetchBusy = false;
    this.activePath = '';
    this.lastStreamActiveAt = 0;
  }

  async stop(): Promise<void> {
    if (!this.running) {
      return;
    }
    this.running = false;
    const s = this.server;
    this.server = undefined;
    if (s !== undefined) {
      try {
        await s.close();
      } catch (e) {
        hilog.debug(DOMAIN, TAG, 'stop failed: %{public}s', JSON.stringify(e));
      }
    }
    const conns = this.connections;
    this.connections = [];
    for (let i = 0; i < conns.length; i++) {
      try {
        await conns[i].close();
      } catch (e) {
        hilog.debug(DOMAIN, TAG, 'stop close conn failed');
      }
    }
    this.sizeCache.clear();
    this.clearRangeCache();
  }

  private handleConnection(conn: socket.TCPSocketConnection): void {
    this.connections.push(conn);
    const connId = this.connSeq + 1;
    this.connSeq = connId;
    hilog.info(DOMAIN, TAG, 'conn#%{public}d accepted total=%{public}d', connId, this.connections.length);
    let buffer = new Uint8Array(0);
    let chain: Promise<void> = Promise.resolve();
    const state: ConnectionState = { closed: false };
    conn.on('message', (info: socket.SocketMessageInfo) => {
      const chunk = new Uint8Array(info.message);
      const merged = new Uint8Array(buffer.length + chunk.length);
      merged.set(buffer);
      merged.set(chunk, buffer.length);
      buffer = merged;
      let headerEnd = StreamServer.findHeaderEnd(buffer);
      while (headerEnd >= 0) {
        const headText = StreamServer.asciiDecode(buffer.slice(0, headerEnd));
        const req = StreamServer.parseRequest(headText);
        buffer = buffer.slice(headerEnd + 4);
        headerEnd = StreamServer.findHeaderEnd(buffer);
        chain = chain.then(async () => {
          await this.serve(conn, req, connId, state);
        }).catch((e: BusinessError) => {
          hilog.debug(DOMAIN, TAG, 'conn#%{public}d serve task error: %{public}s', connId, JSON.stringify(e));
        });
      }
    });
    conn.on('close', () => {
      state.closed = true;
      hilog.info(DOMAIN, TAG, 'conn#%{public}d closed by client', connId);
      this.removeConnection(conn);
    });
    conn.on('error', (err: BusinessError) => {
      state.closed = true;
      hilog.warn(DOMAIN, TAG, 'conn#%{public}d client error: %{public}s', connId, JSON.stringify(err));
      this.removeConnection(conn);
    });
  }

  private removeConnection(conn: socket.TCPSocketConnection): void {
    const idx = this.connections.indexOf(conn);
    if (idx >= 0) {
      this.connections.splice(idx, 1);
    }
  }

  private static findHeaderEnd(buffer: Uint8Array): number {
    for (let i = 0; i + 3 < buffer.length; i++) {
      if (buffer[i] === 13 && buffer[i + 1] === 10 && buffer[i + 2] === 13 && buffer[i + 3] === 10) {
        return i;
      }
    }
    return -1;
  }

  private static parseRequest(headText: string): HttpRequest {
    const lines = headText.split('\r\n');
    let method = 'GET';
    let path = '';
    let rangeStart: number | undefined = undefined;
    let rangeEnd: number | undefined = undefined;
    let suffixLength: number | undefined = undefined;
    if (lines.length > 0) {
      const parts = lines[0].split(' ');
      if (parts.length >= 2) {
        method = parts[0];
        path = parts[1];
      }
    }
    for (let i = 1; i < lines.length; i++) {
      const line = lines[i];
      const colon = line.indexOf(':');
      if (colon > 0) {
        const key = line.substring(0, colon).trim().toLowerCase();
        const value = line.substring(colon + 1).trim();
        if (key === 'range') {
          const m = value.indexOf('=');
          if (m >= 0) {
            const spec = value.substring(m + 1);
            const dash = spec.indexOf('-');
            if (dash > 0) {
              // bytes=N- 或 bytes=N-M；开放区间（N-）尾部为空，不能解析成 bytes=N-0 而只回 1 字节
              rangeStart = Number(spec.substring(0, dash));
              const tail = spec.substring(dash + 1).trim();
              rangeEnd = tail.length > 0 ? Number(tail) : undefined;
            } else if (dash === 0) {
              // bytes=-M：最后 M 字节（需等拿到文件大小后再换算起始偏移）
              suffixLength = Number(spec.substring(1).trim());
            } else {
              rangeStart = Number(spec);
            }
          }
        }
      }
    }
    const req: HttpRequest = {
      method: method,
      path: path,
      rangeStart: rangeStart,
      rangeEnd: rangeEnd,
      suffixLength: suffixLength
    };
    return req;
  }

  private async getCachedSize(relPath: string): Promise<number> {
    const cached = this.sizeCache.get(relPath);
    if (cached !== undefined) {
      return cached;
    }
    const size = await SmbService.getInstance().getSize(relPath);
    this.sizeCache.set(relPath, size);
    return size;
  }

  private async serve(conn: socket.TCPSocketConnection, req: HttpRequest, connId: number,
    state: ConnectionState): Promise<void> {
    const startedAt = Date.now();
    try {
      const qIdx = req.path.indexOf('?f=');
      let relPath = '';
      if (qIdx >= 0) {
        relPath = decodeURIComponent(req.path.substring(qIdx + 3));
      }
      hilog.info(DOMAIN, TAG, 'conn#%{public}d req method=%{public}s range=[%{public}s,%{public}s/%{public}s] path=%{public}s',
        connId, req.method, String(req.rangeStart), String(req.rangeEnd), String(req.suffixLength), relPath);
      if (relPath.length === 0) {
        await StreamServer.sendText(conn, 'HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\n\r\n');
        return;
      }
      this.activePath = relPath;
      const size = await this.getCachedSize(relPath);
      hilog.info(DOMAIN, TAG, 'getSize ok size=%{public}d', size);
      const type = MediaUtil.contentType(relPath);
      if (req.method === 'HEAD') {
        await StreamServer.sendText(conn, 'HTTP/1.1 200 OK\r\nContent-Length: ' + size +
          '\r\nAccept-Ranges: bytes\r\nContent-Type: ' + type + '\r\n\r\n');
        hilog.info(DOMAIN, TAG, 'HEAD responded');
        return;
      }
      const hasSuffix = req.suffixLength !== undefined && req.suffixLength > 0;
      if (req.rangeStart !== undefined || hasSuffix) {
        let start = 0;
        let end = size - 1;
        if (req.rangeStart !== undefined) {
          start = req.rangeStart;
          if (req.rangeEnd !== undefined && req.rangeEnd >= 0) {
            end = Math.min(end, req.rangeEnd);
            start = Math.min(start, end);
          }
        } else if (req.suffixLength !== undefined) {
          const suffix = Math.min(req.suffixLength, size);
          start = size - suffix;
        }
        if (start >= size || start > end || start < 0) {
          await StreamServer.sendText(conn, 'HTTP/1.1 416 Range Not Satisfiable\r\nContent-Length: 0\r\n\r\n');
          return;
        }
        const len = end - start + 1;
        await StreamServer.sendText(conn, 'HTTP/1.1 206 Partial Content\r\nContent-Range: bytes ' + start +
          '-' + end + '/' + size + '\r\nContent-Length: ' + len +
          '\r\nAccept-Ranges: bytes\r\nContent-Type: ' + type + '\r\n\r\n');
        await this.streamRange(conn, relPath, start, len, size, connId, state);
        hilog.info(DOMAIN, TAG, 'conn#%{public}d range done len=%{public}d cost=%{public}dms',
          connId, len, Date.now() - startedAt);
      } else {
        await StreamServer.sendText(conn, 'HTTP/1.1 200 OK\r\nContent-Length: ' + size +
          '\r\nAccept-Ranges: bytes\r\nContent-Type: ' + type + '\r\n\r\n');
        await this.streamRange(conn, relPath, 0, size, size, connId, state);
        hilog.info(DOMAIN, TAG, 'conn#%{public}d full done len=%{public}d cost=%{public}dms',
          connId, size, Date.now() - startedAt);
      }
    } catch (e) {
      const cost = Date.now() - startedAt;
      if (e instanceof ClientSendError) {
        hilog.warn(DOMAIN, TAG, 'conn#%{public}d client send aborted cost=%{public}dms: %{public}s',
          connId, cost, e.message);
      } else {
        hilog.error(DOMAIN, TAG, 'conn#%{public}d serve failed cost=%{public}dms: %{public}s',
          connId, cost, JSON.stringify(e));
        this.lastServeError = JSON.stringify(e);
      }
      try {
        await StreamServer.sendText(conn, 'HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n');
      } catch (e2) {
        hilog.debug(DOMAIN, TAG, 'conn#%{public}d send 404 failed', connId);
      }
    }
  }

  private async streamRange(conn: socket.TCPSocketConnection, relPath: string,
    start: number, len: number, size: number, connId: number, state: ConnectionState): Promise<void> {
    let remaining = len;
    let pos = start;
    this.activeStreams += 1;
    this.lastStreamActiveAt = Date.now();
    try {
      while (remaining > 0) {
        if (state.closed) {
          throw new ClientSendError('client closed');
        }
        const cached = this.cacheSlice(relPath, pos, remaining);
        if (cached.length > 0) {
          const opts: socket.TCPSendOptions = { data: cached.buffer as ArrayBuffer };
          try {
            await StreamServer.sendWithTimeout(conn, opts);
          } catch (e) {
            hilog.warn(DOMAIN, TAG, 'conn#%{public}d send failed pos=%{public}d len=%{public}d: %{public}s',
              connId, pos, cached.length, JSON.stringify(e));
            throw new ClientSendError(JSON.stringify(e));
          }
          hilog.debug(DOMAIN, TAG, 'conn#%{public}d chunk pos=%{public}d len=%{public}d cache=true',
            connId, pos, cached.length);
          pos += cached.length;
          remaining -= cached.length;
          this.lastStreamActiveAt = Date.now();
          continue;
        }
        const blockStart = Math.floor(pos / STREAM_BLOCK) * STREAM_BLOCK;
        const blockLen = Math.min(STREAM_BLOCK, size - blockStart);
        await this.loadBlock(relPath, blockStart, blockLen);
        if (state.closed) {
          throw new ClientSendError('client closed');
        }
        const after = this.cacheSlice(relPath, pos, remaining);
        if (after.length === 0) {
          hilog.warn(DOMAIN, TAG, 'conn#%{public}d read empty at pos=%{public}d remaining=%{public}d',
            connId, pos, remaining);
          break;
        }
      }
    } finally {
      this.activeStreams -= 1;
      this.lastStreamActiveAt = Date.now();
    }
  }

  private static async sendWithTimeout(conn: socket.TCPSocketConnection,
    opts: socket.TCPSendOptions): Promise<void> {
    await Promise.race([
      conn.send(opts),
      new Promise<void>((resolve, reject) => {
        setTimeout(() => {
          reject(new Error('发送超时'));
        }, SEND_TIMEOUT_MS);
      })
    ]);
  }

  private static async sendText(conn: socket.TCPSocketConnection, text: string): Promise<void> {
    const opts: socket.TCPSendOptions = { data: StreamServer.asciiEncode(text).buffer as ArrayBuffer };
    try {
      await StreamServer.sendWithTimeout(conn, opts);
    } catch (e) {
      throw new ClientSendError(JSON.stringify(e));
    }
  }

  private static asciiEncode(s: string): Uint8Array {
    const out = new Uint8Array(s.length);
    for (let i = 0; i < s.length; i++) {
      out[i] = s.charCodeAt(i) & 0xff;
    }
    return out;
  }

  private static asciiDecode(b: Uint8Array): string {
    let s = '';
    for (let i = 0; i < b.length; i++) {
      s += String.fromCharCode(b[i]);
    }
    return s;
  }
}
