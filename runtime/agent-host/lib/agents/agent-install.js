// 无硬编码版本锁的全量 Agent 包管理：
// 支持安装（默认 latest 或指定版本）、更新到 latest、切换版本、卸载以及远端最新版本检测。
// 覆盖 DSH (ACP)、MiniMax Code (mcode)、Claude SDK、Codex、Pi、Antigravity (agy)、
// OpenCode、Gemini CLI、Qwen Code。
import { execFileSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { chmodSync, copyFileSync, createWriteStream, existsSync, mkdirSync, mkdtempSync, renameSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { Readable } from 'node:stream';
import { pipeline } from 'node:stream/promises';
import { CLAUDE_SDK_PACKAGE, installClaudeSdk, uninstallClaudeSdk } from './claude-sdk.js';
import { cleanAgentDiagnostic } from './diagnostics.js';
import { fetchNpmLatestVersion, installPackages, runManager, uninstallPackages } from './package-install.js';

const MB = 1 << 20;
const VERSION_PATTERN = /^[A-Za-z0-9._+-]{1,64}$/;

/** install.sh's Linux platform names. Its musl probes, with the musl loader standing in for `ldd /bin/ls`. */
function agyPlatform() {
  const arch = { x64: 'amd64', arm64: 'arm64' }[process.arch];
  if (process.platform !== 'linux' || !arch) return undefined;
  const musl = ['libc.musl-x86_64.so.1', 'libc.musl-aarch64.so.1', 'ld-musl-x86_64.so.1', 'ld-musl-aarch64.so.1']
    .some(name => existsSync(`/lib/${name}`));
  return `linux_${arch}${musl ? '_musl' : ''}`;
}

/** Where agy comes from and goes; tests point it at a local server and directory. */
export const agyRelease = {
  manifests: 'https://antigravity-cli-auto-updater-974169037036.us-central1.run.app/manifests',
  platform: agyPlatform(),
  dir: '/usr/local/bin',
};

function sanitizeVersion(raw, fallback = 'latest') {
  if (typeof raw !== 'string') return fallback;
  const trimmed = raw.trim();
  if (!trimmed) return fallback;
  return VERSION_PATTERN.test(trimmed) ? trimmed : fallback;
}

/** 返回该后端的包安装规格；不再锁死旧版本，默认 latest 并允许用户指定版本。 */
export function installationOf(id, module, requestedVersion) {
  const v = sanitizeVersion(requestedVersion, 'latest');
  switch (id) {
    case 'claude': {
      const sdkVer = requestedVersion ? v : (module?.CLAUDE_SDK_VERSION || 'latest');
      return { kind: 'claude-sdk', version: sdkVer, primaryPackage: CLAUDE_SDK_PACKAGE };
    }
    case 'codex':
      return { kind: 'npm-global', version: v, primaryPackage: '@openai/codex', packages: [{ name: '@openai/codex', version: v }] };
    case 'acp:dsh':
      return { kind: 'npm-global', version: v, primaryPackage: '@deepseek-ai/dsh', packages: [{ name: '@deepseek-ai/dsh', version: v }] };
    case 'acp:mcode':
      return { kind: 'npm-global', version: v, primaryPackage: '@minimax-ai/code', packages: [{ name: '@minimax-ai/code', version: v }] };
    case 'acp:pi':
      return {
        kind: 'npm-global',
        version: v,
        primaryPackage: '@earendil-works/pi-coding-agent',
        packages: [
          { name: '@earendil-works/pi-coding-agent', version: v },
          { name: 'pi-acp', version: 'latest' },
        ],
      };
    case 'acp:opencode':
      return { kind: 'npm-global', version: v, primaryPackage: 'opencode-ai', packages: [{ name: 'opencode-ai', version: v }] };
    case 'acp:gemini':
      return { kind: 'npm-global', version: v, primaryPackage: '@google/gemini-cli', packages: [{ name: '@google/gemini-cli', version: v }] };
    case 'acp:qwen':
      return { kind: 'npm-global', version: v, primaryPackage: '@qwen-code/qwen-code', packages: [{ name: '@qwen-code/qwen-code', version: v }] };
    case 'acp:agy':
      return agyRelease.platform ? { kind: 'agy-release', version: 'latest', primaryPackage: 'agy' } : undefined;
    default:
      return undefined;
  }
}

async function download(url, signal) {
  const response = await fetch(url, { signal });
  if (!response.ok) throw new Error(`Download failed: HTTP ${response.status} from ${new URL(url).host}`);
  return response;
}

/** Fetch the manifest, check the payload's SHA-512, take `antigravity` out of a .tar.gz, rename it into place. */
async function installAgy({ signal, onProgress }) {
  const tail = [];
  const line = text => {
    tail.push(text);
    onProgress?.({ stage: 'output', manager: 'agy', text });
  };
  onProgress?.({ stage: 'starting', manager: 'agy' });
  const dir = mkdtempSync(join(tmpdir(), 'dsh-agent-install-'));
  try {
    const { version = 'latest', url, sha512 } = await (await download(`${agyRelease.manifests}/${agyRelease.platform}.json`, signal)).json();
    if (typeof url !== 'string' || !/^[0-9a-f]{128}$/i.test(sha512)) throw new Error('The agy release manifest has no download URL or SHA-512.');
    const response = await download(url, signal);
    const total = Number(response.headers.get('content-length')) || 0;
    const size = received => `${Math.round(received / MB)}${total ? `/${Math.round(total / MB)}` : ''} MB`;
    line(`Downloading agy ${version} (${size(0)})`);
    const payload = join(dir, 'payload');
    const hash = createHash('sha512');
    let received = 0, reported = 0;
    await pipeline(Readable.fromWeb(response.body), async function* (chunks) {
      for await (const chunk of chunks) {
        hash.update(chunk);
        received += chunk.length;
        if (received - reported >= 8 * MB) line(`Downloaded ${size(reported = received)}`);
        yield chunk;
      }
    }, createWriteStream(payload), { signal });
    if (hash.digest('hex') !== sha512.toLowerCase()) {
      line('The download does not match the release checksum; nothing was installed.');
      return { code: 1, tail };
    }
    let binary = payload;
    if (url.includes('.tar.gz')) {
      const extracted = await runManager({ file: 'tar', args: [] }, ['-xzf', 'payload', 'antigravity'], { cwd: dir, signal, onLine: line });
      if (extracted.code !== 0) return { code: extracted.code, tail };
      binary = join(dir, 'antigravity');
    }
    signal?.throwIfAborted();
    mkdirSync(agyRelease.dir, { recursive: true });
    const targetBin = join(agyRelease.dir, 'agy');
    const backupBin = join(agyRelease.dir, 'agy.old');
    const backupVerFile = join(agyRelease.dir, '.agy.old.version');
    if (existsSync(targetBin)) {
      try {
        let prevVer = '';
        try {
          const out = String(execFileSync(targetBin, ['--version'], { timeout: 4000, stdio: ['ignore', 'pipe', 'ignore'] }) ?? '');
          const m = out.match(/(\d+\.\d+\.\d+[A-Za-z0-9._-]*)/);
          if (m) prevVer = m[1];
        } catch { /* ignore */ }
        copyFileSync(targetBin, backupBin);
        chmodSync(backupBin, 0o755);
        writeFileSync(backupVerFile, prevVer ? `${prevVer}\n` : '', { mode: 0o644 });
        line(`Backed up previous agy (${prevVer || 'unknown'}) -> ${backupBin}`);
      } catch { /* backup best-effort */ }
    }
    const staged = join(agyRelease.dir, `.agy-${process.pid}`);
    try {
      copyFileSync(binary, staged);
      chmodSync(staged, 0o755);
      renameSync(staged, targetBin);
    } finally {
      rmSync(staged, { force: true });
    }
    line(`Installed agy ${version}.`);
    return { code: 0, tail };
  } catch (error) {
    if (!signal?.aborted) line(cleanAgentDiagnostic([error.message, error.cause?.message].filter(Boolean).join(': ')));
    return { code: null, tail };
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

async function verifyUntilStopped(verify, signal) {
  if (signal.aborted) return { installed: false };
  let stop;
  const stopped = new Promise(resolve => { stop = () => resolve({ installed: false }); });
  signal.addEventListener('abort', stop, { once: true });
  try { return await Promise.race([verify(), stopped]); }
  finally { signal.removeEventListener('abort', stop); }
}

/** 安装或更新/切换指定 Agent 版本。 */
export async function installAgent(id, module, dataRoot, { version, signal: shutdown, installTimeoutMs = 10 * 60_000, onProgress, verify, env } = {}) {
  const deadline = AbortSignal.timeout(installTimeoutMs);
  const signal = shutdown ? AbortSignal.any([shutdown, deadline]) : deadline;
  const spec = installationOf(id, module, version);
  if (!spec) return { ok: false, tail: [`Backend ${id} is not managed by package installer.`] };
  if (id === 'claude') {
    const result = await installClaudeSdk(dataRoot, spec.version, { signal, onProgress, env });
    if (signal.reason?.name === 'TimeoutError' && !result.ok && Array.isArray(result.tail) && result.tail.length > 0) {
      result.tail[result.tail.length - 1] = 'SDK installation timed out.';
    }
    return result;
  }
  const manager = spec.kind === 'agy-release' ? 'agy' : 'npm';
  try {
    const result = spec.kind === 'agy-release'
      ? await installAgy({ signal, onProgress })
      : await installPackages(spec.packages, { global: true, signal, onProgress, env });
    let ok = result.code === 0 && !signal.aborted;
    if (ok && verify) {
      const detected = await verifyUntilStopped(verify, signal);
      ok = detected.installed;
      if (!ok && !signal.aborted) result.tail.push(cleanAgentDiagnostic(detected.hint ?? 'The installed command was not found on this host.'));
    }
    if (signal.aborted) {
      ok = false;
      result.tail.push(signal.reason?.name === 'TimeoutError' ? 'Agent installation timed out.' : 'Agent installation was cancelled.');
    }
    onProgress?.({ stage: ok ? 'complete' : 'failed', manager });
    return ok ? { ok: true } : { ok: false, tail: result.tail.slice(-20) };
  } catch (error) {
    onProgress?.({ stage: 'failed', manager });
    return { ok: false, tail: [cleanAgentDiagnostic(error.message)] };
  }
}

/** 卸载指定 Agent。 */
export async function uninstallAgent(id, module, dataRoot, { signal: shutdown, onProgress, env } = {}) {
  const spec = installationOf(id, module);
  if (!spec) return { ok: false, tail: [`Backend ${id} cannot be uninstalled automatically.`] };
  if (id === 'claude') {
    return uninstallClaudeSdk(dataRoot, { onProgress });
  }
  if (spec.kind === 'agy-release') {
    onProgress?.({ stage: 'starting', manager: 'agy' });
    try {
      const target = join(agyRelease.dir, 'agy');
      if (existsSync(target)) rmSync(target, { force: true });
      onProgress?.({ stage: 'complete', manager: 'agy' });
      return { ok: true };
    } catch (error) {
      onProgress?.({ stage: 'failed', manager: 'agy' });
      return { ok: false, tail: [cleanAgentDiagnostic(error.message)] };
    }
  }
  const names = spec.packages.map(p => p.name);
  const result = await uninstallPackages(names, { signal: shutdown, onProgress, env });
  const ok = result.code === 0;
  onProgress?.({ stage: ok ? 'complete' : 'failed', manager: result.manager?.name ?? 'npm' });
  return ok ? { ok: true } : { ok: false, tail: result.tail.slice(-20) };
}

/** 查询指定 Agent 远端最新版本，供前端展示更新提示。 */
export async function checkAgentUpdate(id, module, { currentVersion, signal, env } = {}) {
  const spec = installationOf(id, module);
  if (!spec) return undefined;
  let latestVersion;
  if (spec.kind === 'agy-release') {
    try {
      const timeout = AbortSignal.timeout(8_000);
      const merged = signal ? AbortSignal.any([signal, timeout]) : timeout;
      const res = await fetch(`${agyRelease.manifests}/${agyRelease.platform}.json`, { signal: merged });
      if (res.ok) {
        const data = await res.json();
        if (typeof data?.version === 'string' && data.version) latestVersion = data.version;
      }
    } catch { /* ignore */ }
  } else if (spec.primaryPackage) {
    latestVersion = await fetchNpmLatestVersion(spec.primaryPackage, { env, signal });
  }
  const cleanCur = typeof currentVersion === 'string' ? currentVersion.replace(/^v/i, '').trim() : undefined;
  const cleanLat = typeof latestVersion === 'string' ? latestVersion.replace(/^v/i, '').trim() : undefined;
  return {
    id,
    package: spec.primaryPackage,
    currentVersion: cleanCur ?? null,
    latestVersion: cleanLat ?? null,
    updateAvailable: Boolean(cleanCur && cleanLat && cleanCur !== cleanLat),
  };
}
