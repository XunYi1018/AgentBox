// AgentBox 扩展运维与增强能力路由（与上游 dsh-Go 解耦的独立模块）
// 路由前缀：/dsh-go/v1/ecosystem/*
// 包含 5 大后端能力（第 5 项宿主审计与高危拦截位于原生 C hostbridge + Kotlin 隔离边界）：
//   1. 便携配置快照导出/导入（跨设备漫游，支持敏感凭据脱敏或 AES-256-GCM 口令加密）
//   2. 容器进程级 RSS/CPU 实时看板 + 一键休眠空闲 Agent 释放内存
//   3. 按需托管 Antigravity 云端 Remote Control 隧道（含 Root 模式 oom_score_adj 加固）
//   4. MCP 一键健康探活与延迟/工具数实时体检（HTTP/SSE + Stdio + mi-browser CDP 专项诊断）
//   6. 内置 CLI 统一版本与更新中心（agy / mcode / dsh / pi + agy 锁版与 .old 回滚）
import { execFile, spawn } from 'node:child_process';
import { createCipheriv, createDecipheriv, randomBytes, randomUUID, scryptSync } from 'node:crypto';
import { existsSync } from 'node:fs';
import { chmod, copyFile, lstat, mkdir, open, readdir, readFile, realpath, rename, rm, stat, writeFile } from 'node:fs/promises';
import { homedir } from 'node:os';
import { basename, delimiter, dirname, isAbsolute, join, posix, relative, resolve } from 'node:path';
import { promisify } from 'node:util';
import { agyRelease, checkAgentUpdate, installAgent } from './agents/agent-install.js';
import { readCliPolicy, writeCliPolicy } from './agentbox-migrations.js';
import { getAgentContextConfig, updateAgentContextConfig } from './agentbox-context.js';
import {
  discoverBuiltinAndPluginMcps,
  ECOSYSTEM_PREFIX,
  loadUserMcpServers,
  syncMcpToNativeAgents,
} from './ecosystem.js';

const execFileAsync = promisify(execFile);
const UNSAFE_KEYS = new Set(['__proto__', 'constructor', 'prototype']);
const MAX_RC_LOG_BYTES = 2 * 1024 * 1024;
const MAX_PROBE_BYTES = 256 * 1024;

function httpError(status, code, message) {
  const err = new Error(message);
  err.status = status;
  err.code = code;
  return err;
}

function home() {
  return process.env.HOME || homedir();
}

async function readJsonSafe(filePath, fallback) {
  try {
    return JSON.parse(await readFile(filePath, 'utf8'));
  } catch {
    return fallback;
  }
}

