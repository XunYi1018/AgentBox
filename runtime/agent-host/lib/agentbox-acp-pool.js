// Layer-1 warm ACP subprocess pool for AgentBox.
// Keeps initialized/authenticated ACP processes alive across session/new and session/load
// so opening a new chat or switching sessions reuses the warm process instead of cold-spawning.
import { createHash } from 'node:crypto';

const DEFAULT_MAX_STANDBY_MS = 15 * 60_000;
const SESSION_CLOSE_TIMEOUT_MS = 3_000;

const advertised = value => typeof value === 'object' && value !== null && !Array.isArray(value);
export const supportsAcpClose = init => advertised(init?.agentCapabilities?.sessionCapabilities?.close);

function hashEnv(env) {
  if (!env || typeof env !== 'object') return '';
  const pairs = Object.entries(env)
    .filter(([, value]) => value !== undefined)
    .sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0));
  const hash = createHash('sha256');
  for (const [key, value] of pairs) {
    hash.update(key);
    hash.update('\0');
    hash.update(String(value));
    hash.update('\0');
  }
  return hash.digest('hex').slice(0, 24);
}

export function acpPoolKeyOf({ backendId, command, args = [], env = {}, authMethod = '' }) {
  return JSON.stringify([backendId ?? '', command ?? '', [...args], hashEnv(env), authMethod || '']);
}

function withBoundedTimeout(promise, ms) {
  let timer;
  return Promise.race([
    promise,
    new Promise(resolve => {
      timer = setTimeout(resolve, ms);
      timer.unref?.();
    }),
  ]).finally(() => clearTimeout(timer));
}

class PooledAcpHandle {
  #pool;
  #entry;
  #released = false;
  sessionId = '';

  constructor(pool, entry, handlers) {
    this.#pool = pool;
    this.#entry = entry;
    this.handlers = handlers;
  }

  get alive() {
    return !this.#released && !this.#entry.closed && this.#entry.raw.alive;
  }

  get raw() {
    return this.#entry.raw;
  }

