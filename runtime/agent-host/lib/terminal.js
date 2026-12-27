// 独立轻量 PTY 终端服务（不依赖 dsh web）：
// 通过容器内静态 /opt/agentbox/bin/pty-helper 提供完整交互式 PTY，
// 协议帧格式（snapshot / output / state / ack + write / resize）直接对齐客户端 TerminalPage。
import { spawn } from 'node:child_process';
import { randomUUID } from 'node:crypto';
import { existsSync, statSync } from 'node:fs';
import { homedir } from 'node:os';
import { basename } from 'node:path';
import { StringDecoder } from 'node:string_decoder';
import { acceptUpgrade } from './ws.js';

export const TERMINAL_PREFIX = '/dsh-go/v1/terminal';
export const TERMINAL_WS_PATH = `${TERMINAL_PREFIX}/ws`;

const MAX_TERMINALS = 8;
const MAX_HISTORY_BYTES = 256 * 1024;
const MAX_INPUT_BYTES = 65536;
const WS_HIGH_WATER_BYTES = 1024 * 1024;
const DEFAULT_COLS = 80;
const DEFAULT_ROWS = 24;

function clamp(n, min, max, fallback) {
  const v = Number(n);
  if (!Number.isFinite(v)) return fallback;
  return Math.max(min, Math.min(max, Math.floor(v)));
}

function detectShells() {
  const candidates = ['/bin/bash', '/usr/bin/bash', '/bin/zsh', '/usr/bin/zsh', '/bin/sh'];
  const seen = new Set();
  const list = [];
  for (const p of candidates) {
    if (seen.has(p) || !existsSync(p)) continue;
    try {
      if (!statSync(p).isFile()) continue;
    } catch { continue; }
    seen.add(p);
    list.push({ path: p, name: basename(p), args: p.endsWith('bash') ? ['-i'] : [] });
  }
  if (list.length === 0) list.push({ path: '/bin/sh', name: 'sh', args: [] });
  return list;
}

function ptyHelperPath() {
  const fromEnv = process.env.AGENTBOX_PTY_HELPER?.trim();
  if (fromEnv && existsSync(fromEnv)) return fromEnv;
  if (existsSync('/opt/agentbox/bin/pty-helper')) return '/opt/agentbox/bin/pty-helper';
  return undefined;
}

class TerminalSession {
  constructor({ id, shell, cwd, cols, rows, title, env }) {
    this.id = id;
    this.shell = shell;
    this.cwd = cwd;
    this.cols = cols;
    this.rows = rows;
    this.title = title || shell.name;
    this.state = 'running';
    this.exitCode = null;
    this.error = null;
    this.sequence = 0;
    this.historyChunks = [];
    this.historyBytes = 0;
    this.clients = new Set();
    this.sockets = new Map();
    this.drainListeners = new Map();
    this.paused = false;
    this.writer = null;
    this.ctrl = null;
    this.proc = null;

    const helper = ptyHelperPath();
    const spawnEnv = {
      npm_config_dangerously_allow_all_scripts: 'true',
      ...env,
      TERM: 'xterm-256color',
      COLORTERM: 'truecolor',
      HOME: env.HOME || homedir(),
    };

    try {
      if (helper) {
        const helperArgs = [
          '--cols', String(cols),
          '--rows', String(rows),
          '--cwd', cwd,
          '--',
          shell.path,
          ...(shell.args ?? []),
        ];
        // fd 3 作为控制管道接收 "R <cols> <rows>\n"
        this.proc = spawn(helper, helperArgs, {
          cwd,
          env: spawnEnv,
          stdio: ['pipe', 'pipe', 'pipe', 'pipe'],
        });
        this.ctrl = this.proc.stdio[3];
      } else {
        this.proc = spawn(shell.path, shell.args ?? [], {
          cwd,
          env: spawnEnv,
          stdio: ['pipe', 'pipe', 'pipe'],
        });
      }
    } catch (err) {
      this.state = 'failed';
      this.error = String(err?.message ?? err);
      return;
    }

    this.proc.stdin?.on('error', () => {});
    this.ctrl?.on('error', () => {});

    const stdoutDecoder = new StringDecoder('utf8');
    const stderrDecoder = new StringDecoder('utf8');
    const emitText = text => {
      if (!text) return;
      const buf = Buffer.from(text, 'utf8');
      this.historyChunks.push(buf);
      this.historyBytes += buf.length;
      if (this.historyBytes > MAX_HISTORY_BYTES) {
        const target = Math.floor(MAX_HISTORY_BYTES * 0.8);
        let combined = Buffer.concat(this.historyChunks, this.historyBytes);
        let start = Math.max(0, combined.length - target);
        // Advance past UTF-8 continuation bytes so truncation never splits a code point.
        while (start < combined.length && (combined[start] & 0xc0) === 0x80) start += 1;
        combined = combined.subarray(start);
        this.historyChunks = combined.length > 0 ? [Buffer.from(combined)] : [];
        this.historyBytes = combined.length;
      }
      this.sequence += 1;
      this.broadcast({ type: 'output', sequence: this.sequence, data: text });
      this.updateBackpressure();
    };

    this.proc.stdout?.on('data', chunk => emitText(stdoutDecoder.write(chunk)));
    this.proc.stdout?.on('end', () => emitText(stdoutDecoder.end()));
    this.proc.stderr?.on('data', chunk => emitText(stderrDecoder.write(chunk)));
    this.proc.stderr?.on('end', () => emitText(stderrDecoder.end()));
    this.proc.on('error', err => {
      this.state = 'failed';
      this.error = String(err?.message ?? err);
      this.broadcastState();
    });
    this.proc.on('exit', code => {
      if (this.state === 'running') {
        this.state = 'exited';
        this.exitCode = code ?? 0;
      }
      this.broadcastState();
    });
  }