async function writeFileAtomic(filePath, content, { mode = 0o600 } = {}) {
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

// ============================================================================
// 1. 便携配置快照导出 / 导入（支持脱敏 & AES-256-GCM 口令加密）
// ============================================================================

const PORTABLE_SINGLE_FILES = [
  'GEMINI.md',
  'AGENTS.md',
  '.gemini/config/config.json',
  '.gemini/config/mcp_config.json',
  '.dsh-go/agents/mcp-servers.json',
  '.dsh-go/agents/mcp-builtin-overrides.json',
  '.dsh-go/agents/skills-state.json',
  '.dsh-go/agents/cli-policy.json',
  '.dsh-go/agents/agentbox-context-prefs.json',
  '.pi/agent/settings.json',
  '.pi/agent/models.json',
  '.pi/agent/mcp.json',
  '.dsh/profiles/acp/cordis.patch.yml',
];

const PORTABLE_SINGLE_FILES_SET = new Set(PORTABLE_SINGLE_FILES);

const PORTABLE_DIRS = [
  '.gemini/config/skills',
  '.agents/skills',
  '.dsh/skills',
  '.minimax/skills',
  '.pi/agent/skills',
];

const SECRET_KEY_RE = /(authorization|api[_-]?key|token|secret|password|passwd|credential|cookie|bearer|private[_-]?key)/i;
const SECRET_VAL_RE = /^(Bearer\s+\S+|sk-[A-Za-z0-9_-]{12,}|tvly-[A-Za-z0-9_-]{12,}|gh[pou]_[A-Za-z0-9]{16,}|AIza[0-9A-Za-z_-]{20,})$/i;
const REDACTED = '[REDACTED]';

function sanitizeJsonValue(value, keyHint = '') {
  if (typeof value === 'string') {
    if (SECRET_KEY_RE.test(keyHint) || SECRET_VAL_RE.test(value.trim())) {
      return value.trim() ? REDACTED : '';
    }
    return value;
  }
  if (Array.isArray(value)) return value.map(item => sanitizeJsonValue(item, keyHint));
  if (value && typeof value === 'object') {
    const out = {};
    for (const [k, v] of Object.entries(value)) {
      if (UNSAFE_KEYS.has(k)) continue;
      out[k] = sanitizeJsonValue(v, k);
    }
    return out;
  }
  return value;
}

function sanitizeFileContent(relPath, content) {
  if (relPath.endsWith('.json')) {
    try {
      const parsed = JSON.parse(content);
      return `${JSON.stringify(sanitizeJsonValue(parsed), null, 2)}\n`;
    } catch { /* fall through to regex */ }
  }
  return content
    .replace(/(Bearer\s+)[A-Za-z0-9._~+/=-]{12,}/gi, `$1${REDACTED}`)
    .replace(/\b(sk-[A-Za-z0-9_-]{12,}|tvly-[A-Za-z0-9_-]{12,}|gh[pou]_[A-Za-z0-9]{16,}|AIza[0-9A-Za-z_-]{20,})\b/g, REDACTED);
}

/** 合并导入 JSON 时，若新值为 [REDACTED] 且本地原本已有真实密钥，自动保留本地原值避免把密钥冲掉。 */
function preserveExistingSecrets(existing, incoming) {
  if (incoming === REDACTED && typeof existing === 'string' && existing && existing !== REDACTED) {
    return existing;
  }
  if (incoming && typeof incoming === 'object' && !Array.isArray(incoming) &&
      existing && typeof existing === 'object' && !Array.isArray(existing)) {
    const out = { ...incoming };
    for (const [k, v] of Object.entries(incoming)) {
      if (UNSAFE_KEYS.has(k)) continue;
      if (Object.hasOwn(existing, k)) {
        out[k] = preserveExistingSecrets(existing[k], v);
      }
    }
    return out;
  }
  return incoming;
}

async function collectPortableDirFiles(homeDir, relDir, outFiles, { maxBytes = 256 * 1024, maxCount = 200 } = {}) {
  const absDir = join(homeDir, relDir);
  if (!existsSync(absDir)) return;
  async function walk(curAbs) {
    if (outFiles.length >= maxCount) return;
    let entries;
    try {
      entries = await readdir(curAbs, { withFileTypes: true });
    } catch {
      return;
    }
    for (const ent of entries) {
      if (outFiles.length >= maxCount) break;
      if (ent.name === '.git' || ent.name === 'node_modules' || ent.name === '__pycache__') continue;
      const full = join(curAbs, ent.name);
      if (ent.isDirectory()) {
        await walk(full);
      } else if (ent.isFile()) {
        try {
          const st = await stat(full);
          if (st.size > maxBytes) continue;
          const buf = await readFile(full);
          // 跳过二进制文件（含 NUL 字节）
          if (buf.includes(0)) continue;
          const rel = relative(homeDir, full).replace(/\\/g, '/');
          outFiles.push({ path: rel, content: buf.toString('utf8') });
        } catch { /* skip unreadable */ }
      }
    }
  }
  await walk(absDir);
}

function isSafeRelativeHomePath(rel) {
  if (typeof rel !== 'string' || !rel || rel.includes('\0') || rel.includes('\\') || isAbsolute(rel)) return false;
  const parts = rel.split('/');
  if (parts.some(p => !p || p === '.' || p === '..')) return false;
  if (posix.normalize(rel) !== rel) return false;
  return true;
}

function isAllowedPortableRelPath(rel) {
  if (!isSafeRelativeHomePath(rel)) return false;
  if (PORTABLE_SINGLE_FILES_SET.has(rel)) return true;
  return PORTABLE_DIRS.some(dir => rel.startsWith(`${dir}/`));
}

function isStrictlyContained(targetPath, rootPath) {
  const prefix = rootPath === '/' ? '/' : `${rootPath}/`;
  return targetPath.startsWith(prefix);
}

/** Reject symlinks anywhere along `rel` and confirm deepest existing ancestor resolves inside `realHome`. */
async function resolveSafePortableTarget(homeDir, realHome, rel) {
  if (!isAllowedPortableRelPath(rel)) return null;
  const parts = rel.split('/');
  let cur = homeDir;
  let deepestExisting = realHome;
  let missingSeen = false;
  for (const part of parts) {
    cur = join(cur, part);
    if (missingSeen) continue;
    try {
      const lst = await lstat(cur);
      if (lst.isSymbolicLink()) return null;
      deepestExisting = await realpath(cur);
    } catch (err) {
      if (err?.code === 'ENOENT') {
        missingSeen = true;
      } else {
        return null;
      }
    }
  }
  if (deepestExisting !== realHome && !isStrictlyContained(deepestExisting, realHome)) {
    return null;
  }
  const dst = resolve(homeDir, rel);
  if (!isStrictlyContained(dst, resolve(homeDir))) return null;
  return dst;
}

async function resolveExportTargetPath(dataRoot, rawDestPath, fallbackFilename) {
  const allowedRoots = ['/sdcard/Download/AgentBox', resolve(dataRoot, 'exports')];
  const raw = String(rawDestPath ?? '').trim();

  const pickDefaultRoot = async () => {
    const sdcardDir = allowedRoots[0];
    try {
      await mkdir(sdcardDir, { recursive: true });
      const probe = join(sdcardDir, `.write-test-${randomUUID()}`);
      await writeFile(probe, 'ok', { mode: 0o600 });
      await rm(probe, { force: true });
      return sdcardDir;
    } catch {
      const fallback = allowedRoots[1];
      await mkdir(fallback, { recursive: true, mode: 0o700 });
      await chmod(fallback, 0o700).catch(() => {});
      return fallback;
    }
  };

  if (!raw) {
    return join(await pickDefaultRoot(), fallbackFilename);
  }
  if (raw.includes('\0') || raw.includes('\\')) {
    throw httpError(400, 'bad-request', '导出路径包含非法字符');
  }
  const segments = raw.split('/');
  if (segments.some(seg => seg === '..')) {
    throw httpError(400, 'bad-request', '导出路径不允许包含 ..');
  }
  if (!isAbsolute(raw)) {
    const name = basename(raw);
    if (!name || name === '.' || name === '..' || name !== raw) {
      throw httpError(400, 'bad-request', '相对导出路径仅允许安全文件名');
    }
    return join(await pickDefaultRoot(), name);
  }

  const resolvedTarget = resolve(raw);
  const matchedRoot = allowedRoots.find(root => isStrictlyContained(resolvedTarget, root));
  if (!matchedRoot) {
    throw httpError(400, 'bad-request', '导出路径仅允许位于 /sdcard/Download/AgentBox 或应用 exports 目录内');
  }

  await mkdir(matchedRoot, { recursive: true, mode: matchedRoot === allowedRoots[1] ? 0o700 : 0o755 }).catch(() => {});
  if (existsSync(matchedRoot)) {
    const realRoot = await realpath(matchedRoot);
    const rel = relative(matchedRoot, resolvedTarget).replace(/\\/g, '/');
    let cur = matchedRoot;
    let deepestExisting = realRoot;
    let missingSeen = false;
    for (const part of rel.split('/')) {
      cur = join(cur, part);
      if (missingSeen) continue;
      try {
        const lst = await lstat(cur);
        if (lst.isSymbolicLink()) {
          throw httpError(400, 'bad-request', '导出路径不允许包含符号链接');
        }
        deepestExisting = await realpath(cur);
      } catch (err) {
        if (err?.status === 400) throw err;
        if (err?.code === 'ENOENT') missingSeen = true;
        else throw httpError(400, 'bad-request', '导出路径不可访问');
      }
    }
    if (deepestExisting !== realRoot && !isStrictlyContained(deepestExisting, realRoot)) {
      throw httpError(400, 'bad-request', '导出路径超出允许目录');
    }
  }
  return resolvedTarget;
}

function encryptProfileEnvelope(plainObj, passphrase) {
  const salt = randomBytes(16);
  const iv = randomBytes(12);
  const key = scryptSync(passphrase, salt, 32, { N: 16384, r: 8, p: 1 });
  const cipher = createCipheriv('aes-256-gcm', key, iv);
  const plaintext = Buffer.from(JSON.stringify(plainObj), 'utf8');
  const encrypted = Buffer.concat([cipher.update(plaintext), cipher.final()]);
  const authTag = cipher.getAuthTag();
  return {
    format: 'agentbox-profile',
    version: 1,
    encrypted: true,
    kdf: 'scrypt',
    cipher: 'aes-256-gcm',
    exportedAt: plainObj.exportedAt,
    fileCount: Object.keys(plainObj.files ?? {}).length,
    salt: salt.toString('base64'),
    iv: iv.toString('base64'),
    authTag: authTag.toString('base64'),
    ciphertext: encrypted.toString('base64'),
  };
}

function decryptProfileEnvelope(envelope, passphrase) {
  if (!passphrase) throw httpError(400, 'bad-request', '该配置文件已加密，请输入导出时设置的解密口令');
  const salt = Buffer.from(String(envelope.salt ?? ''), 'base64');
  const iv = Buffer.from(String(envelope.iv ?? ''), 'base64');
  const authTag = Buffer.from(String(envelope.authTag ?? ''), 'base64');
  const ciphertext = Buffer.from(String(envelope.ciphertext ?? ''), 'base64');
  if (salt.length !== 16 || iv.length !== 12 || authTag.length !== 16) {
    throw httpError(400, 'bad-request', '加密快照参数无效或已损坏');
  }
  const key = scryptSync(passphrase, salt, 32, { N: 16384, r: 8, p: 1 });
  try {
    const decipher = createDecipheriv('aes-256-gcm', key, iv, { authTagLength: 16 });
    decipher.setAuthTag(authTag);
    const plain = Buffer.concat([decipher.update(ciphertext), decipher.final()]).toString('utf8');
    return JSON.parse(plain);
  } catch {
    throw new Error('口令错误或加密快照已损坏，无法解密');
  }
}

async function exportPortableProfile(dataRoot, { sanitize = true, passphrase = '', destPath = '' } = {}) {
  const h = home();
  const files = {};
  const collected = [];

  for (const rel of PORTABLE_SINGLE_FILES) {
    const abs = join(h, rel);
    if (!existsSync(abs)) continue;
    try {
      const lst = await lstat(abs);
      if (lst.isSymbolicLink() || !lst.isFile() || lst.size > 512 * 1024) continue;
      collected.push({ path: rel, content: await readFile(abs, 'utf8') });
    } catch { /* skip */ }
  }
  for (const dirRel of PORTABLE_DIRS) {
    await collectPortableDirFiles(h, dirRel, collected);
  }

  const cleanPass = typeof passphrase === 'string' ? passphrase.trim() : '';
  if (cleanPass && cleanPass.length < 4) {
    throw httpError(400, 'bad-request', '加密口令至少需要 4 位字符');
  }
  // 无口令导出时默认脱敏；加密导出时按用户 sanitize 参数决定是否同时脱敏
  const effectiveSanitize = cleanPass ? sanitize === true : sanitize !== false;

  for (const item of collected) {
    files[item.path] = effectiveSanitize ? sanitizeFileContent(item.path, item.content) : item.content;
  }

  const plainPayload = {
    format: 'agentbox-profile',
    version: 1,
    encrypted: false,
    sanitized: effectiveSanitize,
    exportedAt: new Date().toISOString(),
    files,
  };
  const outputObj = cleanPass ? encryptProfileEnvelope(plainPayload, cleanPass) : plainPayload;
  const serialized = `${JSON.stringify(outputObj, null, 2)}\n`;

  const stamp = new Date().toISOString().replace(/[-:]/g, '').replace(/\..+$/, '').replace('T', '-');
  const tag = cleanPass ? 'encrypted' : (effectiveSanitize ? 'sanitized' : 'full');
  const targetPath = await resolveExportTargetPath(dataRoot, destPath, `agentbox-profile-${stamp}-${tag}.json`);

  await writeFileAtomic(targetPath, serialized, { mode: 0o600 });
  return {
    ok: true,
    path: targetPath,
    bytes: Buffer.byteLength(serialized, 'utf8'),
    fileCount: Object.keys(files).length,
    encrypted: Boolean(cleanPass),
    sanitized: effectiveSanitize,
  };
}

async function importPortableProfile(dataRoot, { path = '', passphrase = '' } = {}) {
  const srcPath = String(path ?? '').trim();
  if (!srcPath || !existsSync(srcPath)) {
    throw new Error('找不到指定的配置快照文件');
  }
  const raw = JSON.parse(await readFile(srcPath, 'utf8'));
  if (!raw || raw.format !== 'agentbox-profile') {
    throw new Error('文件格式无效：不是 AgentBox 便携配置快照');
  }
  const payload = raw.encrypted ? decryptProfileEnvelope(raw, String(passphrase ?? '').trim()) : raw;
  const files = payload?.files;
  if (!files || typeof files !== 'object' || Array.isArray(files)) {
    throw new Error('快照中不包含有效配置内容');
  }

  const h = home();
  const realHome = await realpath(h);
  const stamp = new Date().toISOString().replace(/[:.]/g, '-');
  const backupRoot = join(dataRoot, 'pre-import-backups');
  const backupDir = join(backupRoot, stamp);
  let restoredCount = 0;
  let backedUpCount = 0;

  for (const [rel, incomingText] of Object.entries(files)) {
    if (typeof incomingText !== 'string') continue;
    const dst = await resolveSafePortableTarget(h, realHome, rel);
    if (!dst) continue;

    let finalText = incomingText;
    if (existsSync(dst)) {
      const bakPath = join(backupDir, rel);
      await mkdir(backupRoot, { recursive: true, mode: 0o700 });
      await chmod(backupRoot, 0o700);
      await mkdir(dirname(bakPath), { recursive: true, mode: 0o700 });
      await chmod(backupDir, 0o700);
      try {
        await copyFile(dst, bakPath);
        await chmod(bakPath, 0o600);
        backedUpCount += 1;
      } catch { /* ignore backup error */ }
      if (rel.endsWith('.json')) {
        try {
          const oldJson = JSON.parse(await readFile(dst, 'utf8'));
          const newJson = JSON.parse(incomingText);
          finalText = `${JSON.stringify(preserveExistingSecrets(oldJson, newJson), null, 2)}\n`;
        } catch { /* write raw text */ }
      }
    }
    await writeFileAtomic(dst, finalText, { mode: 0o600 });
    restoredCount += 1;
  }

  // 重新生效 CLI 锁版策略并同步 MCP 至各 Agent 原生配置
  const policy = await readCliPolicy(dataRoot);
  if (policy.agyAutoUpdateDisabled) process.env.AGY_CLI_DISABLE_AUTO_UPDATE = '1';
  else delete process.env.AGY_CLI_DISABLE_AUTO_UPDATE;

  let synced = [];
  try {
    const mcpMap = await loadUserMcpServers(dataRoot);
    synced = await syncMcpToNativeAgents(mcpMap);
  } catch { /* ignore */ }

  return {
    ok: true,
    restoredCount,
    backedUpCount,
    backupDir: backedUpCount > 0 ? backupDir : '',
    synced,
  };
}

// ============================================================================
// 2. 容器进程级 RSS/CPU 实时看板 + 一键休眠空闲 Agent
// ============================================================================

function classifyProcess(pid, name, cmdline) {
  if (pid === process.pid) return { category: 'host', label: 'AgentBox 引擎 (agent-host)' };
  const lc = `${name} ${cmdline}`.toLowerCase();
  if (/dsh-go-agents\.js|agent-host/i.test(lc)) {
    return { category: 'host', label: 'AgentBox 引擎 (agent-host)' };
  }
  if (lc.includes('--remote-control') || lc.includes('remote-control')) {
    return { category: 'remote', label: 'Antigravity Remote Control' };
  }
  if (/\bagy\b|\bantigravity\b/.test(lc)) return { category: 'agent', label: 'Antigravity CLI' };
  if (/\bmcode\b|minimax/.test(lc)) return { category: 'agent', label: 'MiniMax Code' };
  if (/\bdsh\b|deepseek/.test(lc)) return { category: 'agent', label: 'DeepSeek Harness' };
  if (/\bpi-acp\b|pi-coding-agent|(?:^|\/)pi(?:\s|$)/.test(lc)) return { category: 'agent', label: 'Pi Agent' };
  if (/\bclaude\b/.test(lc)) return { category: 'agent', label: 'Claude Code' };
  if (/\bcodex\b/.test(lc)) return { category: 'agent', label: 'Codex' };
  if (/mcp|mem-mcp-bridge|mi-browser/.test(lc)) return { category: 'mcp', label: 'MCP 服务进程' };
  if (/pty-helper|\/bin\/bash|\/bin\/sh/.test(lc)) return { category: 'terminal', label: '容器终端 / Shell' };
  if (/node|python/.test(lc)) return { category: 'runtime', label: name || '运行时进程' };
  return { category: 'other', label: name || '进程' };
}

function isContainerOwnedProcess(cmdline, name) {
  const s = `${name} ${cmdline}`;
  return /agent-host|dsh-go-agents|\/opt\/node|\/usr\/local\/bin\/|\/root\/|pty-helper|\bagy\b|\bmcode\b|\bdsh\b|\bpi-acp\b|\bclaude\b|\bcodex\b|mcp|bash|\/bin\/sh|python3/.test(s);
}

function redactCmdline(cmdline) {
  if (!cmdline) return '';
  return String(cmdline)
    .replace(/(--?(?:token|api[-_]?key|secret|password|passwd|auth(?:orization)?|bearer|cookie|access[-_]?token))=([^\s]+)/gi, `$1=${REDACTED}`)
    .replace(/(--?(?:token|api[-_]?key|secret|password|passwd|auth(?:orization)?|bearer|cookie|access[-_]?token))\s+([^\s-][^\s]*)/gi, `$1 ${REDACTED}`)
    .replace(/(Authorization:\s*(?:Bearer\s+)?)[^\s]+/gi, `$1${REDACTED}`)
    .replace(/(Bearer\s+)[A-Za-z0-9._~+/=-]+/gi, `$1${REDACTED}`)
    .replace(/\b([A-Za-z_][A-Za-z0-9_]*(?:TOKEN|API_KEY|SECRET|PASSWORD|PASSWD|COOKIE|CREDENTIAL)[A-Za-z0-9_]*)=([^\s]+)/gi, `$1=${REDACTED}`)
    .replace(/\b(sk-[A-Za-z0-9_-]{12,}|tvly-[A-Za-z0-9_-]{12,}|gh[pou]_[A-Za-z0-9]{16,}|AIza[0-9A-Za-z_-]{20,})\b/g, REDACTED);
}

async function listContainerProcesses(hub) {
  const myUid = typeof process.getuid === 'function' ? process.getuid() : -1;
  let uptimeSec = 0;
  try {
    uptimeSec = Number((await readFile('/proc/uptime', 'utf8')).split(/\s+/)[0]) || 0;
  } catch { /* ignore */ }

  let entries = [];
  try {
    entries = await readdir('/proc');
  } catch { /* ignore */ }

  const processes = [];
  for (const ent of entries) {
    if (!/^\d+$/.test(ent)) continue;
    const pid = Number(ent);
    try {
      const statusText = await readFile(`/proc/${pid}/status`, 'utf8');
      const uidLine = statusText.match(/^Uid:\s*(\d+)/m);
      if (myUid >= 0 && uidLine && Number(uidLine[1]) !== myUid) continue;
      const rssMatch = statusText.match(/^VmRSS:\s*(\d+)\s*kB/m);
      const rssKb = rssMatch ? Number(rssMatch[1]) : 0;
      if (rssKb <= 0 && pid !== process.pid) continue;
      const nameMatch = statusText.match(/^Name:\s*(.+)$/m);
      const name = nameMatch ? nameMatch[1].trim() : '';
      const threadsMatch = statusText.match(/^Threads:\s*(\d+)/m);
      const threads = threadsMatch ? Number(threadsMatch[1]) : 1;

      let cmdline = '';
      try {
        cmdline = (await readFile(`/proc/${pid}/cmdline`)).toString('utf8').replace(/\0+/g, ' ').trim();
      } catch { /* ignore */ }
      if (pid !== process.pid && !isContainerOwnedProcess(cmdline, name)) continue;

      let cpuSec = 0;
      let ageSec = 0;
      try {
        const statText = await readFile(`/proc/${pid}/stat`, 'utf8');
        const rp = statText.lastIndexOf(')');
        if (rp > 0) {
          const fields = statText.slice(rp + 2).split(' ');
          // fields[11]=utime, fields[12]=stime, fields[19]=starttime (in clock ticks, usually 100 Hz)
          const utime = Number(fields[11]) || 0;
          const stime = Number(fields[12]) || 0;
          const startTicks = Number(fields[19]) || 0;
          cpuSec = Math.round(((utime + stime) / 100) * 10) / 10;
          if (uptimeSec > 0 && startTicks > 0) {
            ageSec = Math.max(0, Math.round(uptimeSec - startTicks / 100));
          }
        }
      } catch { /* ignore */ }

      const { category, label } = classifyProcess(pid, name, cmdline);
      processes.push({
        pid,
        name,
        label,
        category,
        killable: pid !== process.pid,
        rssMb: Math.round((rssKb / 1024) * 10) / 10,
        threads,
        cpuSec,
        ageSec,
        cmdline: redactCmdline(cmdline).slice(0, 220),
      });
    } catch { /* process exited */ }
  }

  processes.sort((a, b) => b.rssMb - a.rssMb);
  const live = hub?.liveSessions?.() ?? [];
  const idleSessions = live.filter(s => s.status === 'idle');
  const activeSessions = live.filter(s => s.status !== 'idle');
  const totalRssMb = Math.round(processes.reduce((sum, p) => sum + p.rssMb, 0) * 10) / 10;
  const hostRssMb = Math.round(processes.filter(p => p.category === 'host').reduce((s, p) => s + p.rssMb, 0) * 10) / 10;
  const agentsRssMb = Math.round(processes.filter(p => p.category === 'agent' || p.category === 'mcp').reduce((s, p) => s + p.rssMb, 0) * 10) / 10;

  return {
    totalRssMb,
    hostRssMb,
    agentsRssMb,
    processCount: processes.length,
    liveSessions: live.map(s => ({
      key: s.key,
      backendId: s.backendId,
      status: s.status,
      clients: s.clients,
      lastActive: s.lastActive,
    })),
    idleSessionCount: idleSessions.length,
    activeSessionCount: activeSessions.length,
    processes,
  };
}

async function sleepIdleAgents(hub) {
  const before = await listContainerProcesses(hub);
  const idle = (hub?.liveSessions?.() ?? []).filter(s => s.status === 'idle');
  let closedSessions = 0;
  for (const s of idle) {
    try {
      await hub.close(s.key, { park: true });
      closedSessions += 1;
    } catch { /* ignore */ }
  }
  await new Promise(r => setTimeout(r, 350));
  const after = await listContainerProcesses(hub);
  const freedMb = Math.max(0, Math.round((before.totalRssMb - after.totalRssMb) * 10) / 10);
  return {
    ok: true,
    closedSessions,
    beforeRssMb: before.totalRssMb,
    afterRssMb: after.totalRssMb,
    freedMb,
    snapshot: after,
  };
}

async function killContainerTarget(hub, remoteControl, { pid = 0, sessionKey = '', force = false } = {}) {
  const before = await listContainerProcesses(hub);
  const cleanKey = String(sessionKey ?? '').trim();
  const targetPid = Number(pid) || 0;

  if (cleanKey) {
    const live = (hub?.liveSessions?.() ?? []).find(s => s.key === cleanKey);
    if (!live) {
      throw new Error('该 Agent 会话已结束或不存在');
    }
    await hub.close(cleanKey, { park: true });
    await new Promise(r => setTimeout(r, 350));
    const after = await listContainerProcesses(hub);
    const freedMb = Math.max(0, Math.round((before.totalRssMb - after.totalRssMb) * 10) / 10);
    return {
      ok: true,
      kind: 'session',
      target: cleanKey,
      beforeRssMb: before.totalRssMb,
      afterRssMb: after.totalRssMb,
      freedMb,
      snapshot: after,
    };
  }

  if (!Number.isInteger(targetPid) || targetPid <= 1) {
    throw new Error('无效的进程 PID');
  }
  if (targetPid === process.pid) {
    throw new Error('不能单独终止 agent-host 引擎主进程，如需停机请使用引擎总开关');
  }

  // 安全校验：必须属于当前容器 UID 且为容器托管进程
  const matched = before.processes.find(p => p.pid === targetPid);
  if (!matched) {
    throw new Error(`未找到可管理的容器进程 (PID ${targetPid})，可能已退出`);
  }

  // 若目标进程是托管中的 Remote Control，走优雅停机清理状态文件
  const rcSt = await remoteControl?.status?.().catch(() => null);
  if (rcSt?.running && rcSt.pid === targetPid) {
    await remoteControl.stop();
  } else {
    const sig = force ? 'SIGKILL' : 'SIGTERM';
    try { process.kill(targetPid, sig); } catch (err) {
      if (err?.code !== 'ESRCH') throw new Error(`终止进程失败：${err?.message || err}`);
    }
    // 等待最多 1.2s，若未退出则自动升级 SIGKILL 确保释放内存
    let alive = true;
    for (let i = 0; i < 8; i++) {
      await new Promise(r => setTimeout(r, 150));
      try {
        process.kill(targetPid, 0);
      } catch {
        alive = false;
        break;
      }
    }
    if (alive) {
      try { process.kill(targetPid, 'SIGKILL'); } catch { /* ignore */ }
      await new Promise(r => setTimeout(r, 200));
    }
  }

  const after = await listContainerProcesses(hub);
  const freedMb = Math.max(0, Math.round((before.totalRssMb - after.totalRssMb) * 10) / 10);
  return {
    ok: true,
    kind: 'process',
    pid: targetPid,
    label: matched.label,
    beforeRssMb: before.totalRssMb,
    afterRssMb: after.totalRssMb,
    freedMb,
    snapshot: after,
  };
}

// ============================================================================
// 3. 按需托管 Antigravity 云端 Remote Control 隧道
// ============================================================================

const REMOTE_WEB_URL = 'https://antigravity.google.com';

function createRemoteControlManager(dataRoot, getEnv) {
  let child = null;
  let managedPid = 0;
  let startedAt = 0;
  let oomProtected = false;
  let dangerouslySkip = false;

  const statePath = join(dataRoot, 'remote-control.json');
  // 日志存于 AgentBox 自身数据目录，对 ~/.gemini/antigravity-cli/ 保持严格零写入。
  const logFile = join(dataRoot, 'agy-remote-control.log');

  async function isPidRemoteControl(pid) {
    if (!pid || pid <= 1) return false;
    try {
      const cmd = (await readFile(`/proc/${pid}/cmdline`)).toString('utf8').replace(/\0+/g, ' ');
      return cmd.includes('agy') && cmd.includes('remote-control');
    } catch {
      return false;
    }
  }

  async function readPidRssMb(pid) {
    if (!pid || pid <= 1) return 0;
    try {
      const st = await readFile(`/proc/${pid}/status`, 'utf8');
      const m = st.match(/^VmRSS:\s*(\d+)\s*kB/m);
      return m ? Math.round((Number(m[1]) / 1024) * 10) / 10 : 0;
    } catch {
      return 0;
    }
  }

  async function resolveLivePid() {
    if (child && child.exitCode === null && child.pid && await isPidRemoteControl(child.pid)) {
      return child.pid;
    }
    if (managedPid && await isPidRemoteControl(managedPid)) return managedPid;
    const saved = await readJsonSafe(statePath, null);
    if (saved?.pid && await isPidRemoteControl(saved.pid)) {
      managedPid = saved.pid;
      startedAt = saved.startedAt || startedAt;
      oomProtected = Boolean(saved.oomProtected);
      dangerouslySkip = saved.dangerouslySkip === true;
      return managedPid;
    }
    managedPid = 0;
    return 0;
  }

  async function parseLogStatus() {
    if (!existsSync(logFile)) {
      return {
        connectionState: 'idle',
        authEmail: '',
        instanceId: '',
        localAddress: '',
        lastEvent: '',
        lastLine: '',
        tail: [],
      };
    }
    let fh;
    try {
      fh = await open(logFile, 'r');
      const st = await fh.stat();
      // 最多读取尾部 256 KB，避免长日志整文件读入内存 OOM
      const readLen = Math.min(st.size, 262144);
      const pos = Math.max(0, st.size - readLen);
      const slice = Buffer.alloc(readLen);
      if (readLen > 0) await fh.read(slice, 0, readLen, pos);
      const allLines = slice.toString('utf8').split(/\r?\n/).filter(Boolean);
      let startIdx = 0;
      for (let i = allLines.length - 1; i >= 0; i--) {
        if (allLines[i].includes('[agentbox] starting agy remote-control') ||
            allLines[i].includes('Starting language server process with pid')) {
          startIdx = i;
          break;
        }
      }
      const runLines = allLines.slice(startIdx);
      let connectionState = 'connecting';
      let authEmail = '';
      let instanceId = '';
      let localAddress = '';
      let lastEvent = '';
      const keyLines = [];

      for (const line of runLines) {
        const emailM = line.match(/Headless auth: authenticated as "([^"]+)"/);
        if (emailM) authEmail = emailM[1];
        const instM = line.match(/\[remote-control-([0-9a-f-]+)-v2\]/i);
        if (instM) instanceId = instM[1];
        const addrM = line.match(/Address:\s+(https?:\/\/\S+)/);
        if (addrM) localAddress = addrM[1];
        const portM = line.match(/Language server listening on .*? port at (\d+) for HTTP/);
        if (portM && !localAddress) localAddress = `http://127.0.0.1:${portM[1]}`;

        if (line.includes('Connection status: Connected') ||
            line.includes('session established') ||
            line.includes('ready for remote')) {
          connectionState = 'connected';
          lastEvent = '已连接 jetski-webchannel.googleapis.com:443';
        } else if (line.includes('Starting V2 remote control connection')) {
          connectionState = 'connecting';
          lastEvent = '正在连接 Remote Control V2 隧道…';
        } else if (line.includes('No validated signed-in account') ||
            line.includes('Remote control is not enabled') ||
            /unauthenticated|login required/i.test(line)) {
          connectionState = 'auth-required';
          lastEvent = line.split(']').slice(1).join(']').trim() || '需先登录 Antigravity 账号';
        } else if (line.includes('WebChannel OnClose') ||
            line.includes('Reconnection attempt') ||
            line.includes('Connection ended') ||
            line.includes('Connection status: Disconnected')) {
          connectionState = 'reconnecting';
          lastEvent = line.split(']').slice(1).join(']').trim() || '连接断开，正在重连…';
        } else if (line.includes('Remote control disabled, stopping connection')) {
          connectionState = 'stopped';
          lastEvent = '已停止';
        }

        if (/\[agentbox\]|CLI version:|Address:|Headless auth|RemoteControl|remote-control-|Connection status:|Reconnection|WebChannel|Error|error:|failed/i.test(line) &&
            !/Migration \[MIGRATION_ID_|file_watcher\.go:/.test(line)) {
          keyLines.push(line);
        }
      }

      const displayTail = (keyLines.length > 0 ? keyLines : runLines).slice(-14);
      return {
        connectionState,
        authEmail,
        instanceId,
        localAddress,
        lastEvent,
        lastLine: displayTail.at(-1) ?? '',
        tail: displayTail,
      };
    } catch {
      return {
        connectionState: 'idle',
        authEmail: '',
        instanceId: '',
        localAddress: '',
        lastEvent: '',
        lastLine: '',
        tail: [],
      };
    } finally {
      await fh?.close().catch(() => {});
    }
  }

  function resolveAgyBin(env) {
    const candidates = ['/usr/local/bin/agy', join(home(), '.local', 'bin', 'agy')];
    for (const p of candidates) {
      if (existsSync(p)) return p;
    }
    const pathStr = String(env?.PATH || process.env.PATH || '');
    for (const dir of pathStr.split(delimiter).filter(Boolean)) {
      const p = join(dir, 'agy');
      if (existsSync(p)) return p;
    }
    return null;
  }

  let startInFlight = null;

  async function status() {
    const agyInstalled = Boolean(resolveAgyBin());
    const pid = await resolveLivePid();
    const running = pid > 0;
    const rssMb = running ? await readPidRssMb(pid) : 0;
    const logInfo = running
      ? await parseLogStatus()
      : { connectionState: 'stopped', authEmail: '', instanceId: '', localAddress: '', lastEvent: '', lastLine: '', tail: [] };
    return {
      installed: agyInstalled,
      running,
      pid,
      rssMb,
      startedAt: running ? startedAt : 0,
      oomProtected: running ? oomProtected : false,
      dangerouslySkipPermissions: dangerouslySkip,
      connectionState: running ? logInfo.connectionState : 'stopped',
      authEmail: logInfo.authEmail,
      instanceId: logInfo.instanceId,
      localAddress: logInfo.localAddress,
      lastEvent: logInfo.lastEvent,
      lastLine: logInfo.lastLine,
      tail: logInfo.tail,
      logFile,
      webUrl: REMOTE_WEB_URL,
      rootMode: process.env.AGENTBOX_ROOT_MODE === '1',
    };
  }

  async function startImpl({ dangerouslySkipPermissions = false, addDirs = [], protectOom = true } = {}) {
    const existingPid = await resolveLivePid();
    if (existingPid > 0) return status();

    const env = { ...(await getEnv()), HOME: home() };
    const agyBin = resolveAgyBin(env);
    if (!agyBin) {
      throw new Error('未检测到 Antigravity CLI (agy)，请先在 Agent 页或 CLI 更新中心安装');
    }

    await mkdir(dirname(logFile), { recursive: true, mode: 0o700 });
    const header = `[agentbox] starting agy remote-control at ${new Date().toISOString()}\n`;
    await writeFile(logFile, header, { mode: 0o600 });
    let logBytes = Buffer.byteLength(header, 'utf8');

    const args = ['--remote-control'];
    if (dangerouslySkipPermissions) args.push('--dangerously-skip-permissions');
    for (const d of Array.isArray(addDirs) ? addDirs : []) {
      const clean = String(d ?? '').trim();
      if (clean && existsSync(clean)) args.push('--add-dir', clean);
    }
    args.push('--log-file', logFile, 'server', 'run');

    const policy = await readCliPolicy(dataRoot);
    if (policy.agyAutoUpdateDisabled) env.AGY_CLI_DISABLE_AUTO_UPDATE = '1';

    let proc;
    try {
      proc = spawn(agyBin, args, {
        cwd: home(),
        env,
        stdio: ['ignore', 'pipe', 'pipe'],
        detached: true,
      });
    } catch (err) {
      throw new Error(`启动 Antigravity Remote Control 失败：${err?.message ?? err}`);
    }

    const appendOutput = chunk => {
      const text = Buffer.isBuffer(chunk) ? chunk.toString('utf8') : String(chunk);
      if (!text.trim()) return;
      const chunkBytes = Buffer.byteLength(text, 'utf8');
      if (logBytes + chunkBytes > MAX_RC_LOG_BYTES) return;
      logBytes += chunkBytes;
      void writeFile(logFile, text, { flag: 'a', mode: 0o600 }).catch(() => {});
    };

    const spawnErr = await new Promise(resolveSpawn => {
      let settled = false;
      const onError = err => {
        if (settled) return;
        settled = true;
        proc.off('spawn', onSpawn);
        resolveSpawn(err);
      };
      const onSpawn = () => {
        if (settled) return;
        settled = true;
        proc.off('error', onError);
        resolveSpawn(null);
      };
      proc.once('error', onError);
      proc.once('spawn', onSpawn);
    });
    proc.on('error', err => {
      if (child === proc) {
        child = null;
        managedPid = 0;
      }
      appendOutput(`[agentbox] agy remote-control error: ${err?.message ?? err}\n`);
    });
    proc.on('exit', () => {
      if (child === proc) {
        child = null;
        managedPid = 0;
      }
    });
    if (spawnErr) {
      throw new Error(`启动 Antigravity Remote Control 失败：${spawnErr?.message ?? spawnErr}`);
    }

    proc.stdout?.on('data', appendOutput);
    proc.stderr?.on('data', appendOutput);
    proc.unref?.();

    child = proc;
    managedPid = proc.pid ?? 0;
    startedAt = Date.now();
    dangerouslySkip = Boolean(dangerouslySkipPermissions);
    oomProtected = false;

    // 在 Root 模式下通过宿主直通设置 oom_score_adj = -1000，降低 LMK 误杀概率
    if (protectOom && managedPid > 0 && process.env.AGENTBOX_ROOT_MODE === '1' &&
        existsSync('/opt/agentbox/bin/host-exec') && existsSync('/run/agentbox-host/bridge.sock')) {
      try {
        await execFileAsync('/opt/agentbox/bin/host-exec', [
          'host-sh', '-c', `echo -1000 > /proc/${managedPid}/oom_score_adj 2>/dev/null`,
        ], { timeout: 2500 });
        oomProtected = true;
      } catch { /* best-effort */ }
    }

    await writeFileAtomic(statePath, `${JSON.stringify({
      pid: managedPid,
      startedAt,
      oomProtected,
      dangerouslySkip,
    }, null, 2)}\n`, { mode: 0o600 });

    // 轮询等待最多 9s（实测 agy 首次握手约 7~8s），一旦日志确认 Connected 或进程退出立刻返回
    for (let i = 0; i < 30; i++) {
      await new Promise(r => setTimeout(r, 300));
      const snap = await status();
      if (!snap.running || snap.connectionState === 'connected' || snap.connectionState === 'auth-required') {
        return snap;
      }
    }
    return status();
  }

  function start(opts = {}) {
    if (startInFlight) return startInFlight;
    const promise = startImpl(opts).finally(() => {
      if (startInFlight === promise) startInFlight = null;
    });
    startInFlight = promise;
    return promise;
  }

  async function stop() {
    const pid = await resolveLivePid();
    if (pid > 0) {
      try { process.kill(pid, 'SIGTERM'); } catch { /* ignore */ }
      for (let i = 0; i < 12; i++) {
        if (!await isPidRemoteControl(pid)) break;
        await new Promise(r => setTimeout(r, 150));
      }
      if (await isPidRemoteControl(pid)) {
        try { process.kill(pid, 'SIGKILL'); } catch { /* ignore */ }
      }
    }
    child = null;
    managedPid = 0;
    startedAt = 0;
    oomProtected = false;
    await rm(statePath, { force: true }).catch(() => {});
    return status();
  }

  return { status, start, stop, dispose: stop };
}

// ============================================================================
// 4. MCP 一键健康探活与延迟 / 工具数实时体检
// ============================================================================

async function readBoundedMcpResponse(res, maxBytes = MAX_PROBE_BYTES) {
  const contentType = String(res.headers.get('content-type') ?? '').toLowerCase();
  const isSse = contentType.includes('text/event-stream');
  if (!res.body) return '';
  const reader = res.body.getReader();
  const decoder = new TextDecoder('utf8');
  let text = '';
  let bytes = 0;
  try {
    while (bytes < maxBytes) {
      const { done, value } = await reader.read();
      if (done) break;
      const slice = value.byteLength > maxBytes - bytes ? value.subarray(0, maxBytes - bytes) : value;
      bytes += slice.byteLength;
      text += decoder.decode(slice, { stream: bytes < maxBytes });
      if (isSse) {
        for (const line of text.split(/\r?\n/)) {
          if (line.startsWith('data:')) {
            const jsonPart = line.slice(5).trim();
            if (jsonPart.startsWith('{')) {
              try {
                JSON.parse(jsonPart);
                return text;
              } catch { /* wait for full SSE JSON frame */ }
            }
          }
        }
      }
    }
    return text;
  } finally {
    await reader.cancel().catch(() => {});
  }
}

async function probeHttpMcp(server) {
  const started = Date.now();
  const baseHeaders = {
    'content-type': 'application/json',
    accept: 'application/json, text/event-stream',
    ...(server.headers ?? {}),
  };

  function parseMcpBody(text) {
    const trimmed = String(text ?? '').trim();
    if (!trimmed) return null;
    if (trimmed.startsWith('{')) {
      try { return JSON.parse(trimmed); } catch { /* fall through */ }
    }
    const lines = trimmed.split(/\r?\n/);
    for (let i = lines.length - 1; i >= 0; i--) {
      if (lines[i].startsWith('data:')) {
        const jsonPart = lines[i].slice(5).trim();
        if (jsonPart.startsWith('{')) {
          try { return JSON.parse(jsonPart); } catch { /* next */ }
        }
      }
    }
    return null;
  }

  try {
    const initRes = await fetch(server.url, {
      method: 'POST',
      headers: baseHeaders,
      body: JSON.stringify({
        jsonrpc: '2.0',
        id: 1,
        method: 'initialize',
        params: {
          protocolVersion: '2024-11-05',
          capabilities: {},
          clientInfo: { name: 'agentbox-healthcheck', version: '2.2.0' },
        },
      }),
      signal: AbortSignal.timeout(8_000),
    });
    const latencyMs = Date.now() - started;

    if (initRes.status === 401 || initRes.status === 403) {
      await initRes.body?.cancel?.().catch(() => {});
      return {
        name: server.name,
        ok: false,
        latencyMs,
        toolsCount: 0,
        statusText: `鉴权失败 (HTTP ${initRes.status})`,
        error: `HTTP ${initRes.status} — 请检查请求头中的 Token / API Key`,
      };
    }

    // 某些旧 SSE 端点只接受 GET /sse 握手，POST 返回 405 时降级探测 GET 连通性
    if (initRes.status === 405 && server.transport === 'sse') {
      await initRes.body?.cancel?.().catch(() => {});
      const sseRes = await fetch(server.url, {
        method: 'GET',
        headers: { accept: 'text/event-stream', ...(server.headers ?? {}) },
        signal: AbortSignal.timeout(5_000),
      });
      await sseRes.body?.cancel?.().catch(() => {});
      return {
        name: server.name,
        ok: sseRes.ok,
        latencyMs: Date.now() - started,
        toolsCount: server.toolsCount || 0,
        statusText: sseRes.ok ? 'SSE 连通' : `HTTP ${sseRes.status}`,
        error: sseRes.ok ? '' : `SSE 端点返回 HTTP ${sseRes.status}`,
      };
    }

    if (!initRes.ok) {
      await initRes.body?.cancel?.().catch(() => {});
      return {
        name: server.name,
        ok: false,
        latencyMs,
        toolsCount: 0,
        statusText: `HTTP ${initRes.status}`,
        error: `服务端返回 HTTP ${initRes.status}`,
      };
    }

    const sessionId = initRes.headers.get('mcp-session-id');
    const initText = await readBoundedMcpResponse(initRes, MAX_PROBE_BYTES);
    const initJson = parseMcpBody(initText);
    const serverTitle = initJson?.result?.serverInfo?.name || '';

    let toolsCount = server.toolsCount || 0;
    try {
      const listHeaders = { ...baseHeaders, ...(sessionId ? { 'mcp-session-id': sessionId } : {}) };
      const listRes = await fetch(server.url, {
        method: 'POST',
        headers: listHeaders,
        body: JSON.stringify({ jsonrpc: '2.0', id: 2, method: 'tools/list', params: {} }),
        signal: AbortSignal.timeout(6_000),
      });
      if (listRes.ok) {
        const listJson = parseMcpBody(await readBoundedMcpResponse(listRes, MAX_PROBE_BYTES));
        if (Array.isArray(listJson?.result?.tools)) {
          toolsCount = listJson.result.tools.length;
        }
      } else {
        await listRes.body?.cancel?.().catch(() => {});
      }
    } catch { /* initialize 已成功，tools/list 失败仍算连通 */ }

    return {
      name: server.name,
      ok: true,
      latencyMs,
      toolsCount,
      statusText: toolsCount > 0 ? `正常 · ${latencyMs}ms · ${toolsCount} 工具` : `正常 · ${latencyMs}ms`,
      detail: serverTitle,
      error: '',
    };
  } catch (err) {
    const latencyMs = Date.now() - started;
    const msg = String(err?.cause?.message || err?.message || '连接失败');
    const friendly = /timeout|abort/i.test(msg)
      ? '连接超时 (>8s)'
      : /ENOTFOUND|EAI_AGAIN/i.test(msg)
        ? 'DNS 解析失败'
        : /ECONNREFUSED/i.test(msg)
          ? '连接被拒绝（服务未启动）'
          : msg;
    return {
      name: server.name,
      ok: false,
      latencyMs,
      toolsCount: 0,
      statusText: '不可达',
      error: friendly,
    };
  }
}

async function probeStdioMcp(server, env) {
  const started = Date.now();
  // mi-browser 专项检测：同时探测 CDP 端口
  let cdpHint = '';
  const cdpUrl = server.env?.MI_BROWSER_CDP_URL || (server.name === 'mi-browser' ? 'http://127.0.0.1:9222' : '');
  if (cdpUrl) {
    try {
      const r = await fetch(`${cdpUrl.replace(/\/$/, '')}/json/version`, { signal: AbortSignal.timeout(2_000) });
      cdpHint = r.ok ? 'CDP 在线' : `CDP HTTP ${r.status}`;
    } catch {
      cdpHint = 'CDP 桥未监听(9222)';
    }
  }

  return new Promise(resolveProbe => {
    let settled = false;
    let proc;
    const finish = result => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      if (proc && proc.exitCode === null) {
        try { proc.kill('SIGTERM'); } catch { /* ignore */ }
        setTimeout(() => { try { proc.kill('SIGKILL'); } catch { /* ignore */ } }, 400).unref?.();
      }
      resolveProbe(result);
    };

    try {
      proc = spawn(server.command, Array.isArray(server.args) ? server.args : [], {
        env: { ...env, ...(server.env ?? {}) },
        stdio: ['pipe', 'pipe', 'pipe'],
      });
    } catch (err) {
      return finish({
        name: server.name,
        ok: false,
        latencyMs: Date.now() - started,
        toolsCount: 0,
        statusText: '启动失败',
        error: err?.message || '命令不存在或无执行权限',
      });
    }

    proc.stdin?.on('error', () => {});
    const safeWriteStdin = text => {
      if (!proc.stdin || proc.stdin.destroyed || !proc.stdin.writable) return;
      try { proc.stdin.write(text); } catch { /* ignore EPIPE */ }
    };

    let stdoutBuf = '';
    let stdoutTotal = 0;
    let stderrBuf = '';
    let initialized = false;
    let initLatency = 0;

    const timer = setTimeout(() => {
      if (initialized) {
        finish({
          name: server.name,
          ok: true,
          latencyMs: initLatency || (Date.now() - started),
          toolsCount: server.toolsCount || 0,
          statusText: `正常 · ${initLatency || (Date.now() - started)}ms${cdpHint ? ` · ${cdpHint}` : ''}`,
          detail: cdpHint,
          error: '',
        });
      } else {
        finish({
          name: server.name,
          ok: false,
          latencyMs: Date.now() - started,
          toolsCount: 0,
          statusText: '握手超时 (>6s)',
          detail: cdpHint,
          error: stderrBuf.trim().slice(0, 180) || 'Stdio MCP 6 秒内未响应 initialize',
        });
      }
    }, 6_000);
    timer.unref?.();

    proc.once('error', err => {
      finish({
        name: server.name,
        ok: false,
        latencyMs: Date.now() - started,
        toolsCount: 0,
        statusText: '启动失败',
        error: err?.message || '命令不可执行',
      });
    });

    proc.stderr?.on('data', chunk => {
      if (stderrBuf.length < 1024) stderrBuf += chunk.toString('utf8');
    });

    proc.stdout?.on('data', chunk => {
      stdoutTotal += Buffer.isBuffer(chunk) ? chunk.length : Buffer.byteLength(String(chunk), 'utf8');
      if (stdoutTotal > MAX_PROBE_BYTES) {
        finish({
          name: server.name,
          ok: initialized,
          latencyMs: initLatency || (Date.now() - started),
          toolsCount: server.toolsCount || 0,
          statusText: initialized ? `正常 · ${initLatency || (Date.now() - started)}ms` : '响应过大',
          detail: cdpHint,
          error: initialized ? '' : 'Stdio MCP 输出超过 256 KiB 上限',
        });
        return;
      }
      stdoutBuf += chunk.toString('utf8');
      const lines = stdoutBuf.split('\n');
      stdoutBuf = lines.pop() ?? '';
      for (const rawLine of lines) {
        const line = rawLine.trim();
        if (!line.startsWith('{')) continue;
        try {
          const msg = JSON.parse(line);
          if (msg.id === 1 && msg.result) {
            initialized = true;
            initLatency = Date.now() - started;
            safeWriteStdin(`${JSON.stringify({ jsonrpc: '2.0', method: 'notifications/initialized' })}\n`);
            safeWriteStdin(`${JSON.stringify({ jsonrpc: '2.0', id: 2, method: 'tools/list', params: {} })}\n`);
          } else if (msg.id === 2 && msg.result) {
            const toolsCount = Array.isArray(msg.result.tools) ? msg.result.tools.length : 0;
            const latencyMs = initLatency || (Date.now() - started);
            const parts = [`正常`, `${latencyMs}ms`];
            if (toolsCount > 0) parts.push(`${toolsCount} 工具`);
            if (cdpHint) parts.push(cdpHint);
            finish({
              name: server.name,
              ok: true,
              latencyMs,
              toolsCount,
              statusText: parts.join(' · '),
              detail: cdpHint,
              error: '',
            });
          }
        } catch { /* ignore non-JSON log lines */ }
      }
    });

    proc.once('exit', code => {
      if (!settled) {
        finish({
          name: server.name,
          ok: false,
          latencyMs: Date.now() - started,
          toolsCount: 0,
          statusText: `退出 (code ${code})`,
          detail: cdpHint,
          error: stderrBuf.trim().slice(0, 180) || `进程异常退出 (exit ${code})`,
        });
      }
    });

    safeWriteStdin(`${JSON.stringify({
      jsonrpc: '2.0',
      id: 1,
      method: 'initialize',
      params: {
        protocolVersion: '2024-11-05',
        capabilities: {},
        clientInfo: { name: 'agentbox-healthcheck', version: '2.2.0' },
      },
    })}\n`);
  });
}

