// AgentBox 统一生态管理路由（多 Agent 插件/扩展 + Skills 管理 + MCP 服务器管理）
// 路由前缀：/dsh-go/v1/ecosystem/*
// 全量兼容 Antigravity (acp:agy)、MiniMax Code (acp:mcode)、DeepSeek Harness (acp:dsh)、
// Pi Agent (acp:pi)、Claude Code、Codex 以及各 Agent 内置/插件附带的 Skills 与 MCP。
import { execFile } from 'node:child_process';
import { randomUUID } from 'node:crypto';
import { existsSync } from 'node:fs';
import { mkdir, readdir, readFile, rename, rm, stat, writeFile } from 'node:fs/promises';
import { homedir } from 'node:os';
import { delimiter, dirname, join } from 'node:path';
import { promisify } from 'node:util';
import { queryAgentQuota, queryAgyQuota, queryUsageStats, resetUsageStats } from './agentbox-telemetry.js';

const execFileAsync = promisify(execFile);
const MCODE_MARKET_TTL_MS = 6 * 60 * 60 * 1000;
const AGY_PLUGIN_LIST_TTL_MS = 15_000;
let mcodeMarketMemCache = null; // { updatedAt, installed, available }
let mcodeMarketInFlight = null;
let agyPluginListCache = null; // { at, home, list }

const UNSAFE_KEYS = new Set(['__proto__', 'constructor', 'prototype']);
const hasOwnKey = (obj, key) => obj != null && typeof obj === 'object' && !UNSAFE_KEYS.has(key) && Object.hasOwn(obj, key);

function assertSafeCliArg(value, label) {
  const trimmed = typeof value === 'string' ? value.trim() : '';
  if (!trimmed || trimmed.startsWith('-') || trimmed.includes('\0')) {
    throw new Error(`invalid ${label}`);
  }
  return trimmed;
}

async function openSqliteSafe(dbPath, { readOnly = true } = {}) {
  if (!existsSync(dbPath)) return null;
  try {
    const { DatabaseSync } = await import('node:sqlite');
    const db = new DatabaseSync(dbPath, { readOnly });
    try { db.exec('PRAGMA busy_timeout = 3000;'); } catch { /* ignore */ }
    return db;
  } catch {
    return null;
  }
}

export const ECOSYSTEM_PREFIX = '/dsh-go/v1/ecosystem';

const PLUGIN_AGENTS = [
  { id: 'acp:agy', key: 'agy', label: 'Antigravity', kind: 'agy-plugin' },
  { id: 'acp:mcode', key: 'mcode', label: 'MiniMax Code', kind: 'mcode-plugin' },
  { id: 'acp:dsh', key: 'dsh', label: 'DeepSeek Harness (DSH)', kind: 'dsh-plugin' },
  { id: 'acp:pi', key: 'pi', label: 'Pi Agent', kind: 'pi-extension' },
];

const SKILL_SCOPES = [
  { id: 'acp:agy', label: 'Antigravity', rel: ['.gemini', 'config', 'skills'], extraRel: [['.gemini', 'antigravity', 'skills']] },
  { id: 'acp:mcode', label: 'MiniMax Code', rel: ['.minimax', 'skills'] },
  { id: 'shared', label: '全局共享 (~/.agents)', rel: ['.agents', 'skills'] },
  { id: 'acp:dsh', label: 'DeepSeek Harness', rel: ['.dsh', 'skills'] },
  { id: 'acp:pi', label: 'Pi Agent', rel: ['.pi', 'agent', 'skills'] },
  { id: 'claude', label: 'Claude Code', rel: ['.claude', 'skills'] },
  { id: 'codex', label: 'Codex', rel: ['.codex', 'skills'] },
];

const BUILTIN_SKILL_SOURCES = [
  {
    scope: 'acp:agy',
    scopeLabel: 'Antigravity',
    activeRel: ['.gemini', 'antigravity-cli', 'builtin', 'skills'],
    disabledRel: ['.gemini', 'antigravity-cli', 'builtin', 'skills-disabled'],
  },
  {
    scope: 'acp:mcode',
    scopeLabel: 'MiniMax Code',
    activeRel: ['.minimax', '.builtin-skills'],
    disabledRel: ['.minimax', '.builtin-skills-disabled'],
  },
];

function home() {
  return process.env.HOME || homedir();
}

function safeSlug(input) {
  const cleaned = String(input ?? '')
    .trim()
    .toLowerCase()
    .replace(/[^a-z0-9._-]+/g, '-')
    .replace(/^[-.]+|[-.]+$/g, '');
  if (!cleaned || cleaned === '.' || cleaned === '..' || cleaned.includes('/') || cleaned.includes('\\')) {
    return null;
  }
  return cleaned.slice(0, 80);
}

function normalizeAgentId(raw) {
  const v = String(raw ?? '').trim().toLowerCase();
  if (v === 'agy' || v === 'antigravity' || v === 'acp:agy') return 'acp:agy';
  if (v === 'mcode' || v === 'minimax' || v === 'acp:mcode') return 'acp:mcode';
  if (v === 'pi' || v === 'acp:pi') return 'acp:pi';
  if (v === 'dsh' || v === 'acp:dsh') return 'acp:dsh';
  return 'acp:agy';
}

async function readJsonSafe(filePath, fallback) {
  try {
    return JSON.parse(await readFile(filePath, 'utf8'));
  } catch {
    return fallback;
  }
}

async function writeJsonAtomic(filePath, data, { mode = 0o600 } = {}) {
  await mkdir(dirname(filePath), { recursive: true });
  const tmp = `${filePath}.${randomUUID()}.tmp`;
  try {
    await writeFile(tmp, `${JSON.stringify(data, null, 2)}\n`, { encoding: 'utf8', mode });
    await rename(tmp, filePath);
  } catch (err) {
    await rm(tmp, { force: true }).catch(() => {});
    throw err;
  }
}

function safePluginDirName(raw) {
  const name = String(raw ?? '').trim();
  if (!name || name === '.' || name === '..' || name.includes('/') || name.includes('\\') || name.includes('\0')) {
    return null;
  }
  return name;
}

async function runCli(bin, args, { env, timeout = 90_000 } = {}) {
  const execEnv = { ...process.env, ...(env ?? {}) };
  try {
    const { stdout, stderr } = await execFileAsync(bin, args, {
      env: execEnv,
      timeout,
      maxBuffer: 4 * 1024 * 1024,
    });
    return { ok: true, stdout: String(stdout ?? ''), stderr: String(stderr ?? '') };
  } catch (err) {
    return {
      ok: false,
      code: err?.code,
      stdout: String(err?.stdout ?? ''),
      stderr: String(err?.stderr ?? err?.message ?? 'command failed'),
    };
  }
}

async function commandAvailable(bin, env) {
  const pathStr = String(env?.PATH || process.env.PATH || '/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin');
  const extraDirs = [
    join(home(), '.local', 'bin'),
    join(home(), 'bin'),
    '/usr/local/bin',
    '/usr/bin',
    '/opt/node/bin',
  ];
  const dirs = [...new Set([...pathStr.split(delimiter).filter(Boolean), ...extraDirs])];
  for (const dir of dirs) {
    if (existsSync(join(dir, bin))) return true;
  }
  return false;
}

// ============================================================================
// 1. 多 Agent 插件 / 扩展管理 (Antigravity / MiniMax Code / DSH / Pi Agent)
// ============================================================================

async function listAgyPlugins(env, { forceRefresh = false } = {}) {
  const currentHome = home();
  const installed = await commandAvailable('agy', env);
  const configPath = join(currentHome, '.gemini', 'config', 'config.json');
  const config = await readJsonSafe(configPath, {});
  const configPlugins = config?.plugins && typeof config.plugins === 'object' ? config.plugins : {};
  const byId = new Map();

  async function readAgyPluginMeta(dir) {
    for (const rel of [['plugin.json'], ['.antigravity-plugin', 'plugin.json'], ['.gemini-plugin', 'plugin.json'], ['package.json']]) {
      const m = await readJsonSafe(join(dir, ...rel), null);
      if (m && typeof m === 'object') return m;
    }
    return null;
  }

  async function scanAgyPluginDir(baseDir, source, removable) {
    let entries;
    try {
      entries = await readdir(baseDir, { withFileTypes: true });
    } catch {
      return;
    }
    for (const ent of entries) {
      if (!ent.isDirectory() && !ent.isSymbolicLink()) continue;
      if (ent.name.startsWith('.')) continue;
      const full = join(baseDir, ent.name);
      const meta = await readAgyPluginMeta(full);
      const id = String(meta?.name || ent.name);
      const cfgEntry = hasOwnKey(configPlugins, id)
        ? configPlugins[id]
        : (hasOwnKey(configPlugins, ent.name) ? configPlugins[ent.name] : undefined);
      const enabled = typeof cfgEntry?.enabled === 'boolean'
        ? cfgEntry.enabled
        : meta?.disabled !== true;
      byId.set(id, {
        id,
        packageName: id,
        name: meta?.displayName || meta?.name || ent.name,
        version: typeof meta?.version === 'string' ? meta.version : '',
        description: typeof meta?.description === 'string' ? meta.description : '',
        source,
        installed: true,
        enabled,
        toggleable: true,
        removable,
        kind: 'agy-plugin',
      });
    }
  }

  await scanAgyPluginDir(join(currentHome, '.gemini', 'antigravity-cli', 'builtin', 'plugins'), 'builtin', false);
  await scanAgyPluginDir(join(currentHome, '.gemini', 'config', 'plugins'), 'user', true);
  await scanAgyPluginDir(join(currentHome, '.gemini', 'antigravity', 'plugins'), 'user', true);

  if (installed) {
    const now = Date.now();
    let list = null;
    if (!forceRefresh && agyPluginListCache && agyPluginListCache.home === currentHome && (now - agyPluginListCache.at) < AGY_PLUGIN_LIST_TTL_MS) {
      list = agyPluginListCache.list;
    } else {
      const res = await runCli('agy', ['plugin', 'list', '--json'], { env, timeout: 12_000 });
      if (res.ok && res.stdout.trim()) {
        try {
          const parsed = JSON.parse(res.stdout);
          if (Array.isArray(parsed)) {
            list = parsed;
            agyPluginListCache = { at: now, home: currentHome, list };
          }
        } catch {}
      }
    }
    if (Array.isArray(list)) {
      for (const item of list) {
        const id = String(item?.id || item?.name || '').trim();
        if (!id) continue;
        const prev = byId.get(id);
        byId.set(id, {
          id,
          packageName: id,
          name: item?.displayName || item?.name || prev?.name || id,
          version: typeof item?.version === 'string' ? item.version : (prev?.version ?? ''),
          description: typeof item?.description === 'string' ? item.description : (prev?.description ?? ''),
          source: item?.source || prev?.source || 'marketplace',
          installed: true,
          enabled: typeof item?.enabled === 'boolean' ? item.enabled : (prev?.enabled ?? true),
          toggleable: true,
          removable: prev ? prev.removable : item?.builtin !== true,
          kind: 'agy-plugin',
        });
      }
    }
  }

  return {
    agent: 'acp:agy',
    agentLabel: 'Antigravity',
    installed,
    installHint: '插件名、目录、ZIP 或 plugin@marketplace，例如 github@official',
    plugins: [...byId.values()].sort((a, b) => a.name.localeCompare(b.name)),
  };
}

