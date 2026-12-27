// AgentBox Layer-1 上下文窗口归一化与多 Agent 上下文长度调节模块（上游扩展缝）。
//
// 职责（零伪开关，每一项改动均经实机运行期验证生效）：
// 1. Antigravity (acp:agy)：修正 `agy acp` 在 `usage_update.size` 中上报原始 1M 容量而实际
//    OAuth 服务端硬上限为 Gemini 512K / Claude 256K 的问题；UI 不再展示不可生效的调大选项，
//    仅展示只读服务端固定上限事实（直连 GEMINI_API_KEY / BYOK 时保留模型原始 1M 容量；若用户在
//    外部 shell 手动设了 AGY_CLI_AUTO_COMPACT_OVERRIDE 仍兼容识别）。
// 2. DeepSeek Harness (acp:dsh)：
//    - 完整读取并管理 DSH 模型：内置 `deepseek-official`（DeepSeek-V4.1-Flash / DeepSeek-V4-Pro）
//      与 `~/.dsh/profiles/acp/cordis.patch.yml` 中的 `llm-pi-ai` 自定义渠道模型；
//    - 自动修复上游 `dsh-acp-app` 默认 `model: deepseek-v4-flash` 失效 Bug（恢复 `deepseek-flash`
//      与 `promptCapabilities.image = true` 视觉能力）；
//    - 支持真实修改每个 DSH 模型的 `contextWindow`（写入受控 `llm-deepseek` / `llm-pi-ai` 块）
//      与 `compaction-basic` 自动压缩开关/比例；
//    - 支持一键将 `~/.pi/agent/models.json` 中的自定义渠道与模型安全同步到 DSH `llm-pi-ai`
//      （API Key 隔离存于 `0600` 独立环境文件，绝不明文落盘至 YAML）。
// 3. Pi Agent (acp:pi)：原子读写 `~/.pi/agent/models.json` 中各模型的 `contextWindow`（并支持
//    `modelOverrides` 覆盖内置模型）。
// 4. MiniMax Code (acp:mcode)：实时 ACP `contextWindow` 切换走 `agent-backends.mjs` 原生
//    `session/set_config_option`，新会话启动时在 `hub.js` 自动应用主机级默认档位偏好。
// 5. Claude Code (claude) / Codex (codex)：支持 `CLAUDE_AUTOCOMPACT_PCT_OVERRIDE` 与
//    `~/.codex/config.toml` 顶层上下文/压缩参数调节。
import { randomUUID } from 'node:crypto';
import { existsSync, mkdirSync, readdirSync, readFileSync, renameSync, rmSync, statSync, writeFileSync } from 'node:fs';
import { homedir } from 'node:os';
import { dirname, join } from 'node:path';

/** Antigravity OAuth 服务端默认自动压缩有效上限（实机 `agy /context` 与官方文档校验值）。 */
export const AGY_GEMINI_EFFECTIVE_WINDOW = 512_000;
export const AGY_CLAUDE_EFFECTIVE_WINDOW = 256_000;

const CONTEXT_PREFS_FILE = 'agentbox-context-prefs.json';

const DSH_COMPACTION_START = '# >>> agentbox-compaction-basic >>>';
const DSH_COMPACTION_END = '# <<< agentbox-compaction-basic <<<';
const DSH_ACP_START = '# >>> agentbox-dsh-acp >>>';
const DSH_ACP_END = '# <<< agentbox-dsh-acp <<<';
const DSH_DEEPSEEK_START = '# >>> agentbox-dsh-deepseek >>>';
const DSH_DEEPSEEK_END = '# <<< agentbox-dsh-deepseek <<<';
const DSH_PI_AI_START = '# >>> agentbox-dsh-pi-ai >>>';
const DSH_PI_AI_END = '# <<< agentbox-dsh-pi-ai <<<';

const DSH_PI_AI_META_FILE = 'agentbox-dsh-pi-ai.json';
const DSH_PI_AI_ENV_FILE = 'agentbox-dsh-env.json';

/** `@deepseek-ai/dsh-llm-deepseek` 官方内置模型默认元数据（与上游 models.ts 严格对齐）。 */
export const DSH_BUILTIN_DEEPSEEK_MODELS = Object.freeze([
  {
    provider: 'deepseek-official',
    providerName: 'DeepSeek 官方',
    id: 'deepseek-flash',
    name: 'DeepSeek-V4.1-Flash',
    contextWindow: 1_048_576,
    maxTokens: 256_000,
    inputModalities: ['text', 'image'],
    systemPromptUpdate: 'in-history',
    toolUpdate: 'addition-only',
  },
  {
    provider: 'deepseek-official',
    providerName: 'DeepSeek 官方',
    id: 'deepseek-v4-pro',
    name: 'DeepSeek-V4-Pro',
    description: 'Stronger agentic coding, knowledge, and difficult reasoning; suited to complex or quality-critical tasks at higher cost.',
    contextWindow: 1_048_576,
    maxTokens: 256_000,
    inputModalities: ['text'],
  },
]);

const DSH_SUPPORTED_PI_APIS = new Set([
  'openai-completions',
  'openai-responses',
  'anthropic-messages',
  'google-generative-ai',
  'google-vertex',
  'bedrock-converse-stream',
  'azure-openai-responses',
  'mistral-conversations',
]);

const SAFE_MODEL_KEY_RE = /^[A-Za-z0-9._:@/-]{1,128}$/;
const UNSAFE_KEYS = new Set(['__proto__', 'constructor', 'prototype']);

function assertSafeModelKey(value, label) {
  if (typeof value !== 'string' || UNSAFE_KEYS.has(value) || !SAFE_MODEL_KEY_RE.test(value)) {
    throw new Error(`非法的 ${label} 标识`);
  }
  return value;
}

function userHome(overrideHome) {
  return overrideHome || process.env.HOME || homedir();
}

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

function yamlStr(value) {
  return JSON.stringify(String(value ?? ''));
}

function replaceManagedBlock(existingText, startMarker, endMarker, snippetLines) {
  const esc = s => s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
  const blockRe = new RegExp(`\\n?${esc(startMarker)}[\\s\\S]*?${esc(endMarker)}\\n?`, 'u');
  let cleaned = existingText.replace(blockRe, '\n').replace(/\n{3,}/g, '\n\n').trimEnd();
  if (cleaned === '[]') cleaned = '';
  if (snippetLines && snippetLines.length > 0) {
    const block = [startMarker, ...snippetLines, endMarker].join('\n');
    cleaned = cleaned ? `${cleaned}\n\n${block}` : block;
  }
  return cleaned ? `${cleaned}\n` : '[]\n';
}

function readManagedBlock(text, startMarker, endMarker) {
  const start = text.indexOf(startMarker);
  const end = text.indexOf(endMarker);
  if (start === -1 || end === -1 || end <= start) return null;
  return text.slice(start + startMarker.length, end);
}

/**
 * 解析 `AGY_CLI_AUTO_COMPACT_OVERRIDE`，语义与官方 `agy` CLI 完全一致：
 * 支持纯整数（`800000`）、K/M 缩写（`800K`、`0.5M`、`1M`）、百分比（`80%`）。
 * 若已知原始容量 `rawCapacity`，结果会钳位到 `[1, rawCapacity]`。
 */
