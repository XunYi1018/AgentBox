// AgentBox 非破坏性配置迁移守卫 & CLI 策略持久化
// 保障 App 升级、上游 dsh-Go 新特性合入或数据结构演进时，自动备份并在原地平滑迁移，绝不丢失用户数据。
import { randomUUID } from 'node:crypto';
import { existsSync } from 'node:fs';
import { chmod, copyFile, mkdir, readdir, readFile, rename, rm, writeFile } from 'node:fs/promises';
import { dirname, join } from 'node:path';

export const AGENTBOX_SCHEMA_VERSION = 3;

const PROTECTED_FILES = [
  ['mcp-servers.json'],
  ['mcp-builtin-overrides.json'],
  ['skills-state.json'],
  ['agentbox-context-prefs.json'],
  ['workspaces.json'],
  ['session-settings.json'],
  ['cli-policy.json'],
  ['agentbox-schema.json'],
];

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

export function cliPolicyPath(dataRoot) {
  return join(dataRoot, 'cli-policy.json');
}

export async function readCliPolicy(dataRoot) {
  const raw = await readJsonSafe(cliPolicyPath(dataRoot), {});
  return {
    agyAutoUpdateDisabled: raw?.agyAutoUpdateDisabled === true,
    updatedAt: typeof raw?.updatedAt === 'number' ? raw.updatedAt : 0,
  };
}

export function applyCliPolicyToProcessEnv(policy) {
  if (policy?.agyAutoUpdateDisabled) {
    process.env.AGY_CLI_DISABLE_AUTO_UPDATE = '1';
  } else {
    delete process.env.AGY_CLI_DISABLE_AUTO_UPDATE;
  }
}

export async function writeCliPolicy(dataRoot, patch) {
  const current = await readCliPolicy(dataRoot);
  const next = {
    ...current,
    ...(typeof patch?.agyAutoUpdateDisabled === 'boolean'
      ? { agyAutoUpdateDisabled: patch.agyAutoUpdateDisabled }
      : {}),
    updatedAt: Date.now(),
  };
  await writeJsonAtomic(cliPolicyPath(dataRoot), next, { mode: 0o600 });
  applyCliPolicyToProcessEnv(next);
  return next;
}

async function createPreMigrationBackup(dataRoot, fromVersion, toVersion) {
  const backupRoot = join(dataRoot, 'migrations-backup');
  const stamp = new Date().toISOString().replace(/[:.]/g, '-');
  const dir = join(backupRoot, `v${fromVersion}-to-v${toVersion}-${stamp}`);
  let copied = 0;
  for (const rel of PROTECTED_FILES) {
    const src = join(dataRoot, ...rel);
    if (!existsSync(src)) continue;
    const dst = join(dir, ...rel);
    await mkdir(backupRoot, { recursive: true, mode: 0o700 });
    await chmod(backupRoot, 0o700);
    await mkdir(dirname(dst), { recursive: true, mode: 0o700 });
    await chmod(dir, 0o700);
    await copyFile(src, dst);
    await chmod(dst, 0o600);
    copied += 1;
  }
  if (copied > 0) {
    // 最多保留最近 5 份自动迁移快照，避免占用过多空间
    try {
      const entries = (await readdir(backupRoot)).sort();
      while (entries.length > 5) {
        const oldest = entries.shift();
        if (oldest) await rm(join(backupRoot, oldest), { recursive: true, force: true });
      }
    } catch { /* ignore */ }
  }
  return copied;
}

/** Smoothly upgrade untouched legacy phone session limits (10 min / 2 live -> 120 min / 4 live). */
async function migrateLegacySessionSettings(dataRoot, logger) {
  const filePath = join(dataRoot, 'session-settings.json');
  if (!existsSync(filePath)) return;
  const current = await readJsonSafe(filePath, null);
  if (!current || typeof current !== 'object') return;
  if (current.idleMinutes !== 10 || current.maxLive !== 2) return;
  await writeJsonAtomic(filePath, { ...current, idleMinutes: 120, maxLive: 4 }, { mode: 0o600 });
  logger?.info?.('agentbox: upgraded legacy session-settings.json defaults (10m/2 -> 120m/4)');
}

/**
 * 在 agent-host 启动时执行的幂等非破坏性迁移守卫：
 * 1. 记录当前数据目录的 schemaVersion 与演进历史；
 * 2. 若检测到版本升级，先自动备份全部 AgentBox 核心配置元数据再执行迁移；
 * 3. 加载并生效 cli-policy.json（例如 AGY_CLI_DISABLE_AUTO_UPDATE 锁版开关）。
 */
export async function runAgentBoxMigrations(dataRoot, { appVersion = 'unknown', logger } = {}) {
  await mkdir(dataRoot, { recursive: true });
  const schemaPath = join(dataRoot, 'agentbox-schema.json');
  const state = await readJsonSafe(schemaPath, null);
  const prevVersion = typeof state?.schemaVersion === 'number' ? state.schemaVersion : 0;

  if (prevVersion < AGENTBOX_SCHEMA_VERSION) {
    // Back up existing protected files even when schemaVersion is absent (prevVersion === 0).
    const backedUp = await createPreMigrationBackup(dataRoot, prevVersion, AGENTBOX_SCHEMA_VERSION).catch(() => 0);
    if (prevVersion < 3) {
      // Do not swallow migration errors: schemaVersion must only advance after migrations succeed.
      await migrateLegacySessionSettings(dataRoot, logger);
    }
    const history = Array.isArray(state?.history) ? state.history.slice(-19) : [];
    history.push({
      from: prevVersion,
      to: AGENTBOX_SCHEMA_VERSION,
      appVersion,
      backedUp,
      at: Date.now(),
    });
    await writeJsonAtomic(schemaPath, {
      schemaVersion: AGENTBOX_SCHEMA_VERSION,
      appVersion,
      updatedAt: Date.now(),
      history,
    }, { mode: 0o600 });
    logger?.info?.(`agentbox: schema migrated v${prevVersion} -> v${AGENTBOX_SCHEMA_VERSION} (backed up ${backedUp} files)`);
  }

  const policy = await readCliPolicy(dataRoot);
  applyCliPolicyToProcessEnv(policy);
  return { schemaVersion: AGENTBOX_SCHEMA_VERSION, policy };
}
