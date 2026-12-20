// AgentBox Layer-1 上下文窗口归一化与多 Agent 上下文长度调节模块（上游扩展缝）。
//
// 职责：
// 1. Antigravity (acp:agy)：修正 `agy acp` 在 `usage_update.size` 中上报原始模型容量（1M/1.05M）
//    而实际生效上限为服务端自动压缩阈值（Gemini Neon/Carbon/Helium/Hydrogen/Orchestrator = 512K，
//    Claude Opus/Sonnet 5.5 = 256K）的问题；完整支持 `AGY_CLI_AUTO_COMPACT_OVERRIDE` 用户自定义调节，
//    并对直连 `GEMINI_API_KEY`（BYOK）保留原始容量。
// 2. DeepSeek Harness (acp:dsh)：
//    - 在 `session.ready` / `model.changed` 时即时根据本地 pi-ai 目录补发 `context.capacity`；
//    - 支持在 `~/.dsh/profiles/acp/cordis.patch.yml` 以受控标记块调节 `compaction-basic` 的自动压缩开关与触发比例。
// 3. Pi Agent (acp:pi)：支持原子读写 `~/.pi/agent/models.json` 中各自定义模型的 `contextWindow`。
// 4. MiniMax Code (acp:mcode)：实时 ACP `contextWindow` 切换走 `agent-backends.mjs` 原生 `session/set_config_option`，
//    此处额外保存主机级默认偏好供 UI 展示与回显。
// 5. Claude Code (claude) / Codex (codex)：支持 `CLAUDE_AUTOCOMPACT_PCT_OVERRIDE` 与 `~/.codex/config.toml` 窗口/压缩参数调节。
import { existsSync, mkdirSync, readdirSync, readFileSync, renameSync, statSync, writeFileSync } from 'node:fs';
import { homedir } from 'node:os';
import { dirname, join } from 'node:path';

/** Antigravity OAuth 服务端默认自动压缩有效上限（实机 `agy /context` 与官方文档校验值）。 */
export const AGY_GEMINI_EFFECTIVE_WINDOW = 512_000;
export const AGY_CLAUDE_EFFECTIVE_WINDOW = 256_000;

const CONTEXT_PREFS_FILE = 'agentbox-context-prefs.json';
const DSH_COMPACTION_START = '# >>> agentbox-compaction-basic >>>';
const DSH_COMPACTION_END = '# <<< agentbox-compaction-basic <<<';

function userHome(overrideHome) {
  return overrideHome || process.env.HOME || homedir();
}

function writeFileAtomicSync(filePath, content, { mode = 0o600 } = {}) {
  mkdirSync(dirname(filePath), { recursive: true });
  const tmp = `${filePath}.${process.pid}.${Date.now()}.tmp`;
  writeFileSync(tmp, content, { encoding: 'utf8', mode });
  renameSync(tmp, filePath);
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

/** 校验用户配置的 `AGY_CLI_AUTO_COMPACT_OVERRIDE` 表达式（允许绝对值或 10%..100%）。 */
export function validateAgyOverrideText(raw) {
  if (raw === null || raw === undefined) return null;
  if (typeof raw !== 'string') throw new Error('无效的上下文上限表达式');
  const trimmed = raw.trim();
  if (!trimmed) return null;
  const pctMatch = /^(\d+(?:\.\d+)?)\s*%$/u.exec(trimmed);
  if (pctMatch) {
    const pct = Number(pctMatch[1]);
    if (!Number.isFinite(pct) || pct < 10 || pct > 100) {
      throw new Error('百分比需在 10% ~ 100% 之间');
    }
    return `${pct}%`;
  }
  const abs = parseAutoCompactOverride(trimmed, undefined);
  if (abs === undefined || abs < 16_000 || abs > 2_000_000) {
    throw new Error('请输入 16K ~ 2M 之间的数值（如 256K、512K、800K、1M）或百分比（如 80%）');
  }
  return trimmed.toUpperCase();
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
  for (const [k, v] of Object.entries(patch ?? {})) {
    if (v === null || v === undefined || v === '') delete next[k];
    else next[k] = v;
  }
  writeFileAtomicSync(join(dataRoot, CONTEXT_PREFS_FILE), `${JSON.stringify(next, null, 2)}\n`, { mode: 0o600 });
  return next;
}

/** 为指定 Agent 生成应注入到子进程环境的上下文调节环境变量。 */
export function contextEnvOverridesFor(dataRoot, backendId) {
  const prefs = readAgentContextPrefs(dataRoot);
  if (backendId === 'acp:agy' && typeof prefs.agyAutoCompactOverride === 'string' && prefs.agyAutoCompactOverride.trim()) {
    return { AGY_CLI_AUTO_COMPACT_OVERRIDE: prefs.agyAutoCompactOverride.trim() };
  }
  if (backendId === 'claude' && Number.isInteger(prefs.claudeAutoCompactPct) && prefs.claudeAutoCompactPct >= 20 && prefs.claudeAutoCompactPct <= 99) {
    return { CLAUDE_AUTOCOMPACT_PCT_OVERRIDE: String(prefs.claudeAutoCompactPct) };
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

function readUserDshOverrides(paths, byPair, byModel) {
  for (const file of paths) {
    if (!file || !existsSync(file)) continue;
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
  readUserDshOverrides(userPaths, byPair, byModel);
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

/** 仅供单元测试重置 DSH 目录缓存。 */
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
 * - `acp:agy`：将原始 1M/1.05M 容量修正为有效自动压缩上限（512K / 256K 或用户覆盖值），
 *   并在 `session.ready` / `model.changed` 时即刻补发 `context.capacity`。
 * - `acp:dsh`：在 `session.ready` / `model.changed` 时根据本地目录即时补发 `context.capacity`。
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

function piModelsPath(homeDir) {
  return join(userHome(homeDir), '.pi', 'agent', 'models.json');
}

function dshAcpPatchPath(homeDir) {
  return join(userHome(homeDir), '.dsh', 'profiles', 'acp', 'cordis.patch.yml');
}

function codexConfigPath(homeDir) {
  return join(userHome(homeDir), '.codex', 'config.toml');
}

/** 读取 `~/.pi/agent/models.json` 中的全部自定义模型及其 `contextWindow`（绝不返回任何密钥）。 */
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
    if (!cfg || typeof cfg !== 'object' || !Array.isArray(cfg.models)) continue;
    const providerName = typeof cfg.name === 'string' && cfg.name.trim() ? cfg.name.trim() : providerId;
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
      });
    }
  }
  return list;
}

