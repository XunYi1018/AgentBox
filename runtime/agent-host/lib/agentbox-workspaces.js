// AgentBox 独立工作区注册表与目录浏览 RPC 路由（与上游 dsh-Go 解耦的独立模块）
// 为无 dsh web 的纯 agent-host 极简容器提供完整兼容的 Typert RPC 契约：
//   - POST /api/directoryPicker/list
//   - POST /api/directoryPicker/createDirectory
//   - POST /api/workspace/list
//   - POST /api/workspace/create
//   - POST /api/workspace/rename
//   - POST /api/workspace/delete
//   - POST /api/workspace/insertBefore
//   - POST /api/workspace/pinSession
//   - POST /api/workspace/unpinSession
//   - GET  /dsh-go/v1/ecosystem/workspaces（调试与运维只读快照）
import { randomUUID } from 'node:crypto';
import { existsSync } from 'node:fs';
import { lstat, mkdir, readdir, readFile, realpath, rename, rm, stat, writeFile } from 'node:fs/promises';
import { homedir } from 'node:os';
import { basename, dirname, isAbsolute, join, posix } from 'node:path';

const MAX_DIR_ENTRIES = 1000;
const RPC_BODY_LIMIT = 64 * 1024;
const DEFAULT_WORKSPACE_ID = 'default-workspace';
const DEFAULT_WORKSPACE_TITLE = 'default-workspace';

const WORKSPACE_ENDPOINTS = new Set([
  'directoryPicker/list',
  'directoryPicker/createDirectory',
  'workspace/list',
  'workspace/create',
  'workspace/rename',
  'workspace/delete',
  'workspace/insertBefore',
  'workspace/pinSession',
  'workspace/unpinSession',
]);

function homeDir() {
  return normalizePosixPath(process.env.HOME || homedir() || '/root');
}

function normalizePosixPath(raw) {
  if (typeof raw !== 'string') return '';
  const trimmed = raw.trim();
  if (!trimmed) return '';
  const norm = posix.normalize(trimmed);
  if (norm.length > 1 && norm.endsWith('/')) return norm.slice(0, -1);
  return norm;
}

function buildCrumbs(absPath) {
  const norm = normalizePosixPath(absPath);
  if (!norm || !norm.startsWith('/')) return [];
  const crumbs = [{ name: '/', path: '/', hidden: false }];
  if (norm === '/') return crumbs;
  const parts = norm.split('/').filter(Boolean);
  let acc = '';
  for (const part of parts) {
    acc += `/${part}`;
    crumbs.push({ name: part, path: acc, hidden: part.startsWith('.') });
  }
  return crumbs;
}

function rpcOk(send, res, rpcId, value) {
  const result = value === undefined ? { ok: true } : { ok: true, value };
  send(res, 200, { type: 'server-response', rpcId, result });
}

function rpcErr(send, res, rpcId, code, message, details = {}) {
  send(res, 200, {
    type: 'server-response',
    rpcId: rpcId || 'invalid-request',
    result: { ok: false, error: { code, message, details } },
  });
}

async function writeFileAtomic(filePath, content, mode = 0o600) {
  await mkdir(dirname(filePath), { recursive: true });
  const tmp = `${filePath}.${randomUUID()}.tmp`;
  try {
    await writeFile(tmp, content, { encoding: 'utf8', mode });
    await rename(tmp, filePath);
  } catch (err) {
    await rm(tmp, { force: true }).catch(() => {});
    throw err;
  }
}

async function isDirectoryPath(targetPath) {
  try {
    const st = await stat(targetPath);
    return st.isDirectory();
  } catch {
    return false;
  }
}

async function resolveCanonical(targetPath) {
  try {
    return normalizePosixPath(await realpath(targetPath));
  } catch {
    return normalizePosixPath(targetPath);
  }
}

