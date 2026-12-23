// Layer-1 live auto-naming and persistent title store for AgentBox.
// Upstream @deepseek-ai/dsh-acp omits @deepseek-ai/dsh-session-title and never emits
// ACP session_info_update, leaving DSH sessions untitled. This module synthesizes a clean
// title from the first prompt, reconciles with native DSH disk titles when present, and
// persists titles under dataRoot/session-titles.json (0600, atomic write).
import { randomUUID } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { mkdir, readFile, rename, rm, writeFile } from 'node:fs/promises';
import { basename, dirname, join } from 'node:path';
import { dshLogs, readDshLog } from './agents/dsh-history.js';
import { dshStoreHome } from './agents/catalog-filter.js';

const MAX_TITLE_CHARS = 48;
const MAX_STORED_TITLES = 2000;
const DSH_NATIVE_TITLE_DELAY_MS = 2_500;
const FILE_NAME = 'session-titles.json';
const SESSION_MENTION_RE = /@\[([^\]]+)\]\([^)]+\)/g;
const UPLOADED_FILE_LINE_RE = /^(?:Attached|Uploaded)\s+files?\s*:/i;

function isSafeSessionId(id) {
  return typeof id === 'string' && id.length > 0 && id !== '.' && id !== '..' && !/[/\\]/.test(id);
}