  historyText() {
    if (this.historyBytes === 0) return '';
    return Buffer.concat(this.historyChunks, this.historyBytes).toString('utf8');
  }

  updateBackpressure() {
    let congested = false;
    for (const [ws, socket] of this.sockets.entries()) {
      if (!socket || socket.destroyed) continue;
      if ((socket.writableLength ?? 0) > WS_HIGH_WATER_BYTES) {
        congested = true;
        if (!this.drainListeners.has(ws)) {
          const onDrain = () => {
            this.drainListeners.delete(ws);
            this.updateBackpressure();
          };
          this.drainListeners.set(ws, onDrain);
          socket.once('drain', onDrain);
        }
      }
    }
    if (congested && !this.paused) {
      this.paused = true;
      this.proc?.stdout?.pause();
      this.proc?.stderr?.pause();
    } else if (!congested && this.paused) {
      this.paused = false;
      this.proc?.stdout?.resume();
      this.proc?.stderr?.resume();
    }
  }

  info() {
    return {
      id: this.id,
      title: this.title,
      shell: { path: this.shell.path, name: this.shell.name, args: this.shell.args ?? [] },
      cwd: this.cwd,
      cols: this.cols,
      rows: this.rows,
      state: this.state,
      ...(this.exitCode !== null ? { exitCode: this.exitCode } : {}),
      ...(this.error ? { error: this.error } : {}),
      origin: 'user',
    };
  }

  broadcast(frame) {
    const raw = JSON.stringify(frame);
    for (const c of this.clients) {
      try { c.send(raw); } catch { /* ignore */ }
    }
  }

  broadcastState() {
    for (const c of this.clients) {
      const writable = this.state === 'running' && this.writer === c;
      try { c.send(JSON.stringify({ type: 'state', info: this.info(), writable })); } catch { /* ignore */ }
    }
  }