async function listDshPlugins(env) {
  const baseDir = join(home(), '.dsh');
  const activeDir = join(baseDir, 'plugins');
  const disabledDir = join(baseDir, 'plugins-disabled');
  const acpProfileDir = join(baseDir, 'profiles', 'acp');
  const acpPkgPath = join(acpProfileDir, 'package.json');
  const disabledProfilePath = join(acpProfileDir, 'agentbox-disabled-plugins.json');
  const installed = await commandAvailable('dsh', env);
  const byId = new Map();

  async function scanDir(dir, enabled) {
    let entries;
    try {
      entries = await readdir(dir, { withFileTypes: true });
    } catch {
      return;
    }
    for (const ent of entries) {
      if (!ent.isDirectory() && !ent.isSymbolicLink()) continue;
      if (ent.name.startsWith('.')) continue;
      const full = join(dir, ent.name);
      const pkg = await readJsonSafe(join(full, 'package.json'), null);
      const id = pkg?.name || ent.name;
      byId.set(ent.name, {
        id: ent.name,
        packageName: id,
        name: pkg?.displayName || pkg?.name || ent.name,
        version: typeof pkg?.version === 'string' ? pkg.version : '',
        description: typeof pkg?.description === 'string' ? pkg.description : '',
        source: 'local',
        installed: true,
        enabled,
        toggleable: true,
        removable: true,
        kind: 'dsh-plugin',
      });
    }
  }

  await scanDir(activeDir, true);
  await scanDir(disabledDir, false);

  // 读取 DSH acp profile 的 pnpm 插件依赖（dsh plugin --profile acp add <pkg>）
  const acpPkg = await readJsonSafe(acpPkgPath, null);
  const disabledMap = await readJsonSafe(disabledProfilePath, {});
  const deps = acpPkg?.dependencies && typeof acpPkg.dependencies === 'object' ? acpPkg.dependencies : {};
  for (const [pkgName, verSpec] of Object.entries(deps)) {
    if (!pkgName || UNSAFE_KEYS.has(pkgName) || byId.has(pkgName)) continue;
    const modPkg = await readJsonSafe(join(acpProfileDir, 'node_modules', pkgName, 'package.json'), null);
    byId.set(pkgName, {
      id: pkgName,
      packageName: pkgName,
      name: modPkg?.displayName || modPkg?.name || pkgName,
      version: modPkg?.version || String(verSpec ?? '').replace(/^[\^~]/, ''),
      description: typeof modPkg?.description === 'string' ? modPkg.description : '',
      source: 'acp-profile',
      installed: true,
      enabled: true,
      toggleable: true,
      removable: true,
      kind: 'dsh-plugin',
    });
  }
  for (const [pkgName, info] of Object.entries(disabledMap && typeof disabledMap === 'object' ? disabledMap : {})) {
    if (!pkgName || UNSAFE_KEYS.has(pkgName) || byId.has(pkgName)) continue;
    byId.set(pkgName, {
      id: pkgName,
      packageName: pkgName,
      name: info?.name || pkgName,
      version: String(info?.version ?? '').replace(/^[\^~]/, ''),
      description: String(info?.description ?? ''),
      source: 'acp-profile',
      installed: true,
      enabled: false,
      toggleable: true,
      removable: true,
      kind: 'dsh-plugin',
    });
  }

  return {
    agent: 'acp:dsh',
    agentLabel: 'DeepSeek Harness (DSH)',
    installed,
    installHint: 'npm 插件包名（安装到 acp 配置），例如 @deepseek-ai/dsh-plugin-xxx',
    plugins: [...byId.values()].sort((a, b) => a.name.localeCompare(b.name)),
  };
}

/** 扫描 ~/.minimax/v2/plugin-cache 建立 pluginName -> { dir, meta, market } 索引。 */
async function indexMcodePluginCache() {
  const cacheRoot = join(home(), '.minimax', 'v2', 'plugin-cache');
  const byName = new Map();
  let markets;
  try {
    markets = await readdir(cacheRoot, { withFileTypes: true });
  } catch {
    return byName;
  }
  for (const mkt of markets) {
    if (!mkt.isDirectory() || mkt.name.startsWith('.')) continue;
    const mktDir = join(cacheRoot, mkt.name);
    let trees;
    try {
      trees = await readdir(mktDir, { withFileTypes: true });
    } catch {
      continue;
    }
    for (const tree of trees) {
      if (!tree.isDirectory() || tree.name.startsWith('.')) continue;
      const treeDir = join(mktDir, tree.name);
      const meta =
        (await readJsonSafe(join(treeDir, '.minimax-plugin', 'plugin.json'), null))
        ?? (await readJsonSafe(join(treeDir, 'plugin.json'), null))
        ?? (await readJsonSafe(join(treeDir, 'package.json'), null));
      const shortName = String(meta?.name || '').trim();
      if (!shortName) continue;
      let mtime = 0;
      try { mtime = (await stat(treeDir)).mtimeMs; } catch {}
      const prev = byName.get(shortName);
      if (!prev || mtime >= prev.mtime) {
        byName.set(shortName, { dir: treeDir, meta, market: mkt.name, mtime });
      }
    }
  }
  return byName;
}

/**
 * 毫秒级读取 MiniMax Code v2 SQLite（~/.minimax/v2/sqlite/runtime-state.sqlite）中
 * 已安装的官方插件状态（local_runtime_plugin_official_state），不启动任何子进程。
 */
async function readMcodeOfficialStateFromSqlite() {
  const dbPath = join(home(), '.minimax', 'v2', 'sqlite', 'runtime-state.sqlite');
  const byName = new Map();
  const db = await openSqliteSafe(dbPath, { readOnly: true });
  if (!db) return byName;
  try {
    const rows = db.prepare(
      'SELECT principal_id, deployment, state_json, updated_at_ms FROM local_runtime_plugin_official_state ORDER BY updated_at_ms DESC',
    ).all();
    for (const row of rows) {
      let state;
      try { state = JSON.parse(String(row?.state_json ?? '{}')); } catch { continue; }
      const installs = Array.isArray(state?.installations) ? state.installations : [];
      for (const item of installs) {
        const shortName = String(item?.name || '').trim();
        if (!shortName || byName.has(shortName)) continue;
        if (item?.installed === false) continue;
        const pkg = item?.package && typeof item.package === 'object' ? item.package : {};
        byName.set(shortName, {
          id: `${shortName}@official`,
          shortName,
          market: 'official',
          version: typeof pkg.version === 'string' ? pkg.version : '',
          contentDigest: typeof pkg.contentDigest === 'string' ? pkg.contentDigest : '',
          installed: true,
          enabled: item?.enabled !== false,
          principalId: String(row?.principal_id ?? ''),
          deployment: String(row?.deployment ?? ''),
        });
      }
    }
  } catch {
    // 兼容旧版未初始化 v2 sqlite 的环境
  } finally {
    try { db.close(); } catch {}
  }
  return byName;
}

/** 直接更新 SQLite 中官方插件的 enabled 状态（用于账号同步型官方插件在 CLI 返回未找到时的兜底落盘）。 */
async function setMcodeOfficialEnabledInSqlite(shortName, enabled) {
  const dbPath = join(home(), '.minimax', 'v2', 'sqlite', 'runtime-state.sqlite');
  const db = await openSqliteSafe(dbPath, { readOnly: false });
  if (!db) return false;
  let inTx = false;
  try {
    db.exec('BEGIN IMMEDIATE;');
    inTx = true;
    const rows = db.prepare(
      'SELECT principal_id, deployment, state_json FROM local_runtime_plugin_official_state',
    ).all();
    let changed = false;
    const now = Date.now();
    const upd = db.prepare(
      'UPDATE local_runtime_plugin_official_state SET state_json = ?, updated_at_ms = ? WHERE principal_id = ? AND deployment = ?',
    );
    for (const row of rows) {
      let state;
      try { state = JSON.parse(String(row?.state_json ?? '{}')); } catch { continue; }
      const installs = Array.isArray(state?.installations) ? state.installations : [];
      let rowDirty = false;
      for (const item of installs) {
        if (String(item?.name || '').trim() === shortName) {
          item.enabled = Boolean(enabled);
          rowDirty = true;
          changed = true;
        }
      }
      if (rowDirty) {
        upd.run(JSON.stringify(state), now, row.principal_id, row.deployment);
      }
    }
    db.exec('COMMIT;');
    inTx = false;
    return changed;
  } catch {
    if (inTx) {
      try { db.exec('ROLLBACK;'); } catch {}
    }
    return false;
  } finally {
    try { db.close(); } catch {}
  }
}

/** 快速统计插件目录内的 skills 与 mcpServer 数量（纯本地 fs，<2ms）。 */
async function countPluginDirCaps(dir) {
  let skillCount = 0;
  let mcpCount = 0;
  if (!dir) return { skillCount, mcpCount };
  try {
    const ents = await readdir(join(dir, 'skills'), { withFileTypes: true });
    for (const ent of ents) {
      if ((ent.isDirectory() || ent.isSymbolicLink()) && !ent.name.startsWith('.') && existsSync(join(dir, 'skills', ent.name, 'SKILL.md'))) {
        skillCount++;
      }
    }
  } catch {}
  try {
    const files = await readdir(dir);
    for (const f of files) {
      if (!f.endsWith('mcp.json')) continue;
      const doc = await readJsonSafe(join(dir, f), null);
      const obj = doc?.mcpServers && typeof doc.mcpServers === 'object' ? doc.mcpServers : doc;
      if (obj && typeof obj === 'object') {
        for (const v of Object.values(obj)) {
          if (v && typeof v === 'object' && (v.command || v.url || v.serverUrl)) mcpCount++;
        }
      }
    }
  } catch {}
  return { skillCount, mcpCount };
}

function mcodeMarketCachePath(dataRoot) {
  return dataRoot ? join(dataRoot, 'mcode-marketplace-cache.json') : join(home(), '.dsh-go', 'agents', 'mcode-marketplace-cache.json');
}

/** 仅用 SQLite + plugin-cache + ~/.minimax/plugins 毫秒级获取「已安装」MiniMax 插件表（零子进程，供 Skills/MCP/Plugins 共用）。 */
async function readMcodeInstalledFast() {
  const [sqliteMap, cacheIndex] = await Promise.all([
    readMcodeOfficialStateFromSqlite(),
    indexMcodePluginCache(),
  ]);
  const installedByName = new Map();
  for (const [shortName, st] of sqliteMap.entries()) {
    const cached = cacheIndex.get(shortName);
    const meta = cached?.meta ?? null;
    const caps = await countPluginDirCaps(cached?.dir);
    installedByName.set(shortName, {
      id: st.id,
      shortName,
      market: st.market,
      displayName: String(meta?.displayName || meta?.name || shortName),
      version: st.version || (typeof meta?.version === 'string' ? meta.version : ''),
      description: typeof meta?.description === 'string' ? meta.description : '',
      author: typeof meta?.author === 'string' ? meta.author : (meta?.author?.name || ''),
      installed: true,
      enabled: st.enabled,
      skillCount: caps.skillCount,
      mcpCount: caps.mcpCount,
      appCount: 0,
      dir: cached?.dir || '',
    });
  }
  return { installedByName, cacheIndex };
}

/** 后台或冷启动拉取 mcode plugin list --available --json，并持久化到磁盘缓存（60s 超时兼容 Proot）。 */
async function fetchMcodeMarketFromCli(env, dataRoot) {
  if (mcodeMarketInFlight) return mcodeMarketInFlight;
  mcodeMarketInFlight = (async () => {
    const jsonRes = await runCli('mcode', ['plugin', 'list', '--available', '--json'], { env, timeout: 60_000 });
    if (!jsonRes.ok || !jsonRes.stdout.trim()) return null;
    try {
      const parsed = JSON.parse(jsonRes.stdout);
      const parseItem = (item, forceInstalled) => {
        const id = String(item?.pluginId || item?.id || '').trim();
        const shortName = String(item?.name || id.split('@')[0] || '').trim();
        if (!id || !shortName) return null;
        return {
          id,
          shortName,
          market: String(item?.marketplaceName || id.split('@')[1] || 'official'),
          displayName: String(item?.displayName || shortName),
          version: typeof item?.version === 'string' ? item.version : '',
          description: typeof item?.description === 'string' ? item.description : '',
          author: typeof item?.author === 'string' ? item.author : '',
          installed: forceInstalled,
          enabled: forceInstalled ? item?.enabled !== false : false,
          skillCount: Number(item?.capabilities?.skillCount ?? 0) || 0,
          mcpCount: Number(item?.capabilities?.mcpServerCount ?? 0) || 0,
          appCount: Number(item?.capabilities?.appCount ?? 0) || 0,
        };
      };
      const installed = (Array.isArray(parsed?.installed) ? parsed.installed : [])
        .map(i => parseItem(i, true)).filter(Boolean);
      const available = (Array.isArray(parsed?.available) ? parsed.available : [])
        .map(i => parseItem(i, false)).filter(Boolean);
      const snap = { updatedAt: Date.now(), installed, available };
      mcodeMarketMemCache = snap;
      await writeJsonAtomic(mcodeMarketCachePath(dataRoot), snap).catch(() => {});
      return snap;
    } catch {
      return null;
    }
  })().finally(() => {
    mcodeMarketInFlight = null;
  });
  return mcodeMarketInFlight;
}

/** 读取官方市场目录：优先内存/磁盘缓存（<5ms），过期后静默后台刷新，冷启动才同步等待 CLI。 */
async function readMcodeMarketplaceCached(env, dataRoot, { forceRefresh = false } = {}) {
  const now = Date.now();
  if (!forceRefresh && mcodeMarketMemCache && (now - mcodeMarketMemCache.updatedAt) < MCODE_MARKET_TTL_MS) {
    return mcodeMarketMemCache;
  }
  const disk = await readJsonSafe(mcodeMarketCachePath(dataRoot), null);
  if (!forceRefresh && disk && Array.isArray(disk.available) && disk.available.length > 0) {
    mcodeMarketMemCache = disk;
    if ((now - Number(disk.updatedAt || 0)) >= MCODE_MARKET_TTL_MS) {
      void fetchMcodeMarketFromCli(env, dataRoot);
    }
    return disk;
  }
  const fresh = await fetchMcodeMarketFromCli(env, dataRoot);
  return fresh ?? disk ?? { updatedAt: 0, installed: [], available: [] };
}