  bindSessionId(sessionId) {
    if (this.#released) return;
    if (this.sessionId && this.sessionId !== sessionId && this.#entry.sessions.get(this.sessionId) === this) {
      this.#entry.sessions.delete(this.sessionId);
    }
    this.sessionId = typeof sessionId === 'string' ? sessionId : '';
    if (this.sessionId) this.#entry.sessions.set(this.sessionId, this);
    if (this.#entry.pendingNewHandle === this) this.#entry.pendingNewHandle = null;
  }

  async runCreate(fn) {
    const prev = this.#entry.setupQueue;
    let releaseQueue;
    this.#entry.setupQueue = new Promise(resolve => { releaseQueue = resolve; });
    await prev;
    if (this.#released || this.#entry.closed) {
      releaseQueue();
      throw new Error('ACP pooled session handle is closed');
    }
    this.#entry.pendingNewHandle = this;
    try {
      return await fn();
    } finally {
      if (this.#entry.pendingNewHandle === this) this.#entry.pendingNewHandle = null;
      releaseQueue();
    }
  }

  request(method, params, receive, receiveError, signal) {
    if (this.#released) return Promise.reject(new Error(`${method}: session handle is closed`));
    return this.#entry.raw.request(method, params, receive, receiveError, signal);
  }

  notify(method, params) {
    if (!this.#released) this.#entry.raw.notify(method, params);
  }

  /** Detach this session from the warm process without killing it. */
  async release({ sessionId, closeSession = true } = {}) {
    if (this.#released) return;
    this.#released = true;
    const sid = sessionId || this.sessionId;
    this.#entry.handles.delete(this);
    if (sid && this.#entry.sessions.get(sid) === this) this.#entry.sessions.delete(sid);
    if (this.#entry.pendingNewHandle === this) this.#entry.pendingNewHandle = null;
    if (closeSession && sid && !this.#entry.closed && this.#entry.raw.alive && supportsAcpClose(this.#entry.init)) {
      await withBoundedTimeout(
        this.#entry.raw.request('session/close', { sessionId: sid }).catch(() => {}),
        SESSION_CLOSE_TIMEOUT_MS,
      );
    }
    this.#pool._afterHandleReleased(this.#entry);
  }

  /** Hard-close the underlying process (cancel timeout or fatal transport error). */
  async close() {
    this.#released = true;
    this.#entry.handles.delete(this);
    if (this.sessionId && this.#entry.sessions.get(this.sessionId) === this) {
      this.#entry.sessions.delete(this.sessionId);
    }
    if (this.#entry.pendingNewHandle === this) this.#entry.pendingNewHandle = null;
    await this.#pool._evictEntry(this.#entry);
  }

  finish(info) {
    this.#entry.raw.finish(info);
  }
}

export class AcpConnectionPool {
  #entries = new Map();
  #singleSessionKeys = new Set();
  #standbyMs;
  #maxStandbyMs;
  #logger;
  #disposed = false;

  constructor({ idleMs = 120 * 60_000, maxStandbyMs = DEFAULT_MAX_STANDBY_MS, logger } = {}) {
    this.#maxStandbyMs = maxStandbyMs;
    this.#logger = logger;
    this.#standbyMs = this.#computeStandbyMs(idleMs);
  }

  #computeStandbyMs(idleMs) {
    if (idleMs === 0) return 0;
    if (idleMs < 0) return this.#maxStandbyMs;
    return Math.min(idleMs, this.#maxStandbyMs);
  }

  get standbyMs() {
    return this.#standbyMs;
  }

  setIdleMs(idleMs) {
    this.#standbyMs = this.#computeStandbyMs(idleMs);
    for (const entry of this.#entries.values()) {
      if (entry.handles.size === 0 && !entry.closed) this.#armStandby(entry);
    }
  }

  markSingleSession(poolKey) {
    if (poolKey) this.#singleSessionKeys.add(poolKey);
  }

  stats() {
    return {
      pooledCount: this.#entries.size,
      entries: [...this.#entries.values()].map(e => ({
        backendId: e.backendId,
        activeSessions: e.handles.size,
        alive: !e.closed && Boolean(e.raw?.alive),
      })),
    };
  }

  /**
   * Acquire a multiplexed handle on a warm initialized/authenticated ACP connection.
   * Returns `null` when pooling is unavailable for this key (disposed, single-session backend
   * already busy, or target sessionId already active on the entry), signaling the caller to
   * spawn a dedicated AcpConnection.
   */
  async acquire({
    backendId,
    launch,
    authMethod = '',
    sessionId = '',
    spawn,
    initialize,
    authenticate,
    handlers,
    discovery,
    host,
    unsupportedRequest,
  }) {
    if (this.#disposed) return null;
    const poolKey = acpPoolKeyOf({
      backendId,
      command: launch.command,
      args: launch.args,
      env: launch.env,
      authMethod,
    });
    const existing = this.#entries.get(poolKey);
    if (existing && !existing.closed) {
      if (this.#singleSessionKeys.has(poolKey) && existing.handles.size > 0) return null;
      if (sessionId && existing.sessions.has(sessionId)) return null;
      this.#clearStandby(existing);
      try {
        await existing.ready;
      } catch {
        // Initializer failed and cleaned up; fall through to spawn a fresh entry.
      }
      if (
        this.#entries.get(poolKey) === existing &&
        !existing.closed &&
        existing.raw?.alive &&
        !(this.#singleSessionKeys.has(poolKey) && existing.handles.size > 0) &&
        !(sessionId && existing.sessions.has(sessionId))
      ) {
        const handle = new PooledAcpHandle(this, existing, handlers);
        existing.handles.add(handle);
        if (sessionId) handle.bindSessionId(sessionId);
        if (discovery) {
          existing.discoveries.add(discovery);
          discovery.init = existing.init;
          discovery.connections ??= new Map();
          discovery.connections.set(existing.raw, { init: existing.init, host, env: existing.env });
        }
        return { handle, init: existing.init, reused: true, poolKey };
      }
    }

    const entry = {
      key: poolKey,
      backendId,
      command: launch.command,
      args: [...(launch.args ?? [])],
      env: launch.env,
      authMethod,
      raw: null,
      init: undefined,
      ready: null,
      handles: new Set(),
      sessions: new Map(),
      pendingNewHandle: null,
      setupQueue: Promise.resolve(),
      standbyTimer: null,
      discoveries: new Set(discovery ? [discovery] : []),
      closed: false,
    };

    const routeHandle = params => {
      const sid = typeof params?.sessionId === 'string' ? params.sessionId : '';
      if (sid && entry.sessions.has(sid)) return entry.sessions.get(sid);
      if (entry.pendingNewHandle) return entry.pendingNewHandle;
      if (entry.handles.size === 1) return entry.handles.values().next().value;
      return undefined;
    };

    const muxHandlers = {
      notification: (method, params) => {
        if (entry.closed) return;
        const target = routeHandle(params);
        target?.handlers.notification(method, params);
      },
      request: (method, params) => {
        if (entry.closed) {
          return method === 'session/request_permission'
            ? Promise.resolve({ outcome: { outcome: 'cancelled' } })
            : Promise.reject(unsupportedRequest ? unsupportedRequest(method) : new Error(`${method} is not supported`));
        }
        const target = routeHandle(params);
        if (target) return target.handlers.request(method, params);
        if (method === 'session/request_permission') return Promise.resolve({ outcome: { outcome: 'cancelled' } });
        return Promise.reject(unsupportedRequest ? unsupportedRequest(method) : new Error(`${method} is not supported`));
      },
      stderr: line => {
        const target = entry.pendingNewHandle ?? entry.handles.values().next().value;
        if (target) target.handlers.stderr(line);
        else this.#logger?.debug?.(`agents[pool:${backendId}]: ${line}`);
      },
      exit: info => {
        if (entry.closed) return;
        entry.closed = true;
        this.#clearStandby(entry);
        if (this.#entries.get(poolKey) === entry) this.#entries.delete(poolKey);
        for (const disc of entry.discoveries) disc.connections?.delete(entry.raw);
        entry.discoveries.clear();
        const active = [...entry.handles];
        entry.handles.clear();
        entry.sessions.clear();
        entry.pendingNewHandle = null;
        for (const handle of active) handle.handlers.exit(info);
      },
    };

    const handle = new PooledAcpHandle(this, entry, handlers);
    entry.handles.add(handle);
    if (sessionId) handle.bindSessionId(sessionId);
    this.#entries.set(poolKey, entry);

    let init;
    entry.ready = (async () => {
      entry.raw = spawn(launch, muxHandlers);
      const initialized = await initialize(entry.raw);
      await authenticate?.(entry.raw, initialized);
      entry.init = initialized;
      return initialized;
    })();

    try {
      init = await entry.ready;
    } catch (error) {
      entry.handles.delete(handle);
      if (sessionId && entry.sessions.get(sessionId) === handle) entry.sessions.delete(sessionId);
      await this._evictEntry(entry);
      throw error;
    }

    if (this.#disposed || entry.closed || !entry.raw.alive) {
      await this._evictEntry(entry);
      throw new Error(`${backendId}: pooled ACP process closed during initialization`);
    }

    if (discovery) {
      discovery.init = init;
      discovery.connections ??= new Map();
      discovery.connections.set(entry.raw, { init, host, env: entry.env });
    }
    return { handle, init, reused: false, poolKey };
  }

  /**
   * Borrow a warm initialized connection for read-only catalog (`session/list`) or
   * read-only replay (`session/load`) without cold-spawning a new process.
   */
  borrow({ backendId, command, args, env, authMethod }) {
    if (this.#disposed) return undefined;
    if (command !== undefined && args !== undefined && env !== undefined) {
      const key = acpPoolKeyOf({ backendId, command, args, env, authMethod: authMethod ?? '' });
      const exact = this.#entries.get(key);
      if (exact && !exact.closed && exact.init && exact.raw?.alive) {
        return { connection: exact.raw, init: exact.init, entry: exact };
      }
    }
    for (const entry of this.#entries.values()) {
      if (entry.backendId !== backendId || entry.closed || !entry.init || !entry.raw?.alive) continue;
      if (command !== undefined && entry.command !== command) continue;
      return { connection: entry.raw, init: entry.init, entry };
    }
    return undefined;
  }

  /**
   * Read-only official ACP `session/load` replay on an existing warm pooled process
   * (zero external disk reads, e.g. for Antigravity `@history-session` context extraction).
   * Returns collected `session/update` payloads, or `null` if no suitable warm entry exists
   * or the session is currently active on that entry.
   */
  async replayOnWarm({ backendId, sessionId, cwd, timeoutMs = 8_000 }) {
    const borrowed = this.borrow({ backendId });
    if (!borrowed) return null;
    const { entry, init } = borrowed;
    if (init.agentCapabilities?.loadSession !== true) return null;
    if (entry.sessions.has(sessionId)) return null;
    if (this.#singleSessionKeys.has(entry.key) && entry.handles.size > 0) return null;

    this.#clearStandby(entry);
    const MAX_REPLAY_UPDATES = 2_000;
    const MAX_REPLAY_BYTES = 2 * 1024 * 1024;
    const updates = [];
    let replayBytes = 0;
    let capped = false;
    const handle = new PooledAcpHandle(this, entry, {
      notification: (method, params) => {
        if (capped || method !== 'session/update' || params?.sessionId !== sessionId || !params.update) return;
        if (updates.length >= MAX_REPLAY_UPDATES) {
          capped = true;
          return;
        }
        let size = 0;
        try { size = Buffer.byteLength(JSON.stringify(params.update), 'utf8'); } catch { return; }
        if (replayBytes + size > MAX_REPLAY_BYTES) {
          capped = true;
          return;
        }
        replayBytes += size;
        updates.push(params.update);
      },
      request: method =>
        method === 'session/request_permission'
          ? Promise.resolve({ outcome: { outcome: 'cancelled' } })
          : Promise.reject(new Error(`${method} is not supported during replay`)),
      stderr: () => {},
      exit: () => {},
    });
    entry.handles.add(handle);
    handle.bindSessionId(sessionId);
    let timer;
    try {
      await Promise.race([
        entry.raw.request('session/load', { sessionId, cwd, mcpServers: [] }),
        new Promise((_, reject) => {
          timer = setTimeout(() => reject(new Error('replay timeout')), timeoutMs);
          timer.unref?.();
        }),
      ]);
      return updates;
    } catch {
      return updates.length > 0 ? updates : null;
    } finally {
      clearTimeout(timer);
      await handle.release({ sessionId, closeSession: true }).catch(() => {});
    }
  }

  _afterHandleReleased(entry) {
    if (entry.closed || entry.handles.size > 0) return;
    if (this.#disposed || this.#standbyMs <= 0) {
      void this._evictEntry(entry);
      return;
    }
    this.#armStandby(entry);
  }

  #clearStandby(entry) {
    if (entry.standbyTimer !== null) {
      clearTimeout(entry.standbyTimer);
      entry.standbyTimer = null;
    }
  }

  #armStandby(entry) {
    this.#clearStandby(entry);
    if (this.#standbyMs <= 0) {
      void this._evictEntry(entry);
      return;
    }
    entry.standbyTimer = setTimeout(() => {
      entry.standbyTimer = null;
      if (entry.handles.size === 0) void this._evictEntry(entry);
    }, this.#standbyMs);
    entry.standbyTimer.unref?.();
  }

  async _evictEntry(entry) {
    this.#clearStandby(entry);
    if (this.#entries.get(entry.key) === entry) this.#entries.delete(entry.key);
    for (const disc of entry.discoveries) disc.connections?.delete(entry.raw);
    entry.discoveries.clear();
    const wasClosed = entry.closed;
    entry.closed = true;
    const remaining = [...entry.handles];
    entry.handles.clear();
    entry.sessions.clear();
    entry.pendingNewHandle = null;
    if (!wasClosed) {
      for (const handle of remaining) {
        try { handle.handlers.exit({ code: null, signal: null, expected: true }); } catch { /* ignore */ }
      }
    }
    const raw = entry.raw;
    if (raw) {
      try { await raw.close(); } catch { /* ignore shutdown errors */ }
    }
  }

  async closeBackend(backendId) {
    const targets = [];
    for (const entry of this.#entries.values()) {
      if (!backendId || entry.backendId === backendId) targets.push(entry);
    }
    if (!backendId) {
      this.#singleSessionKeys.clear();
    } else {
      const prefix = `[${JSON.stringify(backendId)},`;
      for (const key of this.#singleSessionKeys) {
        if (key.startsWith(prefix)) this.#singleSessionKeys.delete(key);
      }
    }
    await Promise.all(targets.map(entry => this._evictEntry(entry)));
  }

  async dispose() {
    this.#disposed = true;
    await this.closeBackend();
  }
}