  attach(ws, socket) {
    const prevWriter = this.writer;
    this.clients.add(ws);
    if (socket) this.sockets.set(ws, socket);
    this.writer = ws;
    if (prevWriter && prevWriter !== ws) {
      try { prevWriter.send(JSON.stringify({ type: 'state', info: this.info(), writable: false })); } catch {}
    }
    const writable = this.state === 'running';
    ws.send(JSON.stringify({
      type: 'snapshot',
      sequence: this.sequence,
      screen: this.historyText(),
      info: this.info(),
      writable,
      inputWindow: { maxBytes: 1024 * 1024, frameOverheadBytes: 128 },
    }));

    ws.on('message', raw => {
      let msg;
      try { msg = JSON.parse(raw); } catch { return; }
      const seq = Number(msg?.sequence) || 0;
      if (msg?.type === 'write') {
        if (this.state !== 'running') {
          ws.send(JSON.stringify({ type: 'ack', sequence: seq, refusal: 'exited' }));
          return;
        }
        if (this.writer !== ws) {
          ws.send(JSON.stringify({ type: 'ack', sequence: seq, refusal: 'read-only' }));
          return;
        }
        const data = typeof msg.data === 'string' ? msg.data : '';
        if (Buffer.byteLength(data, 'utf8') > MAX_INPUT_BYTES) {
          ws.send(JSON.stringify({ type: 'ack', sequence: seq, refusal: 'too-large' }));
          return;
        }
        try {
          if (!this.proc?.stdin || this.proc.stdin.destroyed || !this.proc.stdin.writable) {
            ws.send(JSON.stringify({ type: 'ack', sequence: seq, refusal: 'write-failed' }));
            return;
          }
          this.proc.stdin.write(data, 'utf8');
          ws.send(JSON.stringify({ type: 'ack', sequence: seq }));
        } catch {
          ws.send(JSON.stringify({ type: 'ack', sequence: seq, refusal: 'write-failed' }));
        }
      } else if (msg?.type === 'resize') {
        if (this.writer === ws && this.state === 'running') {
          this.cols = clamp(msg.cols, 10, 500, this.cols);
          this.rows = clamp(msg.rows, 4, 200, this.rows);
          try {
            if (this.ctrl && !this.ctrl.destroyed && this.ctrl.writable) {
              this.ctrl.write(`R ${this.cols} ${this.rows}\n`);
            }
          } catch { /* ignore */ }
        }
        ws.send(JSON.stringify({ type: 'ack', sequence: seq }));
      }
    });

    ws.once('close', () => {
      this.clients.delete(ws);
      const sock = this.sockets.get(ws);
      const onDrain = this.drainListeners.get(ws);
      if (sock && onDrain) sock.removeListener('drain', onDrain);
      this.drainListeners.delete(ws);
      this.sockets.delete(ws);
      this.updateBackpressure();
      if (this.writer === ws) {
        this.writer = [...this.clients].at(-1) ?? null;
        this.broadcastState();
      }
    });
  }

  close() {
    for (const [ws, onDrain] of this.drainListeners.entries()) {
      this.sockets.get(ws)?.removeListener('drain', onDrain);
    }
    this.drainListeners.clear();
    this.sockets.clear();
    if (this.paused) {
      this.paused = false;
      this.proc?.stdout?.resume();
      this.proc?.stderr?.resume();
    }
    for (const c of this.clients) {
      try { c.close(1000, 'terminal closed'); } catch {}
    }
    this.clients.clear();
    if (this.proc && this.proc.exitCode === null && this.proc.signalCode === null) {
      try { this.proc.kill('SIGHUP'); } catch {}
      setTimeout(() => {
        if (this.proc && this.proc.exitCode === null) {
          try { this.proc.kill('SIGKILL'); } catch {}
        }
      }, 1500).unref?.();
    }
  }
}