async function listMcodePlugins(env, dataRoot, { forceRefresh = false } = {}) {
  const baseDir = join(home(), '.minimax', 'plugins');
  const installed = await commandAvailable('mcode', env);
  const byId = new Map();
  const byShort = new Map();
  const { installedByName, cacheIndex } = await readMcodeInstalledFast();

  async function readMeta(name) {
    const clean = name.split('@')[0];
    const p1 = await readJsonSafe(join(baseDir, clean, '.minimax-plugin', 'plugin.json'), null);
    if (p1) return p1;
    const p2 = await readJsonSafe(join(baseDir, clean, 'plugin.json'), null);
    if (p2) return p2;
    const p3 = await readJsonSafe(join(baseDir, clean, 'package.json'), null);
    if (p3) return p3;
    return cacheIndex.get(clean)?.meta ?? null;
  }

  // 1) 官方市场完整目录（带磁盘+内存缓存，毫秒级命中；包含中文 displayName / 描述 / 能力数）
  const market = installed
    ? await readMcodeMarketplaceCached(env, dataRoot, { forceRefresh })
    : { installed: [], available: [] };
  const marketMetaByShort = new Map();
  for (const item of [...(market.installed ?? []), ...(market.available ?? [])]) {
    if (item?.shortName) marketMetaByShort.set(item.shortName, item);
  }

  // 2) 合并已安装插件：SQLite 官方账号态（24+）+ CLI installed
  for (const st of installedByName.values()) {
    const mkt = marketMetaByShort.get(st.shortName);
    const meta = await readMeta(st.shortName);
    const entry = {
      id: st.id,
      packageName: st.id,
      name: mkt?.displayName || st.displayName || meta?.displayName || meta?.name || st.shortName,
      version: st.version || mkt?.version || (typeof meta?.version === 'string' ? meta.version : ''),
      description: mkt?.description || st.description || (typeof meta?.description === 'string' ? meta.description : ''),
      author: mkt?.author || st.author || '',
      source: st.market,
      installed: true,
      enabled: st.enabled,
      toggleable: true,
      removable: true,
      skillCount: mkt?.skillCount || st.skillCount || 0,
      mcpCount: mkt?.mcpCount || st.mcpCount || 0,
      appCount: mkt?.appCount || st.appCount || 0,
      kind: 'mcode-plugin',
    };
    byId.set(entry.id, entry);
    byShort.set(st.shortName, entry);
  }

  for (const st of market.installed ?? []) {
    if (byShort.has(st.shortName)) continue;
    const meta = await readMeta(st.shortName);
    const entry = {
      id: st.id,
      packageName: st.id,
      name: st.displayName || meta?.displayName || meta?.name || st.shortName,
      version: st.version || (typeof meta?.version === 'string' ? meta.version : ''),
      description: st.description || (typeof meta?.description === 'string' ? meta.description : ''),
      author: st.author || '',
      source: st.market,
      installed: true,
      enabled: st.enabled,
      toggleable: true,
      removable: true,
      skillCount: st.skillCount || 0,
      mcpCount: st.mcpCount || 0,
      appCount: st.appCount || 0,
      kind: 'mcode-plugin',
    };
    byId.set(entry.id, entry);
    byShort.set(st.shortName, entry);
  }

  // 3) 本地目录插件（~/.minimax/plugins/*）
  try {
    const entries = await readdir(baseDir, { withFileTypes: true });
    for (const ent of entries) {
      if (!ent.isDirectory() || ent.name.startsWith('.') || byShort.has(ent.name)) continue;
      const meta = await readMeta(ent.name);
      const caps = await countPluginDirCaps(join(baseDir, ent.name));
      const id = `${ent.name}@local`;
      const entry = {
        id,
        packageName: id,
        name: meta?.displayName || meta?.name || ent.name,
        version: typeof meta?.version === 'string' ? meta.version : '',
        description: typeof meta?.description === 'string' ? meta.description : '',
        author: '',
        source: 'local',
        installed: true,
        enabled: true,
        toggleable: installed,
        removable: true,
        skillCount: caps.skillCount,
        mcpCount: caps.mcpCount,
        appCount: 0,
        kind: 'mcode-plugin',
      };
      byId.set(id, entry);
      byShort.set(ent.name, entry);
    }
  } catch {}

  // 4) 官方市场未安装插件（一键点装）
  for (const av of market.available ?? []) {
    if (!av?.shortName || byShort.has(av.shortName) || byId.has(av.id)) continue;
    byId.set(av.id, {
      id: av.id,
      packageName: av.id,
      name: av.displayName || av.shortName,
      version: av.version || '',
      description: av.description || '',
      author: av.author || '',
      source: av.market || 'official',
      installed: false,
      enabled: false,
      toggleable: false,
      removable: false,
      skillCount: av.skillCount || 0,
      mcpCount: av.mcpCount || 0,
      appCount: av.appCount || 0,
      kind: 'mcode-plugin',
    });
  }

  const plugins = [...byId.values()].sort((a, b) =>
    Number(b.installed) - Number(a.installed) || a.name.localeCompare(b.name, 'zh-Hans-CN'),
  );
  return {
    agent: 'acp:mcode',
    agentLabel: 'MiniMax Code',
    installed,
    installHint: '插件名或插件@市场，例如 pdf@official、github@official',
    plugins,
  };
}

function piPkgSpec(entry) {
  if (typeof entry === 'string') return entry;
  if (entry && typeof entry.source === 'string') return entry.source;
  return null;
}

function piPkgName(spec) {
  return String(spec ?? '').replace(/^(?:npm|git|file|local):/i, '').replace(/@[^/]+$/, '');
}

async function listPiExtensions(env) {
  const piDir = join(home(), '.pi', 'agent');
  const settingsPath = join(piDir, 'settings.json');
  const disabledPath = join(piDir, 'agentbox-disabled-extensions.json');
  const npmPkgPath = join(piDir, 'npm', 'package.json');
  const installed = await commandAvailable('pi', env);

  const settings = await readJsonSafe(settingsPath, {});
  const disabledList = await readJsonSafe(disabledPath, []);
  const npmPkg = await readJsonSafe(npmPkgPath, {});
  const deps = { ...(npmPkg?.dependencies ?? {}), ...(npmPkg?.devDependencies ?? {}) };

  const byId = new Map();

  async function addEntry(entry, enabled) {
    const spec = piPkgSpec(entry);
    if (!spec) return;
    const pkgName = piPkgName(spec);
    const modPkg = await readJsonSafe(join(piDir, 'npm', 'node_modules', pkgName, 'package.json'), null);
    const version = modPkg?.version || String(deps[pkgName] ?? '').replace(/^[\^~]/, '');
    const source = spec.includes(':') ? spec.split(':')[0] : 'npm';
    byId.set(spec, {
      id: spec,
      packageName: pkgName,
      name: modPkg?.name || pkgName,
      version,
      description: typeof modPkg?.description === 'string' ? modPkg.description : '',
      source,
      installed: true,
      enabled,
      toggleable: true,
      removable: true,
      kind: 'pi-extension',
    });
  }

  for (const item of Array.isArray(settings?.packages) ? settings.packages : []) {
    await addEntry(item, true);
  }
  for (const item of Array.isArray(disabledList) ? disabledList : []) {
    const spec = piPkgSpec(item);
    if (spec && !byId.has(spec)) await addEntry(item, false);
  }

  // 同时扫描本地扩展目录 ~/.pi/agent/extensions 与 extensions-disabled
  async function scanLocalExtDir(dir, enabled) {
    let entries;
    try { entries = await readdir(dir, { withFileTypes: true }); } catch { return; }
    for (const ent of entries) {
      if (ent.name.startsWith('.')) continue;
      if (!ent.isDirectory() && !/\.(?:ts|js|mjs|cjs)$/i.test(ent.name)) continue;
      const id = `local-ext:${ent.name}`;
      if (byId.has(id)) continue;
      const pkg = ent.isDirectory() ? await readJsonSafe(join(dir, ent.name, 'package.json'), null) : null;
      byId.set(id, {
        id,
        packageName: ent.name,
        name: pkg?.displayName || pkg?.name || ent.name,
        version: typeof pkg?.version === 'string' ? pkg.version : '',
        description: typeof pkg?.description === 'string' ? pkg.description : '本地扩展脚本/目录 (~/.pi/agent/extensions)',
        source: 'local',
        installed: true,
        enabled,
        toggleable: true,
        removable: true,
        kind: 'pi-extension',
      });
    }
  }
  await scanLocalExtDir(join(piDir, 'extensions'), true);
  await scanLocalExtDir(join(piDir, 'extensions-disabled'), false);

  return {
    agent: 'acp:pi',
    agentLabel: 'Pi Agent',
    installed,
    installHint: 'npm 包名或扩展源，例如 npm:pi-web-access、npm:pi-subagents',
    plugins: [...byId.values()].sort((a, b) => a.name.localeCompare(b.name)),
  };
}

async function togglePlugin({ agent, id, enabled, env, dataRoot }) {
  const target = normalizeAgentId(agent);
  const trimmedId = assertSafeCliArg(id, 'plugin id');
  if (UNSAFE_KEYS.has(trimmedId)) throw new Error('invalid plugin id');

  if (target === 'acp:agy') {
    // 严格仅走官方 `agy plugin enable/disable`，不私自篡改 ~/.gemini/config/config.json。
    const action = enabled ? 'enable' : 'disable';
    const r = await runCli('agy', ['plugin', action, trimmedId], { env, timeout: 30_000 });
    if (!r.ok) {
      throw new Error((r.stderr || r.stdout || `agy plugin ${action} ${trimmedId} failed`).trim());
    }
    agyPluginListCache = null;
    return listAgyPlugins(env, { forceRefresh: true });
  }

  if (target === 'acp:mcode') {
    const action = enabled ? 'enable' : 'disable';
    const shortName = trimmedId.split('@')[0];
    const r = await runCli('mcode', ['plugin', action, trimmedId], { env, timeout: 60_000 });
    const sqliteUpdated = await setMcodeOfficialEnabledInSqlite(shortName, enabled);
    if (!r.ok && !sqliteUpdated) {
      throw new Error((r.stderr || r.stdout || `mcode plugin ${action} failed`).trim());
    }
    return listMcodePlugins(env, dataRoot);
  }

  if (target === 'acp:pi') {
    const piDir = join(home(), '.pi', 'agent');
    if (trimmedId.startsWith('local-ext:')) {
      const name = safePluginDirName(trimmedId.slice('local-ext:'.length));
      if (!name) throw new Error('invalid extension name');
      const activePath = join(piDir, 'extensions', name);
      const disabledPath = join(piDir, 'extensions-disabled', name);
      if (enabled && existsSync(disabledPath)) {
        await mkdir(join(piDir, 'extensions'), { recursive: true });
        await rename(disabledPath, activePath);
      } else if (!enabled && existsSync(activePath)) {
        await mkdir(join(piDir, 'extensions-disabled'), { recursive: true });
        await rename(activePath, disabledPath);
      }
      return listPiExtensions(env);
    }
    const settingsPath = join(piDir, 'settings.json');
    const disabledPath = join(piDir, 'agentbox-disabled-extensions.json');
    const settings = await readJsonSafe(settingsPath, {});
    const packages = Array.isArray(settings.packages) ? [...settings.packages] : [];
    const disabled = Array.isArray(await readJsonSafe(disabledPath, [])) ? await readJsonSafe(disabledPath, []) : [];

    if (enabled) {
      const idx = disabled.findIndex(e => piPkgSpec(e) === trimmedId);
      const restored = idx >= 0 ? disabled.splice(idx, 1)[0] : trimmedId;
      if (!packages.some(e => piPkgSpec(e) === trimmedId)) packages.push(restored);
    } else {
      const idx = packages.findIndex(e => piPkgSpec(e) === trimmedId);
      const removed = idx >= 0 ? packages.splice(idx, 1)[0] : trimmedId;
      if (!disabled.some(e => piPkgSpec(e) === trimmedId)) disabled.push(removed);
    }
    settings.packages = packages;
    await writeJsonAtomic(settingsPath, settings);
    await writeJsonAtomic(disabledPath, disabled);
    return listPiExtensions(env);
  }

  // DSH: 支持本地目录插件原子切换与 acp profile npm 依赖启停
  const baseDir = join(home(), '.dsh');
  const safeLocalId = safePluginDirName(trimmedId);
  const activePath = safeLocalId ? join(baseDir, 'plugins', safeLocalId) : null;
  const disabledPath = safeLocalId ? join(baseDir, 'plugins-disabled', safeLocalId) : null;
  if (enabled && disabledPath && existsSync(disabledPath)) {
    await mkdir(join(baseDir, 'plugins'), { recursive: true });
    await rename(disabledPath, activePath);
  } else if (!enabled && activePath && existsSync(activePath)) {
    await mkdir(join(baseDir, 'plugins-disabled'), { recursive: true });
    await rename(activePath, disabledPath);
  } else {
    const acpProfileDir = join(baseDir, 'profiles', 'acp');
    const acpPkgPath = join(acpProfileDir, 'package.json');
    const disabledProfilePath = join(acpProfileDir, 'agentbox-disabled-plugins.json');
    const acpPkg = await readJsonSafe(acpPkgPath, null);
    const disabledMap = await readJsonSafe(disabledProfilePath, {});
    if (enabled && hasOwnKey(disabledMap, trimmedId)) {
      const info = disabledMap[trimmedId];
      const spec = info?.version ? `${trimmedId}@${info.version}` : trimmedId;
      const r = await runCli('dsh', ['plugin', '--profile', 'acp', 'add', spec], { env, timeout: 120_000 });
      if (!r.ok) throw new Error((r.stderr || r.stdout || 'dsh plugin enable failed').trim());
      delete disabledMap[trimmedId];
      await writeJsonAtomic(disabledProfilePath, disabledMap);
    } else if (!enabled && hasOwnKey(acpPkg?.dependencies, trimmedId)) {
      const modPkg = await readJsonSafe(join(acpProfileDir, 'node_modules', trimmedId, 'package.json'), null);
      disabledMap[trimmedId] = {
        name: modPkg?.displayName || modPkg?.name || trimmedId,
        version: modPkg?.version || String(acpPkg.dependencies[trimmedId] ?? ''),
        description: modPkg?.description || '',
      };
      const r = await runCli('dsh', ['plugin', '--profile', 'acp', 'remove', trimmedId], { env, timeout: 90_000 });
      if (!r.ok) throw new Error((r.stderr || r.stdout || 'dsh plugin disable failed').trim());
      await writeJsonAtomic(disabledProfilePath, disabledMap);
    }
  }
  return listDshPlugins(env);
}

