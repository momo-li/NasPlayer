import { socket } from '@kit.NetworkKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { NetUtil } from '../service/NetUtil';

const DOMAIN = 0x0000;
const TAG = 'SmbSocket';
const CONNECT_TIMEOUT_MS = 4000;
const MULTI_CONNECT_TIMEOUT_MS = 3000;

export class SmbSocket {
  private tcp: socket.TCPSocket | undefined = undefined;
  /** 分片接收队列：避免每次 message 回调都拷贝整个累积缓冲（大 READ 响应时是 O(n²) 拷贝） */
  private recvParts: Uint8Array[] = [];
  private recvTotal: number = 0;
  private closed: boolean = false;
  private onMessageCb: ((msg: Uint8Array) => void) | undefined = undefined;
  private onClosedCb: (() => void) | undefined = undefined;
  private sendChain: Promise<void> = Promise.resolve();
  private connectedFamily: number = 0;

  get isClosed(): boolean {
    return this.closed;
  }

  get remoteFamily(): number {
    return this.connectedFamily;
  }

  setOnMessage(cb: (msg: Uint8Array) => void): void {
    this.onMessageCb = cb;
  }

  setOnClosed(cb: () => void): void {
    this.onClosedCb = cb;
  }

  async connect(host: string, port: number): Promise<void> {
    const candidates = await NetUtil.resolve(host);
    let lastError: Error = new Error('connect failed');
    for (let i = 0; i < candidates.length; i++) {
      const target = candidates[i];
      const tcp = socket.constructTCPSocketInstance();
      const addr: socket.NetAddress = { address: target.address, port: port, family: target.family };
      const timeout = candidates.length === 1 ? CONNECT_TIMEOUT_MS : MULTI_CONNECT_TIMEOUT_MS;
      const opts: socket.TCPConnectOptions = { address: addr, timeout: timeout };
      try {
        await tcp.connect(opts);
        this.tcp = tcp;
        this.closed = false;
        this.recvParts = [];
        this.recvTotal = 0;
        this.connectedFamily = target.family;
        this.registerHandlers(tcp);
        hilog.info(DOMAIN, TAG, 'tcp connected %{public}s family=%{public}d', target.address, target.family);
        return;
      } catch (e) {
        lastError = e instanceof Error ? e : new Error('connect failed');
        hilog.warn(DOMAIN, TAG, 'tcp connect %{public}s family=%{public}d failed: %{public}s',
          target.address, target.family, JSON.stringify(e));
        try {
          await tcp.close();
        } catch (e2) {
          hilog.debug(DOMAIN, TAG, 'close failed attempt socket');
        }
      }
    }
    hilog.error(DOMAIN, TAG, 'tcp connect all candidates failed: %{public}s', lastError.message);
    throw lastError;
  }

  private registerHandlers(tcp: socket.TCPSocket): void {
    tcp.on('message', (info: socket.SocketMessageInfo) => {
      this.handleData(new Uint8Array(info.message));
    });
    tcp.on('close', () => {
      this.closed = true;
      if (this.onClosedCb !== undefined) {
        this.onClosedCb();
      }
    });
    tcp.on('error', (err: BusinessError) => {
      hilog.error(DOMAIN, TAG, 'tcp error: %{public}s', JSON.stringify(err));
      this.closed = true;
      if (this.onClosedCb !== undefined) {
        this.onClosedCb();
      }
    });
  }

  async write(data: Uint8Array): Promise<void> {
    if (this.closed || this.tcp === undefined) {
      throw new Error('socket closed');
    }
    const wrapped = new Uint8Array(data.length + 4);
    wrapped[0] = 0x00;
    wrapped[1] = (data.length >> 16) & 0xff;
    wrapped[2] = (data.length >> 8) & 0xff;
    wrapped[3] = data.length & 0xff;
    wrapped.set(data, 4);
    const opts: socket.TCPSendOptions = { data: wrapped.buffer as ArrayBuffer };
    const task = this.sendChain.then(async () => {
      if (this.closed || this.tcp === undefined) {
        throw new Error('socket closed');
      }
      await this.tcp.send(opts);
    });
    this.sendChain = task.catch(() => undefined);
    await task;
  }

  async close(): Promise<void> {
    if (this.closed) {
      return;
    }
    this.closed = true;
    this.connectedFamily = 0;
    this.recvParts = [];
    this.recvTotal = 0;
    const tcp = this.tcp;
    this.tcp = undefined;
    if (tcp !== undefined) {
      try {
        await tcp.close();
      } catch (e) {
        hilog.error(DOMAIN, TAG, 'tcp close error: %{public}s', JSON.stringify(e));
      }
    }
  }

  private recvByte(index: number): number {
    let remain = index;
    for (let i = 0; i < this.recvParts.length; i++) {
      const part = this.recvParts[i];
      if (remain < part.length) {
        return part[remain];
      }
      remain -= part.length;
    }
    return 0;
  }

  /** 从接收队列头部取出 count 字节（线性拷贝一次），剩余分片保留原样继续复用 */
  private consumeBytes(count: number): Uint8Array {
    const out = new Uint8Array(count);
    let filled = 0;
    while (filled < count) {
      const part = this.recvParts[0];
      const need = count - filled;
      if (part.length <= need) {
        out.set(part, filled);
        filled += part.length;
        this.recvParts.shift();
      } else {
        out.set(part.slice(0, need), filled);
        this.recvParts[0] = part.slice(need);
        filled += need;
      }
    }
    this.recvTotal -= count;
    return out;
  }

  private handleData(chunk: Uint8Array): void {
    if (chunk.length === 0) {
      return;
    }
    this.recvParts.push(chunk);
    this.recvTotal += chunk.length;
    while (this.recvTotal >= 4) {
      const len = (this.recvByte(1) << 16) | (this.recvByte(2) << 8) | this.recvByte(3);
      if (this.recvTotal < 4 + len) {
        break;
      }
      const msg = this.consumeBytes(4 + len).slice(4);
      if (this.onMessageCb !== undefined) {
        this.onMessageCb(msg);
      }
    }
  }
}