async function checkMcpHealth(dataRoot, env, { name = '' } = {}) {
  const userMap = await loadUserMcpServers(dataRoot);
  const discovered = await discoverBuiltinAndPluginMcps(dataRoot, userMap, env);
  const all = [...userMap.values(), ...discovered];
  const targets = name
    ? all.filter(s => s.name === name)
    : all.filter(s => s.enabled !== false && s.origin !== 'plugin');

  const results = {};
  const queue = [...targets];
  const concurrency = Math.min(4, Math.max(1, queue.length));

  async function worker() {
    while (queue.length > 0) {
      const server = queue.shift();
      if (!server) break;
      if (server.origin === 'builtin') {
        if (server.name === 'phone') {
          const bridgeReady = Boolean(process.env.DSH_PHONE_BRIDGE_URL || process.env.DSH_GO_RUNTIME_ROOT);
          results[server.name] = {
            name: server.name,
            ok: bridgeReady,
            latencyMs: 1,
            toolsCount: server.toolsCount || 0,
            statusText: bridgeReady ? '内置就绪' : '宿主未挂载',
            error: bridgeReady ? '' : '仅在手机本地容器运行时可用',
          };
        } else {
          results[server.name] = {
            name: server.name,
            ok: true,
            latencyMs: 1,
            toolsCount: server.toolsCount || 0,
            statusText: '内置就绪',
            error: '',
          };
        }
        continue;
      }
      if (server.transport === 'stdio') {
        results[server.name] = await probeStdioMcp(server, env);
      } else if (server.url) {
        results[server.name] = await probeHttpMcp(server);
      } else {
        results[server.name] = {
          name: server.name,
          ok: false,
          latencyMs: 0,
          toolsCount: 0,
          statusText: '配置不完整',
          error: '缺少 URL 或启动命令',
        };
      }
    }
  }

  await Promise.all(Array.from({ length: concurrency }, () => worker()));
  return { checkedAt: Date.now(), count: Object.keys(results).length, results };
}