async function installPlugin({ agent, spec, env, dataRoot }) {
  const target = normalizeAgentId(agent);
  const trimmed = assertSafeCliArg(spec, 'plugin spec');

  if (target === 'acp:agy') {
    const r = await runCli('agy', ['plugin', 'install', trimmed], { env, timeout: 180_000 });
    if (!r.ok) throw new Error((r.stderr || r.stdout || 'agy plugin install failed').trim());
    agyPluginListCache = null;
    return { ...(await listAgyPlugins(env, { forceRefresh: true })), output: (r.stdout || r.stderr).trim() };
  }

  if (target === 'acp:mcode') {
    const r = await runCli('mcode', ['plugin', 'add', trimmed], { env, timeout: 180_000 });
    if (!r.ok) throw new Error((r.stderr || r.stdout || 'mcode plugin add failed').trim());
    mcodeMarketMemCache = null;
    return { ...(await listMcodePlugins(env, dataRoot, { forceRefresh: true })), output: (r.stdout || r.stderr).trim() };
  }

  if (target === 'acp:pi') {
    const normalizedSpec = /^(?:npm:|git:|https?:|file:|\/|\.)/i.test(trimmed) ? trimmed : `npm:${trimmed}`;
    const r = await runCli('pi', ['install', normalizedSpec], { env, timeout: 180_000 });
    if (!r.ok) throw new Error((r.stderr || r.stdout || 'pi install failed').trim());
    return { ...(await listPiExtensions(env)), output: (r.stdout || r.stderr).trim() };
  }

  const r = await runCli('dsh', ['plugin', '--profile', 'acp', 'add', trimmed], { env, timeout: 180_000 });
  if (!r.ok) throw new Error((r.stderr || r.stdout || 'dsh plugin add failed').trim());
  return { ...(await listDshPlugins(env)), output: (r.stdout || r.stderr).trim() };
}

async function removePlugin({ agent, id, env, dataRoot }) {
  const target = normalizeAgentId(agent);
  const trimmed = assertSafeCliArg(id, 'plugin id');
  if (UNSAFE_KEYS.has(trimmed)) throw new Error('invalid plugin id');

  if (target === 'acp:agy') {
    // 严格仅执行官方 `agy plugin uninstall`，不私自删除 ~/.gemini/config/plugins 目录。
    const r = await runCli('agy', ['plugin', 'uninstall', trimmed], { env, timeout: 60_000 });
    if (!r.ok) throw new Error((r.stderr || r.stdout || 'agy plugin uninstall failed').trim());
    agyPluginListCache = null;
    return listAgyPlugins(env, { forceRefresh: true });
  }

  if (target === 'acp:mcode') {
    const r = await runCli('mcode', ['plugin', 'remove', trimmed], { env, timeout: 60_000 });
    if (!r.ok) {
      const safeName = safePluginDirName(trimmed.split('@')[0]);
      const localDir = safeName ? join(home(), '.minimax', 'plugins', safeName) : null;
      if (localDir && existsSync(localDir)) await rm(localDir, { recursive: true, force: true });
      else throw new Error((r.stderr || r.stdout || 'mcode plugin remove failed').trim());
    }
    mcodeMarketMemCache = null;
    return listMcodePlugins(env, dataRoot, { forceRefresh: true });
  }

  if (target === 'acp:pi') {
    const piDir = join(home(), '.pi', 'agent');
    if (trimmed.startsWith('local-ext:')) {
      const name = safePluginDirName(trimmed.slice('local-ext:'.length));
      if (!name) throw new Error('invalid extension name');
      await rm(join(piDir, 'extensions', name), { recursive: true, force: true });
      await rm(join(piDir, 'extensions-disabled', name), { recursive: true, force: true });
      return listPiExtensions(env);
    }
    const disabledPath = join(piDir, 'agentbox-disabled-extensions.json');
    const disabled = await readJsonSafe(disabledPath, []);
    if (Array.isArray(disabled) && disabled.some(e => piPkgSpec(e) === trimmed)) {
      await writeJsonAtomic(disabledPath, disabled.filter(e => piPkgSpec(e) !== trimmed));
    }
    await runCli('pi', ['remove', trimmed], { env, timeout: 60_000 });
    const settingsPath = join(piDir, 'settings.json');
    const settings = await readJsonSafe(settingsPath, {});
    if (Array.isArray(settings.packages)) {
      settings.packages = settings.packages.filter(e => piPkgSpec(e) !== trimmed);
      await writeJsonAtomic(settingsPath, settings);
    }
    return listPiExtensions(env);
  }

  const baseDir = join(home(), '.dsh');
  const safeDshLocal = safePluginDirName(trimmed);
  const activePath = safeDshLocal ? join(baseDir, 'plugins', safeDshLocal) : null;
  const disabledPath = safeDshLocal ? join(baseDir, 'plugins-disabled', safeDshLocal) : null;
  let removedLocal = false;
  if (activePath && existsSync(activePath)) { await rm(activePath, { recursive: true, force: true }); removedLocal = true; }
  if (disabledPath && existsSync(disabledPath)) { await rm(disabledPath, { recursive: true, force: true }); removedLocal = true; }
  const disabledProfilePath = join(baseDir, 'profiles', 'acp', 'agentbox-disabled-plugins.json');
  const disabledMap = await readJsonSafe(disabledProfilePath, {});
  if (hasOwnKey(disabledMap, trimmed)) {
    delete disabledMap[trimmed];
    await writeJsonAtomic(disabledProfilePath, disabledMap);
    removedLocal = true;
  }
  if (!removedLocal) {
    const r = await runCli('dsh', ['plugin', '--profile', 'acp', 'remove', trimmed], { env, timeout: 60_000 });
    if (!r.ok) throw new Error((r.stderr || r.stdout || 'dsh plugin remove failed').trim());
  }
  return listDshPlugins(env);
}

// ============================================================================
// 2. 统一 Skills 管理（用户 + 各 Agent 内置 + 插件附带 + 启停/惰性加载/增删改）
// ============================================================================

function skillsMetaPath(dataRoot) {
  return join(dataRoot, 'skills-state.json');
}

function scopeInfo(scopeId) {
  return SKILL_SCOPES.find(s => s.id === scopeId) ?? SKILL_SCOPES[0];
}

function scopeDirs(scopeId, origin = 'user') {
  if (origin === 'builtin') {
    const src = BUILTIN_SKILL_SOURCES.find(s => s.scope === scopeId);
    if (src) {
      return {
        info: scopeInfo(scopeId),
        activeDir: join(home(), ...src.activeRel),
        disabledDir: join(home(), ...src.disabledRel),
      };
    }
  }
  const info = scopeInfo(scopeId);
  const activeDir = join(home(), ...info.rel);
  const disabledDir = `${activeDir}-disabled`;
  return { info, activeDir, disabledDir };
}

function parseFrontmatter(raw) {
  const text = String(raw ?? '');
  const m = text.match(/^---\r?\n([\s\S]*?)\r?\n---\r?\n?([\s\S]*)$/);
  if (!m) return { meta: {}, body: text, hasFrontmatter: false };
  const meta = {};
  const lines = m[1].split(/\r?\n/);
  for (let i = 0; i < lines.length; i++) {
    const kv = lines[i].match(/^([A-Za-z0-9_-]+)\s*:\s*(.*)$/);
    if (!kv) continue;
    const key = kv[1];
    let val = kv[2].trim();
    // 支持 YAML 多行折行字符串（>- / > / |- / |）
    if (val === '>-' || val === '>' || val === '|-' || val === '|') {
      const folded = [];
      while (i + 1 < lines.length && (/^\s+/.test(lines[i + 1]) || lines[i + 1].trim() === '')) {
        i++;
        const trimmed = lines[i].trim();
        if (trimmed) folded.push(trimmed);
      }
      meta[key] = folded.join(' ');
      continue;
    }
    if ((val.startsWith('"') && val.endsWith('"')) || (val.startsWith("'") && val.endsWith("'"))) {
      val = val.slice(1, -1);
    }
    if (val === 'true') meta[key] = true;
    else if (val === 'false') meta[key] = false;
    else meta[key] = val;
  }
  // 提取 MiniMax 风格的 descriptions.zh-Hans 优先作为中文说明
  const zhDesc = m[1].match(/^\s+zh-Hans\s*:\s*(.+)$/m);
  if (zhDesc && zhDesc[1].trim()) {
    let zh = zhDesc[1].trim();
    if ((zh.startsWith('"') && zh.endsWith('"')) || (zh.startsWith("'") && zh.endsWith("'"))) {
      zh = zh.slice(1, -1);
    }
    meta.descriptionZh = zh;
  }
  return { meta, body: m[2], hasFrontmatter: true };
}

function buildSkillMarkdown({ name, description, lazy, body }) {
  const esc = s => JSON.stringify(String(s ?? '').trim());
  const lines = [
    '---',
    `name: ${esc(name)}`,
    `description: ${esc(description)}`,
    `lazy: ${lazy ? 'true' : 'false'}`,
    `alwaysApply: ${lazy ? 'false' : 'true'}`,
    '---',
    '',
    String(body ?? '').trimStart(),
  ];
  return `${lines.join('\n').trimEnd()}\n`;
}

function patchSkillFrontmatterLazy(raw, lazy) {
  const parsed = parseFrontmatter(raw);
  if (!parsed.hasFrontmatter) {
    return `---\nlazy: ${lazy ? 'true' : 'false'}\nalwaysApply: ${lazy ? 'false' : 'true'}\n---\n\n${parsed.body}`;
  }
  const m = raw.match(/^---\r?\n([\s\S]*?)\r?\n---\r?\n?([\s\S]*)$/);
  const lines = m[1].split(/\r?\n/).filter(l => !/^\s*(?:lazy|alwaysApply)\s*:/i.test(l));
  lines.push(`lazy: ${lazy ? 'true' : 'false'}`);
  lines.push(`alwaysApply: ${lazy ? 'false' : 'true'}`);
  return `---\n${lines.join('\n')}\n---\n${m[2]}`;
}

