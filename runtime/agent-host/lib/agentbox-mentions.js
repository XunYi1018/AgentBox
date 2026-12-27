// Layer-1 `@history-session` mention parser, bounded per-session digest store, and
// cross-agent context resolver for AgentBox.
// Strictly preserves Antigravity isolation: never reads ~/.gemini/antigravity-cli/;
// relies solely on AgentHub live logs, AgentBox's own dataRoot/session-digests/,
// hub.preview() (Claude/Codex/DSH), and official ACP `session/load` replay.
import { createHash, randomUUID } from 'node:crypto';
import { existsSync, mkdirSync } from 'node:fs';
import { mkdir, readdir, readFile, rename, rm, stat, writeFile } from 'node:fs/promises';
import { join } from 'node:path';

const SESSION_SCHEME = 'dsh-session:';
// Matches `@[escaped label](dsh-session:<base64url>)` — byte-compatible with references_api.dart.
const SESSION_MENTION_RE = /@\[((?:\\.|[^\\\]\r\n])+)\]\(dsh-session:([A-Za-z0-9_-]+)\)/g;
const MAX_MENTIONS_PER_PROMPT = 5;
const MAX_MESSAGES_PER_DIGEST = 24;
const MAX_CHARS_PER_MESSAGE = 1_200;
const MAX_CHARS_PER_REF = 4_000;
const MAX_TOTAL_CONTEXT_CHARS = 12_000;
const MAX_DIGEST_FILES = 200;

export function unescapeMentionLabel(raw) {
  return raw.replace(/\\([\\\]])/g, '$1');
}

export function decodeSessionReferencePayload(payload) {
  if (typeof payload !== 'string' || !/^[A-Za-z0-9_-]+$/.test(payload)) return null;
  try {
    const pad = (4 - (payload.length % 4)) % 4;
    const decoded = JSON.parse(Buffer.from(payload + '='.repeat(pad), 'base64url').toString('utf8'));
    if (typeof decoded !== 'string' || !decoded) return null;
    const canonical = Buffer.from(JSON.stringify(decoded), 'utf8').toString('base64url').replace(/=+$/, '');
    return canonical === payload ? decoded : null;
  } catch {
    return null;
  }
}

export function encodeSessionReferenceUri(sessionId) {
  return `${SESSION_SCHEME}${Buffer.from(JSON.stringify(sessionId), 'utf8').toString('base64url').replace(/=+$/, '')}`;
}

/**
 * Extracts all valid `@[label](dsh-session:...)` references from [text] and returns
 * the clean display text where each mention is rewritten to `@label`.
 */
export function parseSessionMentions(text) {
  if (typeof text !== 'string' || !text.includes('dsh-session:')) {
    return { mentions: [], displayText: text ?? '' };
  }
  const mentions = [];
  const seen = new Set();
  const displayText = text.replace(SESSION_MENTION_RE, (raw, rawLabel, payload) => {
    const sessionId = decodeSessionReferencePayload(payload);
    if (!sessionId) return raw;
    const label = unescapeMentionLabel(rawLabel).trim() || sessionId;
    if (!seen.has(sessionId) && mentions.length < MAX_MENTIONS_PER_PROMPT) {
      seen.add(sessionId);
      mentions.push({ raw, label, sessionId });
    }
    return `@${label}`;
  });
  return { mentions, displayText };
}

function truncateText(text, limit) {
  const clean = typeof text === 'string' ? text.trim() : '';
  if (!clean) return '';
  if (clean.length <= limit) return clean;
  return `${clean.slice(0, Math.max(0, limit - 1)).trimEnd()}…`;
}

/** Extracts user/assistant message pairs from standard AgentHub events. */
export function extractMessagesFromEvents(events) {
  if (!Array.isArray(events)) return [];
  const out = [];
  for (const event of events) {
    if (!event || event.parentCallId !== undefined) continue;
    if (event.type === 'user.message' && event.source !== 'command-output' && event.source !== 'compaction') {
      const text = truncateText(event.text, MAX_CHARS_PER_MESSAGE);
      if (text) out.push({ role: 'user', text });
    } else if (event.type === 'assistant.message') {
      const joined = (event.blocks ?? [])
        .filter(block => block?.type === 'text' && typeof block.text === 'string')
        .map(block => block.text)
        .join('');
      const text = truncateText(joined, MAX_CHARS_PER_MESSAGE);
      if (text) out.push({ role: 'assistant', text });
    }
  }
  return out.slice(-MAX_MESSAGES_PER_DIGEST);
}