/** 原子更新 `~/.pi/agent/models.json` 中指定模型的 `contextWindow`，保留其余字段与密钥不变。 */
export function updatePiModelContextWindow({ provider, modelId, contextWindow, homeDir }) {
  const win = Math.round(Number(contextWindow));
  if (!Number.isFinite(win) || win < 8_192 || win > 10_000_000) {
    throw new Error('Pi 模型上下文长度需在 8K ~ 10M 之间');
  }
  const file = piModelsPath(homeDir);
  if (!existsSync(file)) throw new Error('未找到 ~/.pi/agent/models.json');
  const data = JSON.parse(readFileSync(file, 'utf8'));
  const targetProvider = data?.providers?.[provider];
  if (!targetProvider || !Array.isArray(targetProvider.models)) {
    throw new Error(`未在 models.json 中找到渠道 ${provider}`);
  }
  const targetModel = targetProvider.models.find(m => m && m.id === modelId);
  if (!targetModel) throw new Error(`未在渠道 ${provider} 中找到模型 ${modelId}`);
  targetModel.contextWindow = win;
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
  const start = text.indexOf(DSH_COMPACTION_START);
  const end = text.indexOf(DSH_COMPACTION_END);
  if (start === -1 || end === -1 || end <= start) return defaults;
  const block = text.slice(start + DSH_COMPACTION_START.length, end);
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
  const blockRe = new RegExp(`\\n?${DSH_COMPACTION_START}[\\s\\S]*?${DSH_COMPACTION_END}\\n?`, 'u');
  let cleaned = existing.replace(blockRe, '\n').replace(/\n{3,}/g, '\n\n').trimEnd();

  if (!reset) {
    const ratio = Number(thresholdRatio);
    if (!Number.isFinite(ratio) || ratio < 0.3 || ratio > 0.98) {
      throw new Error('DSH 自动压缩触发比例需在 30% ~ 98% 之间');
    }
    const rounded = Math.round(ratio * 100) / 100;
    const snippet = [
      DSH_COMPACTION_START,
      '- id: compaction-basic',
      '  config:',
      `    auto: ${Boolean(auto)}`,
      `    thresholdRatio: ${rounded}`,
      DSH_COMPACTION_END,
    ].join('\n');
    cleaned = cleaned ? `${cleaned}\n\n${snippet}` : snippet;
  }

  const finalText = cleaned ? `${cleaned}\n` : '[]\n';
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
    return {
      backendId,
      mode: 'dsh-compaction',
      supportsLiveSwitch: false,
      dsh: readDshCompactionConfig({ homeDir }),
    };
  }
  if (backendId === 'acp:agy') {
    const apiKeyMode = isAgyApiKeyMode({ dataDir, env });
    return {
      backendId,
      mode: 'agy-override',
      supportsLiveSwitch: false,
      apiKeyMode,
      agyAutoCompactOverride: typeof prefs.agyAutoCompactOverride === 'string' ? prefs.agyAutoCompactOverride : null,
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
    writeDshCompactionConfig({
      auto: patch.auto !== false,
      thresholdRatio: patch.thresholdRatio ?? 0.8,
      reset: patch.reset === true,
      homeDir: options.homeDir,
    });
    return getAgentContextConfig(dataRoot, backendId, options);
  }
  if (backendId === 'acp:agy') {
    const validated = validateAgyOverrideText(patch.agyAutoCompactOverride);
    writeAgentContextPrefs(dataRoot, { agyAutoCompactOverride: validated });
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