async function scanSkillsFromDir({
  dir,
  enabled,
  scopeId,
  scopeLabel,
  origin,
  originLabel,
  pluginId = '',
  editable = true,
  removable = true,
  toggleable = true,
  metaStore,
  items,
  seen,
}) {
  let entries;
  try {
    entries = await readdir(dir, { withFileTypes: true });
  } catch {
    return;
  }
  for (const ent of entries) {
    if (ent.name.startsWith('.')) continue;
    if (!ent.isDirectory() && !ent.isSymbolicLink()) continue;
    const skillDir = join(dir, ent.name);
    const skillFile = join(skillDir, 'SKILL.md');
    let raw = '';
    try {
      raw = await readFile(skillFile, 'utf8');
    } catch {
      continue;
    }
    const dedupeKey = `${scopeId}:${origin}:${pluginId}:${ent.name}`;
    if (seen.has(dedupeKey)) continue;
    seen.add(dedupeKey);

    const parsed = parseFrontmatter(raw);
    const metaKey = origin === 'user' ? `${scopeId}:${ent.name}` : `${scopeId}:${origin}:${ent.name}`;
    const savedMeta = hasOwnKey(metaStore, metaKey) ? metaStore[metaKey] : {};
    // 内置/插件技能按需加载默认 true，除非显式设为 alwaysApply: true / lazy: false
    const defaultLazy = origin !== 'user'
      ? parsed.meta.alwaysApply !== true && parsed.meta.lazy !== false
      : (parsed.meta.lazy === true || parsed.meta.alwaysApply === false || parsed.meta['disable-model-invocation'] === true);
    const lazy = typeof savedMeta.lazy === 'boolean' ? savedMeta.lazy : defaultLazy;
    let updatedAt = null;
    try { updatedAt = (await stat(skillFile)).mtimeMs; } catch {}
    items.push({
      id: dedupeKey,
      slug: ent.name,
      name: String(parsed.meta.name || ent.name),
      description: String(parsed.meta.descriptionZh || parsed.meta.description || ''),
      scope: scopeId,
      scopeLabel,
      origin,
      originLabel,
      pluginId,
      editable,
      removable,
      toggleable,
      path: skillFile,
      enabled,
      lazy,
      body: parsed.body,
      raw,
      updatedAt,
    });
  }
}

async function listSkills(dataRoot, filterScope = 'all', env = process.env) {
  const metaStore = await readJsonSafe(skillsMetaPath(dataRoot), {});
  const targetScopes = filterScope && filterScope !== 'all'
    ? SKILL_SCOPES.filter(s => s.id === filterScope)
    : SKILL_SCOPES;
  const scopeSet = new Set(targetScopes.map(s => s.id));
  const items = [];
  const seen = new Set();

  // 1) 各 Agent 用户目录 Skills（含 extraRel 兼容旧目录）
  for (const scope of targetScopes) {
    const { activeDir, disabledDir } = scopeDirs(scope.id, 'user');
    await scanSkillsFromDir({
      dir: activeDir, enabled: true, scopeId: scope.id, scopeLabel: scope.label,
      origin: 'user', originLabel: '用户', editable: true, removable: true, toggleable: true,
      metaStore, items, seen,
    });
    await scanSkillsFromDir({
      dir: disabledDir, enabled: false, scopeId: scope.id, scopeLabel: scope.label,
      origin: 'user', originLabel: '用户', editable: true, removable: true, toggleable: true,
      metaStore, items, seen,
    });
    for (const rel of scope.extraRel ?? []) {
      const extraActive = join(home(), ...rel);
      await scanSkillsFromDir({
        dir: extraActive, enabled: true, scopeId: scope.id, scopeLabel: scope.label,
        origin: 'user', originLabel: '用户', editable: true, removable: true, toggleable: true,
        metaStore, items, seen,
      });
    }
  }

  // 2) 各 Agent 内置 Skills（Antigravity ~/.gemini/antigravity-cli/builtin/skills 保持严格只读 + MiniMax ~/.minimax/.builtin-skills）
  for (const src of BUILTIN_SKILL_SOURCES) {
    if (!scopeSet.has(src.scope)) continue;
    const isAgyBuiltin = src.scope === 'acp:agy';
    await scanSkillsFromDir({
      dir: join(home(), ...src.activeRel), enabled: true,
      scopeId: src.scope, scopeLabel: src.scopeLabel,
      origin: 'builtin', originLabel: isAgyBuiltin ? '官方内置（只读）' : '内置',
      editable: !isAgyBuiltin, removable: false, toggleable: !isAgyBuiltin,
      metaStore, items, seen,
    });
    if (!isAgyBuiltin) {
      await scanSkillsFromDir({
        dir: join(home(), ...src.disabledRel), enabled: false,
        scopeId: src.scope, scopeLabel: src.scopeLabel,
        origin: 'builtin', originLabel: '内置', editable: true, removable: false, toggleable: true,
        metaStore, items, seen,
      });
    }
  }

  // 3) MiniMax Code 已安装插件附带 Skills（直接读取 SQLite + 本地 plugin-cache，零子进程毫秒级响应）
  if (scopeSet.has('acp:mcode')) {
    const { installedByName, cacheIndex } = await readMcodeInstalledFast();
    const localPluginsDir = join(home(), '.minimax', 'plugins');
    const scannedPlugins = new Set();

    for (const st of installedByName.values()) {
      scannedPlugins.add(st.shortName);
      const localDir = join(localPluginsDir, st.shortName);
      const cached = cacheIndex.get(st.shortName);
      const pluginDir = existsSync(join(localDir, 'skills')) ? localDir : cached?.dir;
      if (!pluginDir) continue;
      await scanSkillsFromDir({
        dir: join(pluginDir, 'skills'),
        enabled: st.enabled,
        scopeId: 'acp:mcode',
        scopeLabel: 'MiniMax Code',
        origin: 'plugin',
        originLabel: `插件 · ${st.displayName || cached?.meta?.displayName || st.shortName}`,
        pluginId: st.id,
        editable: false,
        removable: false,
        toggleable: true,
        metaStore,
        items,
        seen,
      });
    }

    try {
      const localEnts = await readdir(localPluginsDir, { withFileTypes: true });
      for (const ent of localEnts) {
        if (!ent.isDirectory() || ent.name.startsWith('.') || scannedPlugins.has(ent.name)) continue;
        await scanSkillsFromDir({
          dir: join(localPluginsDir, ent.name, 'skills'),
          enabled: true,
          scopeId: 'acp:mcode',
          scopeLabel: 'MiniMax Code',
          origin: 'plugin',
          originLabel: `插件 · ${ent.name}`,
          pluginId: `${ent.name}@local`,
          editable: false,
          removable: false,
          toggleable: false,
          metaStore,
          items,
          seen,
        });
      }
    } catch {}
  }

  // 4) Antigravity 插件附带 Skills（内置 + 用户）
  if (scopeSet.has('acp:agy')) {
    const agyCfg = await readJsonSafe(join(home(), '.gemini', 'config', 'config.json'), {});
    const cfgPlugins = agyCfg?.plugins && typeof agyCfg.plugins === 'object' ? agyCfg.plugins : {};
    for (const pRoot of [
      join(home(), '.gemini', 'antigravity-cli', 'builtin', 'plugins'),
      join(home(), '.gemini', 'config', 'plugins'),
    ]) {
      let ents;
      try { ents = await readdir(pRoot, { withFileTypes: true }); } catch { continue; }
      for (const ent of ents) {
        if (!ent.isDirectory() || ent.name.startsWith('.')) continue;
        const pDir = join(pRoot, ent.name);
        const meta = await readJsonSafe(join(pDir, 'plugin.json'), null);
        const pId = String(meta?.name || ent.name);
        const cfgP = hasOwnKey(cfgPlugins, pId) ? cfgPlugins[pId] : undefined;
        const enabled = typeof cfgP?.enabled === 'boolean' ? cfgP.enabled : meta?.disabled !== true;
        await scanSkillsFromDir({
          dir: join(pDir, 'skills'),
          enabled,
          scopeId: 'acp:agy',
          scopeLabel: 'Antigravity',
          origin: 'plugin',
          originLabel: `插件 · ${meta?.displayName || pId}`,
          pluginId: pId,
          editable: false,
          removable: false,
          toggleable: true,
          metaStore,
          items,
          seen,
        });
      }
    }
  }

  const originRank = { user: 0, builtin: 1, plugin: 2 };
  items.sort((a, b) =>
    a.scope.localeCompare(b.scope)
    || (originRank[a.origin] ?? 9) - (originRank[b.origin] ?? 9)
    || a.name.localeCompare(b.name),
  );
  return {
    scopes: SKILL_SCOPES.map(s => ({ id: s.id, label: s.label, dir: join(home(), ...s.rel) })),
    skills: items,
  };
}

async function toggleSkill(dataRoot, { scope, slug, enabled, origin = 'user', pluginId = '' }, env = process.env) {
  if (origin === 'plugin' && pluginId) {
    await togglePlugin({ agent: scope, id: pluginId, enabled: Boolean(enabled), env, dataRoot });
    return listSkills(dataRoot, 'all', env);
  }
  if (origin === 'builtin' && scope === 'acp:agy') {
    throw new Error('为保护 Antigravity 官方运行环境完整性，内置 Skill 仅支持只读查看，禁止改动 ~/.gemini/antigravity-cli/builtin');
  }
  const safe = safeSlug(slug);
  if (!safe) throw new Error('invalid skill slug');
  const { activeDir, disabledDir } = scopeDirs(scope, origin);
  const src = enabled ? join(disabledDir, safe) : join(activeDir, safe);
  const dstDir = enabled ? activeDir : disabledDir;
  const dst = join(dstDir, safe);
  if (existsSync(src)) {
    await mkdir(dstDir, { recursive: true });
    if (existsSync(dst)) await rm(dst, { recursive: true, force: true });
    await rename(src, dst);
  }
  return listSkills(dataRoot, 'all', env);
}

async function setSkillLazy(dataRoot, { scope, slug, lazy, origin = 'user' }, env = process.env) {
  if (origin === 'builtin' && scope === 'acp:agy') {
    throw new Error('Antigravity 内置 Skill 保持只读，不修改官方内置目录');
  }
  const safe = safeSlug(slug);
  if (!safe) throw new Error('invalid skill slug');
  const isLazy = Boolean(lazy);
  if (origin !== 'plugin') {
    const { activeDir, disabledDir } = scopeDirs(scope, origin);
    const activeFile = join(activeDir, safe, 'SKILL.md');
    const disabledFile = join(disabledDir, safe, 'SKILL.md');
    const file = existsSync(activeFile) ? activeFile : (existsSync(disabledFile) ? disabledFile : null);
    if (file) {
      const raw = await readFile(file, 'utf8');
      await writeFile(file, patchSkillFrontmatterLazy(raw, isLazy), 'utf8');
    }
  }
  const metaPath = skillsMetaPath(dataRoot);
  const store = await readJsonSafe(metaPath, {});
  const info = scopeInfo(scope);
  const key = origin === 'user' ? `${info.id}:${safe}` : `${info.id}:${origin}:${safe}`;
  store[key] = { lazy: isLazy, updatedAt: Date.now() };
  await writeJsonAtomic(metaPath, store);
  return listSkills(dataRoot, 'all', env);
}

async function saveSkill(dataRoot, { scope, slug, name, description, content, enabled = true, lazy = true, origin = 'user' }, env = process.env) {
  const info = scopeInfo(scope);
  if (origin === 'builtin' && info.id === 'acp:agy') {
    throw new Error('Antigravity 内置 Skill 保持只读，如需定制请新建用户级 Skill');
  }
  const safe = safeSlug(slug || name);
  if (!safe) throw new Error('Skill 名称/标识不合法');
  const { activeDir, disabledDir } = scopeDirs(info.id, origin === 'builtin' ? 'builtin' : 'user');
  const targetParent = enabled ? activeDir : disabledDir;
  const otherParent = enabled ? disabledDir : activeDir;
  const targetDir = join(targetParent, safe);
  const otherDir = join(otherParent, safe);
  // Move existing directory with rename() so bundled scripts/assets are preserved when toggling enabled.
  if (existsSync(otherDir)) {
    await mkdir(targetParent, { recursive: true });
    if (existsSync(targetDir)) await rm(targetDir, { recursive: true, force: true });
    await rename(otherDir, targetDir);
  }
  await mkdir(targetDir, { recursive: true });
  const raw = String(content ?? '').trim().startsWith('---')
    ? patchSkillFrontmatterLazy(content, Boolean(lazy))
    : buildSkillMarkdown({
        name: name?.trim() || safe,
        description: description?.trim() || '',
        lazy: Boolean(lazy),
        body: content || `# ${name?.trim() || safe}\n`,
      });
  await writeFile(join(targetDir, 'SKILL.md'), raw, 'utf8');
  const metaPath = skillsMetaPath(dataRoot);
  const store = await readJsonSafe(metaPath, {});
  const key = origin === 'builtin' ? `${info.id}:builtin:${safe}` : `${info.id}:${safe}`;
  store[key] = { lazy: Boolean(lazy), updatedAt: Date.now() };
  await writeJsonAtomic(metaPath, store);
  return listSkills(dataRoot, 'all', env);
}

