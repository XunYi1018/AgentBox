// AgentBox Layer-1 无侵入遥测、官方插话适配、Antigravity 官方额度查询与跨 Agent 持久化用量账本模块（上游扩展缝）。
//
// 安全铁律：
// 1. Antigravity (`acp:agy`) 严禁任何二进制/脚本修改、提示词注入、MCP 注入或非标准私有接口探测；
//    AgentBox 仅作为纯 UI 交互桥梁，严格调用官方 `agy` CLI 命令与官方 `agy acp` 协议：
//    - 运行中插话：官方 `agy acp` 文档明确支持的并发 `session/prompt` 转向机制（见 antigravity.google/docs/ide/extensions/acp）；
//    - 额度查询：官方 `agy usage --json` 子命令（`v1.5.22+`）；
//    - 用量与缓存：被动读取 `agy acp` 官方回报的 `usage_update._meta.antigravity.turnUsage` 与 `session/prompt` 响应 `usage`。
// 2. DSH (`acp:dsh`) 与 Pi (`acp:pi`) 的精确缓存与速率补齐均通过只读解析其官方落盘会话文件实现，零修改原包、兼容自由升级。
import { execFile } from 'node:child_process';
import { randomUUID } from 'node:crypto';
import { existsSync, mkdirSync, readdirSync, readFileSync, renameSync, rmSync, statSync, writeFileSync } from 'node:fs';
import { homedir } from 'node:os';
import { delimiter, dirname, join } from 'node:path';
import { promisify } from 'node:util';
import { zstdDecompressSync } from 'node:zlib';

const execFileAsync = promisify(execFile);

const LEDGER_FILE = 'agentbox-usage-ledger.json';
const MAX_DAILY_BUCKETS = 90;
const MAX_PLAUSIBLE_DELTA_TPS = 600; // 云端大模型合理流式解码速率上限；超出说明 delta 仅捕获了多步回合中的极短片段
const AGY_QUOTA_TTL_MS = 45_000;
const MAX_DSH_ZSTD_DECOMPRESSED_BYTES = 16 * 1024 * 1024;

function writeFileAtomicSync(filePath, content, { mode = 0o600 } = {}) {
  mkdirSync(dirname(filePath), { recursive: true });
  const tmp = `${filePath}.${randomUUID()}.tmp`;
  try {
    writeFileSync(tmp, content, { encoding: 'utf8', mode });
    renameSync(tmp, filePath);
  } catch (err) {
    try { rmSync(tmp, { force: true }); } catch { /* ignore */ }
    throw err;
  }
}

function asObj(value) {
  return typeof value === 'object' && value !== null && !Array.isArray(value) ? value : undefined;
}

function asStr(value) {
  return typeof value === 'string' && value.length > 0 ? value : undefined;
}

function asNonNegInt(value) {
  return typeof value === 'number' && Number.isFinite(value) && value >= 0 ? Math.round(value) : undefined;
}

function asNonNegNum(value) {
  return typeof value === 'number' && Number.isFinite(value) && value >= 0 ? value : undefined;
}

function localDayKey(ms = Date.now()) {
  const d = new Date(ms);
  const y = d.getFullYear();
  const m = String(d.getMonth() + 1).padStart(2, '0');
  const day = String(d.getDate()).padStart(2, '0');
  return `${y}-${m}-${day}`;
}

function resolveUserHome(overrideHome) {
  return overrideHome || process.env.HOME || homedir();
}

// ── 1. 官方无侵入 ACP 插话能力判断与发送 ──────────────────────────────────────

/**
 * 返回指定 ACP Agent 官方支持的运行中插话机制：
 * - `'agy-prompt'`：`agy acp` 官方文档支持的并发 `session/prompt` 直接转向当前回合；
 * - `'mcode-rpc'`：`mcode acp` 官方暴露 `mcode/session/steer`；
 * - `'pi-rpc'`：`pi-acp` 官方暴露 `_session/steering`；
 * - `'queue'`：上游 ACP 服务端严格单回合互斥（如 `@deepseek-ai/dsh-acp`），仅走 Host 侧优先插队队列。
 */
export function acpSteerMode(agentKey) {
  if (agentKey === 'agy') return 'agy-prompt';
  if (agentKey === 'mcode') return 'mcode-rpc';
  if (agentKey === 'pi') return 'pi-rpc';
  return 'queue';
}

/**
 * 判断指定 ACP Agent 是否官方原生支持运行中直接插入当前任务（零修改、零注入）。
 */
export function canNativeAcpSteer(agentKey, _init) {
  return acpSteerMode(agentKey) !== 'queue';
}

/**
 * 调用官方原生 ACP 插话 RPC（仅限使用独立 RPC 方法的 `mcode` / `pi`；
 * `agy` 使用标准并发 `session/prompt`，由 `openAcpSession` 统一接管生命周期，严禁向 `agy` 发送任何自定义 RPC）。
 * 返回 `{ accepted: true, injected: true }` 或 `{ accepted: false, fallbackQueue: true }`。
 */
export async function sendNativeAcpSteer({ agentKey, connection, sessionId, input, promptBlocks, signal }) {
  if (agentKey === 'agy') {
    // Antigravity 必须且仅能走标准官方 `session/prompt`（由 openAcpSession 直接发送），绝不发非标准 RPC。
    return { accepted: false, fallbackQueue: true };
  }
  if (!connection || !sessionId) {
    return { accepted: false, fallbackQueue: true };
  }
  if (agentKey === 'mcode') {
    try {
      const text = String(input?.text ?? '').trim();
      if (!text) return { accepted: false, fallbackQueue: true };
      await connection.request('mcode/session/steer', {
        sessionId,
        text,
        ...(input?.clientMessageId ? { clientRequestId: input.clientMessageId } : {}),
      });
      return { accepted: true, injected: true };
    } catch {
      // 若当前回合恰在毫秒间结束，安全回退到 Host 优先队列而不丢消息。
      return { accepted: false, fallbackQueue: true };
    }
  }
  if (agentKey === 'pi') {
    try {
      const prompt = await promptBlocks(input, signal);
      const res = await connection.request('_session/steering', {
        sessionId,
        prompt,
        _meta: { steering: { idleBehavior: 'promptRequired' } },
      });
      if (res?.outcome === 'injected') {
        return { accepted: true, injected: true };
      }
      return { accepted: false, fallbackQueue: true };
    } catch {
      return { accepted: false, fallbackQueue: true };
    }
  }
  return { accepted: false, fallbackQueue: true };
}

// ── 2. 被动 ACP 工具名/路径/Diff 增强（修复 DSH/Antigravity/Pi/Mcode 改动文件识别）──

const TITLE_TOOL_HINTS = [
  [/^(?:bash|pwsh|shell|run_command|execute|terminal)\b/iu, ['Bash', { displayKey: 'tool-name-bash', category: 'exec' }]],
  [/^(?:write|write_file|write_to_file|create_file)\b/iu, ['Write', { displayKey: 'tool-name-edit', category: 'mutate' }]],
  [/^(?:edit|edit_file|multi_edit|multiedit|replace_file_content|multi_replace_file_content|apply_patch|patch|delete_file|move_file)\b/iu, ['Edit', { displayKey: 'tool-name-edit', category: 'mutate' }]],
  [/^str_replace_editor\b/iu, ['str_replace_editor', { displayKey: 'tool-name-edit', category: 'mutate' }]],
  [/^(?:read|read_file|view_file|view_file_outline|view_code_item)\b/iu, ['Read', { displayKey: 'tool-name-read', category: 'other' }]],
  [/^(?:grep|grep_search|search|ripgrep)\b/iu, ['Grep', { displayKey: 'tool-name-grep', category: 'other' }]],
  [/^(?:glob|find_by_name|list_dir)\b/iu, ['Glob', { displayKey: 'tool-name-grep', category: 'other' }]],
  [/^(?:web_fetch|read_url_content|fetch)\b/iu, ['WebFetch', { displayKey: 'tool-name-webfetch', category: 'other' }]],
  [/^(?:web_search|search_web)\b/iu, ['WebSearch', { displayKey: 'tool-name-webfetch', category: 'other' }]],
];

/**
 * 当 ACP server 将 `call.kind` 笼统标成 `other` 或留空（如 `dsh --profile acp`）时，
 * 被动依据 `call.title` / `call.name` / `rawInput` 推断真实规范化工具名。
 */
export function inferAcpToolKind(call, defaultPair) {
  const rawKind = call?.kind;
  const isKnownKind = rawKind && ['execute', 'read', 'edit', 'delete', 'move', 'search', 'fetch'].includes(rawKind);
  if (isKnownKind) {
    // ACP 规范无 write kind，全文件写入通常走 kind="edit" + content/CodeContent
    const input = asObj(call?.rawInput);
    if (
      rawKind === 'edit' &&
      input &&
      (typeof input.CodeContent === 'string' || (typeof input.content === 'string' && input.old_string === undefined && input.oldText === undefined && input.old_str === undefined))
    ) {
      return ['Write', { displayKey: 'tool-name-edit', category: 'mutate' }];
    }
    return defaultPair;
  }
  const probe = asStr(call?.name) ?? asStr(call?.title) ?? '';
  for (const [re, pair] of TITLE_TOOL_HINTS) {
    if (re.test(probe)) return pair;
  }
  const input = asObj(call?.rawInput);
  if (input) {
    if (typeof input.TargetFile === 'string' || typeof input.AbsolutePath === 'string' || typeof input.file_path === 'string' || typeof input.path === 'string') {
      if (typeof input.CodeContent === 'string' || typeof input.file_text === 'string' || typeof input.content === 'string') {
        return ['Write', { displayKey: 'tool-name-edit', category: 'mutate' }];
      }
      if (
        typeof input.ReplacementContent === 'string' ||
        Array.isArray(input.ReplacementChunks) ||
        typeof input.new_string === 'string' ||
        typeof input.new_str === 'string' ||
        typeof input.newText === 'string'
      ) {
        return ['Edit', { displayKey: 'tool-name-edit', category: 'mutate' }];
      }
    }
    if (typeof input.command === 'string' || typeof input.CommandLine === 'string') {
      return ['Bash', { displayKey: 'tool-name-bash', category: 'exec' }];
    }
  }
  return defaultPair;
}