export function createTerminalRoutes({ send, readJson, error, resolveEnv }) {
  const terminals = new Map();
  let disposed = false;

  const defaultCwd = () => {
    const ws = `${homedir()}/workspace`;
    return existsSync(ws) ? ws : homedir();
  };

  async function handle(req, res, path) {
    if (!path.startsWith(TERMINAL_PREFIX)) return false;
    if (path === `${TERMINAL_PREFIX}/env` && req.method === 'GET') {
      send(res, 200, {
        v: 1,
        cwd: defaultCwd(),
        shells: detectShells(),
        maxInputBytes: MAX_INPUT_BYTES,
        maxBufferedBytes: 2 * 1024 * 1024,
        maxCols: 500,
        maxRows: 200,
        scrollback: 2000,
        ptyHelper: Boolean(ptyHelperPath()),
      });
      return true;
    }
    if (path === `${TERMINAL_PREFIX}/list` && req.method === 'GET') {
      send(res, 200, { v: 1, terminals: [...terminals.values()].map(t => t.info()) });
      return true;
    }
    if (path === `${TERMINAL_PREFIX}/create` && req.method === 'POST') {
      const body = await readJson(req);
      const id = typeof body.id === 'string' && body.id.trim() ? body.id.trim().slice(0, 128) : randomUUID();
      if (terminals.has(id)) {
        send(res, 200, { v: 1, terminal: terminals.get(id).info() });
        return true;
      }
      if (terminals.size >= MAX_TERMINALS) {
        // 先回收已退出且无客户端连接的旧终端，避免长期使用被 8 个上限卡死
        for (const [oldId, oldTerm] of terminals.entries()) {
          if (oldTerm.state !== 'running' && oldTerm.clients.size === 0) {
            terminals.delete(oldId);
            oldTerm.close();
          }
        }
      }
      if (terminals.size >= MAX_TERMINALS) {
        error(res, 409, 'terminal-limit', `at most ${MAX_TERMINALS} terminals can be open`);
        return true;
      }
      const shells = detectShells();
      const wanted = typeof body.shellPath === 'string' ? shells.find(s => s.path === body.shellPath) : undefined;
      const shell = wanted ?? shells[0];
      const rawCwd = typeof body.cwd === 'string' && body.cwd.trim() ? body.cwd.trim() : defaultCwd();
      const cwd = existsSync(rawCwd) ? rawCwd : defaultCwd();
      const cols = clamp(body.cols, 10, 500, DEFAULT_COLS);
      const rows = clamp(body.rows, 4, 200, DEFAULT_ROWS);
      const env = (await resolveEnv?.().catch(() => undefined)) ?? process.env;
      if (disposed) {
        error(res, 503, 'disposed', 'terminal service is closing');
        return true;
      }
      // Re-check after await so concurrent creates cannot overwrite or exceed MAX_TERMINALS.
      if (terminals.has(id)) {
        send(res, 200, { v: 1, terminal: terminals.get(id).info() });
        return true;
      }
      if (terminals.size >= MAX_TERMINALS) {
        error(res, 409, 'terminal-limit', `at most ${MAX_TERMINALS} terminals can be open`);
        return true;
      }
      const session = new TerminalSession({
        id, shell, cwd, cols, rows,
        title: typeof body.title === 'string' && body.title.trim() ? body.title.trim().slice(0, 120) : undefined,
        env,
      });
      terminals.set(id, session);
      send(res, 200, { v: 1, terminal: session.info() });
      return true;
    }
    if (path === `${TERMINAL_PREFIX}/rename` && req.method === 'POST') {
      const body = await readJson(req);
      const t = terminals.get(String(body.id ?? ''));
      if (!t) { error(res, 404, 'not-found', 'terminal not found'); return true; }
      const title = typeof body.title === 'string' ? body.title.trim().slice(0, 120) : '';
      if (title) { t.title = title; t.broadcastState(); }
      send(res, 200, { v: 1, terminal: t.info() });
      return true;
    }
    if (path === `${TERMINAL_PREFIX}/close` && req.method === 'POST') {
      const body = await readJson(req);
      const id = String(body.id ?? '');
      const t = terminals.get(id);
      if (t) {
        terminals.delete(id);
        t.close();
      }
      send(res, 200, { v: 1, closed: Boolean(t) });
      return true;
    }
    error(res, 404, 'not-found', 'unknown terminal route');
    return true;
  }

  function upgrade(req, socket, head, url) {
    if (disposed) {
      socket.end('HTTP/1.1 503 Service Unavailable\r\nConnection: close\r\nContent-Length: 0\r\n\r\n');
      return;
    }
    const id = url.searchParams.get('id') ?? '';
    const session = terminals.get(id);
    if (!session) {
      socket.end('HTTP/1.1 404 Not Found\r\nConnection: close\r\nContent-Length: 0\r\n\r\n');
      return;
    }
    const ws = acceptUpgrade(req, socket, head, { maxMessage: 2 * 1024 * 1024 });
    if (!ws) return;
    session.attach(ws, socket);
  }

  return {
    handle,
    upgrade,
    dispose() {
      disposed = true;
      for (const t of terminals.values()) t.close();
      terminals.clear();
    },
  };
}