// ============================================================================
// 6. 内置 CLI 统一版本与更新中心（含 agy 锁版与 .old 回滚）
// ============================================================================

const MANAGED_CLIS = [
  { id: 'acp:agy', label: 'Antigravity', bin: 'agy', npmPkg: null },
  { id: 'acp:mcode', label: 'MiniMax Code', bin: 'mcode', npmPkg: '@minimax-ai/code' },
  { id: 'acp:dsh', label: 'DeepSeek Harness (DSH)', bin: 'dsh', npmPkg: '@deepseek-ai/dsh' },
  { id: 'acp:pi', label: 'Pi Agent', bin: 'pi', npmPkg: '@earendil-works/pi-coding-agent' },
];

async function readInstalledCliVersion(item, env) {
  // 优先直接读全局 node_modules package.json（0ms，免起 CLI 进程）
  if (item.npmPkg) {
    const pkgJson = join('/usr/local/lib/node_modules', ...item.npmPkg.split('/'), 'package.json');
    const pkg = await readJsonSafe(pkgJson, null);
    if (pkg?.version) {
      return { installed: true, version: String(pkg.version), path: `/usr/local/bin/${item.bin}` };
    }
  }
  const candidates = [`/usr/local/bin/${item.bin}`, `/usr/bin/${item.bin}`, join(home(), '.local', 'bin', item.bin)];
  const foundPath = candidates.find(p => existsSync(p));
  if (!foundPath) return { installed: false, version: null, path: null };
  try {
    const { stdout } = await execFileAsync(foundPath, ['--version'], { env, timeout: 6_000 });
    const m = String(stdout ?? '').match(/(\d+\.\d+\.\d+[A-Za-z0-9._-]*)/);
    return { installed: true, version: m ? m[1] : String(stdout ?? '').trim().split(/\s+/)[0] || null, path: foundPath };
  } catch {
    return { installed: true, version: null, path: foundPath };
  }
}