function sanitizeWorkspaceRow(row) {
  if (!row || typeof row !== 'object') return null;
  const workspaceId = typeof row.workspaceId === 'string' ? row.workspaceId.trim() : '';
  const path = normalizePosixPath(row.path);
  if (!workspaceId || !path) return null;
  const title = typeof row.title === 'string' && row.title.trim() ? row.title.trim() : (basename(path) || path);
  const sessionIds = Array.isArray(row.sessionIds)
    ? row.sessionIds.filter(id => typeof id === 'string' && id.trim()).map(id => id.trim())
    : [];
  const nowIso = new Date().toISOString();
  return {
    workspaceId,
    path,
    title,
    sessionIds,
    createdAt: typeof row.createdAt === 'string' && row.createdAt ? row.createdAt : nowIso,
    updatedAt: typeof row.updatedAt === 'string' && row.updatedAt ? row.updatedAt : nowIso,
  };
}

export function createAgentBoxWorkspaceRoutes({ dataRoot, send, readJson }) {
  const storePath = join(dataRoot, 'workspaces.json');
  let writeChain = Promise.resolve();

  function serialized(fn) {
    const run = writeChain.then(fn, fn);
    writeChain = run.then(() => {}, () => {});
    return run;
  }

  async function loadStore() {
    if (existsSync(storePath)) {
      try {
        const parsed = JSON.parse(await readFile(storePath, 'utf8'));
        const items = Array.isArray(parsed?.items)
          ? parsed.items.map(sanitizeWorkspaceRow).filter(Boolean)
          : [];
        const archivedSessionIds = Array.isArray(parsed?.archivedSessionIds)
          ? parsed.archivedSessionIds.filter(s => typeof s === 'string')
          : [];
        const pinnedSessionIds = Array.isArray(parsed?.pinnedSessionIds)
          ? parsed.pinnedSessionIds.filter(s => typeof s === 'string')
          : [];
        return { version: 1, items, archivedSessionIds, pinnedSessionIds };
      } catch {
        // 损坏时回退为空并等待下一次写回修复
        return { version: 1, items: [], archivedSessionIds: [], pinnedSessionIds: [] };
      }
    }

    // 首次初始化：自动登记默认工作区 ~/workspace（若不存在则静默创建）
    const defaultDir = join(homeDir(), 'workspace');
    const items = [];
    try {
      if (!existsSync(defaultDir)) await mkdir(defaultDir, { recursive: true });
      if (await isDirectoryPath(defaultDir)) {
        const nowIso = new Date().toISOString();
        items.push({
          workspaceId: DEFAULT_WORKSPACE_ID,
          path: normalizePosixPath(defaultDir),
          title: DEFAULT_WORKSPACE_TITLE,
          sessionIds: [],
          createdAt: nowIso,
          updatedAt: nowIso,
        });
      }
    } catch { /* ignore */ }

    const initial = { version: 1, items, archivedSessionIds: [], pinnedSessionIds: [] };
    try {
      await writeFileAtomic(storePath, `${JSON.stringify(initial, null, 2)}\n`, 0o600);
    } catch { /* best-effort */ }
    return initial;
  }

  async function saveStore(store) {
    const payload = {
      version: 1,
      items: store.items,
      archivedSessionIds: store.archivedSessionIds,
      pinnedSessionIds: store.pinnedSessionIds,
    };
    await writeFileAtomic(storePath, `${JSON.stringify(payload, null, 2)}\n`, 0o600);
  }

  async function handleDirectoryList(args) {
    const h = homeDir();
    const rawPath = typeof args?.path === 'string' && args.path.trim() ? args.path.trim() : h;
    if (!isAbsolute(rawPath)) {
      return { error: ['directory-picker/unreadable', '目录路径必须是绝对路径', { path: rawPath }] };
    }
    const targetPath = normalizePosixPath(rawPath);
    if (!await isDirectoryPath(targetPath)) {
      return { error: ['directory-picker/unreadable', '无法读取该目录或路径不是文件夹', { path: targetPath }] };
    }
    let dirents;
    try {
      dirents = await readdir(targetPath, { withFileTypes: true });
    } catch (err) {
      return {
        error: ['directory-picker/unreadable', err?.message || '目录不可读', { path: targetPath }],
      };
    }

    const dirs = [];
    for (const ent of dirents) {
      const childPath = targetPath === '/' ? `/${ent.name}` : `${targetPath}/${ent.name}`;
      let isDir = ent.isDirectory();
      if (!isDir && ent.isSymbolicLink()) {
        isDir = await isDirectoryPath(childPath);
      }
      if (!isDir) continue;
      dirs.push({
        name: ent.name,
        path: childPath,
        hidden: ent.name.startsWith('.'),
      });
    }

    dirs.sort((a, b) => a.name.localeCompare(b.name, undefined, { sensitivity: 'base' }));
    const truncated = dirs.length > MAX_DIR_ENTRIES;
    const entries = truncated ? dirs.slice(0, MAX_DIR_ENTRIES) : dirs;
    return {
      value: {
        path: targetPath,
        home: h,
        crumbs: buildCrumbs(targetPath),
        entries,
        truncated,
        canCreateDirectory: true,
      },
    };
  }

  async function handleDirectoryCreate(args) {
    const rawParent = typeof args?.path === 'string' ? args.path.trim() : '';
    const rawName = typeof args?.name === 'string' ? args.name.trim() : '';
    if (!rawParent || !isAbsolute(rawParent) || !await isDirectoryPath(rawParent)) {
      return { error: ['directory-picker/unreadable', '父目录无效或不可访问', { path: rawParent }] };
    }
    if (!rawName || rawName === '.' || rawName === '..' || rawName.includes('/') || rawName.includes('\\') || rawName.includes('\0')) {
      return { error: ['directory-picker/create-failed', '文件夹名称不合法', { name: rawName }] };
    }
    const parentPath = normalizePosixPath(rawParent);
    const childPath = parentPath === '/' ? `/${rawName}` : `${parentPath}/${rawName}`;
    try {
      await lstat(childPath);
      return { error: ['directory-picker/exists', '同名文件或文件夹已存在', { path: childPath }] };
    } catch { /* not exists */ }
    try {
      await mkdir(childPath);
      return { value: childPath };
    } catch (err) {
      if (err?.code === 'EEXIST') {
        return { error: ['directory-picker/exists', '同名文件或文件夹已存在', { path: childPath }] };
      }
      return {
        error: ['directory-picker/create-failed', err?.message || '创建文件夹失败', { path: childPath }],
      };
    }
  }

  async function handleWorkspaceList() {
    const store = await serialized(() => loadStore());
    return {
      value: {
        items: store.items,
        archivedSessionIds: store.archivedSessionIds,
        pinnedSessionIds: store.pinnedSessionIds,
      },
    };
  }

  async function handleWorkspaceCreate(args) {
    const reqObj = (args?.request && typeof args.request === 'object') ? args.request : args;
    const rawPath = typeof reqObj?.path === 'string' ? reqObj.path.trim() : '';
    if (!rawPath || !isAbsolute(rawPath)) {
      return { error: ['workspace/invalid-path', '工作区路径必须是绝对路径', { path: rawPath }] };
    }
    const normPath = normalizePosixPath(rawPath);
    if (!await isDirectoryPath(normPath)) {
      return { error: ['workspace/invalid-path', '该路径不存在或不是文件夹', { path: normPath }] };
    }

    return serialized(async () => {
      const store = await loadStore();
      const canonical = await resolveCanonical(normPath);
      for (const existing of store.items) {
        if (existing.path === normPath || await resolveCanonical(existing.path) === canonical) {
          return { value: { workspace: existing, created: false } };
        }
      }

      const defaultDir = normalizePosixPath(join(homeDir(), 'workspace'));
      const baseTitle = normPath === defaultDir ? DEFAULT_WORKSPACE_TITLE : (basename(normPath) || normPath);
      const taken = new Set(store.items.map(w => w.title.trim().toLowerCase()));
      let title = baseTitle;
      if (taken.has(title.toLowerCase())) {
        let suffix = 2;
        while (taken.has(`${baseTitle} (${suffix})`.toLowerCase())) suffix += 1;
        title = `${baseTitle} (${suffix})`;
      }

      const nowIso = new Date().toISOString();
      const workspace = {
        workspaceId: normPath === defaultDir && !store.items.some(w => w.workspaceId === DEFAULT_WORKSPACE_ID)
          ? DEFAULT_WORKSPACE_ID
          : `ws-${randomUUID()}`,
        path: normPath,
        title,
        sessionIds: [],
        createdAt: nowIso,
        updatedAt: nowIso,
      };
      // 新建工作区置顶于注册表最前，与官方 dsh web 行为保持一致
      store.items = [workspace, ...store.items];
      await saveStore(store);
      return { value: { workspace, created: true } };
    });
  }

  async function handleWorkspaceRename(args) {
    const reqObj = (args?.request && typeof args.request === 'object') ? args.request : args;
    const workspaceId = typeof reqObj?.workspaceId === 'string' ? reqObj.workspaceId.trim() : '';
    const title = typeof reqObj?.title === 'string' ? reqObj.title.trim() : '';
    if (!workspaceId) {
      return { error: ['workspace/not-found', '找不到指定工作区', { workspaceId }] };
    }
    if (!title) {
      return { error: ['gateway/bad-request', '工作区名称不能为空', { workspaceId }] };
    }

    return serialized(async () => {
      const store = await loadStore();
      const idx = store.items.findIndex(w => w.workspaceId === workspaceId);
      if (idx < 0) {
        return { error: ['workspace/not-found', '找不到指定工作区', { workspaceId }] };
      }
      const lower = title.toLowerCase();
      if (store.items.some(w => w.workspaceId !== workspaceId && w.title.trim().toLowerCase() === lower)) {
        return { error: ['workspace/name-conflict', '已有同名工作区', { title }] };
      }
      const updated = { ...store.items[idx], title, updatedAt: new Date().toISOString() };
      store.items[idx] = updated;
      await saveStore(store);
      return { value: { workspace: updated } };
    });
  }

  async function handleWorkspaceDelete(args) {
    const reqObj = (args?.request && typeof args.request === 'object') ? args.request : args;
    const workspaceId = typeof reqObj?.workspaceId === 'string' ? reqObj.workspaceId.trim() : '';
    if (!workspaceId) {
      return { error: ['workspace/not-found', '找不到指定工作区', { workspaceId }] };
    }
    return serialized(async () => {
      const store = await loadStore();
      const before = store.items.length;
      store.items = store.items.filter(w => w.workspaceId !== workspaceId);
      if (store.items.length === before) {
        return { error: ['workspace/not-found', '找不到指定工作区', { workspaceId }] };
      }
      await saveStore(store);
      return { value: { deleted: true } };
    });
  }

  async function handleWorkspaceInsertBefore(args) {
    const reqObj = (args?.request && typeof args.request === 'object') ? args.request : args;
    const workspaceId = typeof reqObj?.workspaceId === 'string' ? reqObj.workspaceId.trim() : '';
    const beforeId = typeof reqObj?.beforeWorkspaceId === 'string' ? reqObj.beforeWorkspaceId.trim() : '';
    return serialized(async () => {
      const store = await loadStore();
      const curIdx = store.items.findIndex(w => w.workspaceId === workspaceId);
      if (curIdx < 0) {
        return { error: ['workspace/not-found', '找不到指定工作区', { workspaceId }] };
      }
      const [moved] = store.items.splice(curIdx, 1);
      if (!beforeId) {
        store.items.push(moved);
      } else {
        const targetIdx = store.items.findIndex(w => w.workspaceId === beforeId);
        if (targetIdx < 0) store.items.push(moved);
        else store.items.splice(targetIdx, 0, moved);
      }
      await saveStore(store);
      return { value: { workspaceIds: store.items.map(w => w.workspaceId) } };
    });
  }

  async function handlePinSession(args, pin) {
    const reqObj = (args?.request && typeof args.request === 'object') ? args.request : args;
    const sessionId = typeof reqObj?.sessionId === 'string' ? reqObj.sessionId.trim() : '';
    return serialized(async () => {
      const store = await loadStore();
      const filtered = store.pinnedSessionIds.filter(id => id !== sessionId);
      store.pinnedSessionIds = pin && sessionId ? [sessionId, ...filtered] : filtered;
      await saveStore(store);
      return { value: { pinnedSessionIds: store.pinnedSessionIds } };
    });
  }

  const IGNORED_SEARCH_DIRS = new Set([
    '.git',
    'node_modules',
    '.dart_tool',
    'build',
    'dist',
    '.next',
    '.gradle',
    '__pycache__',
    '.venv',
    '.idea',
  ]);

  async function handleWorkspaceFiles(url) {
    const rawCwd = url?.searchParams?.get('cwd')?.trim() || '';
    const rawQuery = url?.searchParams?.get('q') ?? '';
    if (!rawCwd || !isAbsolute(rawCwd) || !await isDirectoryPath(rawCwd)) {
      return { files: [] };
    }
    const root = normalizePosixPath(rawCwd);
    const cleanQuery = rawQuery.trim().replace(/^\/+/, '');
    const slashIdx = cleanQuery.lastIndexOf('/');
    const dirPrefix = slashIdx >= 0 ? cleanQuery.slice(0, slashIdx) : '';
    const leafQuery = (slashIdx >= 0 ? cleanQuery.slice(slashIdx + 1) : cleanQuery).toLowerCase();
    const query = cleanQuery.toLowerCase();

    // Drill-down listing when the query contains a slash (`src/` or `src/ut`).
    if (slashIdx >= 0) {
      let realRoot;
      try { realRoot = normalizePosixPath(await realpath(root)); } catch { return { files: [] }; }
      const targetDir = normalizePosixPath(dirPrefix ? `${root}/${dirPrefix}` : root);
      const rootPrefix = root === '/' ? '/' : `${root}/`;
      if (targetDir !== root && !targetDir.startsWith(rootPrefix)) return { files: [] };
      let realTarget;
      try { realTarget = normalizePosixPath(await realpath(targetDir)); } catch { return { files: [] }; }
      const realRootPrefix = realRoot === '/' ? '/' : `${realRoot}/`;
      if (realTarget !== realRoot && !realTarget.startsWith(realRootPrefix)) return { files: [] };
      const dirents = await readdir(realTarget, { withFileTypes: true }).catch(() => []);
      const results = [];
      for (const ent of dirents) {
        if (ent.name === '.git' || ent.name === 'node_modules') continue;
        if (leafQuery && !ent.name.toLowerCase().includes(leafQuery)) continue;
        const rel = dirPrefix ? `${dirPrefix}/${ent.name}` : ent.name;
        results.push({ path: rel, kind: ent.isDirectory() ? 'directory' : 'file' });
        if (results.length >= 40) break;
      }
      results.sort((a, b) => (a.kind === b.kind ? a.path.localeCompare(b.path) : a.kind === 'directory' ? -1 : 1));
      return { files: results };
    }

    // Bounded BFS walk up to depth 4 and 1500 visited entries for fast fuzzy/substring matching.
    const matches = [];
    const queue = [{ abs: root, rel: '', depth: 0 }];
    let visited = 0;
    const MAX_VISITED = 1500;
    const MAX_DEPTH = 4;
    const MAX_RESULTS = 30;
    while (queue.length > 0 && visited < MAX_VISITED) {
      const { abs, rel, depth } = queue.shift();
      const dirents = await readdir(abs, { withFileTypes: true }).catch(() => []);
      for (const ent of dirents) {
        if (visited >= MAX_VISITED) break;
        visited += 1;
        const name = ent.name;
        if (IGNORED_SEARCH_DIRS.has(name)) continue;
        if (!query && name.startsWith('.')) continue;
        const isDir = ent.isDirectory();
        const childRel = rel ? `${rel}/${name}` : name;
        const lowerRel = childRel.toLowerCase();
        const lowerName = name.toLowerCase();
        if (!query) {
          if (depth === 0) matches.push({ path: childRel, kind: isDir ? 'directory' : 'file', score: isDir ? 2 : 1 });
        } else if (lowerName === query) {
          matches.push({ path: childRel, kind: isDir ? 'directory' : 'file', score: 100 });
        } else if (lowerName.startsWith(query)) {
          matches.push({ path: childRel, kind: isDir ? 'directory' : 'file', score: 80 });
        } else if (lowerName.includes(query)) {
          matches.push({ path: childRel, kind: isDir ? 'directory' : 'file', score: 60 });
        } else if (lowerRel.includes(query)) {
          matches.push({ path: childRel, kind: isDir ? 'directory' : 'file', score: 40 });
        }
        if (isDir && depth < MAX_DEPTH && (query || depth === 0)) {
          queue.push({ abs: abs === '/' ? `/${name}` : `${abs}/${name}`, rel: childRel, depth: depth + 1 });
        }
      }
    }
    matches.sort((a, b) => (b.score - a.score) || a.path.localeCompare(b.path));
    return {
      files: matches.slice(0, MAX_RESULTS).map(({ path, kind }) => ({ path, kind })),
    };
  }

  async function handle(req, res, pathname, url) {
    // 运维/调试直读端点
    if (pathname === '/dsh-go/v1/ecosystem/workspaces' && req.method === 'GET') {
      const out = await handleWorkspaceList();
      send(res, 200, out.value);
      return true;
    }
    if (pathname === '/dsh-go/v1/ecosystem/workspace-files' && req.method === 'GET') {
      const out = await handleWorkspaceFiles(url);
      send(res, 200, out);
      return true;
    }

    if (!pathname.startsWith('/api/')) return false;
    const endpoint = pathname.slice('/api/'.length);
    if (!WORKSPACE_ENDPOINTS.has(endpoint)) return false;

    if (req.method !== 'POST') {
      send(res, 405, { error: { code: 'method-not-allowed', message: 'method not allowed' } });
      return true;
    }

    const body = await readJson(req, RPC_BODY_LIMIT);
    const rpcId = typeof body?.rpcId === 'string' && body.rpcId ? body.rpcId : 'invalid-request';
    const args = (body?.payload && typeof body.payload === 'object' && body.payload.args && typeof body.payload.args === 'object')
      ? body.payload.args
      : (body && typeof body === 'object' ? body : {});

    try {
      let outcome;
      switch (endpoint) {
        case 'directoryPicker/list':
          outcome = await handleDirectoryList(args);
          break;
        case 'directoryPicker/createDirectory':
          outcome = await handleDirectoryCreate(args);
          break;
        case 'workspace/list':
          outcome = await handleWorkspaceList();
          break;
        case 'workspace/create':
          outcome = await handleWorkspaceCreate(args);
          break;
        case 'workspace/rename':
          outcome = await handleWorkspaceRename(args);
          break;
        case 'workspace/delete':
          outcome = await handleWorkspaceDelete(args);
          break;
        case 'workspace/insertBefore':
          outcome = await handleWorkspaceInsertBefore(args);
          break;
        case 'workspace/pinSession':
          outcome = await handlePinSession(args, true);
          break;
        case 'workspace/unpinSession':
          outcome = await handlePinSession(args, false);
          break;
        default:
          rpcErr(send, res, rpcId, 'gateway/method-not-found', `unsupported endpoint: ${endpoint}`);
          return true;
      }

      if (outcome.error) {
        const [code, message, details] = outcome.error;
        rpcErr(send, res, rpcId, code, message, details);
      } else {
        rpcOk(send, res, rpcId, outcome.value);
      }
    } catch (err) {
      rpcErr(send, res, rpcId, 'gateway/internal', err?.message || 'workspace request failed');
    }
    return true;
  }

  return { handle };
}