/** Extracts user/assistant turns from raw official ACP `session/update` notifications. */
export function extractMessagesFromAcpUpdates(updates) {
  if (!Array.isArray(updates) || updates.length === 0) return [];
  const out = [];
  let role = null;
  let buf = '';
  const flush = () => {
    if (!role) return;
    const text = truncateText(buf, MAX_CHARS_PER_MESSAGE);
    if (text) out.push({ role, text });
    role = null;
    buf = '';
  };
  for (const update of updates) {
    const kind = update?.sessionUpdate;
    if (kind === 'user_message_chunk' || kind === 'agent_message_chunk') {
      const nextRole = kind === 'user_message_chunk' ? 'user' : 'assistant';
      const chunk = update.content?.type === 'text' && typeof update.content.text === 'string'
        ? update.content.text
        : '';
      if (!chunk) continue;
      if (role && role !== nextRole) flush();
      role = nextRole;
      buf += chunk;
    } else if (kind === 'tool_call' || kind === 'tool_call_update') {
      // Keep assistant turns separated across tool boundaries without dumping raw tool blobs.
      if (role === 'user') flush();
    }
  }
  flush();
  return out.slice(-MAX_MESSAGES_PER_DIGEST);
}

function digestFileName(key) {
  return `${createHash('sha256').update(key).digest('hex').slice(0, 32)}.json`;
}

/** Bounded local per-session digest cache inside AgentBox dataRoot/session-digests (0600). */
export class AgentBoxDigestStore {
  #dir;
  #pending = Promise.resolve();
  #writeCount = 0;

  constructor(dataRoot) {
    this.#dir = dataRoot ? join(dataRoot, 'session-digests') : null;
  }

  get pending() {
    return this.#pending;
  }