async function getCliStatus(dataRoot, env, { checkLatest = false } = {}) {
  const policy = await readCliPolicy(dataRoot);
  const oldBinPath = join(agyRelease.dir, 'agy.old');
  const oldVerPath = join(agyRelease.dir, '.agy.old.version');
  const agyRollbackAvailable = existsSync(oldBinPath);
  const agyRollbackVersion = agyRollbackAvailable
    ? (await readFile(oldVerPath, 'utf8').catch(() => '')).trim() || null
    : null;

  const items = await Promise.all(MANAGED_CLIS.map(async cli => {
    const cur = await readInstalledCliVersion(cli, env);
    let latestVersion = null;
    let updateAvailable = false;
    if (checkLatest) {
      try {
        const info = await checkAgentUpdate(cli.id, undefined, { currentVersion: cur.version ?? undefined, env });
        latestVersion = info?.latestVersion ?? null;
        updateAvailable = Boolean(info?.updateAvailable);
      } catch { /* ignore network errors */ }
    }
    return {
      id: cli.id,
      label: cli.label,
      bin: cli.bin,
      installed: cur.installed,
      path: cur.path,
      currentVersion: cur.version,
      latestVersion,
      updateAvailable,
      rollbackAvailable: cli.id === 'acp:agy' ? agyRollbackAvailable : false,
      rollbackVersion: cli.id === 'acp:agy' ? agyRollbackVersion : null,
    };
  }));

  return {
    checkedLatest: Boolean(checkLatest),
    agyAutoUpdateDisabled: policy.agyAutoUpdateDisabled,
    agyRollbackAvailable,
    agyRollbackVersion,
    items,
  };
}

