// AgentBox Layer-1 上下文窗口归一化与多 Agent 容量补齐模块（上游扩展缝）。
//
// 职责：
// 1. Antigravity (acp:agy)：修正 `agy acp` 在 `usage_update.size` 中上报原始模型容量（1M/1.05M）
//    而实际生效上限为服务端自动压缩阈值（Gemini Neon/Carbon/Helium/Hydrogen/Orchestrator = 512K，
//    Claude Opus/Sonnet 5.5 = 256K）的问题；严格尊重 `AGY_CLI_AUTO_COMPACT_OVERRIDE` 环境变量，
//    并对直连 `GEMINI_API_KEY`（BYOK）保留原始容量。
// 2. DeepSeek Harness (acp:dsh)：在 `session.ready` / `model.changed` 时即时根据本地 pi-ai
//    目录与用户自定义配置补发 `context.capacity`，避免首轮前或切模型后残留旧模型上限。
// 3. 统一封装 `normalizeContextBatch` 与 `normalizeContextUsageSummary`，在 `hub.js` 仅留极薄挂载点。
import { existsSync, readdirSync, readFileSync, statSync } from 'node:fs';
import { homedir } from 'node:os';
import { join } from 'node:path';

/** Antigravity OAuth 服务端默认自动压缩有效上限（实机 `agy /context` 与官方文档校验值）。 */
export const AGY_GEMINI_EFFECTIVE_WINDOW = 512_000;
export const AGY_CLAUDE_EFFECTIVE_WINDOW = 256_000;

/**
 * 解析 `AGY_CLI_AUTO_COMPACT_OVERRIDE`，语义与官方 `agy` CLI 完全一致：
 * 支持纯整数（`800000`）、K/M 缩写（`800K`、`0.5M`）、百分比（`80%`）。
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

function defaultUserDshConfigPaths() {
  const home = homedir();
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
        else if (existing !== Math.round(win)) byModel.set(id, null); // 跨 provider 存在歧义时不盲猜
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

function loadDshCatalog({ catalogDirs, userConfigPaths } = {}) {
  const dirs = catalogDirs ?? [
    ...(process.env.DSH_PI_AI_DATA_DIR ? [process.env.DSH_PI_AI_DATA_DIR] : []),
    ...DEFAULT_DSH_CATALOG_DIRS,
  ];
  const userPaths = userConfigPaths ?? defaultUserDshConfigPaths();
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
 * - `acp:agy`：将原始 1M/1.05M 容量修正为有效自动压缩上限（512K / 256K 或覆盖值），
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