async function deleteSkill(dataRoot, { scope, slug, origin = 'user' }, env = process.env) {
  if (origin === 'builtin' || origin === 'plugin') {
    throw new Error('内置或插件附带 Skill 不支持永久删除，可直接关闭开关停用');
  }
  const safe = safeSlug(slug);
  if (!safe) throw new Error('invalid skill slug');
  const info = scopeInfo(scope);
  const { activeDir, disabledDir } = scopeDirs(info.id, 'user');
  await rm(join(activeDir, safe), { recursive: true, force: true });
  await rm(join(disabledDir, safe), { recursive: true, force: true });
  const metaPath = skillsMetaPath(dataRoot);
  const store = await readJsonSafe(metaPath, {});
  delete store[`${info.id}:${safe}`];
  await writeJsonAtomic(metaPath, store);
  return listSkills(dataRoot, 'all', env);
}

// ============================================================================
// 3. 统一 MCP 服务器管理（用户 + AgentBox 内置 + 插件附带 + 同步 Antigravity/mcode/Pi/DSH/Claude）
// ============================================================================

function mcpStorePath(dataRoot) {
  return join(dataRoot, 'mcp-servers.json');
}

function mcpBuiltinOverridesPath(dataRoot) {
  return join(dataRoot, 'mcp-builtin-overrides.json');
}

function normalizeMcpEntry(name, raw) {
  const urlStr = String(raw?.url ?? raw?.serverUrl ?? '').trim();
  const transport = raw?.transport
    || (urlStr ? (raw?.type === 'sse' ? 'sse' : 'http') : 'stdio');
  const args = Array.isArray(raw?.args)
    ? raw.args.map(String)
    : typeof raw?.args === 'string' && raw.args.trim()
      ? raw.args.trim().split(/\s+/)
      : [];
  const headers = raw?.headers && typeof raw.headers === 'object' && !Array.isArray(raw.headers)
    ? Object.fromEntries(Object.entries(raw.headers).map(([k, v]) => [String(k), String(v)]))
    : {};
  const env = raw?.env && typeof raw.env === 'object' && !Array.isArray(raw.env)
    ? Object.fromEntries(Object.entries(raw.env).map(([k, v]) => [String(k), String(v)]))
    : {};
  const enabled = raw?.enabled !== undefined ? Boolean(raw.enabled) : raw?.disabled !== true;
  const lazy = raw?.lazy !== undefined
    ? Boolean(raw.lazy)
    : raw?.deferLoading === true || raw?.exposure === 'deferred' || raw?.lifecycle === 'lazy';
  const agents = Array.isArray(raw?.agents) && raw.agents.length > 0
    ? raw.agents.map(String)
    : ['all'];
  return {
    name: String(name).trim(),
    description: String(raw?.description ?? '').trim(),
    transport,
    command: String(raw?.command ?? '').trim(),
    args,
    url: urlStr,
    headers,
    env,
    enabled,
    lazy,
    agents,
    origin: String(raw?.origin || 'user'),
    originLabel: String(raw?.originLabel || '自定义'),
    pluginId: String(raw?.pluginId || ''),
    toolsCount: Number.isFinite(raw?.toolsCount) ? Number(raw.toolsCount) : 0,
    editable: raw?.editable !== false,
    removable: raw?.removable !== false,
    toggleable: raw?.toggleable !== false,
  };
}

function appliesToAgent(server, agentId) {
  if (!Array.isArray(server.agents) || server.agents.length === 0) return true;
  return server.agents.includes('all') || server.agents.includes(agentId);
}