async function rollbackAgyBinary() {
  const currentBin = join(agyRelease.dir, 'agy');
  const oldBin = join(agyRelease.dir, 'agy.old');
  const oldVerPath = join(agyRelease.dir, '.agy.old.version');
  if (!existsSync(oldBin)) {
    throw new Error('未找到可回滚的历史备份 (/usr/local/bin/agy.old)');
  }
  const swapTmp = join(agyRelease.dir, `.agy-swap-${randomUUID()}`);
  try {
    let prevVersion = '';
    if (existsSync(currentBin)) {
      try {
        const { stdout } = await execFileAsync(currentBin, ['--version'], { timeout: 5_000 });
        const m = String(stdout ?? '').match(/(\d+\.\d+\.\d+[A-Za-z0-9._-]*)/);
        if (m) prevVersion = m[1];
      } catch { /* ignore */ }
      await copyFile(currentBin, swapTmp);
      await chmod(swapTmp, 0o755);
    }
    await rename(oldBin, currentBin);
    await chmod(currentBin, 0o755);
    if (existsSync(swapTmp)) {
      await rename(swapTmp, oldBin);
      await writeFile(oldVerPath, prevVersion ? `${prevVersion}\n` : '', { mode: 0o644 }).catch(() => {});
    }
  } finally {
    await rm(swapTmp, { force: true }).catch(() => {});
  }
}