  async read(key) {
    if (!this.#dir || !key) return null;
    try {
      const parsed = JSON.parse(await readFile(join(this.#dir, digestFileName(key)), 'utf8'));
      if (parsed?.key !== key || !Array.isArray(parsed.messages)) return null;
      return parsed;
    } catch {
      return null;
    }
  }

  write(key, { title = '', cwd = '', messages = [] } = {}) {
    if (!this.#dir || !key || !Array.isArray(messages) || messages.length === 0) return;
    const trimmed = messages.slice(-MAX_MESSAGES_PER_DIGEST).map(m => ({
      role: m.role === 'user' ? 'user' : 'assistant',
      text: truncateText(m.text, MAX_CHARS_PER_MESSAGE),
    })).filter(m => m.text);
    if (trimmed.length === 0) return;
    const dir = this.#dir;
    const file = join(dir, digestFileName(key));
    const payload = { version: 1, key, title, cwd, updatedAt: Date.now(), messages: trimmed };
    this.#pending = this.#pending.then(async () => {
      if (!existsSync(dir)) mkdirSync(dir, { recursive: true, mode: 0o700 });
      else await mkdir(dir, { recursive: true });
      const tmp = `${file}.${randomUUID()}.tmp`;
      try {
        await writeFile(tmp, `${JSON.stringify(payload)}\n`, { mode: 0o600 });
        await rename(tmp, file);
      } catch (error) {
        await rm(tmp, { force: true }).catch(() => {});
        throw error;
      }
      this.#writeCount += 1;
      if (this.#writeCount % 25 === 0) await this.#prune(dir);
    }).catch(() => {});
  }

  async #prune(dir) {
    const names = await readdir(dir).catch(() => []);
    if (names.length <= MAX_DIGEST_FILES) return;
    const stats = await Promise.all(names.map(async name => {
      const full = join(dir, name);
      const info = await stat(full).catch(() => null);
      return info ? { full, mtimeMs: info.mtimeMs } : null;
    }));
    const valid = stats.filter(Boolean).sort((a, b) => a.mtimeMs - b.mtimeMs);
    const excess = valid.length - MAX_DIGEST_FILES;
    for (let i = 0; i < excess; i += 1) {
      await rm(valid[i].full, { force: true }).catch(() => {});
    }
  }
}

function formatConversationSection({ label, sessionId, cwd, messages }) {
  const headerAttrs = [
    `id="${sessionId.replace(/"/g, '&quot;')}"`,
    `title="${label.replace(/"/g, '&quot;')}"`,
    ...(cwd ? [`cwd="${cwd.replace(/"/g, '&quot;')}"`] : []),
  ].join(' ');
  if (!messages || messages.length === 0) {
    return `<conversation ${headerAttrs}>\n(No cached transcript was available; referenced by title/id only.)\n</conversation>`;
  }
  // Keep newest turns first when trimming to MAX_CHARS_PER_REF.
  const lines = [];
  let used = 0;
  for (let i = messages.length - 1; i >= 0; i -= 1) {
    const m = messages[i];
    const line = `${m.role === 'user' ? 'User' : 'Assistant'}: ${m.text}`;
    if (used + line.length + 1 > MAX_CHARS_PER_REF && lines.length > 0) break;
    lines.unshift(line);
    used += line.length + 1;
  }
  return `<conversation ${headerAttrs}>\n${lines.join('\n')}\n</conversation>`;
}

/**
 * Resolves `@[label](dsh-session:...)` mentions in a prompt into clean display text
 * plus a bounded `<referenced_conversations>` context block.
 * Returns `null` when the prompt contains no session mentions.
 */
export async function resolvePromptMentions({
  text,
  backendId,
  cwd,
  digestStore,
  getLiveSnapshot,
  getClosedSnapshot,
  getCatalogEntry,
  previewSession,
  replayAcpSession,
}) {
  const { mentions, displayText } = parseSessionMentions(text);
  if (mentions.length === 0) return null;

  const sections = [];
  let totalChars = 0;

  for (const mention of mentions) {
    const key = `${backendId}/${mention.sessionId}`;
    const catalogEntry = getCatalogEntry?.(backendId, mention.sessionId) ?? null;
    let refCwd = catalogEntry?.cwd || '';
    let refTitle = catalogEntry?.title || mention.label;
    let messages = [];

    // 1. Live session on the hub
    const liveSnap = getLiveSnapshot?.(key);
    if (liveSnap) {
      refCwd = liveSnap.cwd || refCwd;
      refTitle = liveSnap.title || refTitle;
      messages = extractMessagesFromEvents(liveSnap.events);
    }

    // 2. Recently closed/evicted session buffer
    if (messages.length === 0) {
      const closed = getClosedSnapshot?.(key);
      if (closed?.messages?.length) {
        refCwd = closed.cwd || refCwd;
        messages = closed.messages.map(m => ({
          role: m.who === 'asked' ? 'user' : 'assistant',
          text: truncateText(m.text, MAX_CHARS_PER_MESSAGE),
        })).filter(m => m.text);
      }
    }

    const effectiveCwd = refCwd || cwd;

    // 3. Disk preview (Claude / Codex / DSH)
    if (messages.length === 0 && previewSession) {
      const preview = await previewSession(backendId, mention.sessionId, { cwd: effectiveCwd, limit: 60 }).catch(() => null);
      if (preview?.events?.length) {
        messages = extractMessagesFromEvents(preview.events);
      }
    }

    // 4. AgentBox own digest store (dataRoot/session-digests)
    if (messages.length === 0 && digestStore) {
      const cached = await digestStore.read(key);
      if (cached?.messages?.length) {
        refCwd = cached.cwd || refCwd;
        refTitle = cached.title || refTitle;
        messages = cached.messages;
      }
    }

    // 5. Official ACP read-only `session/load` replay (warm process, zero ~/.gemini reads)
    if (messages.length === 0 && typeof backendId === 'string' && backendId.startsWith('acp:') && replayAcpSession) {
      const updates = await replayAcpSession(backendId, mention.sessionId, { cwd: refCwd || cwd }).catch(() => null);
      if (updates?.length) {
        messages = extractMessagesFromAcpUpdates(updates);
        if (messages.length > 0 && digestStore) {
          digestStore.write(key, { title: refTitle, cwd: refCwd || cwd || '', messages });
        }
      }
    }

    const section = formatConversationSection({
      label: refTitle,
      sessionId: mention.sessionId,
      cwd: refCwd,
      messages,
    });
    if (totalChars + section.length > MAX_TOTAL_CONTEXT_CHARS && sections.length > 0) break;
    sections.push(section);
    totalChars += section.length;
  }

  if (sections.length === 0) return null;
  const contextBlock = [
    '<referenced_conversations>',
    'The user explicitly referenced the following prior conversation(s) via @mention. Use them as read-only context when answering:',
    ...sections,
    '</referenced_conversations>',
  ].join('\n');

  return {
    displayText,
    contextBlock,
    contextBlocks: [{ type: 'text', text: contextBlock }],
    combinedText: `${displayText}\n\n${contextBlock}`,
  };
}