export function parseAutoCompactOverride(raw, rawCapacity) {
  if (typeof raw !== 'string') return undefined;
  const text = raw.trim();
  if (!text) return undefined;
  const hasCap = Number.isFinite(rawCapacity) && rawCapacity > 0;
  let parsed;
  const pctMatch = /^(\d+(?:\.\d+)?)\s*%$/u.exec(text);
  if (pctMatch) {
    if (!hasCap) return undefined;
    const pct = Number(pctMatch[1]);
    if (!Number.isFinite(pct) || pct <= 0) return undefined;
    parsed = Math.round((rawCapacity * pct) / 100);
  } else {
    const unitMatch = /^(\d+(?:\.\d+)?)\s*([kKmM])$/u.exec(text);
    if (unitMatch) {
      const value = Number(unitMatch[1]);
      if (!Number.isFinite(value) || value <= 0) return undefined;
      const mult = unitMatch[2].toLowerCase() === 'm' ? 1_000_000 : 1_000;
      parsed = Math.round(value * mult);
    } else if (/^\d+$/u.test(text)) {
      parsed = Number.parseInt(text, 10);
    } else {
      return undefined;
    }
  }
  if (!Number.isFinite(parsed) || parsed <= 0) return undefined;
  if (hasCap) return Math.max(1, Math.min(Math.round(rawCapacity), parsed));
  return Math.max(1, Math.round(parsed));
}

/** 读取主机级多 Agent 上下文调节偏好（`${dataRoot}/agentbox-context-prefs.json`）。 */
export function readAgentContextPrefs(dataRoot) {
  if (!dataRoot) return {};
  try {
    const parsed = JSON.parse(readFileSync(join(dataRoot, CONTEXT_PREFS_FILE), 'utf8'));
    return parsed && typeof parsed === 'object' && !Array.isArray(parsed) ? parsed : {};
  } catch {
    return {};
  }
}

/** 原子更新主机级多 Agent 上下文调节偏好。 */
export function writeAgentContextPrefs(dataRoot, patch) {
  if (!dataRoot) throw new Error('dataRoot 未配置');
  const current = readAgentContextPrefs(dataRoot);
  const next = { ...current };
  // 清理旧版误留的 agyAutoCompactOverride（Antigravity OAuth 为服务端固定 512K/256K）
  delete next.agyAutoCompactOverride;
  for (const [k, v] of Object.entries(patch ?? {})) {
    if (v === null || v === undefined || v === '') delete next[k];
    else next[k] = v;
  }
  writeFileAtomicSync(join(dataRoot, CONTEXT_PREFS_FILE), `${JSON.stringify(next, null, 2)}\n`, { mode: 0o600 });
  return next;
}

/** 读取 DSH 自定义 `llm-pi-ai` 渠道隔离存储的环境变量密钥（权限 0600，绝不写进 YAML）。 */
export function readDshPiAiEnv({ homeDir } = {}) {
  const file = join(dshAcpProfileDir(homeDir), DSH_PI_AI_ENV_FILE);
  if (!existsSync(file)) return {};
  try {
    const parsed = JSON.parse(readFileSync(file, 'utf8'));
    if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) return {};
    const out = {};
    for (const [k, v] of Object.entries(parsed)) {
      if (/^[A-Z_][A-Z0-9_]*$/u.test(k) && typeof v === 'string' && v.trim()) {
        out[k] = v.trim();
      }
    }
    return out;
  } catch {
    return {};
  }
}

/** 为指定 Agent 生成应注入到子进程环境的上下文/渠道环境变量。 */
export function contextEnvOverridesFor(dataRoot, backendId, { homeDir } = {}) {
  const prefs = readAgentContextPrefs(dataRoot);
  if (backendId === 'claude' && Number.isInteger(prefs.claudeAutoCompactPct) && prefs.claudeAutoCompactPct >= 20 && prefs.claudeAutoCompactPct <= 99) {
    return { CLAUDE_AUTOCOMPACT_PCT_OVERRIDE: String(prefs.claudeAutoCompactPct) };
  }
  if (backendId === 'acp:dsh') {
    return readDshPiAiEnv({ homeDir });
  }
  return {};
}

/**
 * 判断 `acp:agy` 当前是否以直连 `GEMINI_API_KEY`（BYOK）认证，
 * 逻辑与 `agent-backends.mjs` 中的 `selectedAgyAuth` 保持一致。
 */
export function isAgyApiKeyMode({ dataDir, env = process.env } = {}) {
  if (typeof env?.GEMINI_API_KEY === 'string' && env.GEMINI_API_KEY.trim() !== '') return true;
  if (typeof dataDir !== 'string' || !dataDir) return false;
  try {
    const keys = JSON.parse(readFileSync(join(dataDir, 'api-keys.json'), 'utf8'));
    if (typeof keys?.active === 'string' && keys.active.trim() !== '') return true;
  } catch { /* 忽略不存在或格式异常 */ }
  try {
    const auth = JSON.parse(readFileSync(join(dataDir, 'agy-auth.json'), 'utf8'));
    if (auth?.methodId === 'gemini-api-key') return true;
  } catch { /* 忽略不存在或格式异常 */ }
  return false;
}

/**
 * 计算 Antigravity 模型在当前配置下的有效上下文窗口上限。
 */
export function resolveAgyEffectiveWindow(modelId, rawCapacity, { env = process.env, apiKeyMode = false } = {}) {
  const hasRaw = Number.isFinite(rawCapacity) && rawCapacity > 0;
  const override = parseAutoCompactOverride(env?.AGY_CLI_AUTO_COMPACT_OVERRIDE, rawCapacity);
  if (override !== undefined) return override;
  if (apiKeyMode) return hasRaw ? Math.round(rawCapacity) : undefined;

  const model = typeof modelId === 'string' ? modelId.trim().toLowerCase() : '';
  if (!model) return hasRaw ? Math.round(rawCapacity) : undefined;

  let serverCap;
  if (/^claude(?:[-_/]|$)/u.test(model)) {
    serverCap = AGY_CLAUDE_EFFECTIVE_WINDOW;
  } else if (/^gemini(?:[-_/]|$)/u.test(model) || model.includes('orchestrator')) {
    serverCap = AGY_GEMINI_EFFECTIVE_WINDOW;
  }
  if (serverCap === undefined) return hasRaw ? Math.round(rawCapacity) : undefined;
  return hasRaw ? Math.min(Math.round(rawCapacity), serverCap) : serverCap;
}

// ── DSH 模型配置与上下文目录 ─────────────────────────────────────────────────

function dshAcpProfileDir(homeDir) {
  return join(userHome(homeDir), '.dsh', 'profiles', 'acp');
}

function dshAcpPatchPath(homeDir) {
  return join(dshAcpProfileDir(homeDir), 'cordis.patch.yml');
}

function dshPiAiMetaPath(homeDir) {
  return join(dshAcpProfileDir(homeDir), DSH_PI_AI_META_FILE);
}

function dshPiAiEnvPath(homeDir) {
  return join(dshAcpProfileDir(homeDir), DSH_PI_AI_ENV_FILE);
}

function piModelsPath(homeDir) {
  return join(userHome(homeDir), '.pi', 'agent', 'models.json');
}

function piAuthPath(homeDir) {
  return join(userHome(homeDir), '.pi', 'agent', 'auth.json');
}

function codexConfigPath(homeDir) {
  return join(userHome(homeDir), '.codex', 'config.toml');
}