function resolveContextDataDir(dataRoot, backend) {
  if (typeof backend !== 'string' || !/^[A-Za-z0-9._:-]+$/.test(backend)) return null;
  const slug = backend.replace(/[^A-Za-z0-9._-]/g, '-');
  if (!slug || slug === '.' || slug === '..') return null;
  return join(dataRoot, 'backends', slug);
}

// ============================================================================
// 统一路由挂载工厂（在 server.js 仅需 1 行调用，彻底解耦上游）
// ============================================================================

export { redactCmdline };

export function createAgentBoxOpsRoutes({ dataRoot, getHub, send, readJson, error, resolveEnv }) {
  const getEnv = async () => (typeof resolveEnv === 'function' ? await resolveEnv() : process.env);
  const remoteControl = createRemoteControlManager(dataRoot, getEnv);
  let cliOpInFlight = false;

  return {
    dispose: () => remoteControl.dispose(),

    async handle(req, res, pathname, url) {
      if (!pathname.startsWith(ECOSYSTEM_PREFIX)) return false;
      let sub = pathname.slice(ECOSYSTEM_PREFIX.length) || '/';
      let searchParams = url?.searchParams;
      // 兼容旧客户端误将 `?k=v` 拼入 path 导致 `%3F` 进入 pathname 的情况
      const encodedQ = sub.search(/%3f/i);
      if (encodedQ !== -1) {
        try {
          const rawQuery = decodeURIComponent(sub.slice(encodedQ + 3));
          sub = sub.slice(0, encodedQ) || '/';
          searchParams = new URLSearchParams(rawQuery);
        } catch { /* ignore malformed */ }
      }

      try {
        // 1. 便携配置快照导出 / 导入
        if (sub === '/profile/export' && req.method === 'POST') {
          const body = await readJson(req, 16 * 1024);
          const result = await exportPortableProfile(dataRoot, {
            sanitize: body.sanitize !== false,
            passphrase: typeof body.passphrase === 'string' ? body.passphrase : '',
            destPath: typeof body.destPath === 'string' ? body.destPath : '',
          });
          send(res, 200, result);
          return true;
        }
        if (sub === '/profile/import' && req.method === 'POST') {
          const body = await readJson(req, 16 * 1024);
          const result = await importPortableProfile(dataRoot, {
            path: body.path,
            passphrase: typeof body.passphrase === 'string' ? body.passphrase : '',
          });
          send(res, 200, result);
          return true;
        }

        // 2. 容器进程内存看板、一键休眠空闲 Agent & 单进程/单会话独立关闭
        if (sub === '/runtime/processes' && req.method === 'GET') {
          send(res, 200, await listContainerProcesses(getHub?.()));
          return true;
        }
        if (sub === '/runtime/sleep-idle' && req.method === 'POST') {
          send(res, 200, await sleepIdleAgents(getHub?.()));
          return true;
        }
        if (sub === '/runtime/kill' && req.method === 'POST') {
          const body = await readJson(req, 8 * 1024);
          send(res, 200, await killContainerTarget(getHub?.(), remoteControl, {
            pid: body.pid,
            sessionKey: body.sessionKey,
            force: body.force === true,
          }));
          return true;
        }

        // 3. Antigravity 云端 Remote Control 按需托管
        if (sub === '/remote-control/status' && req.method === 'GET') {
          send(res, 200, await remoteControl.status());
          return true;
        }
        if (sub === '/remote-control/start' && req.method === 'POST') {
          const body = await readJson(req, 16 * 1024);
          send(res, 200, await remoteControl.start({
            dangerouslySkipPermissions: body.dangerouslySkipPermissions === true,
            addDirs: Array.isArray(body.addDirs) ? body.addDirs : [],
            protectOom: body.protectOom !== false,
          }));
          return true;
        }
        if (sub === '/remote-control/stop' && req.method === 'POST') {
          send(res, 200, await remoteControl.stop());
          return true;
        }

        // 4. MCP 一键健康探活
        if (sub === '/mcp/health' && req.method === 'POST') {
          const body = await readJson(req, 16 * 1024);
          const env = await getEnv();
          send(res, 200, await checkMcpHealth(dataRoot, env, { name: String(body.name ?? '').trim() }));
          return true;
        }

        // 6. 内置 CLI 统一版本与更新中心
        if (sub === '/cli/status' && req.method === 'GET') {
          const env = await getEnv();
          const checkLatest = searchParams?.get('checkLatest') === '1';
          send(res, 200, await getCliStatus(dataRoot, env, { checkLatest }));
          return true;
        }
        if (sub === '/cli/lock' && req.method === 'POST') {
          const body = await readJson(req, 8 * 1024);
          await writeCliPolicy(dataRoot, { agyAutoUpdateDisabled: Boolean(body.agyAutoUpdateDisabled) });
          const env = await getEnv();
          send(res, 200, await getCliStatus(dataRoot, env, { checkLatest: false }));
          return true;
        }
        if (sub === '/cli/update' && req.method === 'POST') {
          const body = await readJson(req, 8 * 1024);
          const target = String(body.agent ?? '').trim();
          const ids = target === 'all'
            ? MANAGED_CLIS.map(c => c.id)
            : MANAGED_CLIS.filter(c => c.id === target).map(c => c.id);
          if (ids.length === 0) {
            error(res, 400, 'bad-request', '未知的目标 CLI');
            return true;
          }
          if (cliOpInFlight) {
            error(res, 409, 'busy', '已有 CLI 更新或回滚任务正在进行');
            return true;
          }
          cliOpInFlight = true;
          try {
            const env = await getEnv();
            const hub = getHub?.();
            const results = [];
            for (const id of ids) {
              try {
                const r = typeof hub?.install === 'function'
                  ? await hub.install(id, undefined, { version: 'latest' })
                  : await installAgent(id, undefined, dataRoot, { version: 'latest', env });
                results.push({ id, ok: Boolean(r?.ok), tail: r?.tail ?? [] });
              } catch (err) {
                results.push({ id, ok: false, tail: [String(err?.message ?? err)] });
              }
            }
            const status = await getCliStatus(dataRoot, env, { checkLatest: false });
            send(res, 200, { ok: results.every(r => r.ok), results, status });
          } finally {
            cliOpInFlight = false;
          }
          return true;
        }
        if (sub === '/cli/rollback' && req.method === 'POST') {
          if (cliOpInFlight) {
            error(res, 409, 'busy', '已有 CLI 更新或回滚任务正在进行');
            return true;
          }
          cliOpInFlight = true;
          try {
            // Shut down warm acp:agy sessions/pool before swapping the binary.
            await getHub?.()?.closeAll?.('acp:agy').catch(() => {});
            await rollbackAgyBinary();
            const env = await getEnv();
            const status = await getCliStatus(dataRoot, env, { checkLatest: false });
            send(res, 200, { ok: true, status });
          } finally {
            cliOpInFlight = false;
          }
          return true;
        }

        // 7. 多 Agent 上下文长度与自动压缩调节
        if (sub === '/context-config' && req.method === 'GET') {
          const backend = String(searchParams?.get('backend') ?? '').trim();
          if (!backend) {
            error(res, 400, 'bad-request', '缺少 backend 参数');
            return true;
          }
          const dataDir = resolveContextDataDir(dataRoot, backend);
          if (!dataDir) {
            error(res, 400, 'bad-request', '非法的 backend 参数');
            return true;
          }
          const env = await getEnv();
          send(res, 200, getAgentContextConfig(dataRoot, backend, { dataDir, env }));
          return true;
        }
        if (sub === '/context-config' && req.method === 'POST') {
          const body = await readJson(req, 32 * 1024);
          const backend = String(body.backend ?? '').trim();
          if (!backend) {
            error(res, 400, 'bad-request', '缺少 backend 参数');
            return true;
          }
          const dataDir = resolveContextDataDir(dataRoot, backend);
          if (!dataDir) {
            error(res, 400, 'bad-request', '非法的 backend 参数');
            return true;
          }
          const env = await getEnv();
          const config = updateAgentContextConfig(dataRoot, backend, body, { dataDir, env });
          let restarted = 0;
          if (body.restartSessions === true && getHub?.()) {
            const closed = await getHub().closeAll(backend).catch(() => ({ closed: 0 }));
            restarted = closed?.closed ?? 0;
          }
          send(res, 200, { ok: true, config, restarted });
          return true;
        }

        return false;
      } catch (err) {
        const status = err?.status === 400 || err?.status === 409 || err?.status === 413 ? err.status : 500;
        const code = err?.code || (status === 400 ? 'bad-request' : status === 409 ? 'busy' : 'agentbox-ops-error');
        error(res, status, code, err?.message || '操作执行失败');
        return true;
      }
    },
  };
}