/** Synthesizes a concise, clean title from a user's first prompt. */
export function synthesizeSessionTitle(rawText, { maxChars = MAX_TITLE_CHARS } = {}) {
  if (typeof rawText !== 'string') return '';
  const unwrapped = rawText.replace(SESSION_MENTION_RE, '$1');
  const lines = unwrapped.split(/\r?\n/);
  let chosen = '';
  for (const rawLine of lines) {
    let line = rawLine.trim();
    if (!line) continue;
    if (line.startsWith('```') || line.startsWith('~~~')) continue;
    if (UPLOADED_FILE_LINE_RE.test(line)) continue;
    line = line
      .replace(/^#{1,6}\s+/, '')
      .replace(/^>\s*/, '')
      .replace(/^(?:[-*+]|\d+[.)])\s+/, '')
      .replace(/^["'`「『《【]+/, '')
      .replace(/["'`」』》】]+$/, '')
      .replace(/\s+/g, ' ')
      .trim();
    if (!line) continue;
    chosen = line;
    break;
  }
  if (!chosen || /^\/[a-z0-9_-]+$/i.test(chosen)) return '';
  const chars = Array.from(chosen);
  if (chars.length <= maxChars) return chosen;
  let cut = maxChars - 1;
  // Avoid splitting an ASCII word in half when a space is nearby.
  const slice = chars.slice(0, cut).join('');
  const lastSpace = slice.lastIndexOf(' ');
  if (lastSpace >= Math.floor(cut * 0.65) && /[A-Za-z0-9]/.test(chars[cut - 1] ?? '') && /[A-Za-z0-9]/.test(chars[cut] ?? '')) {
    cut = lastSpace;
  }
  return `${chars.slice(0, cut).join('').trimEnd()}…`;
}

async function readJsonSafe(file) {
  try {
    return JSON.parse(await readFile(file, 'utf8'));
  } catch {
    return undefined;
  }
}

/** Reads a native DSH title from local session_projcache or session.v4.jsonl(.zstd). */
export async function readDshDiskTitle(dshHome, sessionId) {
  if (!isSafeSessionId(sessionId)) return null;
  const home = dshStoreHome(dshHome);
  const cached = await readJsonSafe(join(home, 'storages', 'session_projcache', 'sessions', `${sessionId}.json`));
  const record = cached?.record && typeof cached.record === 'object' ? cached.record : cached;
  const cachedTitle = typeof record?.rows?.title?.val === 'string' ? record.rows.title.val.trim() : '';
  if (cachedTitle) return cachedTitle;
  for await (const [, file] of dshLogs(home, new Set([sessionId]))) {
    const log = await readDshLog(file, sessionId);
    const logTitle = typeof log?.title === 'string' ? log.title.trim() : '';
    if (logTitle) return logTitle;
  }
  return null;
}

const SOURCE_PRIORITY = { auto: 1, native: 2, user: 3 };

export class AgentBoxTitleStore {
  #file;
  #entries;
  #pending = Promise.resolve();

  constructor(dataRoot) {
    this.#file = dataRoot ? join(dataRoot, FILE_NAME) : null;
  }

  get pending() {
    return this.#pending;
  }

  #ensureLoaded() {
    if (this.#entries !== undefined) return;
    this.#entries = new Map();
    if (!this.#file) return;
    try {
      const parsed = JSON.parse(readFileSync(this.#file, 'utf8'));
      const items = parsed?.titles && typeof parsed.titles === 'object' ? parsed.titles : parsed;
      if (items && typeof items === 'object' && !Array.isArray(items)) {
        for (const [key, value] of Object.entries(items)) {
          if (typeof value?.title === 'string' && value.title.trim()) {
            this.#entries.set(key, {
              title: value.title.trim(),
              source: value.source === 'user' || value.source === 'native' ? value.source : 'auto',
              updatedAt: typeof value.updatedAt === 'number' && Number.isFinite(value.updatedAt) ? value.updatedAt : 0,
            });
          }
        }
      }
    } catch { /* missing or unreadable file starts empty */ }
  }

  get(key) {
    this.#ensureLoaded();
    return this.#entries.get(key);
  }

  /**
   * Stores a session title unless a higher-priority source (`user` > `native` > `auto`)
   * already holds one. Returns true if the stored title changed.
   */
  set(key, rawTitle, { source = 'auto' } = {}) {
    const title = typeof rawTitle === 'string' ? rawTitle.trim() : '';
    if (!key || !title) return false;
    this.#ensureLoaded();
    const existing = this.#entries.get(key);
    const nextRank = SOURCE_PRIORITY[source] ?? 1;
    const prevRank = existing ? (SOURCE_PRIORITY[existing.source] ?? 1) : 0;
    if (existing && prevRank > nextRank) return false;
    if (existing && existing.title === title && prevRank === nextRank) return false;
    this.#entries.delete(key);
    this.#entries.set(key, { title, source, updatedAt: Date.now() });
    while (this.#entries.size > MAX_STORED_TITLES) {
      this.#entries.delete(this.#entries.keys().next().value);
    }
    this.#schedulePersist();
    return true;
  }

  mergeCatalogRows(backendId, rows) {
    this.#ensureLoaded();
    if (!Array.isArray(rows) || rows.length === 0 || this.#entries.size === 0) return rows;
    return rows.map(row => {
      const saved = this.#entries.get(`${backendId}/${row.id}`);
      if (!saved) return row;
      const current = typeof row.title === 'string' ? row.title.trim() : '';
      const folder = typeof row.cwd === 'string' && row.cwd ? basename(row.cwd.replace(/[/\\]+$/, '')) : '';
      const isFallback = !current || current === 'default-workspace' || (folder && current === folder);
      if (saved.source === 'user' || isFallback) {
        return { ...row, title: saved.title };
      }
      return row;
    });
  }

  #schedulePersist() {
    if (!this.#file) return;
    const snapshot = Object.fromEntries(this.#entries);
    const file = this.#file;
    this.#pending = this.#pending.then(async () => {
      await mkdir(dirname(file), { recursive: true });
      const tmp = `${file}.${randomUUID()}.tmp`;
      try {
        await writeFile(tmp, `${JSON.stringify({ version: 1, titles: snapshot }, null, 2)}\n`, { mode: 0o600 });
        await rename(tmp, file);
      } catch (error) {
        await rm(tmp, { force: true }).catch(() => {});
        throw error;
      }
    }).catch(() => {});
  }
}

/**
 * Restores any persisted or native-disk title onto a newly opened/resumed live session
 * when its backend did not replay a title event.
 */
export async function restoreSessionTitle({ titleStore, live, history, dshHome }) {
  const existing = live.title?.trim() || '';
  if (existing) {
    titleStore.set(live.key, existing, { source: 'native' });
    return;
  }
  const saved = titleStore.get(live.key);
  let title = saved?.title || '';
  if (!title && live.backendId === 'acp:dsh') {
    const diskTitle = await readDshDiskTitle(dshHome, live.session.ref.sessionId).catch(() => null);
    if (diskTitle) {
      title = diskTitle;
      titleStore.set(live.key, title, { source: 'native' });
    }
  }
  if (!title) return;
  live.title = title;
  if (!history.some(e => e.type === 'session.title' && e.title?.trim())) {
    history.push({ type: 'session.title', title });
  }
}

/**
 * Observes a live session's incoming events to:
 * 1. Persist native `session.title` events.
 * 2. Auto-name `acp:dsh` immediately on the first real user prompt (and untitled ACP
 *    sessions on turn 1 completion) so sessions never stay stuck as "新对话".
 * 3. Reconcile `acp:dsh` once after turn 1 ends in case DSH writes a native title to disk.
 */
export function observeLiveTitleEvents({
  titleStore,
  live,
  batch,
  publishTitle,
  dshHome,
  nativeDelayMs = DSH_NATIVE_TITLE_DELAY_MS,
}) {
  if (!batch?.length) return;
  const isAcp = typeof live.backendId === 'string' && live.backendId.startsWith('acp:');
  const isDsh = live.backendId === 'acp:dsh';
  let sawTurnEnd = false;
  let newPromptText = '';

  for (const event of batch) {
    if (event.parentCallId !== undefined) continue;
    if (event.type === 'session.title' && typeof event.title === 'string' && event.title.trim()) {
      const source = event.source === 'user' ? 'user' : event.source === 'auto' ? 'auto' : 'native';
      titleStore.set(live.key, event.title.trim(), { source });
      continue;
    }
    if (event.type === 'user.message' && event.source !== 'command-output' && event.source !== 'compaction') {
      if (!live.firstUserText && typeof event.text === 'string' && event.text.trim()) {
        live.firstUserText = event.text;
        newPromptText = event.text;
      }
      continue;
    }
    if (event.type === 'turn.end') sawTurnEnd = true;
  }

  const hasTitle = Boolean(live.title && live.title.trim());

  // DSH ACP never emits session_info_update: synthesize immediately on the first prompt.
  if (isDsh && !hasTitle && newPromptText) {
    const autoTitle = synthesizeSessionTitle(newPromptText);
    if (autoTitle) {
      live.title = autoTitle;
      titleStore.set(live.key, autoTitle, { source: 'auto' });
      publishTitle(autoTitle, 'auto');
    }
  } else if (isAcp && !isDsh && sawTurnEnd && !hasTitle && live.firstUserText) {
    // Fallback for any other ACP agent that finished turn 1 without sending a title.
    const autoTitle = synthesizeSessionTitle(live.firstUserText);
    if (autoTitle) {
      live.title = autoTitle;
      titleStore.set(live.key, autoTitle, { source: 'auto' });
      publishTitle(autoTitle, 'auto');
    }
  }

  // After turn 1 settles on DSH, check once whether DSH persisted a native LLM title to disk.
  if (isDsh && sawTurnEnd && !live.dshDiskTitleChecked) {
    live.dshDiskTitleChecked = true;
    clearTimeout(live.dshTitleTimer);
    live.dshTitleTimer = setTimeout(async () => {
      live.dshTitleTimer = undefined;
      if (titleStore.get(live.key)?.source === 'user') return;
      const diskTitle = await readDshDiskTitle(dshHome, live.session.ref.sessionId).catch(() => null);
      if (!diskTitle || diskTitle === live.title) return;
      if (titleStore.set(live.key, diskTitle, { source: 'native' })) {
        live.title = diskTitle;
        publishTitle(diskTitle, 'native');
      }
    }, nativeDelayMs);
    live.dshTitleTimer.unref?.();
  }
}

export function clearLiveTitleTimer(live) {
  if (live?.dshTitleTimer !== undefined) {
    clearTimeout(live.dshTitleTimer);
    live.dshTitleTimer = undefined;
  }
}