/** 读取受控的 DSH `llm-deepseek` 自定义上下文窗口覆盖映射（modelId -> contextWindow）。 */
function readDshDeepseekOverrides({ homeDir } = {}) {
  const file = dshAcpPatchPath(homeDir);
  if (!existsSync(file)) return {};
  try {
    const text = readFileSync(file, 'utf8');
    const block = readManagedBlock(text, DSH_DEEPSEEK_START, DSH_DEEPSEEK_END);
    if (!block) return {};
    const map = {};
    let currentId = null;
    for (const line of block.split(/\r?\n/u)) {
      const idMatch = /^\s*-\s+id:\s*["']?([A-Za-z0-9._-]+)["']?\s*$/u.exec(line);
      if (idMatch) {
        currentId = idMatch[1];
        continue;
      }
      const cwMatch = /^\s*contextWindow:\s*(\d+)\s*$/u.exec(line);
      if (cwMatch && currentId) {
        map[currentId] = Number.parseInt(cwMatch[1], 10);
      }
    }
    return map;
  } catch {
    return {};
  }
}

/** 读取受控的 DSH `llm-pi-ai` 渠道元数据（无明文密钥）。 */
function readDshPiAiProviders({ homeDir } = {}) {
  const metaFile = dshPiAiMetaPath(homeDir);
  if (existsSync(metaFile)) {
    try {
      const parsed = JSON.parse(readFileSync(metaFile, 'utf8'));
      if (parsed && typeof parsed === 'object' && parsed.providers && typeof parsed.providers === 'object') {
        return parsed.providers;
      }
    } catch { /* fall through */ }
  }
  return {};
}

/** 读取 DSH 当前 ACP 默认选定模型（来自 `cordis.patch.yml` 的 `- id: acp`）。 */
export function readDshAcpDefaultModel({ homeDir } = {}) {
  const file = dshAcpPatchPath(homeDir);
  if (!existsSync(file)) return { provider: 'deepseek-official', model: 'deepseek-v4-flash', brokenDefault: true };
  try {
    const text = readFileSync(file, 'utf8');
    const managed = readManagedBlock(text, DSH_ACP_START, DSH_ACP_END);
    const target = managed ?? text;
    const acpMatch = /-\s+id:\s*acp\b[\s\S]*?config:\s*\n([\s\S]*?)(?=\n-\s+id:|\n# <<<|$)/u.exec(target);
    if (!acpMatch) return { provider: 'deepseek-official', model: 'deepseek-v4-flash', brokenDefault: true };
    const body = acpMatch[1];
    const p = /^\s*provider:\s*["']?([^\s"']+)["']?/mu.exec(body)?.[1];
    const m = /^\s*model:\s*["']?([^\s"']+)["']?/mu.exec(body)?.[1];
    if (!p || !m) return { provider: 'deepseek-official', model: 'deepseek-v4-flash', brokenDefault: true };
    return { provider: p, model: m, brokenDefault: p === 'deepseek-official' && m === 'deepseek-v4-flash' };
  } catch {
    return { provider: 'deepseek-official', model: 'deepseek-v4-flash', brokenDefault: true };
  }
}

/**
 * 确保 DSH `~/.dsh/profiles/acp/cordis.patch.yml` 已修复上游过时 `deepseek-v4-flash` 默认值
 * （将其修正为真实内置 `deepseek-flash`，让 `dsh --profile acp` 立即暴露全部模型与 `image: true` 视觉能力）。
 * 若用户已显式配置了有效的 `- id: acp`，则不覆写。
 */
export function ensureDshAcpDefaults({ homeDir, provider, model } = {}) {
  const file = dshAcpPatchPath(homeDir);
  const existing = existsSync(file) ? readFileSync(file, 'utf8') : '';
  const current = readDshAcpDefaultModel({ homeDir });
  const shouldWrite = Boolean((provider && model) || current.brokenDefault);
  if (!shouldWrite) return current;

  const targetProvider = provider || 'deepseek-official';
  const targetModel = model || 'deepseek-flash';
  const snippet = [
    '- id: acp',
    '  config:',
    `    provider: ${yamlStr(targetProvider)}`,
    `    model: ${yamlStr(targetModel)}`,
  ];
  const next = replaceManagedBlock(existing, DSH_ACP_START, DSH_ACP_END, snippet);
  writeFileAtomicSync(file, next, { mode: 0o644 });
  return { provider: targetProvider, model: targetModel, brokenDefault: false };
}

/** 序列化受控的 `llm-deepseek` patch 块（完整保留内置 `inputModalities` / 协议属性）。 */
function writeDshDeepseekOverrides(overrides, { homeDir } = {}) {
  const file = dshAcpPatchPath(homeDir);
  const existing = existsSync(file) ? readFileSync(file, 'utf8') : '';
  const hasAny = Object.keys(overrides).length > 0;
  let snippet = null;
  if (hasAny) {
    const lines = [
      '- id: llm-deepseek',
      '  config:',
      `    defaultContextWindow: ${overrides['deepseek-flash'] ?? 1_048_576}`,
      '    models:',
    ];
    for (const m of DSH_BUILTIN_DEEPSEEK_MODELS) {
      const win = overrides[m.id] ?? m.contextWindow;
      lines.push(`      - id: ${yamlStr(m.id)}`);
      lines.push(`        name: ${yamlStr(m.name)}`);
      if (m.description) lines.push(`        description: ${yamlStr(m.description)}`);
      lines.push(`        contextWindow: ${win}`);
      if (Array.isArray(m.inputModalities) && m.inputModalities.length > 0) {
        lines.push('        inputModalities:');
        for (const mod of m.inputModalities) lines.push(`          - ${yamlStr(mod)}`);
      }
      if (m.systemPromptUpdate) lines.push(`        systemPromptUpdate: ${yamlStr(m.systemPromptUpdate)}`);
      if (m.toolUpdate) lines.push(`        toolUpdate: ${yamlStr(m.toolUpdate)}`);
    }
    snippet = lines;
  }
  const next = replaceManagedBlock(existing, DSH_DEEPSEEK_START, DSH_DEEPSEEK_END, snippet);
  writeFileAtomicSync(file, next, { mode: 0o644 });
  resetDshCatalogCacheForTest();
}

/** 序列化受控的 `llm-pi-ai` patch 块到 `cordis.patch.yml` 并保存无密元数据 JSON。 */
function writeDshPiAiProviders(providers, { homeDir } = {}) {
  const metaPath = dshPiAiMetaPath(homeDir);
  const patchPath = dshAcpPatchPath(homeDir);
  const existing = existsSync(patchPath) ? readFileSync(patchPath, 'utf8') : '';
  const entries = Object.entries(providers ?? {}).filter(([, p]) => p && Array.isArray(p.models) && p.models.length > 0);

  writeFileAtomicSync(metaPath, `${JSON.stringify({ version: 1, providers: Object.fromEntries(entries) }, null, 2)}\n`, { mode: 0o600 });

  let snippet = null;
  if (entries.length > 0) {
    const lines = [
      '- id: llm-pi-ai',
      '  config:',
      '    providers:',
    ];
    for (const [providerId, cfg] of entries) {
      lines.push(`      ${yamlStr(providerId)}:`);
      if (cfg.displayName) lines.push(`        displayName: ${yamlStr(cfg.displayName)}`);
      lines.push(`        api: ${yamlStr(cfg.api)}`);
      if (cfg.baseURL) lines.push(`        baseURL: ${yamlStr(cfg.baseURL)}`);
      if (cfg.apiKeyEnv) lines.push(`        apiKeyEnv: ${yamlStr(cfg.apiKeyEnv)}`);
      lines.push('        models:');
      for (const m of cfg.models) {
        lines.push(`          - id: ${yamlStr(m.id)}`);
        lines.push(`            name: ${yamlStr(m.name || m.id)}`);
        if (Number.isFinite(m.contextWindow) && m.contextWindow > 0) {
          lines.push(`            contextWindow: ${Math.round(m.contextWindow)}`);
        }
        if (Number.isFinite(m.maxTokens) && m.maxTokens > 0) {
          lines.push(`            maxTokens: ${Math.round(m.maxTokens)}`);
        }
        const modalities = Array.isArray(m.input) && m.input.length > 0 ? m.input : ['text'];
        lines.push('            input:');
        for (const mod of modalities) lines.push(`              - ${yamlStr(mod)}`);
      }
    }
    snippet = lines;
  }
  const next = replaceManagedBlock(existing, DSH_PI_AI_START, DSH_PI_AI_END, snippet);
  writeFileAtomicSync(patchPath, next, { mode: 0o644 });
  resetDshCatalogCacheForTest();
}

/** 读取 DSH 当前全部模型（内置 `deepseek-official` + 已配置 `llm-pi-ai` 自定义模型，不含任何密钥）。 */
export function readDshContextModels({ homeDir } = {}) {
  const deepseekOverrides = readDshDeepseekOverrides({ homeDir });
  const list = DSH_BUILTIN_DEEPSEEK_MODELS.map(m => ({
    provider: m.provider,
    providerName: m.providerName,
    id: m.id,
    fullId: `${m.provider}/${m.id}`,
    acpValue: JSON.stringify([m.provider, m.id]),
    name: m.name,
    contextWindow: deepseekOverrides[m.id] ?? m.contextWindow,
    defaultContextWindow: m.contextWindow,
    maxTokens: m.maxTokens,
    input: [...m.inputModalities],
    source: 'builtin',
  }));

  const piAiProviders = readDshPiAiProviders({ homeDir });
  for (const [providerId, cfg] of Object.entries(piAiProviders)) {
    const providerName = typeof cfg?.displayName === 'string' && cfg.displayName.trim() ? cfg.displayName.trim() : providerId;
    for (const m of cfg?.models ?? []) {
      if (!m || typeof m.id !== 'string' || !m.id.trim()) continue;
      list.push({
        provider: providerId,
        providerName,
        id: m.id.trim(),
        fullId: `${providerId}/${m.id.trim()}`,
        acpValue: JSON.stringify([providerId, m.id.trim()]),
        name: typeof m.name === 'string' && m.name.trim() ? m.name.trim() : m.id.trim(),
        contextWindow: Number.isFinite(Number(m.contextWindow)) && Number(m.contextWindow) > 0 ? Math.round(Number(m.contextWindow)) : null,
        defaultContextWindow: null,
        maxTokens: Number.isFinite(Number(m.maxTokens)) && Number(m.maxTokens) > 0 ? Math.round(Number(m.maxTokens)) : null,
        input: Array.isArray(m.input) && m.input.length > 0 ? m.input : ['text'],
        source: 'pi-ai',
      });
    }
  }
  return list;
}

/** 修改指定 DSH 模型（内置 `deepseek-official` 或自定义 `llm-pi-ai`）的 `contextWindow`（真实写入生效）。 */
export function updateDshModelContextWindow({ provider, modelId, contextWindow, homeDir }) {
  const win = Math.round(Number(contextWindow));
  if (!Number.isFinite(win) || win < 8_192 || win > 10_000_000) {
    throw new Error('DSH 模型上下文长度需在 8K ~ 10M 之间');
  }
  if (provider === 'deepseek-official') {
    const found = DSH_BUILTIN_DEEPSEEK_MODELS.find(m => m.id === modelId);
    if (!found) throw new Error(`未知的 DeepSeek 内置模型：${modelId}`);
    const overrides = readDshDeepseekOverrides({ homeDir });
    overrides[modelId] = win;
    writeDshDeepseekOverrides(overrides, { homeDir });
    ensureDshAcpDefaults({ homeDir });
    return readDshContextModels({ homeDir });
  }
  const providers = readDshPiAiProviders({ homeDir });
  const safeProvider = assertSafeModelKey(provider, 'provider');
  const targetProvider = Object.hasOwn(providers, safeProvider) ? providers[safeProvider] : undefined;
  if (!targetProvider || !Array.isArray(targetProvider.models)) {
    throw new Error(`未在 DSH llm-pi-ai 配置中找到渠道 ${safeProvider}`);
  }
  const targetModel = targetProvider.models.find(m => m && m.id === modelId);
  if (!targetModel) throw new Error(`未在 DSH 渠道 ${safeProvider} 中找到模型 ${modelId}`);
  targetModel.contextWindow = win;
  writeDshPiAiProviders(providers, { homeDir });
  ensureDshAcpDefaults({ homeDir });
  return readDshContextModels({ homeDir });
}

/** 扫描 `~/.pi/agent/models.json` 中可导入 DSH `llm-pi-ai` 的自定义模型集合（支持 provider/model 级 api 与 baseUrl）。 */
function collectPiImportableProviders({ homeDir } = {}) {
  const file = piModelsPath(homeDir);
  if (!existsSync(file)) return { providers: {}, envMap: {}, modelCount: 0 };
  let data;
  try {
    data = JSON.parse(readFileSync(file, 'utf8'));
  } catch {
    return { providers: {}, envMap: {}, modelCount: 0 };
  }
  let auth = {};
  try {
    if (existsSync(piAuthPath(homeDir))) {
      auth = JSON.parse(readFileSync(piAuthPath(homeDir), 'utf8')) ?? {};
    }
  } catch { /* ignore */ }

  const outProviders = {};
  const envMap = {};
  let modelCount = 0;

  for (const [providerId, cfg] of Object.entries(data?.providers ?? {})) {
    if (!cfg || typeof cfg !== 'object' || !Array.isArray(cfg.models) || cfg.models.length === 0) continue;
    const providerKey = (typeof cfg.apiKey === 'string' && cfg.apiKey.trim())
      ? cfg.apiKey.trim()
      : (auth?.[providerId]?.type === 'api_key' && typeof auth[providerId].key === 'string' ? auth[providerId].key.trim() : '');
    if (!providerKey) continue;

    // 按 (api, baseUrl) 分组（兼容 minimax-cn 这类把 api/baseUrl 写在 model 级的情况）
    const groups = new Map();
    for (const m of cfg.models) {
      if (!m || typeof m.id !== 'string' || !m.id.trim()) continue;
      const api = (typeof m.api === 'string' && m.api.trim()) ? m.api.trim() : (typeof cfg.api === 'string' ? cfg.api.trim() : '');
      const baseURL = (typeof m.baseUrl === 'string' && m.baseUrl.trim()) ? m.baseUrl.trim() : (typeof cfg.baseUrl === 'string' ? cfg.baseUrl.trim() : '');
      if (!api || !DSH_SUPPORTED_PI_APIS.has(api) || !baseURL) continue;
      const gKey = `${api}@@${baseURL}`;
      if (!groups.has(gKey)) groups.set(gKey, { api, baseURL, models: [] });
      groups.get(gKey).models.push({
        id: m.id.trim(),
        name: typeof m.name === 'string' && m.name.trim() ? m.name.trim() : m.id.trim(),
        contextWindow: Number.isFinite(Number(m.contextWindow)) && Number(m.contextWindow) > 0 ? Math.round(Number(m.contextWindow)) : 200_000,
        maxTokens: Number.isFinite(Number(m.maxTokens)) && Number(m.maxTokens) > 0 ? Math.round(Number(m.maxTokens)) : 32_768,
        input: Array.isArray(m.input) && m.input.length > 0 ? m.input.filter(x => x === 'text' || x === 'image') : ['text'],
      });
    }

    let idx = 0;
    for (const grp of groups.values()) {
      const safeId = (idx === 0 ? providerId : `${providerId}-${idx + 1}`).replace(/[^A-Za-z0-9._-]/g, '-');
      const envName = `AGENTBOX_DSH_KEY_${safeId.replace(/[^A-Za-z0-9]/g, '_').toUpperCase()}`;
      envMap[envName] = providerKey;
      outProviders[safeId] = {
        displayName: (typeof cfg.name === 'string' && cfg.name.trim() ? cfg.name.trim() : providerId) + (idx > 0 ? ` (${grp.api})` : ''),
        api: grp.api,
        baseURL: grp.baseURL,
        apiKeyEnv: envName,
        models: grp.models,
      };
      modelCount += grp.models.length;
      idx += 1;
    }
  }
  return { providers: outProviders, envMap, modelCount };
}

/** 一键将 Pi Agent 中已配置 API Key 的自定义渠道模型安全导入到 DSH `llm-pi-ai`。 */
export function importPiModelsToDsh({ homeDir } = {}) {
  const { providers, envMap, modelCount } = collectPiImportableProviders({ homeDir });
  if (modelCount === 0) {
    throw new Error('未在 ~/.pi/agent/models.json 中找到包含完整 API Key 与端点地址的可导入模型');
  }
  const existingProviders = readDshPiAiProviders({ homeDir });
  const existingEnv = readDshPiAiEnv({ homeDir });
  const mergedProviders = { ...existingProviders, ...providers };
  const mergedEnv = { ...existingEnv, ...envMap };
  writeFileAtomicSync(dshPiAiEnvPath(homeDir), `${JSON.stringify(mergedEnv, null, 2)}\n`, { mode: 0o600 });
  writeDshPiAiProviders(mergedProviders, { homeDir });
  ensureDshAcpDefaults({ homeDir });
  return { importedCount: modelCount, models: readDshContextModels({ homeDir }) };
}

// ── DSH 模型上下文目录缓存 ───────────────────────────────────────────────────

const DEFAULT_DSH_CATALOG_DIRS = [
  '/usr/local/lib/node_modules/@deepseek-ai/dsh/node_modules/@earendil-works/pi-ai/dist/providers/data',
  '/usr/lib/node_modules/@deepseek-ai/dsh/node_modules/@earendil-works/pi-ai/dist/providers/data',
];

const PROVIDER_ALIASES = new Map([
  ['deepseek-official', 'deepseek'],
  ['deepseek-account', 'deepseek'],
  ['deepseek-api-key', 'deepseek'],
  ['deepseek-api', 'deepseek'],
  ['anthropic-api', 'anthropic'],
  ['openai-api', 'openai'],
  ['google-api', 'google'],
]);

let cachedDshCatalog = null;

function defaultUserDshConfigPaths(homeDir) {
  const home = userHome(homeDir);
  return [
    join(home, '.dsh', 'config.json'),
    join(home, '.dsh', 'models.json'),
    join(home, '.config', 'dsh', 'config.json'),
    dshAcpPatchPath(home),
    dshPiAiMetaPath(home),
  ];
}

function readCatalogFromDir(dir, byPair, byModel) {
  if (!dir || !existsSync(dir)) return;
  let files;
  try {
    files = readdirSync(dir);
  } catch {
    return;
  }
  for (const file of files) {
    if (!file.endsWith('.json')) continue;
    const providerKey = file.slice(0, -5).toLowerCase();
    let parsed;
    try {
      parsed = JSON.parse(readFileSync(join(dir, file), 'utf8'));
    } catch {
      continue;
    }
    if (!parsed || typeof parsed !== 'object') continue;
    for (const protocolModels of Object.values(parsed)) {
      if (!protocolModels || typeof protocolModels !== 'object') continue;
      for (const item of Object.values(protocolModels)) {
        if (!item || typeof item !== 'object') continue;
        const id = typeof item.id === 'string' ? item.id.trim().toLowerCase() : '';
        const win = Number(item.contextWindow);
        if (!id || !Number.isFinite(win) || win <= 0) continue;
        const provider = (typeof item.provider === 'string' && item.provider.trim() ? item.provider.trim().toLowerCase() : providerKey);
        byPair.set(`${provider}/${id}`, Math.round(win));
        const existing = byModel.get(id);
        if (existing === undefined) byModel.set(id, Math.round(win));
        else if (existing !== Math.round(win)) byModel.set(id, null);
      }
    }
  }
}

function readUserDshOverrides(paths, byPair, byModel, homeDir) {
  for (const file of paths) {
    if (!file || !existsSync(file) || !file.endsWith('.json')) continue;
    let parsed;
    try {
      parsed = JSON.parse(readFileSync(file, 'utf8'));
    } catch {
      continue;
    }
    const providers = parsed?.providers && typeof parsed.providers === 'object' ? parsed.providers : undefined;
    if (!providers) continue;
    for (const [providerName, cfg] of Object.entries(providers)) {
      const provider = providerName.trim().toLowerCase();
      const models = Array.isArray(cfg?.models) ? cfg.models : (cfg?.models && typeof cfg.models === 'object' ? Object.values(cfg.models) : []);
      for (const m of models) {
        const id = typeof m?.id === 'string' ? m.id.trim().toLowerCase() : '';
        const win = Number(m?.contextWindow);
        if (!id || !Number.isFinite(win) || win <= 0) continue;
        byPair.set(`${provider}/${id}`, Math.round(win));
        byModel.set(id, Math.round(win));
      }
    }
  }
  // 合并 DSH `llm-deepseek` 受控覆盖与默认内置容量
  const dsOverrides = readDshDeepseekOverrides({ homeDir });
  for (const m of DSH_BUILTIN_DEEPSEEK_MODELS) {
    const win = dsOverrides[m.id] ?? m.contextWindow;
    byPair.set(`deepseek-official/${m.id}`, win);
    byPair.set(`deepseek/${m.id}`, win);
    byModel.set(m.id, win);
  }
}

function signatureOf(paths) {
  return paths.map(file => {
    try {
      const s = statSync(file);
      return `${file}:${s.mtimeMs}:${s.size}`;
    } catch {
      return `${file}:-`;
    }
  }).join('|');
}

function loadDshCatalog({ catalogDirs, userConfigPaths, homeDir } = {}) {
  const dirs = catalogDirs ?? [
    ...(process.env.DSH_PI_AI_DATA_DIR ? [process.env.DSH_PI_AI_DATA_DIR] : []),
    ...DEFAULT_DSH_CATALOG_DIRS,
  ];
  const userPaths = userConfigPaths ?? defaultUserDshConfigPaths(homeDir);
  const sig = `${dirs.join(';')}##${signatureOf(userPaths)}`;
  if (cachedDshCatalog && cachedDshCatalog.sig === sig) return cachedDshCatalog;

  const byPair = new Map();
  const byModel = new Map();
  for (const dir of dirs) readCatalogFromDir(dir, byPair, byModel);
  readUserDshOverrides(userPaths, byPair, byModel, homeDir);
  cachedDshCatalog = { sig, byPair, byModel };
  return cachedDshCatalog;
}

/** 解析 `dsh-acp` 模型标识：`JSON.stringify([provider, model])`、`provider/model` 或纯 `model`。 */
export function parseDshModelId(rawModel) {
  if (typeof rawModel !== 'string') return undefined;
  const trimmed = rawModel.trim();
  if (!trimmed) return undefined;
  if (trimmed.startsWith('[')) {
    try {
      const arr = JSON.parse(trimmed);
      if (Array.isArray(arr) && arr.length >= 2 && typeof arr[0] === 'string' && typeof arr[1] === 'string') {
        return { provider: arr[0].trim().toLowerCase(), model: arr[1].trim().toLowerCase() };
      }
    } catch { /* fall through */ }
  }
  const slash = trimmed.indexOf('/');
  if (slash > 0 && slash < trimmed.length - 1) {
    return { provider: trimmed.slice(0, slash).trim().toLowerCase(), model: trimmed.slice(slash + 1).trim().toLowerCase() };
  }
  return { provider: undefined, model: trimmed.toLowerCase() };
}

/** 查询 `acp:dsh` 模型对应的上下文窗口容量；未知时返回 `undefined`。 */
export function resolveDshModelWindow(rawModel, options = {}) {
  const parsed = parseDshModelId(rawModel);
  if (!parsed || !parsed.model) return undefined;
  const { byPair, byModel } = loadDshCatalog(options);
  if (parsed.provider) {
    const direct = byPair.get(`${parsed.provider}/${parsed.model}`);
    if (direct !== undefined) return direct;
    const alias = PROVIDER_ALIASES.get(parsed.provider);
    if (alias) {
      const aliased = byPair.get(`${alias}/${parsed.model}`);
      if (aliased !== undefined) return aliased;
    }
  }
  const unique = byModel.get(parsed.model);
  return typeof unique === 'number' && unique > 0 ? unique : undefined;
}

/** 仅供单元测试或写回后重置 DSH 目录缓存。 */
export function resetDshCatalogCacheForTest() {
  cachedDshCatalog = null;
}

function hasSubsequentCapacity(batch, afterIndex, currentModel) {
  for (let i = afterIndex + 1; i < batch.length; i++) {
    const item = batch[i];
    if (!item || typeof item !== 'object') continue;
    if (item.type === 'model.changed') {
      const next = typeof item.model === 'string' ? item.model.trim() : '';
      if (next && next !== currentModel) return false;
      continue;
    }
    if (item.type === 'context.capacity' && Number.isFinite(item.contextWindow) && item.contextWindow > 0) return true;
    if (item.type === 'context.usage' && Number.isFinite(item.max) && item.max > 0) return true;
  }
  return false;
}

/**
 * 归一化单批上下文事件：
 * - `acp:agy`：将原始 1M/1.05M 容量修正为服务端有效自动压缩上限（512K / 256K），
 *   并在 `session.ready` / `model.changed` 时即刻补发 `context.capacity`。
 * - `acp:dsh`：在 `session.ready` / `model.changed` 时根据本地目录与用户 DSH 模型覆盖即时补发 `context.capacity`。
 */
export function normalizeContextBatch(live, batch, { env = process.env, agyApiKeyMode = false, dshCatalogOptions } = {}) {
  if (!Array.isArray(batch) || batch.length === 0) return batch;
  const backendId = live?.backendId;
  if (backendId !== 'acp:agy' && backendId !== 'acp:dsh') return batch;

  let currentModel = typeof live.effectiveModel === 'string' && live.effectiveModel
    ? live.effectiveModel
    : (typeof live.model === 'string' ? live.model : '');

  const out = [];
  for (let i = 0; i < batch.length; i++) {
    const event = batch[i];
    if (!event || typeof event !== 'object') {
      out.push(event);
      continue;
    }

    if (event.type === 'session.ready' || event.type === 'model.changed') {
      const nextModel = typeof event.model === 'string' && event.model.trim() !== '' ? event.model.trim() : '';
      const changed = Boolean(nextModel && currentModel && nextModel !== currentModel);
      if (nextModel) currentModel = nextModel;
      if (changed) live.rawContextWindow = undefined;

      if (backendId === 'acp:agy' && event.type === 'session.ready' && Number.isFinite(event.contextWindow) && event.contextWindow > 0) {
        live.rawContextWindow = event.contextWindow;
        const effective = resolveAgyEffectiveWindow(currentModel, event.contextWindow, { env, apiKeyMode: agyApiKeyMode });
        out.push(effective !== undefined && effective !== event.contextWindow ? { ...event, contextWindow: effective } : event);
        continue;
      }

      out.push(event);

      if (currentModel && !hasSubsequentCapacity(batch, i, currentModel)) {
        if (backendId === 'acp:agy') {
          const effective = resolveAgyEffectiveWindow(currentModel, live.rawContextWindow, { env, apiKeyMode: agyApiKeyMode });
          if (effective !== undefined) {
            out.push({ type: 'context.capacity', contextWindow: effective });
          }
        } else if (backendId === 'acp:dsh') {
          const dshWindow = resolveDshModelWindow(currentModel, dshCatalogOptions);
          if (dshWindow !== undefined) {
            out.push({ type: 'context.capacity', contextWindow: dshWindow });
          }
        }
      }
      continue;
    }

    if (backendId === 'acp:agy') {
      if (event.type === 'context.capacity' && Number.isFinite(event.contextWindow) && event.contextWindow > 0) {
        live.rawContextWindow = event.contextWindow;
        const effective = resolveAgyEffectiveWindow(currentModel, event.contextWindow, { env, apiKeyMode: agyApiKeyMode });
        out.push(effective !== undefined && effective !== event.contextWindow ? { ...event, contextWindow: effective } : event);
        continue;
      }
      if (event.type === 'context.usage' && Number.isFinite(event.max) && event.max > 0) {
        live.rawContextWindow = event.max;
        const effective = resolveAgyEffectiveWindow(currentModel, event.max, { env, apiKeyMode: agyApiKeyMode });
        out.push(effective !== undefined && effective !== event.max ? { ...event, max: effective } : event);
        continue;
      }
    }

    out.push(event);
  }

  if (currentModel) live.effectiveModel = currentModel;
  return out;
}

/** 归一化主动查询的 `contextUsage` 摘要对象。 */
export function normalizeContextUsageSummary(live, summary, { env = process.env, agyApiKeyMode = false } = {}) {
  if (!summary || typeof summary !== 'object' || live?.backendId !== 'acp:agy') return summary;
  if (!Number.isFinite(summary.max) || summary.max <= 0) return summary;
  const model = live.effectiveModel || live.model || '';
  const effective = resolveAgyEffectiveWindow(model, summary.max, { env, apiKeyMode: agyApiKeyMode });
  if (effective === undefined || effective === summary.max) return summary;
  return { ...summary, max: effective };
}

// ── 多 Agent 上下文长度与压缩配置读写器 ───────────────────────────────────────

/** 读取 `~/.pi/agent/models.json` 中的全部自定义模型与 `modelOverrides`（绝不返回任何密钥）。 */
export function readPiContextModels({ homeDir } = {}) {
  const file = piModelsPath(homeDir);
  if (!existsSync(file)) return [];
  let data;
  try {
    data = JSON.parse(readFileSync(file, 'utf8'));
  } catch {
    return [];
  }
  const providers = data?.providers && typeof data.providers === 'object' ? data.providers : {};
  const list = [];
  for (const [providerId, cfg] of Object.entries(providers)) {
    if (!cfg || typeof cfg !== 'object') continue;
    const providerName = typeof cfg.name === 'string' && cfg.name.trim() ? cfg.name.trim() : providerId;
    if (Array.isArray(cfg.models)) {
      for (const m of cfg.models) {
        if (!m || typeof m !== 'object' || typeof m.id !== 'string' || !m.id.trim()) continue;
        list.push({
          provider: providerId,
          providerName,
          id: m.id.trim(),
          fullId: `${providerId}/${m.id.trim()}`,
          name: typeof m.name === 'string' && m.name.trim() ? m.name.trim() : m.id.trim(),
          contextWindow: Number.isFinite(Number(m.contextWindow)) && Number(m.contextWindow) > 0 ? Math.round(Number(m.contextWindow)) : null,
          maxTokens: Number.isFinite(Number(m.maxTokens)) && Number(m.maxTokens) > 0 ? Math.round(Number(m.maxTokens)) : null,
          input: Array.isArray(m.input) ? m.input : ['text'],
          source: 'custom',
        });
      }
    }
    if (cfg.modelOverrides && typeof cfg.modelOverrides === 'object') {
      for (const [modelId, ov] of Object.entries(cfg.modelOverrides)) {
        if (!ov || typeof ov !== 'object' || list.some(x => x.provider === providerId && x.id === modelId)) continue;
        list.push({
          provider: providerId,
          providerName,
          id: modelId,
          fullId: `${providerId}/${modelId}`,
          name: typeof ov.name === 'string' && ov.name.trim() ? ov.name.trim() : modelId,
          contextWindow: Number.isFinite(Number(ov.contextWindow)) && Number(ov.contextWindow) > 0 ? Math.round(Number(ov.contextWindow)) : null,
          maxTokens: Number.isFinite(Number(ov.maxTokens)) && Number(ov.maxTokens) > 0 ? Math.round(Number(ov.maxTokens)) : null,
          input: Array.isArray(ov.input) ? ov.input : ['text'],
          source: 'override',
        });
      }
    }
  }
  return list;
}

/** 原子更新 `~/.pi/agent/models.json` 中指定模型的 `contextWindow`（支持自定义模型与内置 `modelOverrides`）。 */
export function updatePiModelContextWindow({ provider, modelId, contextWindow, homeDir }) {
  const safeProvider = assertSafeModelKey(provider, 'provider');
  const safeModelId = assertSafeModelKey(modelId, 'modelId');
  const win = Math.round(Number(contextWindow));
  if (!Number.isFinite(win) || win < 8_192 || win > 10_000_000) {
    throw new Error('Pi 模型上下文长度需在 8K ~ 10M 之间');
  }
  const file = piModelsPath(homeDir);
  const parsed = existsSync(file) ? JSON.parse(readFileSync(file, 'utf8')) : { providers: {} };
  const data = parsed && typeof parsed === 'object' && !Array.isArray(parsed) ? parsed : { providers: {} };
  if (!data.providers || typeof data.providers !== 'object' || Array.isArray(data.providers)) {
    data.providers = {};
  }
  const targetProvider = Object.hasOwn(data.providers, safeProvider) ? data.providers[safeProvider] : undefined;
  if (targetProvider && Array.isArray(targetProvider.models)) {
    const targetModel = targetProvider.models.find(m => m && m.id === safeModelId);
    if (targetModel) {
      targetModel.contextWindow = win;
      writeFileAtomicSync(file, `${JSON.stringify(data, null, 2)}\n`, { mode: 0o600 });
      return readPiContextModels({ homeDir });
    }
  }
  // 支持通过官方 `modelOverrides` 覆盖内置 provider 模型
  const providerObj = Object.hasOwn(data.providers, safeProvider) && data.providers[safeProvider] && typeof data.providers[safeProvider] === 'object'
    ? data.providers[safeProvider]
    : {};
  data.providers[safeProvider] = providerObj;
  const overrides = providerObj.modelOverrides && typeof providerObj.modelOverrides === 'object' && !Array.isArray(providerObj.modelOverrides)
    ? providerObj.modelOverrides
    : {};
  providerObj.modelOverrides = overrides;
  const existingOverride = Object.hasOwn(overrides, safeModelId) && overrides[safeModelId] && typeof overrides[safeModelId] === 'object'
    ? overrides[safeModelId]
    : {};
  overrides[safeModelId] = {
    ...existingOverride,
    contextWindow: win,
  };
  writeFileAtomicSync(file, `${JSON.stringify(data, null, 2)}\n`, { mode: 0o600 });
  return readPiContextModels({ homeDir });
}

/** 读取 `~/.dsh/profiles/acp/cordis.patch.yml` 中的受控 `compaction-basic` 块。 */
export function readDshCompactionConfig({ homeDir } = {}) {
  const file = dshAcpPatchPath(homeDir);
  const defaults = { auto: true, thresholdRatio: 0.8, custom: false, path: file };
  if (!existsSync(file)) return defaults;
  let text;
  try {
    text = readFileSync(file, 'utf8');
  } catch {
    return defaults;
  }
  const block = readManagedBlock(text, DSH_COMPACTION_START, DSH_COMPACTION_END);
  if (!block) return defaults;
  const autoMatch = /^\s*auto:\s*(true|false)\s*$/mu.exec(block);
  const ratioMatch = /^\s*thresholdRatio:\s*([0-9.]+)\s*$/mu.exec(block);
  const auto = autoMatch ? autoMatch[1] === 'true' : true;
  const ratio = ratioMatch ? Number(ratioMatch[1]) : 0.8;
  return {
    auto,
    thresholdRatio: Number.isFinite(ratio) && ratio >= 0.3 && ratio <= 0.98 ? ratio : 0.8,
    custom: true,
    path: file,
  };
}

/** 以受控标记块原子写入/移除 `~/.dsh/profiles/acp/cordis.patch.yml` 中的 `compaction-basic` 策略。 */
export function writeDshCompactionConfig({ auto = true, thresholdRatio = 0.8, reset = false, homeDir } = {}) {
  const file = dshAcpPatchPath(homeDir);
  const existing = existsSync(file) ? readFileSync(file, 'utf8') : '';
  let snippet = null;
  if (!reset) {
    const ratio = Number(thresholdRatio);
    if (!Number.isFinite(ratio) || ratio < 0.3 || ratio > 0.98) {
      throw new Error('DSH 自动压缩触发比例需在 30% ~ 98% 之间');
    }
    const rounded = Math.round(ratio * 100) / 100;
    snippet = [
      '- id: compaction-basic',
      '  config:',
      `    auto: ${Boolean(auto)}`,
      `    thresholdRatio: ${rounded}`,
    ];
  }
  const finalText = replaceManagedBlock(existing, DSH_COMPACTION_START, DSH_COMPACTION_END, snippet);
  writeFileAtomicSync(file, finalText, { mode: 0o644 });
  return readDshCompactionConfig({ homeDir });
}

/** 读取 `~/.codex/config.toml` 顶层的 `model_context_window` 与 `model_auto_compact_token_limit`。 */
export function readCodexContextConfig({ homeDir } = {}) {
  const file = codexConfigPath(homeDir);
  const out = { modelContextWindow: null, autoCompactTokenLimit: null, path: file };
  if (!existsSync(file)) return out;
  let text;
  try {
    text = readFileSync(file, 'utf8');
  } catch {
    return out;
  }
  const firstTable = text.search(/^\s*\[/mu);
  const top = firstTable === -1 ? text : text.slice(0, firstTable);
  const cwMatch = /^\s*model_context_window\s*=\s*(\d+)\s*(?:#.*)?$/mu.exec(top);
  const acMatch = /^\s*model_auto_compact_token_limit\s*=\s*(\d+)\s*(?:#.*)?$/mu.exec(top);
  if (cwMatch) out.modelContextWindow = Number.parseInt(cwMatch[1], 10);
  if (acMatch) out.autoCompactTokenLimit = Number.parseInt(acMatch[1], 10);
  return out;
}

/** 原子更新 `~/.codex/config.toml` 顶层上下文与自动压缩配置（不破坏后续 TOML 表段）。 */
export function writeCodexContextConfig({ modelContextWindow, autoCompactTokenLimit, homeDir } = {}) {
  const file = codexConfigPath(homeDir);
  const existing = existsSync(file) ? readFileSync(file, 'utf8') : '';
  const firstTable = existing.search(/^\s*\[/mu);
  let top = firstTable === -1 ? existing : existing.slice(0, firstTable);
  const rest = firstTable === -1 ? '' : existing.slice(firstTable);

  const setTopInt = (src, key, value) => {
    const lineRe = new RegExp(`^\\s*${key}\\s*=.*$`, 'gmu');
    const stripped = src.replace(lineRe, '').replace(/\n{3,}/g, '\n\n').trimEnd();
    if (value === null || value === undefined || value === '') return stripped;
    const n = Math.round(Number(value));
    if (!Number.isFinite(n) || n < 16_000 || n > 10_000_000) {
      throw new Error(`Codex ${key} 需在 16K ~ 10M 之间`);
    }
    return stripped ? `${stripped}\n${key} = ${n}` : `${key} = ${n}`;
  };

  if (modelContextWindow !== undefined) top = setTopInt(top, 'model_context_window', modelContextWindow);
  if (autoCompactTokenLimit !== undefined) top = setTopInt(top, 'model_auto_compact_token_limit', autoCompactTokenLimit);

  const combined = rest
    ? `${top.trimEnd()}${top.trim() ? '\n\n' : ''}${rest.trimStart()}`
    : (top.trim() ? `${top.trimEnd()}\n` : '');
  writeFileAtomicSync(file, combined, { mode: 0o600 });
  return readCodexContextConfig({ homeDir });
}

/** 查询指定 Agent 的上下文长度与压缩策略配置（用于设置页/用量弹层/模型面板统一展示）。 */
export function getAgentContextConfig(dataRoot, backendId, { dataDir, env = process.env, homeDir } = {}) {
  const prefs = readAgentContextPrefs(dataRoot);
  if (backendId === 'acp:mcode') {
    return {
      backendId,
      mode: 'live-acp',
      supportsLiveSwitch: true,
      defaultContextWindow: typeof prefs.mcodeDefaultContextWindow === 'string' ? prefs.mcodeDefaultContextWindow : null,
      presets: [
        { id: '400000', label: '400K' },
        { id: '512000', label: '512K' },
        { id: '1000000', label: '1M' },
      ],
    };
  }
  if (backendId === 'acp:pi') {
    return {
      backendId,
      mode: 'pi-models',
      supportsLiveSwitch: false,
      models: readPiContextModels({ homeDir }),
    };
  }
  if (backendId === 'acp:dsh') {
    const piImportable = collectPiImportableProviders({ homeDir });
    const acpDefault = readDshAcpDefaultModel({ homeDir });
    return {
      backendId,
      mode: 'dsh-models',
      supportsLiveSwitch: false,
      models: readDshContextModels({ homeDir }),
      dsh: {
        ...readDshCompactionConfig({ homeDir }),
        defaultProvider: acpDefault.provider,
        defaultModel: acpDefault.model,
        brokenDefault: acpDefault.brokenDefault,
        piImportableCount: piImportable.modelCount,
      },
    };
  }
  if (backendId === 'acp:agy') {
    const apiKeyMode = isAgyApiKeyMode({ dataDir, env });
    const shellOverride = typeof env?.AGY_CLI_AUTO_COMPACT_OVERRIDE === 'string' && env.AGY_CLI_AUTO_COMPACT_OVERRIDE.trim()
      ? env.AGY_CLI_AUTO_COMPACT_OVERRIDE.trim()
      : null;
    return {
      backendId,
      mode: 'fixed-server',
      supportsLiveSwitch: false,
      apiKeyMode,
      agyAutoCompactOverride: shellOverride,
      defaultGeminiWindow: AGY_GEMINI_EFFECTIVE_WINDOW,
      defaultClaudeWindow: AGY_CLAUDE_EFFECTIVE_WINDOW,
    };
  }
  if (backendId === 'claude') {
    return {
      backendId,
      mode: 'claude-autocompact',
      supportsLiveSwitch: false,
      claudeAutoCompactPct: Number.isInteger(prefs.claudeAutoCompactPct) ? prefs.claudeAutoCompactPct : null,
    };
  }
  if (backendId === 'codex') {
    return {
      backendId,
      mode: 'codex-toml',
      supportsLiveSwitch: false,
      codex: readCodexContextConfig({ homeDir }),
    };
  }
  return { backendId, mode: 'unsupported', supportsLiveSwitch: false };
}

/** 更新指定 Agent 的持久化上下文长度/压缩配置并返回最新快照。 */
export function updateAgentContextConfig(dataRoot, backendId, patch = {}, options = {}) {
  if (backendId === 'acp:mcode') {
    const raw = patch.defaultContextWindow;
    const normalized = raw === null || raw === undefined || raw === ''
      ? null
      : (/^\d+$/.test(String(raw).trim()) ? String(raw).trim() : null);
    writeAgentContextPrefs(dataRoot, { mcodeDefaultContextWindow: normalized });
    return getAgentContextConfig(dataRoot, backendId, options);
  }
  if (backendId === 'acp:pi') {
    if (Array.isArray(patch.models)) {
      for (const item of patch.models) {
        updatePiModelContextWindow({
          provider: item.provider,
          modelId: item.id ?? item.modelId,
          contextWindow: item.contextWindow,
          homeDir: options.homeDir,
        });
      }
    } else if (patch.provider && (patch.modelId || patch.id)) {
      updatePiModelContextWindow({
        provider: patch.provider,
        modelId: patch.modelId ?? patch.id,
        contextWindow: patch.contextWindow,
        homeDir: options.homeDir,
      });
    } else {
      throw new Error('缺少目标模型 provider / modelId');
    }
    return getAgentContextConfig(dataRoot, backendId, options);
  }
  if (backendId === 'acp:dsh') {
    if (patch.action === 'import-from-pi') {
      importPiModelsToDsh({ homeDir: options.homeDir });
      return getAgentContextConfig(dataRoot, backendId, options);
    }
    if (patch.action === 'fix-default-model') {
      ensureDshAcpDefaults({
        homeDir: options.homeDir,
        provider: typeof patch.provider === 'string' ? patch.provider : 'deepseek-official',
        model: typeof patch.model === 'string' ? patch.model : 'deepseek-flash',
      });
      return getAgentContextConfig(dataRoot, backendId, options);
    }
    if (patch.provider && (patch.modelId || patch.id) && patch.contextWindow !== undefined) {
      updateDshModelContextWindow({
        provider: patch.provider,
        modelId: patch.modelId ?? patch.id,
        contextWindow: patch.contextWindow,
        homeDir: options.homeDir,
      });
      return getAgentContextConfig(dataRoot, backendId, options);
    }
    if (patch.resetModels === true) {
      writeDshDeepseekOverrides({}, { homeDir: options.homeDir });
      ensureDshAcpDefaults({ homeDir: options.homeDir });
      return getAgentContextConfig(dataRoot, backendId, options);
    }
    writeDshCompactionConfig({
      auto: patch.auto !== false,
      thresholdRatio: patch.thresholdRatio ?? 0.8,
      reset: patch.reset === true,
      homeDir: options.homeDir,
    });
    ensureDshAcpDefaults({ homeDir: options.homeDir });
    return getAgentContextConfig(dataRoot, backendId, options);
  }
  if (backendId === 'acp:agy') {
    // 清除历史误存的 agyAutoCompactOverride；Antigravity OAuth 服务端固定 512K / 256K 不可调大
    writeAgentContextPrefs(dataRoot, { agyAutoCompactOverride: null });
    return getAgentContextConfig(dataRoot, backendId, options);
  }
  if (backendId === 'claude') {
    const raw = patch.claudeAutoCompactPct;
    if (raw === null || raw === undefined || raw === '') {
      writeAgentContextPrefs(dataRoot, { claudeAutoCompactPct: null });
    } else {
      const pct = Math.round(Number(raw));
      if (!Number.isFinite(pct) || pct < 20 || pct > 99) {
        throw new Error('Claude 自动压缩阈值需在 20% ~ 99% 之间');
      }
      writeAgentContextPrefs(dataRoot, { claudeAutoCompactPct: pct });
    }
    return getAgentContextConfig(dataRoot, backendId, options);
  }
  if (backendId === 'codex') {
    writeCodexContextConfig({
      modelContextWindow: patch.modelContextWindow,
      autoCompactTokenLimit: patch.autoCompactTokenLimit,
      homeDir: options.homeDir,
    });
    return getAgentContextConfig(dataRoot, backendId, options);
  }
  throw new Error(`${backendId} 暂不支持上下文长度配置`);
}