/** 从 ACP `rawInput` / `locations` / `content` 中提取统一文件路径。 */
export function extractAcpPath(call) {
  const input = asObj(call?.rawInput);
  const direct =
    asStr(input?.file_path) ??
    asStr(input?.path) ??
    asStr(input?.TargetFile) ??
    asStr(input?.AbsolutePath) ??
    asStr(input?.filePath) ??
    asStr(input?.target_file) ??
    asStr(input?.filename) ??
    asStr(input?.uri);
  if (direct) return direct.replace(/^file:\/\//iu, '');
  const loc = asStr(call?.locations?.[0]?.path);
  if (loc) return loc;
  for (const item of call?.content ?? []) {
    if (item?.type === 'diff' && typeof item.path === 'string' && item.path.length > 0) {
      return item.path;
    }
  }
  return undefined;
}

/** 补齐 ACP 工具输入字段，让前端 `ToolView` 与 `fileChangesOf` 统一识别路径、编辑文本与命令。 */
export function enrichAcpToolInput(call, baseArgs) {
  const args = asObj(baseArgs) ? { ...baseArgs } : {};
  const path = extractAcpPath(call);
  if (path !== undefined) {
    if (!asStr(args.file_path)) args.file_path = path;
    if (!asStr(args.path)) args.path = path;
  }
  if (!asStr(args.command) && asStr(args.CommandLine)) {
    args.command = args.CommandLine;
  }
  if (args.old_string === undefined) {
    if (typeof args.oldText === 'string') args.old_string = args.oldText;
    else if (typeof args.old_str === 'string') args.old_string = args.old_str;
    else if (typeof args.TargetContent === 'string') args.old_string = args.TargetContent;
  }
  if (args.new_string === undefined) {
    if (typeof args.newText === 'string') args.new_string = args.newText;
    else if (typeof args.new_str === 'string') args.new_string = args.new_str;
    else if (typeof args.ReplacementContent === 'string') args.new_string = args.ReplacementContent;
  }
  if (args.content === undefined) {
    if (typeof args.CodeContent === 'string') args.content = args.CodeContent;
    else if (typeof args.file_text === 'string') args.content = args.file_text;
  }
  return args;
}

/**
 * 当 ACP server 未在 `call.content` 中附带 `type: "diff"` 时，被动从 `rawInput`
 * （`ReplacementChunks` / `TargetContent+ReplacementContent` / `old_str+new_str` / `CodeContent`）提取结构化 diff。
 */
export function extractAcpFallbackDiffs(call, nativeDiffs) {
  if (Array.isArray(nativeDiffs) && nativeDiffs.length > 0) return nativeDiffs;
  const input = asObj(call?.rawInput);
  if (!input) return [];
  const path = extractAcpPath(call);
  if (!path) return [];

  if (Array.isArray(input.ReplacementChunks) && input.ReplacementChunks.length > 0) {
    const out = [];
    for (const chunk of input.ReplacementChunks) {
      const c = asObj(chunk);
      if (!c || typeof c.ReplacementContent !== 'string') continue;
      out.push({
        path,
        oldText: typeof c.TargetContent === 'string' ? c.TargetContent : null,
        newText: c.ReplacementContent,
      });
    }
    if (out.length > 0) return out;
  }

  const oldText =
    typeof input.old_string === 'string' ? input.old_string :
    typeof input.oldText === 'string' ? input.oldText :
    typeof input.old_str === 'string' ? input.old_str :
    typeof input.TargetContent === 'string' ? input.TargetContent : undefined;
  const newText =
    typeof input.new_string === 'string' ? input.new_string :
    typeof input.newText === 'string' ? input.newText :
    typeof input.new_str === 'string' ? input.new_str :
    typeof input.ReplacementContent === 'string' ? input.ReplacementContent : undefined;
  if (newText !== undefined) {
    return [{ path, oldText: oldText ?? null, newText }];
  }

  const whole =
    typeof input.CodeContent === 'string' ? input.CodeContent :
    typeof input.file_text === 'string' ? input.file_text :
    typeof input.content === 'string' ? input.content : undefined;
  if (whole !== undefined && (input.Overwrite === true || input.command === 'create' || call?.kind === 'edit' || /^(?:write|create)/iu.test(call?.title ?? call?.name ?? ''))) {
    return [{ path, oldText: null, newText: whole }];
  }
  return [];
}

// ── 3. 被动 Token / 缓存 / 解码速率归一化与多语种校准估算 ────────────────────

/**
 * 扩展 ACP `session/prompt` / `usage_update` 的 usage 归一化：
 * - 支持驼峰与蛇形字段；
 * - 统一规范为 `TraceUsage` 口径（`input` = uncachedInput，总输入 = `input + cacheRead + cacheWrite`），
 *   当上游报告包含式 `input_tokens`（满足 `input + output === totalTokens` 且 `cacheRead > 0`）时自动扣减缓存避免重复计数。
 */
export function normalizeAcpPromptUsage(value) {
  const raw = asObj(value);
  if (!raw) return undefined;
  const pick = (...names) => {
    for (const name of names) {
      const n = asNonNegInt(raw[name]);
      if (n !== undefined) return n;
    }
    return undefined;
  };
  let input = pick('inputTokens', 'input_tokens', 'promptTokens', 'prompt_tokens', 'input');
  const output = pick('outputTokens', 'output_tokens', 'completionTokens', 'completion_tokens', 'output');
  const cacheRead = pick(
    'cachedReadTokens',
    'cacheReadTokens',
    'cache_read_input_tokens',
    'cache_read_tokens',
    'cached_tokens',
    'cacheRead',
  );
  const cacheWrite = pick(
    'cachedWriteTokens',
    'cacheWriteTokens',
    'cache_creation_input_tokens',
    'cache_write_tokens',
    'cacheWrite',
  );
  const reasoning = pick(
    'thoughtTokens',
    'thinkingTokens',
    'thinking_tokens',
    'reasoningTokens',
    'reasoning_tokens',
    'reasoning',
  );
  const totalTokens = pick('totalTokens', 'total_tokens', 'total');

  if (
    totalTokens !== undefined &&
    input !== undefined &&
    output !== undefined &&
    (cacheRead ?? 0) > 0 &&
    input + output === totalTokens &&
    input >= (cacheRead ?? 0) + (cacheWrite ?? 0)
  ) {
    input = input - (cacheRead ?? 0) - (cacheWrite ?? 0);
  }

  const usage = {};
  if (input !== undefined) usage.input = input;
  if (output !== undefined) usage.output = output;
  if (cacheRead !== undefined) usage.cacheRead = cacheRead;
  if (cacheWrite !== undefined) usage.cacheWrite = cacheWrite;
  if (reasoning !== undefined) usage.reasoning = reasoning;
  if (Object.keys(usage).length === 0) return undefined;
  return usage;
}

/**
 * 合并两段 usage（例如并发 steer 交接边界上旧回合恰在毫秒前返回了独立 usage）。
 */
export function mergeNormalizedUsage(a, b) {
  if (!a) return b;
  if (!b) return a;
  const keys = ['input', 'output', 'cacheRead', 'cacheWrite', 'reasoning'];
  const out = {};
  for (const k of keys) {
    const va = asNonNegInt(a[k]);
    const vb = asNonNegInt(b[k]);
    if (va !== undefined || vb !== undefined) out[k] = (va ?? 0) + (vb ?? 0);
  }
  if (a.estimated === true && b.estimated === true) out.estimated = true;
  return Object.keys(out).length > 0 ? out : undefined;
}

/**
 * 从 ACP `usage_update` 通知中提取官方附带的结构化用量（如 `agy acp` 的 `_meta.antigravity.turnUsage`）。
 */
export function extractAcpUsageUpdate(update) {
  const obj = asObj(update);
  if (!obj) return undefined;
  return (
    normalizeAcpPromptUsage(obj._meta?.antigravity?.turnUsage) ??
    normalizeAcpPromptUsage(obj._meta?.turnUsage) ??
    normalizeAcpPromptUsage(obj._meta?.usage) ??
    normalizeAcpPromptUsage(obj.usage)
  );
}

/**
 * 从 ACP `session/prompt` 返回值提取官方附带的 `durationMs`（如 `mcode` 的 `_meta['minimax-code/turn'].durationMs`）。
 */
export function extractAcpPromptMetaDurationMs(result) {
  const meta = asObj(result?._meta);
  if (!meta) return 0;
  const direct = asNonNegInt(meta.durationMs) ?? asNonNegInt(meta.antigravity?.durationMs);
  if (direct !== undefined && direct > 0) return direct;
  const mcodeTurn = asObj(meta['minimax-code/turn']);
  const mcodeMs = asNonNegInt(mcodeTurn?.durationMs);
  if (mcodeMs !== undefined && mcodeMs > 0) return mcodeMs;
  for (const val of Object.values(meta)) {
    const sub = asObj(val);
    const ms = asNonNegInt(sub?.durationMs);
    if (ms !== undefined && ms > 0) return ms;
  }
  return 0;
}

/**
 * 计算可靠且物理合理的解码时长（毫秒），避免：
 * 1. 单 chunk/缓冲回报导致 `firstTokenTime === lastTokenTime`（`decodingMs = 0` → `tokens/s` 显示 `—`）；
 * 2. 多步工具回合仅最后短回复有流式间隔（如 569ms）却除全回合 2733 output tokens 导致 4800 t/s 虚高。
 */
export function resolveEffectiveDecodingMs({
  deltaMs = 0,
  activeModelMs = 0,
  providerDurationMs = 0,
  outputTokens = 0,
} = {}) {
  const d = asNonNegInt(deltaMs) ?? 0;
  const a = asNonNegInt(activeModelMs) ?? 0;
  const p = asNonNegInt(providerDurationMs) ?? 0;
  const out = asNonNegInt(outputTokens) ?? 0;

  const plausible = ms => ms >= 200 && (out <= 0 || out / (ms / 1000) <= MAX_PLAUSIBLE_DELTA_TPS);
  if (plausible(d)) return d;
  if (p >= 200) return p;
  if (a >= 200) return a;
  return d >= 200 ? d : 0;
}

/**
 * 多语种（CJK + Latin/代码）校准 Token 估算：仅在 Agent 未上报精确 `outputTokens` 时作为诚实回退，
 * 并显式标记 `estimated: true`。
 */
function countTextChars(text, counts) {
  if (typeof text !== 'string' || text.length === 0) return;
  for (let i = 0; i < text.length; i += 1) {
    const code = text.charCodeAt(i);
    if (
      (code >= 0x4e00 && code <= 0x9fff) ||
      (code >= 0x3400 && code <= 0x4dbf) ||
      (code >= 0x3000 && code <= 0x30ff) ||
      (code >= 0xac00 && code <= 0xd7af) ||
      (code >= 0xff00 && code <= 0xffef)
    ) {
      counts.cjkChars += 1;
    } else {
      counts.otherChars += 1;
    }
  }
}

function tokensFromCharCounts(cjkChars, otherChars) {
  if (cjkChars <= 0 && otherChars <= 0) return 0;
  return Math.max(1, Math.round(cjkChars * 0.65 + otherChars * 0.27));
}

export function estimateTextTokens(text) {
  const counts = { cjkChars: 0, otherChars: 0 };
  countTextChars(text, counts);
  return tokensFromCharCounts(counts.cjkChars, counts.otherChars);
}

// ── 3.5 DSH / Pi 只读落盘会话遥测补全（零侵入原包，恢复完整缓存与真实速率）───

/** 与 `@deepseek-ai/dsh-session-persistence` 一致的 projectKey 算法。 */
export function dshProjectKey(cwd) {
  if (!cwd || typeof cwd !== 'string') return '_no-cwd';
  let readable = '';
  let separatorRun = false;
  for (let i = 0; i < cwd.length; i += 1) {
    const code = cwd.charCodeAt(i);
    const ch = String.fromCharCode(code);
    if (ch === '/' || ch === '\\' || ch === ':') {
      if (!separatorRun) readable += '-';
      separatorRun = true;
    } else if (ch !== '~' && /^[A-Za-z0-9._-]$/u.test(ch)) {
      readable += ch;
      separatorRun = false;
    } else {
      readable += `~${code.toString(16).toUpperCase().padStart(4, '0')}`;
      separatorRun = false;
    }
  }
  const slug = readable.replace(/^-+/u, '') || 'root';
  return `--${slug.slice(0, 251)}--`;
}

/** 与 `@deepseek-ai/dsh-session-persistence` 一致的 encodeSegment 算法。 */
function dshEncodeSegment(raw) {
  if (raw === '.') return '~002E';
  if (raw === '..') return '~002E~002E';
  let out = '';
  for (let i = 0; i < raw.length; i += 1) {
    const code = raw.charCodeAt(i);
    const ch = String.fromCharCode(code);
    if (ch !== '~' && /^[A-Za-z0-9._-]$/u.test(ch)) out += ch;
    else out += `~${code.toString(16).toUpperCase().padStart(4, '0')}`;
  }
  return out;
}

function locateDshSessionZstd(sessionId, cwd, homeDir) {
  if (!sessionId) return null;
  const base = join(resolveUserHome(homeDir), '.dsh', 'sessions');
  if (!existsSync(base)) return null;
  const seg = dshEncodeSegment(sessionId);
  if (cwd) {
    const direct = join(base, dshProjectKey(cwd), seg, 'session.v4.jsonl.zstd');
    if (existsSync(direct)) return direct;
  }
  try {
    for (const ent of readdirSync(base, { withFileTypes: true })) {
      if (!ent.isDirectory()) continue;
      const candidate = join(base, ent.name, seg, 'session.v4.jsonl.zstd');
      if (existsSync(candidate)) return candidate;
    }
  } catch { /* ignore */ }
  return null;
}

/** 从 DSH `assistant/message` 的 `data.stream` 数组提取单步真实流式解码时长（ms）。 */
function dshStreamDecodingMs(stream) {
  if (!Array.isArray(stream) || stream.length === 0) return 0;
  let minT = Infinity;
  let maxT = -Infinity;
  const mark = t => {
    if (typeof t === 'number' && Number.isFinite(t) && t > 0) {
      if (t < minT) minT = t;
      if (t > maxT) maxT = t;
    }
  };
  for (const item of stream) {
    if (!item || typeof item !== 'object') continue;
    if (typeof item.time === 'number') mark(item.time);
    if (typeof item.time0 === 'number') {
      mark(item.time0);
      if (Array.isArray(item.dt)) {
        let sum = item.time0;
        for (const d of item.dt) {
          if (typeof d === 'number' && Number.isFinite(d) && d >= 0) sum += d;
        }
        mark(sum);
      }
    }
  }
  return minT < Infinity && maxT >= minT ? Math.round(maxT - minT) : 0;
}

function decompressZstdFramesBounded(buffer, maxBytes = MAX_DSH_ZSTD_DECOMPRESSED_BYTES) {
  const parts = [];
  let offset = 0;
  let totalOut = 0;
  while (offset < buffer.length) {
    const remaining = maxBytes - totalOut;
    if (remaining <= 0) throw new Error('zstd decompressed output exceeded cap');
    const slice = offset === 0 ? buffer : buffer.subarray(offset);
    // Node 22 stops after the first zstd frame; engine.bytesWritten gives the exact frame length.
    const { buffer: out, engine } = zstdDecompressSync(slice, { info: true, maxOutputLength: remaining });
    const consumed = engine?.bytesWritten ?? 0;
    if (consumed <= 0) throw new Error('zstd frame made no progress');
    totalOut += out.length;
    parts.push(out);
    offset += consumed;
  }
  return Buffer.concat(parts, totalOut);
}

function parseDshZstdEvents(filePath) {
  try {
    const raw = readFileSync(filePath);
    if (!raw || raw.length === 0) return [];
    const text = decompressZstdFramesBounded(raw).toString('utf8');
    const out = [];
    for (const line of text.split('\n')) {
      if (!line || !line.includes('"assistant/message"')) continue;
      try {
        const obj = JSON.parse(line);
        if (obj?.type === 'assistant/message') out.push(obj);
      } catch { /* skip malformed tail */ }
    }
    return out;
  } catch {
    return [];
  }
}

function locatePiSessionJsonl(sessionId, cwd, homeDir) {
  if (!sessionId) return null;
  const base = join(resolveUserHome(homeDir), '.pi', 'agent', 'sessions');
  if (!existsSync(base)) return null;
  const suffix = `_${sessionId}.jsonl`;
  const exactName = `${sessionId}.jsonl`;
  const dirsToCheck = [];
  if (cwd) {
    const cwdSlug = `--${cwd.replace(/^[/\\]+/u, '').replace(/[/\\:]+/gu, '-')}--`;
    dirsToCheck.push(join(base, cwdSlug));
  }
  try {
    for (const ent of readdirSync(base, { withFileTypes: true })) {
      if (ent.isDirectory()) {
        const full = join(base, ent.name);
        if (!dirsToCheck.includes(full)) dirsToCheck.push(full);
      } else if (ent.isFile() && (ent.name.endsWith(suffix) || ent.name === exactName)) {
        return join(base, ent.name);
      }
    }
  } catch { /* ignore */ }
  for (const dir of dirsToCheck) {
    try {
      if (!existsSync(dir)) continue;
      for (const name of readdirSync(dir)) {
        if (name.endsWith(suffix) || name === exactName) return join(dir, name);
      }
    } catch { /* ignore */ }
  }
  return null;
}

function parsePiAssistantEntries(filePath) {
  try {
    const text = readFileSync(filePath, 'utf8');
    const out = [];
    for (const line of text.split('\n')) {
      if (!line || !line.includes('"assistant"')) continue;
      try {
        const obj = JSON.parse(line);
        if (obj?.type === 'message' && obj?.message?.role === 'assistant') out.push(obj);
      } catch { /* ignore */ }
    }
    return out;
  } catch {
    return [];
  }
}

/**
 * 为不在 ACP 线上回报 `usage` / `cacheRead` / `decodingMs` 的后端（`dsh`、`pi`）
 * 创建只读会话文件追踪器：仅增量聚合本回合新产生的 assistant 步骤，绝不修改任何原文件。
 */
export function createExternalTurnTelemetryReader(agentKey, { sessionId, cwd, homeDir } = {}) {
  if (agentKey !== 'dsh' && agentKey !== 'pi') return null;

  if (agentKey === 'dsh') {
    let resolvedFile = null;
    let lastSeq = 0;
    const findFile = () => {
      if (resolvedFile && existsSync(resolvedFile)) return resolvedFile;
      resolvedFile = locateDshSessionZstd(sessionId, cwd, homeDir);
      return resolvedFile;
    };
    return {
      seed() {
        const file = findFile();
        if (!file) return;
        for (const ev of parseDshZstdEvents(file)) {
          if (typeof ev.seq === 'number' && ev.seq > lastSeq) lastSeq = ev.seq;
        }
      },
      readTurn() {
        const file = findFile();
        if (!file) return null;
        const events = parseDshZstdEvents(file);
        let input = 0;
        let output = 0;
        let cacheRead = 0;
        let cacheWrite = 0;
        let reasoning = 0;
        let decodingMs = 0;
        let matched = 0;
        let maxSeq = lastSeq;
        for (const ev of events) {
          const seq = typeof ev.seq === 'number' ? ev.seq : 0;
          if (seq <= lastSeq) continue;
          if (seq > maxSeq) maxSeq = seq;
          const u = normalizeAcpPromptUsage(ev.data?.usage);
          if (u) {
            input += u.input ?? 0;
            output += u.output ?? 0;
            cacheRead += u.cacheRead ?? 0;
            cacheWrite += u.cacheWrite ?? 0;
            reasoning += u.reasoning ?? 0;
            matched += 1;
          }
          decodingMs += dshStreamDecodingMs(ev.data?.stream);
        }
        lastSeq = maxSeq;
        if (matched === 0) return null;
        return {
          usage: {
            input,
            output,
            ...(cacheRead > 0 ? { cacheRead } : {}),
            ...(cacheWrite > 0 ? { cacheWrite } : {}),
            ...(reasoning > 0 ? { reasoning } : {}),
          },
          decodingMs,
        };
      },
    };
  }

  // agentKey === 'pi'
  let resolvedFile = null;
  const seenIds = new Set();
  const findFile = () => {
    if (resolvedFile && existsSync(resolvedFile)) return resolvedFile;
    resolvedFile = locatePiSessionJsonl(sessionId, cwd, homeDir);
    return resolvedFile;
  };
  return {
    seed() {
      const file = findFile();
      if (!file) return;
      for (const entry of parsePiAssistantEntries(file)) {
        const id = asStr(entry.id) ?? `${entry.timestamp ?? ''}`;
        if (id) seenIds.add(id);
      }
    },
    readTurn() {
      const file = findFile();
      if (!file) return null;
      const entries = parsePiAssistantEntries(file);
      let input = 0;
      let output = 0;
      let cacheRead = 0;
      let cacheWrite = 0;
      let reasoning = 0;
      let decodingMs = 0;
      let costDelta = 0;
      let matched = 0;
      for (const entry of entries) {
        const id = asStr(entry.id) ?? `${entry.timestamp ?? ''}`;
        if (id && seenIds.has(id)) continue;
        if (id) seenIds.add(id);
        const msg = asObj(entry.message);
        const u = normalizeAcpPromptUsage(msg?.usage);
        if (u) {
          input += u.input ?? 0;
          output += u.output ?? 0;
          cacheRead += u.cacheRead ?? 0;
          cacheWrite += u.cacheWrite ?? 0;
          reasoning += u.reasoning ?? 0;
          matched += 1;
        }
        const dur = asNonNegInt(msg?.durationMs);
        if (dur) decodingMs += dur;
        const c = asNonNegNum(msg?.usage?.cost?.total);
        if (c && c > 0) costDelta += c;
      }
      if (matched === 0) return null;
      return {
        usage: {
          input,
          output,
          ...(cacheRead > 0 ? { cacheRead } : {}),
          ...(cacheWrite > 0 ? { cacheWrite } : {}),
          ...(reasoning > 0 ? { reasoning } : {}),
        },
        decodingMs,
        ...(costDelta > 0 ? { costDelta } : {}),
      };
    },
  };
}

// ── 3.8 官方 Antigravity 余量额度查询（严格调用官方 `agy usage --json`）──────

let agyQuotaCache = null; // { at, payload }
let agyQuotaInFlight = null;

function resolveAgyBinary(env) {
  const pathStr = String(env?.PATH || process.env.PATH || '');
  const isWin = process.platform === 'win32';
  const names = isWin ? ['agy.exe', 'agy.cmd', 'agy'] : ['agy'];
  const extraDirs = isWin
    ? []
    : [join(resolveUserHome(), '.local', 'bin'), '/usr/local/bin', '/usr/bin'];
  const dirs = [...new Set([...pathStr.split(delimiter).filter(Boolean), ...extraDirs])];
  for (const dir of dirs) {
    for (const name of names) {
      const candidate = join(dir, name);
      try {
        if (existsSync(candidate) && statSync(candidate).isFile()) return candidate;
      } catch { /* ignore */ }
    }
  }
  return null;
}

/**
 * 解析官方 `agy usage --json` 输出为稳定结构（兼容剩余比例、次数型桶以及 Workspace/PAYG 文本摘要）。
 */
export function parseAgyUsageJson(stdout, stderr = '') {
  const rawText = String(stdout ?? '').trim();
  const errText = String(stderr ?? '').trim();
  if (!rawText) {
    return {
      ok: false,
      status: /not\s+logged|auth|sign\s*in/iu.test(errText) ? 'not-signed-in' : 'error',
      groups: [],
      error: errText || 'agy usage 未返回数据',
    };
  }
  let parsed;
  try {
    parsed = JSON.parse(rawText);
  } catch {
    // 兼容极少数旧版或纯文本响应
    return {
      ok: true,
      status: 'text',
      summaryText: rawText,
      groups: [],
    };
  }

  const statusRaw = String(parsed?.status ?? '').toUpperCase();
  if (statusRaw === 'ERROR' || parsed?.error) {
    const msg = String(parsed?.error || parsed?.response || errText || '获取 Antigravity 额度失败').trim();
    let status = 'error';
    if (/api\s*key|aistudio/iu.test(msg)) status = 'api-key-mode';
    else if (/not\s+logged|auth|sign\s*in|login/iu.test(msg)) status = 'not-signed-in';
    return { ok: false, status, groups: [], error: msg };
  }

  const data = asObj(parsed?.command?.data) ?? asObj(parsed?.data);
  const rawGroups = Array.isArray(data?.groups) ? data.groups : [];
  const groups = [];
  for (const g of rawGroups) {
    const gObj = asObj(g);
    if (!gObj) continue;
    const rawBuckets = Array.isArray(gObj.buckets) ? gObj.buckets : [];
    const buckets = [];
    for (const b of rawBuckets) {
      const bObj = asObj(b);
      if (!bObj) continue;
      const frac = asNonNegNum(bObj.remaining_fraction ?? bObj.remainingFraction);
      const remAmt = asNonNegNum(bObj.remaining_amount ?? bObj.remainingAmount);
      const limAmt = asNonNegNum(bObj.limit_amount ?? bObj.limitAmount);
      const resetTime = asStr(bObj.reset_time ?? bObj.resetTime) ?? null;
      const resetMs = resetTime ? Date.parse(resetTime) : NaN;
      const remainsMs = Number.isFinite(resetMs) ? Math.max(0, resetMs - Date.now()) : null;
      buckets.push({
        id: asStr(bObj.id) ?? `${groups.length}-${buckets.length}`,
        name: asStr(bObj.name) ?? asStr(bObj.window) ?? 'Limit',
        description: asStr(bObj.description) ?? '',
        window: asStr(bObj.window) ?? '',
        remainingFraction: frac !== undefined ? Math.max(0, Math.min(1, frac)) : null,
        remainingAmount: remAmt ?? null,
        limitAmount: limAmt ?? null,
        unlimited: bObj.unlimited === true,
        resetTime,
        remainsMs,
      });
    }
    // 展示顺序：5h 短窗优先于 weekly 长窗
    buckets.sort((a, b) => {
      const rank = w => (w === '5h' ? 0 : w === 'daily' ? 1 : w === 'weekly' ? 2 : 3);
      return rank(a.window) - rank(b.window);
    });
    groups.push({
      name: asStr(gObj.name) ?? 'Models',
      description: asStr(gObj.description) ?? '',
      buckets,
    });
  }

  const summaryText = asStr(parsed?.response) ?? '';
  const description = asStr(data?.description) ?? '';
  if (groups.length === 0 && /api\s*key|aistudio/iu.test(summaryText)) {
    return {
      ok: false,
      agent: 'acp:agy',
      source: 'agy usage --json',
      status: 'api-key-mode',
      description,
      summaryText,
      groups: [],
      error: summaryText,
    };
  }
  return {
    ok: true,
    agent: 'acp:agy',
    source: 'agy usage --json',
    status: 'ok',
    description,
    summaryText,
    groups,
  };
}

/**
 * 严格通过官方 `agy usage --json` 查询 Antigravity 账号余量额度（纯 UI 桥梁，零私接口探测）。
 */
export async function queryAgyQuota({ env = process.env, refresh = false, agyBin, execFileFn } = {}) {
  const now = Date.now();
  if (!refresh && !execFileFn && agyQuotaCache && now - agyQuotaCache.at < AGY_QUOTA_TTL_MS) {
    return { ...agyQuotaCache.payload, cached: true };
  }
  if (!refresh && !execFileFn && agyQuotaInFlight) {
    return agyQuotaInFlight;
  }

  const run = async () => {
    const bin = agyBin ?? (execFileFn ? 'agy' : resolveAgyBinary(env));
    if (!bin) {
      return {
        ok: false,
        agent: 'acp:agy',
        source: 'agy usage --json',
        status: 'not-installed',
        fetchedAt: Date.now(),
        cached: false,
        description: '',
        summaryText: '',
        groups: [],
        error: '未检测到官方 Antigravity CLI (agy)，请先在 Agent 管理页安装。',
      };
    }
    const runner = execFileFn ?? execFileAsync;
    try {
      const { stdout, stderr } = await runner(bin, ['usage', '--json'], {
        env: { ...process.env, ...(env ?? {}) },
        timeout: 30_000,
        maxBuffer: 2 * 1024 * 1024,
      });
      const parsed = parseAgyUsageJson(stdout, stderr);
      const payload = {
        agent: 'acp:agy',
        source: 'agy usage --json',
        ...parsed,
        fetchedAt: Date.now(),
        cached: false,
      };
      if (!execFileFn && payload.ok) {
        agyQuotaCache = { at: Date.now(), payload };
      }
      return payload;
    } catch (err) {
      const stdout = String(err?.stdout ?? '');
      const stderr = String(err?.stderr ?? err?.message ?? '');
      if (stdout.trim().startsWith('{')) {
        const parsed = parseAgyUsageJson(stdout, stderr);
        return { agent: 'acp:agy', source: 'agy usage --json', ...parsed, fetchedAt: Date.now(), cached: false };
      }
      let status = 'error';
      let errorMsg = (stderr || '执行 agy usage --json 失败').trim();
      if (/unknown\s+command|flag\s+provided\s+but\s+not\s+defined/iu.test(errorMsg)) {
        status = 'version-unsupported';
        errorMsg = '当前 agy 版本不支持 `agy usage --json`，请更新 Antigravity CLI 至 v1.5.22 或更高版本。';
      } else if (/not\s+logged|auth|sign\s*in|login/iu.test(errorMsg)) {
        status = 'not-signed-in';
        errorMsg = '尚未登录 Antigravity 账号，请先完成官方登录。';
      } else if (/api\s*key|aistudio/iu.test(errorMsg)) {
        status = 'api-key-mode';
      }
      return {
        ok: false,
        agent: 'acp:agy',
        source: 'agy usage --json',
        status,
        fetchedAt: Date.now(),
        cached: false,
        description: '',
        summaryText: '',
        groups: [],
        error: errorMsg,
      };
    }
  };

  if (execFileFn) return run();
  const promise = run().finally(() => {
    if (agyQuotaInFlight === promise) agyQuotaInFlight = null;
  });
  agyQuotaInFlight = promise;
  return promise;
}

// ── 3.9 MiniMax Code 官方 Token Plan 余量额度查询 ─────────────────────────────

const MCODE_QUOTA_TTL_MS = 45_000;
const MCODE_REMAINS_BASE = {
  cn: 'https://www.minimaxi.com',
  en: 'https://platform.minimax.io',
};
let mcodeQuotaCache = null; // { at, payload }
let mcodeQuotaInFlight = null;

/**
 * 严格只读读取 MiniMax Code 本地 OAuth 登录态（`~/.minimax/auth/prod/{cn,en}/mcode-public/auth.json`），
 * 不做任何写入、刷新或文件改动；未登录 OAuth 时尝试回退至环境变量 `MINIMAX_API_KEY`。
 */
export function readMcodeAuthToken({ homeDir, env = process.env } = {}) {
  const root = join(resolveUserHome(homeDir), '.minimax', 'auth', 'prod');
  const candidates = [];
  for (const region of ['cn', 'en']) {
    const nsDir = join(root, region, 'mcode-public');
    const statePath = join(nsDir, 'auth-state.json');
    const credPath = join(nsDir, 'auth.json');
    if (!existsSync(credPath)) continue;
    let state = null;
    try { state = JSON.parse(readFileSync(statePath, 'utf8')); } catch { /* ignore */ }
    if (state?.status && state.status !== 'authenticated' && state.status !== 'refreshing') continue;
    let creds = null;
    try { creds = JSON.parse(readFileSync(credPath, 'utf8')); } catch { continue; }
    const records = asObj(creds?.records);
    if (!records) continue;
    for (const val of Object.values(records)) {
      let rec = null;
      if (typeof val === 'string') {
        try { rec = JSON.parse(val); } catch { /* ignore */ }
      } else {
        rec = asObj(val);
      }
      const token = asStr(rec?.accessToken ?? rec?.access_token);
      if (!token) continue;
      const expiresAtMs = asNonNegNum(rec?.expiresAtMs ?? state?.expiresAtMs) ?? 0;
      candidates.push({
        token,
        region: asStr(state?.region) === 'en' ? 'en' : region,
        expiresAtMs,
        source: 'oauth',
      });
    }
  }
  if (candidates.length > 0) {
    // 优先选择尚未过期且有效期最新的 OAuth 会话（cn 与 en 同在时优先有效者）
    const now = Date.now();
    candidates.sort((a, b) => {
      const aValid = a.expiresAtMs === 0 || a.expiresAtMs > now ? 1 : 0;
      const bValid = b.expiresAtMs === 0 || b.expiresAtMs > now ? 1 : 0;
      if (aValid !== bValid) return bValid - aValid;
      return b.expiresAtMs - a.expiresAtMs;
    });
    const best = candidates[0];
    return { ...best, expired: best.expiresAtMs > 0 && best.expiresAtMs <= now };
  }
  const apiKey = asStr(env?.MINIMAX_API_KEY);
  if (apiKey) {
    const region = /minimax\.io/iu.test(String(env?.MINIMAX_BASE_URL ?? '')) ? 'en' : 'cn';
    return { token: apiKey, region, expiresAtMs: 0, expired: false, source: 'api-key' };
  }
  return null;
}

/**
 * 解析 MiniMax 官方 `/v1/api/openplatform/coding_plan/remains` 响应，
 * 口径与官方 `@minimax-ai/code` 的 `Gi()` / `bh()` 完全一致。
 */
export function parseMcodeRemainsJson(raw, { now = Date.now(), region = 'cn' } = {}) {
  const obj = typeof raw === 'string'
    ? (() => { try { return JSON.parse(raw); } catch { return null; } })()
    : asObj(raw);
  if (!obj) {
    return {
      ok: false,
      agent: 'acp:mcode',
      source: 'minimax coding_plan/remains',
      status: 'error',
      description: '',
      summaryText: '',
      groups: [],
      error: 'MiniMax 余量接口返回格式异常',
    };
  }
  const baseResp = asObj(obj.base_resp);
  if (typeof baseResp?.status_code === 'number' && baseResp.status_code !== 0) {
    const msg = asStr(baseResp.status_msg) ?? `MiniMax 接口返回错误码 ${baseResp.status_code}`;
    const isAuth = baseResp.status_code === 1004 || /auth|token|login|expired|invalid/iu.test(msg);
    return {
      ok: false,
      agent: 'acp:mcode',
      source: 'minimax coding_plan/remains',
      status: isAuth ? 'not-signed-in' : 'error',
      description: '',
      summaryText: '',
      groups: [],
      error: isAuth ? 'MiniMax 登录已过期，请重新登录 MiniMax Code。' : msg,
    };
  }

  const data = asObj(obj.data) ?? obj;
  const rows = (Array.isArray(data.model_remains) ? data.model_remains : []).map(asObj).filter(Boolean);
  if (rows.length === 0) {
    return {
      ok: false,
      agent: 'acp:mcode',
      source: 'minimax coding_plan/remains',
      status: 'not-subscribed',
      description: '',
      summaryText: '',
      groups: [],
      error: '当前 MiniMax 账号暂无 Token Plan / Coding Plan 套餐余量数据。',
    };
  }

  const buildWindowBucket = (row, kind) => {
    const prefix = kind === 'interval' ? 'current_interval' : 'current_weekly';
    const unlimited = asNonNegInt(row[`${prefix}_status`]) === 3;
    const pctRaw = asNonNegNum(row[`${prefix}_remaining_percent`]);
    const total = asNonNegNum(row[`${prefix}_total_count`]);
    const usage = asNonNegNum(row[`${prefix}_usage_count`]);
    let frac = null;
    if (unlimited) {
      frac = 1;
    } else if (pctRaw !== undefined) {
      frac = Math.max(0, Math.min(1, pctRaw / 100));
    } else if (total !== undefined && total > 0 && usage !== undefined) {
      // 官方 @minimax-ai/code 中 usage_count 实际语义为当前周期剩余计数（与 Gi() 一致）
      frac = Math.max(0, Math.min(1, usage / total));
    }
    const endMs = asNonNegNum(row[kind === 'interval' ? 'end_time' : 'weekly_end_time']);
    const remMsRaw = asNonNegNum(row[kind === 'interval' ? 'remains_time' : 'weekly_remains_time']);
    let resetTime = null;
    let remainsMs = null;
    if (endMs !== undefined && endMs > 0) {
      resetTime = new Date(endMs).toISOString();
      remainsMs = remMsRaw !== undefined ? Math.round(remMsRaw) : Math.max(0, Math.round(endMs - now));
    } else if (remMsRaw !== undefined && remMsRaw >= 0) {
      remainsMs = Math.round(remMsRaw);
      resetTime = new Date(now + remainsMs).toISOString();
    }
    if (!unlimited && frac === null) return null;
    return {
      id: kind === 'interval' ? 'mcode-5h' : 'mcode-weekly',
      name: kind === 'interval' ? 'Five Hour Limit Remaining' : 'Weekly Limit Remaining',
      description: '',
      window: kind === 'interval' ? '5h' : 'weekly',
      remainingFraction: frac,
      remainingAmount: !unlimited && total && total > 0 && usage !== undefined ? usage : null,
      limitAmount: !unlimited && total && total > 0 ? total : null,
      unlimited,
      resetTime,
      remainsMs,
    };
  };

  const groups = [];
  const general = rows.find(r => (asStr(r.model_name) ?? '').toLowerCase() === 'general')
    ?? rows.find(r => !/video/iu.test(asStr(r.model_name) ?? ''))
    ?? rows[0];
  if (general) {
    const buckets = [
      buildWindowBucket(general, 'interval'),
      buildWindowBucket(general, 'weekly'),
    ].filter(Boolean);
    if (buckets.length > 0) {
      groups.push({
        name: 'MiniMax Token Plan',
        description: region === 'en' ? 'MiniMax Global Coding Plan' : 'MiniMax Coding / Token Plan 通用模型额度',
        buckets,
      });
    }
  }

  const videoRow = rows.find(r => /video/iu.test(asStr(r.model_name) ?? '') && (asNonNegNum(r.current_interval_total_count) ?? 0) > 0);
  if (videoRow) {
    const unlimited = asNonNegInt(videoRow.current_interval_status) === 3;
    const total = asNonNegNum(videoRow.current_interval_total_count) ?? 0;
    const rem = asNonNegNum(videoRow.current_interval_usage_count) ?? 0;
    const endMs = asNonNegNum(videoRow.end_time);
    const remMsRaw = asNonNegNum(videoRow.remains_time);
    const resetTime = endMs && endMs > 0
      ? new Date(endMs).toISOString()
      : (remMsRaw !== undefined ? new Date(now + remMsRaw).toISOString() : null);
    const remainsMs = remMsRaw !== undefined
      ? Math.round(remMsRaw)
      : (endMs && endMs > 0 ? Math.max(0, Math.round(endMs - now)) : null);
    groups.push({
      name: 'MiniMax 视频模型',
      description: '视频生成周期次数额度',
      buckets: [{
        id: 'mcode-video',
        name: 'Video Limit Remaining',
        description: '',
        window: 'daily',
        remainingFraction: unlimited ? 1 : (total > 0 ? Math.max(0, Math.min(1, rem / total)) : null),
        remainingAmount: unlimited ? null : rem,
        limitAmount: unlimited ? null : total,
        unlimited,
        resetTime,
        remainsMs,
      }],
    });
  }

  return {
    ok: groups.length > 0,
    agent: 'acp:mcode',
    source: 'minimax coding_plan/remains',
    status: groups.length > 0 ? 'ok' : 'not-subscribed',
    description: '',
    summaryText: '',
    groups,
    ...(groups.length === 0 ? { error: '暂未获取到 MiniMax 可用周期额度' } : {}),
  };
}

/**
 * 通过 MiniMax 官方 OpenPlatform `/v1/api/openplatform/coding_plan/remains` 查询 MiniMax Code 余量额度。
 */
export async function queryMcodeQuota({ env = process.env, homeDir, refresh = false, fetchFn } = {}) {
  const now = Date.now();
  if (!refresh && !fetchFn && mcodeQuotaCache && now - mcodeQuotaCache.at < MCODE_QUOTA_TTL_MS) {
    return { ...mcodeQuotaCache.payload, cached: true };
  }
  if (!refresh && !fetchFn && mcodeQuotaInFlight) {
    return mcodeQuotaInFlight;
  }

  const run = async () => {
    const auth = readMcodeAuthToken({ homeDir, env });
    if (!auth) {
      return {
        ok: false,
        agent: 'acp:mcode',
        source: 'minimax coding_plan/remains',
        status: 'not-signed-in',
        fetchedAt: Date.now(),
        cached: false,
        description: '',
        summaryText: '',
        groups: [],
        error: '尚未登录 MiniMax Code 账号，请先完成登录以查看套餐余量。',
      };
    }
    if (auth.expired) {
      return {
        ok: false,
        agent: 'acp:mcode',
        source: 'minimax coding_plan/remains',
        status: 'not-signed-in',
        fetchedAt: Date.now(),
        cached: false,
        description: '',
        summaryText: '',
        groups: [],
        error: 'MiniMax Code 登录凭证已过期，请发一条消息自动续期或重新登录。',
      };
    }
    const base = MCODE_REMAINS_BASE[auth.region] ?? MCODE_REMAINS_BASE.cn;
    const url = new URL('/v1/api/openplatform/coding_plan/remains', base);
    url.searchParams.set('business', 'Agent');
    url.searchParams.set('device_platform', 'mcode');
    const runner = fetchFn ?? fetch;
    try {
      const res = await runner(url.toString(), {
        method: 'GET',
        headers: {
          Accept: 'application/json',
          Authorization: `Bearer ${auth.token}`,
        },
        signal: AbortSignal.timeout(12_000),
      });
      if (res.status === 401 || res.status === 403) {
        return {
          ok: false,
          agent: 'acp:mcode',
          source: 'minimax coding_plan/remains',
          status: 'not-signed-in',
          fetchedAt: Date.now(),
          cached: false,
          description: '',
          summaryText: '',
          groups: [],
          error: 'MiniMax Code 登录态已失效，请重新登录。',
        };
      }
      if (!res.ok) {
        return {
          ok: false,
          agent: 'acp:mcode',
          source: 'minimax coding_plan/remains',
          status: 'error',
          fetchedAt: Date.now(),
          cached: false,
          description: '',
          summaryText: '',
          groups: [],
          error: `查询 MiniMax 余量失败 (HTTP ${res.status})`,
        };
      }
      const json = await res.json();
      const parsed = parseMcodeRemainsJson(json, { now: Date.now(), region: auth.region });
      const payload = { ...parsed, fetchedAt: Date.now(), cached: false };
      if (!fetchFn && payload.ok) {
        mcodeQuotaCache = { at: Date.now(), payload };
      }
      return payload;
    } catch (err) {
      return {
        ok: false,
        agent: 'acp:mcode',
        source: 'minimax coding_plan/remains',
        status: 'error',
        fetchedAt: Date.now(),
        cached: false,
        description: '',
        summaryText: '',
        groups: [],
        error: `查询 MiniMax 余量失败：${err?.message ?? err}`,
      };
    }
  };

  if (fetchFn) return run();
  const promise = run().finally(() => {
    if (mcodeQuotaInFlight === promise) mcodeQuotaInFlight = null;
  });
  mcodeQuotaInFlight = promise;
  return promise;
}

/** 统一多 Agent 官方余量额度查询分发器（Antigravity + MiniMax Code）。 */
export async function queryAgentQuota(agentId, opts = {}) {
  const raw = String(agentId ?? '').trim().toLowerCase();
  if (raw === 'acp:agy' || raw === 'agy' || raw === 'antigravity') {
    return queryAgyQuota(opts);
  }
  if (raw === 'acp:mcode' || raw === 'mcode' || raw === 'minimax') {
    return queryMcodeQuota(opts);
  }
  return {
    ok: false,
    agent: agentId || '',
    source: '',
    status: 'unsupported',
    fetchedAt: Date.now(),
    cached: false,
    description: '',
    summaryText: '',
    groups: [],
    error: `当前 Agent (${agentId || 'unknown'}) 暂无官方套餐余量查询接口。`,
  };
}

export function resetAgyQuotaCacheForTesting() {
  agyQuotaCache = null;
  agyQuotaInFlight = null;
  mcodeQuotaCache = null;
  mcodeQuotaInFlight = null;
}

// ── 4. 跨 Agent 持久化用量统计账本 ───────────────────────────────────────────

function emptyBucket() {
  return {
    turns: 0,
    steps: 0,
    toolCalls: 0,
    changedFiles: 0,
    input: 0,
    output: 0,
    cacheRead: 0,
    cacheWrite: 0,
    reasoning: 0,
    total: 0,
    exactTurns: 0,
    estimatedTurns: 0,
    decodingMs: 0,
    outputForSpeed: 0,
    durationMs: 0,
    cost: {},
  };
}

function addSampleToBucket(bucket, sample) {
  bucket.turns += 1;
  bucket.steps += sample.steps;
  bucket.toolCalls += sample.toolCalls;
  bucket.changedFiles += sample.changedFiles;
  bucket.input += sample.input;
  bucket.output += sample.output;
  bucket.cacheRead += sample.cacheRead;
  bucket.cacheWrite += sample.cacheWrite;
  bucket.reasoning += sample.reasoning;
  bucket.total += sample.total;
  if (sample.estimated) bucket.estimatedTurns += 1;
  else bucket.exactTurns += 1;
  if (sample.decodingMs >= 200 && sample.output > 0) {
    bucket.decodingMs += sample.decodingMs;
    bucket.outputForSpeed += sample.output;
  }
  bucket.durationMs += sample.durationMs;
  if (sample.costDelta > 0 && sample.costCurrency) {
    bucket.cost[sample.costCurrency] = Number(((bucket.cost[sample.costCurrency] ?? 0) + sample.costDelta).toFixed(6));
  }
}

function mergeBucket(target, src) {
  if (!src) return;
  target.turns += src.turns ?? 0;
  target.steps += src.steps ?? 0;
  target.toolCalls += src.toolCalls ?? 0;
  target.changedFiles += src.changedFiles ?? 0;
  target.input += src.input ?? 0;
  target.output += src.output ?? 0;
  target.cacheRead += src.cacheRead ?? 0;
  target.cacheWrite += src.cacheWrite ?? 0;
  target.reasoning += src.reasoning ?? 0;
  target.total += src.total ?? 0;
  target.exactTurns += src.exactTurns ?? 0;
  target.estimatedTurns += src.estimatedTurns ?? 0;
  target.decodingMs += src.decodingMs ?? 0;
  target.outputForSpeed += src.outputForSpeed ?? 0;
  target.durationMs += src.durationMs ?? 0;
  for (const [currency, amount] of Object.entries(src.cost ?? {})) {
    if (typeof amount === 'number' && Number.isFinite(amount)) {
      target.cost[currency] = Number(((target.cost[currency] ?? 0) + amount).toFixed(6));
    }
  }
}

function ledgerPath(dataRoot) {
  return join(dataRoot, LEDGER_FILE);
}

function loadLedgerFile(dataRoot) {
  const fallback = { version: 1, updatedAt: 0, daily: {} };
  if (!dataRoot) return fallback;
  const file = ledgerPath(dataRoot);
  if (!existsSync(file)) return fallback;
  try {
    const parsed = JSON.parse(readFileSync(file, 'utf8'));
    if (!parsed || typeof parsed !== 'object' || typeof parsed.daily !== 'object' || parsed.daily === null) {
      return fallback;
    }
    return {
      version: 1,
      updatedAt: Number(parsed.updatedAt) || 0,
      daily: parsed.daily,
    };
  } catch {
    return fallback;
  }
}

function isMutatingToolName(name) {
  if (typeof name !== 'string') return false;
  const n = name.toLowerCase();
  return (
    n === 'edit' ||
    n === 'write' ||
    n === 'multiedit' ||
    n === 'notebookedit' ||
    n === 'apply_patch' ||
    n === 'str_replace_editor' ||
    n === 'write_file' ||
    n === 'write_to_file' ||
    n === 'edit_file' ||
    n === 'create_file' ||
    n === 'replace_file_content' ||
    n === 'multi_replace_file_content' ||
    n === 'delete' ||
    n === 'move'
  );
}

export class AgentBoxUsageLedger {
  #dataRoot;
  #data;
  #sessions = new Map(); // session key -> per-session passive tracker
  #flushTimer = null;
  #dirty = false;

  constructor(dataRoot) {
    this.#dataRoot = dataRoot;
    this.#data = loadLedgerFile(dataRoot);
  }

  #session(live) {
    let st = this.#sessions.get(live.key);
    if (!st) {
      st = {
        turnStart: 0,
        firstToken: 0,
        lastToken: 0,
        decodingMs: 0,
        reportedDecodingMs: 0,
        modelPhaseStart: 0,
        activeModelMs: 0,
        attemptFirstToken: new Map(),
        attemptLastToken: new Map(),
        steps: 0,
        toolCalls: 0,
        editedFiles: new Set(),
        cjkChars: 0,
        otherChars: 0,
        turnUsageInput: 0,
        turnUsageOutput: 0,
        turnUsageCacheRead: 0,
        turnUsageCacheWrite: 0,
        turnUsageReasoning: 0,
        turnUsageExact: false,
        lastContextUsed: 0,
        prevContextUsed: 0,
        lastCostAmount: 0,
        recordedTurns: new Set(),
      };
      this.#sessions.set(live.key, st);
    }
    return st;
  }

  /** 被动观察 `hub.js` 事件流，在每轮 `turn.end` 时将真实统计入账。 */
  observe(live, events) {
    if (!this.#dataRoot || !live || !Array.isArray(events) || events.length === 0) return;
    const st = this.#session(live);
    for (const event of events) {
      if (!event || event.parentCallId !== undefined) continue;
      const nowMs = typeof event.time === 'number' && Number.isFinite(event.time) ? event.time : Date.now();
      switch (event.type) {
        case 'turn.start':
          st.turnStart = nowMs;
          st.firstToken = 0;
          st.lastToken = 0;
          st.decodingMs = 0;
          st.reportedDecodingMs = 0;
          st.modelPhaseStart = nowMs;
          st.activeModelMs = 0;
          st.attemptFirstToken.clear();
          st.attemptLastToken.clear();
          st.steps = 0;
          st.toolCalls = 0;
          st.editedFiles.clear();
          st.cjkChars = 0;
          st.otherChars = 0;
          st.turnUsageInput = 0;
          st.turnUsageOutput = 0;
          st.turnUsageCacheRead = 0;
          st.turnUsageCacheWrite = 0;
          st.turnUsageReasoning = 0;
          st.turnUsageExact = false;
          st.prevContextUsed = st.lastContextUsed;
          break;
        case 'assistant.attempt.start':
          st.steps += 1;
          if (!st.modelPhaseStart) st.modelPhaseStart = nowMs;
          break;
        case 'assistant.delta': {
          const aid = String(event.attemptId ?? '');
          const kind = event.delta?.kind;
          if (kind === 'text' || kind === 'reasoning') {
            if (!st.attemptFirstToken.has(aid)) st.attemptFirstToken.set(aid, nowMs);
            st.attemptLastToken.set(aid, nowMs);
            if (!st.firstToken) st.firstToken = nowMs;
            st.lastToken = nowMs;
            if (typeof event.delta?.text === 'string') countTextChars(event.delta.text, st);
          }
          break;
        }
        case 'assistant.message': {
          const aid = String(event.attemptId ?? '');
          const first = typeof event.firstTokenTime === 'number' ? event.firstTokenTime : st.attemptFirstToken.get(aid);
          const last = typeof event.lastTokenTime === 'number' ? event.lastTokenTime : (st.attemptLastToken.get(aid) ?? nowMs);
          if (first && last >= first) st.decodingMs += (last - first);
          if (st.modelPhaseStart && nowMs >= st.modelPhaseStart) {
            st.activeModelMs += (nowMs - st.modelPhaseStart);
            st.modelPhaseStart = 0;
          }
          st.attemptFirstToken.delete(aid);
          st.attemptLastToken.delete(aid);
          if (event.usage) {
            const u = normalizeAcpPromptUsage(event.usage);
            if (u) {
              st.turnUsageInput += u.input ?? 0;
              st.turnUsageOutput += u.output ?? 0;
              st.turnUsageCacheRead += u.cacheRead ?? 0;
              st.turnUsageCacheWrite += u.cacheWrite ?? 0;
              st.turnUsageReasoning += u.reasoning ?? 0;
              if (event.usage.estimated !== true) st.turnUsageExact = true;
            }
          }
          break;
        }
        case 'tool.call':
          if (st.modelPhaseStart && nowMs >= st.modelPhaseStart) {
            st.activeModelMs += (nowMs - st.modelPhaseStart);
            st.modelPhaseStart = 0;
          }
          st.toolCalls += 1;
          if (st.steps === 0) st.steps = 1;
          if (isMutatingToolName(event.name)) {
            try {
              const args = JSON.parse(event.argsJson ?? '{}');
              const p = asStr(args?.file_path) ?? asStr(args?.path) ?? asStr(event.presentation?.filePath);
              if (p) st.editedFiles.add(p);
            } catch { /* ignore */ }
          }
          break;
        case 'tool.result':
          st.modelPhaseStart = nowMs;
          if (!event.isError) {
            const diffs = event.presentation?.diffs ?? event.structured?.diffs;
            if (Array.isArray(diffs)) {
              for (const d of diffs) {
                if (typeof d?.path === 'string' && d.path) st.editedFiles.add(d.path);
              }
            }
          }
          break;
        case 'permission.request':
          if (st.modelPhaseStart && nowMs >= st.modelPhaseStart) {
            st.activeModelMs += (nowMs - st.modelPhaseStart);
            st.modelPhaseStart = 0;
          }
          break;
        case 'context.usage':
          if (typeof event.used === 'number' && Number.isFinite(event.used) && event.used >= 0) {
            st.lastContextUsed = Math.round(event.used);
          }
          break;
        case 'usage': {
          const u = normalizeAcpPromptUsage(event.usage);
          if (u) {
            st.turnUsageInput += u.input ?? 0;
            st.turnUsageOutput += u.output ?? 0;
            st.turnUsageCacheRead += u.cacheRead ?? 0;
            st.turnUsageCacheWrite += u.cacheWrite ?? 0;
            st.turnUsageReasoning += u.reasoning ?? 0;
            if (event.usage?.estimated !== true) st.turnUsageExact = true;
          }
          const repMs = asNonNegInt(event.decodingMs);
          if (repMs && repMs > 0) st.reportedDecodingMs += repMs;
          break;
        }
        case 'turn.end': {
          const turnId = event.turn ?? 0;
          if (st.recordedTurns.has(turnId)) break;
          st.recordedTurns.add(turnId);
          for (const [aid, first] of st.attemptFirstToken.entries()) {
            const last = st.attemptLastToken.get(aid) ?? nowMs;
            if (last >= first) st.decodingMs += (last - first);
          }
          st.attemptFirstToken.clear();
          st.attemptLastToken.clear();
          if (st.modelPhaseStart && nowMs >= st.modelPhaseStart) {
            st.activeModelMs += (nowMs - st.modelPhaseStart);
            st.modelPhaseStart = 0;
          }

          const endUsage = normalizeAcpPromptUsage(event.usage);
          let input = st.turnUsageInput;
          let output = st.turnUsageOutput;
          let cacheRead = st.turnUsageCacheRead;
          let cacheWrite = st.turnUsageCacheWrite;
          let reasoning = st.turnUsageReasoning;
          let exact = st.turnUsageExact;

          if (endUsage && input === 0 && output === 0 && cacheRead === 0 && cacheWrite === 0) {
            input = endUsage.input ?? 0;
            output = endUsage.output ?? 0;
            cacheRead = endUsage.cacheRead ?? 0;
            cacheWrite = endUsage.cacheWrite ?? 0;
            reasoning = endUsage.reasoning ?? 0;
            exact = event.usage?.estimated !== true;
          }

          let estimated = !exact;
          const totalStreamedChars = st.cjkChars + st.otherChars;
          if (output === 0 && totalStreamedChars > 0) {
            output = tokensFromCharCounts(st.cjkChars, st.otherChars);
            estimated = true;
          }
          st.cjkChars = 0;
          st.otherChars = 0;
          if (input === 0 && st.lastContextUsed > 0) {
            const delta = st.lastContextUsed - st.prevContextUsed;
            input = delta > 0 ? Math.max(0, delta - output) : st.lastContextUsed;
            estimated = true;
          }
          const total = input + output + cacheRead + cacheWrite;
          if (total === 0 && st.steps === 0 && st.toolCalls === 0) break;

          let costDelta = 0;
          let costCurrency = null;
          if (typeof event.cost?.amount === 'number' && Number.isFinite(event.cost.amount)) {
            costCurrency = typeof event.cost.currency === 'string' ? event.cost.currency : 'USD';
            costDelta = Math.max(0, event.cost.amount - st.lastCostAmount);
            st.lastCostAmount = event.cost.amount;
          }

          const rawDeltaMs = st.decodingMs > 0
            ? st.decodingMs
            : (st.firstToken > 0 && st.lastToken >= st.firstToken ? st.lastToken - st.firstToken : 0);
          const reportedMs = st.reportedDecodingMs > 0 ? st.reportedDecodingMs : (asNonNegInt(event.decodingMs) ?? 0);
          const decodingMs = reportedMs >= 200
            ? reportedMs
            : resolveEffectiveDecodingMs({
                deltaMs: rawDeltaMs,
                activeModelMs: st.activeModelMs,
                outputTokens: output,
              });
          const durationMs = st.turnStart > 0 && nowMs >= st.turnStart ? nowMs - st.turnStart : 0;

          this.#record({
            ts: nowMs,
            backendId: live.backendId || 'unknown',
            model: live.model || 'default',
            steps: Math.max(st.steps, output > 0 || st.toolCalls > 0 ? 1 : 0),
            toolCalls: st.toolCalls,
            changedFiles: st.editedFiles.size,
            input,
            output,
            cacheRead,
            cacheWrite,
            reasoning,
            total,
            estimated,
            decodingMs,
            durationMs,
            costDelta,
            costCurrency,
          });
          break;
        }
      }
    }
  }

  forgetSession(key) {
    this.#sessions.delete(key);
  }

  #record(sample) {
    const day = localDayKey(sample.ts);
    const dayEntry = (this.#data.daily[day] ??= {
      total: emptyBucket(),
      byBackend: {},
      byModel: {},
    });
    addSampleToBucket(dayEntry.total, sample);
    const bBucket = (dayEntry.byBackend[sample.backendId] ??= emptyBucket());
    addSampleToBucket(bBucket, sample);
    const modelKey = `${sample.backendId}::${sample.model}`;
    const mBucket = (dayEntry.byModel[modelKey] ??= emptyBucket());
    addSampleToBucket(mBucket, sample);

    const days = Object.keys(this.#data.daily).sort();
    while (days.length > MAX_DAILY_BUCKETS) {
      delete this.#data.daily[days.shift()];
    }
    this.#data.updatedAt = sample.ts;
    this.#dirty = true;
    this.#scheduleFlush();
  }

  #scheduleFlush() {
    if (this.#flushTimer) return;
    this.#flushTimer = setTimeout(() => {
      this.#flushTimer = null;
      this.flush();
    }, 500);
    this.#flushTimer.unref?.();
  }

  flush() {
    if (this.#flushTimer) {
      clearTimeout(this.#flushTimer);
      this.#flushTimer = null;
    }
    if (!this.#dirty || !this.#dataRoot) return;
    this.#dirty = false;
    try {
      writeFileAtomicSync(ledgerPath(this.#dataRoot), `${JSON.stringify(this.#data, null, 2)}\n`, { mode: 0o600 });
    } catch { /* ignore */ }
  }

  /** 直接从实时内存账本查询（先落盘未刷写脏数据），零延迟且与并发入账强一致。 */
  query({ days = 30 } = {}) {
    this.flush();
    return summarizeLedger(this.#data, { days });
  }

  /** 清空内存与磁盘账本，防止后续回合重新覆盖回旧数据。 */
  reset() {
    if (this.#flushTimer) {
      clearTimeout(this.#flushTimer);
      this.#flushTimer = null;
    }
    this.#dirty = false;
    this.#data = { version: 1, updatedAt: Date.now(), daily: {} };
    if (!this.#dataRoot) return { ok: false };
    try {
      writeFileAtomicSync(ledgerPath(this.#dataRoot), `${JSON.stringify(this.#data, null, 2)}\n`, { mode: 0o600 });
      return { ok: true };
    } catch {
      return { ok: false };
    }
  }
}

function finalizeBucket(bucket) {
  const inputAll = bucket.input + bucket.cacheRead + bucket.cacheWrite;
  const cacheHitRate = inputAll > 0 && bucket.cacheRead > 0 ? Number((bucket.cacheRead / inputAll).toFixed(4)) : null;
  const tokensPerSec = bucket.decodingMs >= 200 && bucket.outputForSpeed > 0
    ? Number((bucket.outputForSpeed / (bucket.decodingMs / 1000)).toFixed(1))
    : null;
  return { ...bucket, cacheHitRate, tokensPerSec };
}

function summarizeLedger(ledger, { days = 30 } = {}) {
  const clampedDays = Math.max(1, Math.min(90, Number(days) || 30));
  const todayKey = localDayKey(Date.now());
  const cutoff7 = localDayKey(Date.now() - 6 * 86_400_000);
  const cutoffRange = localDayKey(Date.now() - (clampedDays - 1) * 86_400_000);

  const today = emptyBucket();
  const last7d = emptyBucket();
  const allTime = emptyBucket();
  const byBackendAll = {};
  const byBackend7d = {};
  const byBackendToday = {};
  const byModelAll = {};
  const daily = [];

  for (const [day, entry] of Object.entries(ledger.daily ?? {}).sort(([a], [b]) => a.localeCompare(b))) {
    mergeBucket(allTime, entry.total);
    for (const [bid, b] of Object.entries(entry.byBackend ?? {})) {
      mergeBucket((byBackendAll[bid] ??= emptyBucket()), b);
      if (day >= cutoff7) mergeBucket((byBackend7d[bid] ??= emptyBucket()), b);
      if (day === todayKey) mergeBucket((byBackendToday[bid] ??= emptyBucket()), b);
    }
    for (const [mk, m] of Object.entries(entry.byModel ?? {})) {
      mergeBucket((byModelAll[mk] ??= emptyBucket()), m);
    }
    if (day >= cutoff7) mergeBucket(last7d, entry.total);
    if (day === todayKey) mergeBucket(today, entry.total);
    if (day >= cutoffRange) {
      daily.push({ day, ...finalizeBucket(entry.total ?? emptyBucket()) });
    }
  }

  const sortMap = map =>
    Object.entries(map)
      .map(([key, bucket]) => ({ key, ...finalizeBucket(bucket) }))
      .sort((a, b) => b.total - a.total || b.turns - a.turns);

  return {
    updatedAt: ledger.updatedAt ?? 0,
    todayKey,
    today: finalizeBucket(today),
    last7d: finalizeBucket(last7d),
    allTime: finalizeBucket(allTime),
    byBackend: {
      today: sortMap(byBackendToday),
      last7d: sortMap(byBackend7d),
      allTime: sortMap(byBackendAll),
    },
    byModel: sortMap(byModelAll).slice(0, 20).map(item => {
      const idx = item.key.indexOf('::');
      return {
        backendId: idx > 0 ? item.key.slice(0, idx) : 'unknown',
        model: idx > 0 ? item.key.slice(idx + 2) : item.key,
        ...item,
      };
    }),
    daily,
  };
}

/** 查询跨 Agent 持久化用量统计汇总（供 `/dsh-go/v1/ecosystem/usage-stats` 调用）。 */
export function queryUsageStats(dataRoot, { days = 30 } = {}) {
  return summarizeLedger(loadLedgerFile(dataRoot), { days });
}

export function resetUsageStats(dataRoot) {
  if (!dataRoot) return { ok: false };
  writeFileAtomicSync(ledgerPath(dataRoot), `${JSON.stringify({ version: 1, updatedAt: Date.now(), daily: {} }, null, 2)}\n`, { mode: 0o600 });
  return { ok: true };
}
