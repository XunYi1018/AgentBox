// AgentBox Layer-1 无侵入遥测、官方插话适配与跨 Agent 持久化用量账本模块（上游扩展缝）。
//
// 安全铁律：
// 1. 严禁对 Antigravity (`acp:agy`) 做任何形式的二进制/脚本修改、提示词注入、MCP 注入或非标准 RPC 探测；
//    `canNativeAcpSteer('agy')` 恒返回 false，仅通过 Host 侧优先插队队列 + 标准 `session/prompt` 无侵入衔接。
// 2. 所有步骤、改动文件、tokens/s 与用量统计均来自被动观察标准事件流，不干扰任何 Agent 运行。
import { existsSync, mkdirSync, readFileSync, renameSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';

const LEDGER_FILE = 'agentbox-usage-ledger.json';
const MAX_DAILY_BUCKETS = 90;

function writeFileAtomicSync(filePath, content, { mode = 0o600 } = {}) {
  mkdirSync(dirname(filePath), { recursive: true });
  const tmp = `${filePath}.${process.pid}.${Date.now()}.tmp`;
  writeFileSync(tmp, content, { encoding: 'utf8', mode });
  renameSync(tmp, filePath);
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

function localDayKey(ms = Date.now()) {
  const d = new Date(ms);
  const y = d.getFullYear();
  const m = String(d.getMonth() + 1).padStart(2, '0');
  const day = String(d.getDate()).padStart(2, '0');
  return `${y}-${m}-${day}`;
}

// ── 1. 官方无侵入 ACP 插话能力判断与发送 ──────────────────────────────────────

/**
 * 判断指定 ACP Agent 是否官方原生支持运行中插话（零修改、零注入）：
 * - `agy`（Antigravity）：硬编码禁止，恒返回 false，严禁发送非标准 RPC。
 * - `mcode`（MiniMax Code）：官方暴露 `mcode/session/steer`。
 * - `pi`（Pi Agent / pi-acp）：官方暴露 `_session/steering`。
 */
export function canNativeAcpSteer(agentKey, _init) {
  if (agentKey === 'agy') return false;
  return agentKey === 'mcode' || agentKey === 'pi';
}

/**
 * 调用官方原生 ACP 插话 RPC（仅限已验证官方支持的 `mcode` / `pi`；对 `agy` 恒不执行）。
 * 返回 `{ accepted: true, injected: true }` 或 `{ accepted: false, fallbackQueue: true }`。
 */
export async function sendNativeAcpSteer({ agentKey, connection, sessionId, input, promptBlocks, signal }) {
  if (agentKey === 'agy') {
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

// ── 3. 被动 Token 归一化与多语种校准估算 ────────────────────────────────────

/**
 * 扩展 ACP `session/prompt` 的 usage 归一化：支持标准驼峰与蛇形字段，并补全 `thoughtTokens` / `totalTokens`。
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
  const input = pick('inputTokens', 'input_tokens', 'promptTokens', 'prompt_tokens', 'input');
  const output = pick('outputTokens', 'output_tokens', 'completionTokens', 'completion_tokens', 'output');
  const cacheRead = pick('cachedReadTokens', 'cacheReadTokens', 'cache_read_input_tokens', 'cached_tokens', 'cacheRead');
  const cacheWrite = pick('cachedWriteTokens', 'cacheWriteTokens', 'cache_creation_input_tokens', 'cacheWrite');
  const reasoning = pick('thoughtTokens', 'reasoningTokens', 'reasoning_tokens', 'thinkingTokens', 'reasoning');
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
 * 多语种（CJK + Latin/代码）校准 Token 估算：仅在 Agent 未上报精确 `outputTokens` 时作为诚实回退，
 * 并显式标记 `estimated: true`。
 */
export function estimateTextTokens(text) {
  if (typeof text !== 'string' || text.length === 0) return 0;
  let cjk = 0;
  let other = 0;
  for (let i = 0; i < text.length; i += 1) {
    const code = text.charCodeAt(i);
    if (
      (code >= 0x4e00 && code <= 0x9fff) ||
      (code >= 0x3400 && code <= 0x4dbf) ||
      (code >= 0x3000 && code <= 0x30ff) ||
      (code >= 0xac00 && code <= 0xd7af) ||
      (code >= 0xff00 && code <= 0xffef)
    ) {
      cjk += 1;
    } else {
      other += 1;
    }
  }
  return Math.max(1, Math.round(cjk * 0.65 + other * 0.27));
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
        attemptFirstToken: new Map(),
        attemptLastToken: new Map(),
        steps: 0,
        toolCalls: 0,
        editedFiles: new Set(),
        streamedText: '',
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
          st.attemptFirstToken.clear();
          st.attemptLastToken.clear();
          st.steps = 0;
          st.toolCalls = 0;
          st.editedFiles.clear();
          st.streamedText = '';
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
          break;
        case 'assistant.delta': {
          const aid = String(event.attemptId ?? '');
          const kind = event.delta?.kind;
          if (kind === 'text' || kind === 'reasoning') {
            if (!st.attemptFirstToken.has(aid)) st.attemptFirstToken.set(aid, nowMs);
            st.attemptLastToken.set(aid, nowMs);
            if (!st.firstToken) st.firstToken = nowMs;
            st.lastToken = nowMs;
            if (typeof event.delta?.text === 'string') st.streamedText += event.delta.text;
          }
          break;
        }
        case 'assistant.message': {
          const aid = String(event.attemptId ?? '');
          const first = typeof event.firstTokenTime === 'number' ? event.firstTokenTime : st.attemptFirstToken.get(aid);
          const last = typeof event.lastTokenTime === 'number' ? event.lastTokenTime : (st.attemptLastToken.get(aid) ?? nowMs);
          if (first && last >= first) st.decodingMs += (last - first);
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
          if (!event.isError) {
            const diffs = event.presentation?.diffs ?? event.structured?.diffs;
            if (Array.isArray(diffs)) {
              for (const d of diffs) {
                if (typeof d?.path === 'string' && d.path) st.editedFiles.add(d.path);
              }
            }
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
          break;
        }
        case 'turn.end': {
          const turnId = event.turn ?? 0;
          if (st.recordedTurns.has(turnId)) break;
          st.recordedTurns.add(turnId);
          // 结算未闭合 attempt 的解码时长
          for (const [aid, first] of st.attemptFirstToken.entries()) {
            const last = st.attemptLastToken.get(aid) ?? nowMs;
            if (last >= first) st.decodingMs += (last - first);
          }
          st.attemptFirstToken.clear();
          st.attemptLastToken.clear();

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
          if (output === 0 && st.streamedText.length > 0) {
            output = estimateTextTokens(st.streamedText);
            estimated = true;
          }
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

          const decodingMs = st.decodingMs > 0
            ? st.decodingMs
            : (st.firstToken > 0 && st.lastToken >= st.firstToken ? st.lastToken - st.firstToken : 0);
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

    // 保留最近 90 天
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