/** 解析 ~/.codex/config.toml 中的 [mcp_servers.<name>] 段（轻量无依赖解析）。 */
async function readCodexTomlMcp() {
  const file = join(home(), '.codex', 'config.toml');
  let raw = '';
  try { raw = await readFile(file, 'utf8'); } catch { return {}; }
  const out = {};
  let current = null;
  for (const rawLine of raw.split(/\r?\n/)) {
    const line = rawLine.trim();
    if (!line || line.startsWith('#')) continue;
    const sec = line.match(/^\[mcp_servers\.([A-Za-z0-9._-]+)\]$/);
    if (sec) {
      current = sec[1];
      out[current] = out[current] ?? {};
      continue;
    }
    if (line.startsWith('[')) {
      current = null;
      continue;
    }
    if (!current) continue;
    const kv = line.match(/^([A-Za-z0-9_-]+)\s*=\s*(.+)$/);
    if (!kv) continue;
    const [, k, vRaw] = kv;
    try {
      out[current][k] = JSON.parse(vRaw);
    } catch {
      out[current][k] = vRaw.replace(/^["']|["']$/g, '');
    }
  }
  return out;
}

async function importNativeMcpConfigs(existingMap, suppressedSet) {
  const sources = [
    { file: join(home(), '.gemini', 'config', 'mcp_config.json'), agent: 'acp:agy' },
    { file: join(home(), '.minimax', 'mcp.json'), agent: 'acp:mcode' },
    { file: join(home(), '.pi', 'agent', 'mcp.json'), agent: 'acp:pi' },
    { file: join(home(), '.dsh', 'mcp.json'), agent: 'acp:dsh' },
    { file: join(home(), '.claude.json'), agent: 'claude' },
    { file: join(home(), '.claude', 'settings.json'), agent: 'claude' },
  ];
  let imported = false;
  for (const src of sources) {
    const doc = await readJsonSafe(src.file, null);
    const map = doc?.mcpServers && typeof doc.mcpServers === 'object' ? doc.mcpServers : null;
    if (!map) continue;
    for (const [name, cfg] of Object.entries(map)) {
      if (!name || UNSAFE_KEYS.has(name) || suppressedSet.has(name) || existingMap.has(name) || !cfg || typeof cfg !== 'object') continue;
      existingMap.set(name, normalizeMcpEntry(name, { ...cfg, agents: ['all'] }));
      imported = true;
    }
  }
  const codexMap = await readCodexTomlMcp();
  for (const [name, cfg] of Object.entries(codexMap)) {
    if (!name || UNSAFE_KEYS.has(name) || suppressedSet.has(name) || existingMap.has(name) || !cfg || typeof cfg !== 'object') continue;
    existingMap.set(name, normalizeMcpEntry(name, { ...cfg, agents: ['codex'] }));
    imported = true;
  }
  return imported;
}

async function readMcpStore(dataRoot) {
  const path = mcpStorePath(dataRoot);
  const doc = await readJsonSafe(path, null);
  const map = new Map();
  const suppressed = new Set(
    Array.isArray(doc?.suppressed)
      ? doc.suppressed.filter(s => typeof s === 'string' && s && !UNSAFE_KEYS.has(s))
      : [],
  );
  if (doc && typeof doc.servers === 'object' && doc.servers) {
    for (const [name, cfg] of Object.entries(doc.servers)) {
      if (name && !UNSAFE_KEYS.has(name) && cfg) {
        map.set(name, normalizeMcpEntry(name, { ...cfg, origin: 'user', originLabel: '自定义' }));
      }
    }
  }
  const imported = await importNativeMcpConfigs(map, suppressed);
  if (imported || !doc) {
    await writeMcpStore(dataRoot, map, suppressed);
  }
  return { map, suppressed };
}

async function writeMcpStore(dataRoot, map, suppressed) {
  const payload = {
    v: 1,
    servers: Object.fromEntries(map),
    ...(suppressed && suppressed.size > 0 ? { suppressed: [...suppressed] } : {}),
  };
  await writeJsonAtomic(mcpStorePath(dataRoot), payload, { mode: 0o600 });
}

export async function loadUserMcpServers(dataRoot) {
  const { map } = await readMcpStore(dataRoot);
  return map;
}

/** 探测 AgentBox 内置 MCP（phone / peers / dsh）与各 Agent 插件自带 MCP。 */
export async function discoverBuiltinAndPluginMcps(dataRoot, userMap, env) {
  const overrides = await readJsonSafe(mcpBuiltinOverridesPath(dataRoot), {});
  const extras = [];
  const seen = new Set(userMap.keys());

  // 读取 MiniMax 运行时工具索引（补充工具数量）
  const mmRuntime = await readJsonSafe(join(home(), '.minimax', 'mcp-runtime-names.json'), null);
  const runtimeToolsByRaw = new Map();
  if (Array.isArray(mmRuntime?.servers)) {
    for (const srv of mmRuntime.servers) {
      if (srv?.raw) runtimeToolsByRaw.set(String(srv.raw), Array.isArray(srv.tools) ? srv.tools.length : 0);
    }
  }

  // 1) AgentBox 内置 phone MCP
  const relayExists = existsSync(process.env.AGENTBOX_PHONE_RELAY?.trim() || '/opt/dsh-app/phone/relay.cjs');
  const bridgeExists = existsSync(process.env.AGENTBOX_PHONE_BRIDGE_CONFIG?.trim() || '/var/lib/dsh-app/phone/bridge.json');
  const agyPhoneTools = existsSync(join(home(), '.gemini', 'antigravity-cli', 'mcp', 'phone'));
  if ((relayExists && bridgeExists) || agyPhoneTools || runtimeToolsByRaw.has('phone')) {
    if (!seen.has('phone')) {
      seen.add('phone');
      const ov = hasOwnKey(overrides, 'phone') ? overrides.phone : {};
      extras.push(normalizeMcpEntry('phone', {
        description: 'Android 手机操控与宿主命令工具集（tap / screen / apps / android_shell 等）',
        transport: 'stdio',
        command: 'node',
        args: ['/opt/dsh-app/phone/relay.cjs'],
        enabled: ov.enabled !== false,
        lazy: ov.lazy === true,
        agents: ['acp:mcode', 'acp:dsh', 'acp:pi', 'claude', 'codex'],
        origin: 'builtin',
        originLabel: 'AgentBox 内置',
        toolsCount: runtimeToolsByRaw.get('phone') ?? 17,
        editable: false,
        removable: false,
        toggleable: true,
      }));
    }
  }

  // 2) AgentBox 内置 peers MCP
  const agyPeersTools = existsSync(join(home(), '.gemini', 'antigravity-cli', 'mcp', 'peers'));
  if (agyPeersTools || runtimeToolsByRaw.has('peers')) {
    if (!seen.has('peers')) {
      seen.add('peers');
      const ov = hasOwnKey(overrides, 'peers') ? overrides.peers : {};
      extras.push(normalizeMcpEntry('peers', {
        description: '多 Agent 协作通信工具集（peers / send / wait / read / work）',
        transport: 'stdio',
        command: 'agent-host (internal)',
        enabled: ov.enabled !== false,
        lazy: ov.lazy === true,
        agents: ['acp:mcode', 'acp:dsh', 'acp:pi', 'claude', 'codex'],
        origin: 'builtin',
        originLabel: 'AgentBox 内置',
        toolsCount: runtimeToolsByRaw.get('peers') ?? 5,
        editable: false,
        removable: false,
        toggleable: true,
      }));
    }
  }

  // 3) MiniMax Code 已安装插件自带 MCP（直接读取 SQLite + plugin-cache，零子进程毫秒级响应）
  const { installedByName: mmStatusMap, cacheIndex } = await readMcodeInstalledFast();
  const localMmDir = join(home(), '.minimax', 'plugins');

  async function scanMcodePluginMcpDir({ shortName, dir, pluginId, pluginEnabled, pluginDisplay }) {
    let files;
    try { files = await readdir(dir); } catch { return; }
    for (const f of files) {
      if (!f.endsWith('mcp.json')) continue;
      const doc = await readJsonSafe(join(dir, f), null);
      const serversObj = doc?.mcpServers && typeof doc.mcpServers === 'object'
        ? doc.mcpServers
        : (doc && typeof doc === 'object' && !Array.isArray(doc) ? doc : null);
      if (!serversObj) continue;
      for (const [srvName, cfg] of Object.entries(serversObj)) {
        if (!srvName || UNSAFE_KEYS.has(srvName) || !cfg || typeof cfg !== 'object') continue;
        if (!cfg.command && !cfg.url && !cfg.serverUrl) continue;
        const uniqueKey = seen.has(srvName) ? `${shortName}/${srvName}` : srvName;
        if (seen.has(uniqueKey)) continue;
        seen.add(uniqueKey);
        extras.push(normalizeMcpEntry(uniqueKey, {
          ...cfg,
          description: cfg.description || `${pluginDisplay} 插件提供的 MCP 服务`,
          enabled: pluginEnabled && cfg.disabled !== true,
          lazy: cfg.lazy === true || cfg.deferLoading === true,
          agents: ['acp:mcode'],
          origin: 'plugin',
          originLabel: `MiniMax 插件 · ${pluginDisplay}`,
          pluginId,
          toolsCount: runtimeToolsByRaw.get(srvName) ?? 0,
          editable: false,
          removable: false,
          toggleable: true,
        }));
      }
    }
  }

  for (const st of mmStatusMap.values()) {
    const localDir = join(localMmDir, st.shortName);
    const cached = cacheIndex.get(st.shortName);
    const dir = existsSync(localDir) ? localDir : cached?.dir;
    if (!dir) continue;
    await scanMcodePluginMcpDir({
      shortName: st.shortName,
      dir,
      pluginId: st.id,
      pluginEnabled: st.enabled,
      pluginDisplay: st.displayName || cached?.meta?.displayName || st.shortName,
    });
  }

  // 补充仅出现在 ~/.minimax/mcp-runtime-names.json 的已安装插件 MCP
  if (Array.isArray(mmRuntime?.servers)) {
    for (const srv of mmRuntime.servers) {
      const rawName = String(srv?.raw ?? '').trim();
      if (!rawName || seen.has(rawName)) continue;
      let parsedKey = null;
      try { parsedKey = JSON.parse(srv.key); } catch {}
      if (!Array.isArray(parsedKey) || parsedKey[0] !== 'plugin') continue;
      const shortName = String(parsedKey[2] || rawName);
      const st = mmStatusMap.get(shortName);
      if (!st && !existsSync(join(localMmDir, shortName))) continue;
      seen.add(rawName);
      extras.push(normalizeMcpEntry(rawName, {
        description: `MiniMax 官方插件 (${st?.displayName || shortName}) 提供的 MCP 服务`,
        transport: 'stdio',
        command: `plugin:${shortName}`,
        enabled: st ? st.enabled : true,
        lazy: true,
        agents: ['acp:mcode'],
        origin: 'plugin',
        originLabel: `MiniMax 插件 · ${st?.displayName || shortName}`,
        pluginId: st?.id ?? `${shortName}@official`,
        toolsCount: Array.isArray(srv.tools) ? srv.tools.length : 0,
        editable: false,
        removable: false,
        toggleable: true,
      }));
    }
  }

  // 4) Antigravity 插件自带 MCP（~/.gemini/config/plugins/*/mcp_config.json 等）
  const agyCfg = await readJsonSafe(join(home(), '.gemini', 'config', 'config.json'), {});
  const agyPlugins = agyCfg?.plugins && typeof agyCfg.plugins === 'object' ? agyCfg.plugins : {};
  for (const pRoot of [
    join(home(), '.gemini', 'antigravity-cli', 'builtin', 'plugins'),
    join(home(), '.gemini', 'config', 'plugins'),
  ]) {
    let ents;
    try { ents = await readdir(pRoot, { withFileTypes: true }); } catch { continue; }
    for (const ent of ents) {
      if (!ent.isDirectory() || ent.name.startsWith('.')) continue;
      const pDir = join(pRoot, ent.name);
      const doc = await readJsonSafe(join(pDir, 'mcp_config.json'), null);
      const map = doc?.mcpServers && typeof doc.mcpServers === 'object' ? doc.mcpServers : null;
      if (!map) continue;
      const meta = await readJsonSafe(join(pDir, 'plugin.json'), null);
      const pId = String(meta?.name || ent.name);
      const pCfg = hasOwnKey(agyPlugins, pId) ? agyPlugins[pId] : undefined;
      const pEnabled = typeof pCfg?.enabled === 'boolean' ? pCfg.enabled : meta?.disabled !== true;
      for (const [srvName, cfg] of Object.entries(map)) {
        if (!srvName || UNSAFE_KEYS.has(srvName) || !cfg || typeof cfg !== 'object') continue;
        const uniqueKey = seen.has(srvName) ? `agy/${srvName}` : srvName;
        if (seen.has(uniqueKey)) continue;
        seen.add(uniqueKey);
        extras.push(normalizeMcpEntry(uniqueKey, {
          ...cfg,
          description: cfg.description || `Antigravity 插件 (${meta?.displayName || pId}) 提供的 MCP 服务`,
          enabled: pEnabled && cfg.disabled !== true,
          lazy: true,
          agents: ['acp:agy'],
          origin: 'plugin',
          originLabel: `Antigravity 插件 · ${meta?.displayName || pId}`,
          pluginId: pId,
          editable: false,
          removable: false,
          toggleable: true,
        }));
      }
    }
  }

  return extras;
}

export async function syncMcpToNativeAgents(serversMap) {
  const list = [...serversMap.values()];
  const synced = [];

  // 1) Antigravity (~/.gemini/config/mcp_config.json — HTTP 使用 serverUrl + headers，原生支持 disabled 字段)
  const agyDir = join(home(), '.gemini', 'config');
  const agyFile = join(agyDir, 'mcp_config.json');
  if (existsSync(join(home(), '.gemini')) || existsSync(agyDir) || existsSync(agyFile)) {
    const prev = await readJsonSafe(agyFile, {});
    const mcpServers = {};
    for (const s of list) {
      if (!appliesToAgent(s, 'acp:agy')) continue;
      const entry = { disabled: !s.enabled };
      if (s.transport === 'stdio') {
        entry.command = s.command;
        if (s.args.length) entry.args = s.args;
        if (Object.keys(s.env).length) entry.env = s.env;
      } else {
        entry.serverUrl = s.url;
        if (Object.keys(s.headers).length) entry.headers = s.headers;
      }
      mcpServers[s.name] = entry;
    }
    await writeJsonAtomic(agyFile, { ...prev, mcpServers }, { mode: 0o600 });
    synced.push('acp:agy');
  }

  // 2) MiniMax Code (~/.minimax/mcp.json)
  const mmDir = join(home(), '.minimax');
  const mmFile = join(mmDir, 'mcp.json');
  if (existsSync(mmDir) || existsSync(mmFile)) {
    const prev = await readJsonSafe(mmFile, {});
    const mcpServers = {};
    for (const s of list) {
      if (!appliesToAgent(s, 'acp:mcode')) continue;
      const entry = {
        type: s.transport === 'stdio' ? 'stdio' : (s.transport === 'sse' ? 'sse' : 'http'),
        enabled: s.enabled,
        configured: true,
        lazy: s.lazy,
        deferLoading: s.lazy,
        ...(s.description ? { description: s.description } : {}),
      };
      if (s.transport === 'stdio') {
        entry.command = s.command;
        if (s.args.length) entry.args = s.args;
        if (Object.keys(s.env).length) entry.env = s.env;
      } else {
        entry.url = s.url;
        if (Object.keys(s.headers).length) entry.headers = s.headers;
      }
      mcpServers[s.name] = entry;
    }
    await writeJsonAtomic(mmFile, { ...prev, mcpServers }, { mode: 0o600 });
    synced.push('acp:mcode');
  }

  // 3) Pi Agent (~/.pi/agent/mcp.json) — 原生支持 exposure: "deferred" | "direct"
  const piDir = join(home(), '.pi', 'agent');
  const piFile = join(piDir, 'mcp.json');
  if (existsSync(piDir) || existsSync(piFile)) {
    const prev = await readJsonSafe(piFile, {});
    const mcpServers = {};
    for (const s of list) {
      if (!s.enabled || !appliesToAgent(s, 'acp:pi')) continue;
      const entry = {
        exposure: s.lazy ? 'deferred' : 'direct',
        ...(s.description ? { description: s.description } : {}),
      };
      if (s.transport === 'stdio') {
        entry.command = s.command;
        if (s.args.length) entry.args = s.args;
        if (Object.keys(s.env).length) entry.env = s.env;
      } else {
        entry.url = s.url;
        if (Object.keys(s.headers).length) entry.headers = s.headers;
      }
      mcpServers[s.name] = entry;
    }
    await writeJsonAtomic(piFile, { ...prev, mcpServers }, { mode: 0o600 });
    synced.push('acp:pi');
  }

  // 4) DeepSeek Harness (~/.dsh/mcp.json)
  const dshDir = join(home(), '.dsh');
  const dshFile = join(dshDir, 'mcp.json');
  if (existsSync(dshDir) || existsSync(dshFile)) {
    const prev = await readJsonSafe(dshFile, {});
    const mcpServers = {};
    for (const s of list) {
      if (!appliesToAgent(s, 'acp:dsh')) continue;
      const entry = {
        disabled: !s.enabled,
        lazy: s.lazy,
        deferLoading: s.lazy,
        ...(s.description ? { description: s.description } : {}),
      };
      if (s.transport === 'stdio') {
        entry.command = s.command;
        if (s.args.length) entry.args = s.args;
        if (Object.keys(s.env).length) entry.env = s.env;
      } else {
        entry.url = s.url;
        if (Object.keys(s.headers).length) entry.headers = s.headers;
      }
      mcpServers[s.name] = entry;
    }
    await writeJsonAtomic(dshFile, { ...prev, mcpServers }, { mode: 0o600 });
    synced.push('acp:dsh');
  }

  // 5) Claude Code (~/.claude.json)
  const claudeFile = join(home(), '.claude.json');
  if (existsSync(claudeFile) || existsSync(join(home(), '.claude'))) {
    const prev = await readJsonSafe(claudeFile, {});
    const mcpServers = {};
    for (const s of list) {
      if (!s.enabled || !appliesToAgent(s, 'claude')) continue;
      const entry = s.transport === 'stdio'
        ? {
            command: s.command,
            ...(s.args.length ? { args: s.args } : {}),
            ...(Object.keys(s.env).length ? { env: s.env } : {}),
          }
        : {
            type: s.transport,
            url: s.url,
            ...(Object.keys(s.headers).length ? { headers: s.headers } : {}),
          };
      mcpServers[s.name] = entry;
    }
    await writeJsonAtomic(claudeFile, { ...prev, mcpServers }, { mode: 0o600 });
    synced.push('claude');
  }

  return synced;
}

/** Check whether a built-in MCP (such as `peers` or `phone`) is enabled in mcp-builtin-overrides.json. */
export async function isBuiltinMcpEnabled(dataRoot, name) {
  if (!name || UNSAFE_KEYS.has(name)) return false;
  const overrides = await readJsonSafe(mcpBuiltinOverridesPath(dataRoot), {});
  if (!hasOwnKey(overrides, name)) return true;
  return overrides[name]?.enabled !== false;
}

/** 过滤内置 MCP（如 phone / peers），尊重用户在 MCP 管理页中的启停开关；对 Antigravity 严格零自动注入。 */
export function wrapBuiltinMcpProvider(dataRoot, provider) {
  return async (cwd, key, backendId) => {
    const agentId = typeof backendId === 'string' ? backendId : key?.backend;
    // Antigravity 保持纯官方 CLI 桥梁（session/new mcpServers 恒为空），绝不自动注入宿主内置 MCP。
    if (agentId === 'acp:agy') return [];
    const list = await Promise.resolve(provider?.(cwd, key, backendId)).catch(() => []);
    if (!Array.isArray(list) || list.length === 0) return [];
    const overrides = await readJsonSafe(mcpBuiltinOverridesPath(dataRoot), {});
    return list.filter(item => {
      if (!hasOwnKey(overrides, item?.name)) return true;
      return overrides[item.name]?.enabled !== false;
    });
  };
}

/**
 * 供 server.js combineMcpServers 注入：
 * - Antigravity / MiniMax Code / Pi / Claude / Codex 已原生读取各自同步后的配置文件，避免 ACP 重复注入导致双开。
 * - DSH (acp:dsh) 等不自动读全局 mcp.json 的 ACP Agent，将启用且非惰性的 stdio MCP 注入会话；
 *   对于 HTTP MCP，若本机存在 /root/bin/mem-mcp-bridge，自动包装为 stdio 桥接注入，确保 agent-backends.mjs 始终收到合法 { command, args }。
 */
const NATIVE_MCP_FILE_AGENTS = new Set(['acp:agy', 'acp:mcode', 'acp:pi', 'claude', 'codex']);

export function createAgentBoxMcpProvider(dataRoot) {
  return async (_cwd, key, backendId) => {
    const agentId = typeof backendId === 'string' ? backendId : key?.backend;
    if (agentId && NATIVE_MCP_FILE_AGENTS.has(agentId)) return [];
    const map = await loadUserMcpServers(dataRoot);
    const bridgeScript = join(home(), 'bin', 'mem-mcp-bridge');
    const hasBridge = existsSync(bridgeScript);
    const out = [];
    for (const s of map.values()) {
      if (!s.enabled || s.lazy) continue;
      if (agentId && !appliesToAgent(s, agentId)) continue;
      if (s.transport === 'stdio' && s.command) {
        out.push({
          name: s.name,
          command: s.command,
          args: Array.isArray(s.args) ? s.args : [],
          ...(Object.keys(s.env).length ? { env: s.env } : {}),
        });
      } else if ((s.transport === 'http' || s.transport === 'sse') && s.url && hasBridge) {
        const authHeader = s.headers.Authorization || s.headers.authorization || '';
        const token = authHeader.replace(/^Bearer\s+/i, '').trim();
        out.push({
          name: s.name,
          command: process.execPath,
          args: [bridgeScript],
          env: {
            ACM_URL: s.url,
            ...(token ? { ACM_TOKEN: token } : {}),
            ...(s.headers['X-Device-Id'] ? { ACM_DEVICE: s.headers['X-Device-Id'] } : {}),
            ACM_AGENT: agentId ? agentId.replace(/^acp:/, '') : 'agentbox',
          },
        });
      }
    }
    return out;
  };
}

// ============================================================================
// HTTP 路由封装
// ============================================================================

export function createEcosystemRoutes({ dataRoot, getHub, send, readJson, error, resolveEnv }) {
  const getEnv = async () => (await resolveEnv?.().catch(() => undefined)) ?? process.env;

  async function mcpResponse(synced) {
    const env = await getEnv();
    const map = await loadUserMcpServers(dataRoot);
    const extras = await discoverBuiltinAndPluginMcps(dataRoot, map, env);
    const originRank = { user: 0, builtin: 1, plugin: 2 };
    const servers = [...map.values(), ...extras].sort(
      (a, b) => (originRank[a.origin] ?? 9) - (originRank[b.origin] ?? 9) || a.name.localeCompare(b.name),
    );
    return { servers, ...(synced ? { synced } : {}) };
  }

  return {
    async handle(req, res, pathname, url) {
      if (!pathname.startsWith(ECOSYSTEM_PREFIX)) return false;
      let sub = pathname.slice(ECOSYSTEM_PREFIX.length);
      let fallbackParams = url.searchParams;
      const encQ = sub.indexOf('%3F');
      if (encQ >= 0) {
        const qs = decodeURIComponent(sub.slice(encQ + 3));
        sub = sub.slice(0, encQ);
        fallbackParams = new URLSearchParams(qs);
      }
      try {
        // ── 插件 / 扩展 ──
        if ((sub === '/plugins' && req.method === 'GET') || (sub === '/plugins/list' && req.method === 'POST')) {
          const body = req.method === 'POST' ? await readJson(req, 16 * 1024) : {};
          const agent = normalizeAgentId(body.agent ?? fallbackParams.get('agent'));
          const forceRefresh = Boolean(body.refresh || fallbackParams.get('refresh') === '1');
          const env = await getEnv();
          const data = agent === 'acp:agy'
            ? await listAgyPlugins(env, { forceRefresh })
            : agent === 'acp:mcode'
              ? await listMcodePlugins(env, dataRoot, { forceRefresh })
              : agent === 'acp:pi'
                ? await listPiExtensions(env)
                : await listDshPlugins(env);
          send(res, 200, { ...data, supportedAgents: PLUGIN_AGENTS });
          return true;
        }
        if (sub === '/plugins/toggle' && req.method === 'POST') {
          const body = await readJson(req, 64 * 1024);
          const env = await getEnv();
          const data = await togglePlugin({ agent: body.agent, id: body.id, enabled: Boolean(body.enabled), env, dataRoot });
          send(res, 200, { ...data, supportedAgents: PLUGIN_AGENTS });
          return true;
        }
        if (sub === '/plugins/install' && req.method === 'POST') {
          const body = await readJson(req, 64 * 1024);
          const env = await getEnv();
          const data = await installPlugin({ agent: body.agent, spec: body.spec, env, dataRoot });
          send(res, 200, { ...data, supportedAgents: PLUGIN_AGENTS });
          return true;
        }
        if (sub === '/plugins/remove' && req.method === 'POST') {
          const body = await readJson(req, 64 * 1024);
          const env = await getEnv();
          const data = await removePlugin({ agent: body.agent, id: body.id, env, dataRoot });
          send(res, 200, { ...data, supportedAgents: PLUGIN_AGENTS });
          return true;
        }

        // ── Skills 管理 ──
        if ((sub === '/skills' && req.method === 'GET') || (sub === '/skills/list' && req.method === 'POST')) {
          const body = req.method === 'POST' ? await readJson(req, 16 * 1024) : {};
          const scope = body.scope || fallbackParams.get('scope') || 'all';
          const env = await getEnv();
          send(res, 200, await listSkills(dataRoot, scope, env));
          return true;
        }
        if (sub === '/skills/toggle' && req.method === 'POST') {
          const body = await readJson(req, 64 * 1024);
          const env = await getEnv();
          send(res, 200, await toggleSkill(dataRoot, body, env));
          return true;
        }
        if (sub === '/skills/lazy' && req.method === 'POST') {
          const body = await readJson(req, 64 * 1024);
          const env = await getEnv();
          send(res, 200, await setSkillLazy(dataRoot, body, env));
          return true;
        }
        if (sub === '/skills/save' && req.method === 'POST') {
          const body = await readJson(req, 512 * 1024);
          const env = await getEnv();
          send(res, 200, await saveSkill(dataRoot, body, env));
          return true;
        }
        if (sub === '/skills/delete' && req.method === 'POST') {
          const body = await readJson(req, 64 * 1024);
          const env = await getEnv();
          send(res, 200, await deleteSkill(dataRoot, body, env));
          return true;
        }

        // ── MCP 服务器管理 ──
        if (sub === '/mcp' && req.method === 'GET') {
          send(res, 200, await mcpResponse());
          return true;
        }
        if (sub === '/mcp/save' && req.method === 'POST') {
          const body = await readJson(req, 256 * 1024);
          const name = String(body.name ?? '').trim();
          if (!name || !/^[a-zA-Z0-9._-]+$/.test(name) || UNSAFE_KEYS.has(name)) {
            error(res, 400, 'bad-request', 'MCP 名称仅支持字母、数字、点、下划线和连字符');
            return true;
          }
          const entry = normalizeMcpEntry(name, { ...body, origin: 'user', originLabel: '自定义' });
          if (entry.transport === 'stdio' && !entry.command) {
            error(res, 400, 'bad-request', 'stdio 类型 MCP 必须填写启动命令 (command)');
            return true;
          }
          if (entry.transport !== 'stdio' && !entry.url) {
            error(res, 400, 'bad-request', 'HTTP/SSE 类型 MCP 必须填写服务端 URL');
            return true;
          }
          const { map, suppressed } = await readMcpStore(dataRoot);
          suppressed.delete(name);
          if (typeof body.previousName === 'string' && body.previousName && body.previousName !== name && !UNSAFE_KEYS.has(body.previousName)) {
            map.delete(body.previousName);
            suppressed.add(body.previousName);
          }
          map.set(name, entry);
          await writeMcpStore(dataRoot, map, suppressed);
          const synced = await syncMcpToNativeAgents(map);
          send(res, 200, await mcpResponse(synced));
          return true;
        }
        if (sub === '/mcp/toggle' && req.method === 'POST') {
          const body = await readJson(req, 64 * 1024);
          const name = String(body.name ?? '');
          const origin = String(body.origin ?? 'user');
          const env = await getEnv();
          if (origin === 'plugin' && body.pluginId) {
            const targetAgent = Array.isArray(body.agents) && body.agents[0] ? body.agents[0] : 'acp:mcode';
            await togglePlugin({ agent: targetAgent, id: String(body.pluginId), enabled: Boolean(body.enabled), env, dataRoot });
            send(res, 200, await mcpResponse());
            return true;
          }
          if (origin === 'builtin') {
            if (!name || UNSAFE_KEYS.has(name)) { error(res, 400, 'bad-request', 'invalid builtin MCP name'); return true; }
            const ovPath = mcpBuiltinOverridesPath(dataRoot);
            const ov = await readJsonSafe(ovPath, {});
            ov[name] = { ...(hasOwnKey(ov, name) ? ov[name] : {}), enabled: Boolean(body.enabled) };
            await writeJsonAtomic(ovPath, ov, { mode: 0o600 });
            send(res, 200, await mcpResponse());
            return true;
          }
          const { map, suppressed } = await readMcpStore(dataRoot);
          const existing = map.get(name);
          if (!existing) { error(res, 404, 'not-found', '未找到指定 MCP 服务器'); return true; }
          existing.enabled = Boolean(body.enabled);
          map.set(existing.name, existing);
          await writeMcpStore(dataRoot, map, suppressed);
          const synced = await syncMcpToNativeAgents(map);
          send(res, 200, await mcpResponse(synced));
          return true;
        }
        if (sub === '/mcp/lazy' && req.method === 'POST') {
          const body = await readJson(req, 64 * 1024);
          const name = String(body.name ?? '');
          const origin = String(body.origin ?? 'user');
          if (origin === 'builtin') {
            if (!name || UNSAFE_KEYS.has(name)) { error(res, 400, 'bad-request', 'invalid builtin MCP name'); return true; }
            const ovPath = mcpBuiltinOverridesPath(dataRoot);
            const ov = await readJsonSafe(ovPath, {});
            ov[name] = { ...(hasOwnKey(ov, name) ? ov[name] : {}), lazy: Boolean(body.lazy) };
            await writeJsonAtomic(ovPath, ov, { mode: 0o600 });
            send(res, 200, await mcpResponse());
            return true;
          }
          const { map, suppressed } = await readMcpStore(dataRoot);
          const existing = map.get(name);
          if (!existing) { error(res, 404, 'not-found', '未找到指定 MCP 服务器'); return true; }
          existing.lazy = Boolean(body.lazy);
          map.set(existing.name, existing);
          await writeMcpStore(dataRoot, map, suppressed);
          const synced = await syncMcpToNativeAgents(map);
          send(res, 200, await mcpResponse(synced));
          return true;
        }
        if (sub === '/mcp/delete' && req.method === 'POST') {
          const body = await readJson(req, 64 * 1024);
          const deletedName = String(body.name ?? '').trim();
          const { map, suppressed } = await readMcpStore(dataRoot);
          if (deletedName && !UNSAFE_KEYS.has(deletedName)) {
            map.delete(deletedName);
            suppressed.add(deletedName);
          }
          await writeMcpStore(dataRoot, map, suppressed);
          const synced = await syncMcpToNativeAgents(map);
          send(res, 200, await mcpResponse(synced));
          return true;
        }
        if (sub === '/mcp/sync' && req.method === 'POST') {
          const map = await loadUserMcpServers(dataRoot);
          const synced = await syncMcpToNativeAgents(map);
          send(res, 200, await mcpResponse(synced));
          return true;
        }

        // ── 多 Agent 官方余量额度查询（Antigravity `agy usage --json` + MiniMax Code `coding_plan/remains`）──
        if (sub === '/agent-quota' && req.method === 'GET') {
          const agent = url.searchParams.get('agent') || 'acp:agy';
          const refresh = url.searchParams.get('refresh') === '1' || url.searchParams.get('refresh') === 'true';
          const env = await getEnv();
          send(res, 200, await queryAgentQuota(agent, { env, refresh }));
          return true;
        }
        if (sub === '/agy-quota' && req.method === 'GET') {
          const refresh = url.searchParams.get('refresh') === '1' || url.searchParams.get('refresh') === 'true';
          const env = await getEnv();
          send(res, 200, await queryAgyQuota({ env, refresh }));
          return true;
        }

        // ── 多 Agent 持久化用量统计账本 ──
        if (sub === '/usage-stats' && req.method === 'GET') {
          const days = Number(url.searchParams.get('days') || '30');
          const stats = getHub?.()?.usageStats?.({ days }) ?? queryUsageStats(dataRoot, { days });
          send(res, 200, stats);
          return true;
        }
        if (sub === '/usage-stats/reset' && req.method === 'POST') {
          const result = getHub?.()?.resetUsageStats?.() ?? resetUsageStats(dataRoot);
          send(res, 200, result);
          return true;
        }

        error(res, 404, 'not-found', `unknown ecosystem route: ${sub}`);
        return true;
      } catch (err) {
        const status = err?.status === 400 || err?.status === 409 || err?.status === 413 ? err.status : 500;
        const code = err?.code || (status === 400 ? 'bad-request' : status === 409 ? 'busy' : 'ecosystem-error');
        error(res, status, code, err?.message || '生态操作失败');
        return true;
      }
    },
  };
}
