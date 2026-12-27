import assert from 'node:assert/strict';
import { createCipheriv, randomBytes, scryptSync } from 'node:crypto';
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, statSync, symlinkSync, writeFileSync } from 'node:fs';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { Readable } from 'node:stream';
import { test } from 'node:test';
import { zstdCompressSync } from 'node:zlib';

import { AcpConnectionPool } from '../agent-host/lib/agentbox-acp-pool.js';
import { updatePiModelContextWindow } from '../agent-host/lib/agentbox-context.js';
import { parseSessionMentions } from '../agent-host/lib/agentbox-mentions.js';
import { AGENTBOX_SCHEMA_VERSION, runAgentBoxMigrations } from '../agent-host/lib/agentbox-migrations.js';
import { createAgentBoxOpsRoutes, redactCmdline } from '../agent-host/lib/agentbox-ops.js';
import { AgentBoxUsageLedger, createExternalTurnTelemetryReader } from '../agent-host/lib/agentbox-telemetry.js';
import { createAgentBoxWorkspaceRoutes } from '../agent-host/lib/agentbox-workspaces.js';
import { agyRelease } from '../agent-host/lib/agents/agent-install.js';
import { AgentHub } from '../agent-host/lib/agents/hub.js';
import { createCompatLlmRoutes } from '../agent-host/lib/compat-llm.js';
import { createEcosystemRoutes } from '../agent-host/lib/ecosystem.js';
import { startAgentHost } from '../agent-host/lib/server.js';
import { createTerminalRoutes, TERMINAL_PREFIX } from '../agent-host/lib/terminal.js';

function withTempEnv(t) {
  const root = mkdtempSync(join(tmpdir(), 'agentbox-sec-'));
  const homeDir = join(root, 'home');
  const dataRoot = join(root, 'data');
  mkdirSync(homeDir, { recursive: true });
  mkdirSync(dataRoot, { recursive: true });
  const prevHome = process.env.HOME;
  process.env.HOME = homeDir;
  t.after(() => {
    if (prevHome === undefined) delete process.env.HOME;
    else process.env.HOME = prevHome;
    rmSync(root, { recursive: true, force: true });
  });
  return { root, homeDir, dataRoot };
}

function mockRes() {
  const res = {
    status: 200,
    headers: {},
    body: null,
    chunks: [],
    headersSent: false,
    writableEnded: false,
    destroyed: false,
    _listeners: new Map(),
    writeHead(code, headers = {}) {
      res.status = code;
      res.headers = { ...res.headers, ...headers };
      res.headersSent = true;
    },
    write(chunk) {
      res.chunks.push(String(chunk));
      return true;
    },
    end(chunk) {
      if (chunk !== undefined) res.chunks.push(String(chunk));
      res.writableEnded = true;
      for (const fn of res._listeners.get('close') ?? []) fn();
      res._listeners.delete('close');
    },
    once(evt, fn) {
      const list = res._listeners.get(evt) ?? [];
      list.push(fn);
      res._listeners.set(evt, list);
    },
    emitCloseWithoutEnd() {
      res.destroyed = true;
      for (const fn of res._listeners.get('close') ?? []) fn();
      res._listeners.delete('close');
    },
  };
  return res;
}

function makeRouterIo() {
  let out = { status: 0, payload: null };
  return {
    send(res, status, payload) {
      out = { status, payload };
      res.status = status;
      res.body = payload;
    },
    error(res, status, code, message) {
      out = { status, payload: { error: { code, message } } };
      res.status = status;
      res.body = out.payload;
    },
    readJson: async req => req._body ?? {},
    get: () => out,
  };
}

function fileMode(p) {
  return statSync(p).mode & 0o777;
}

function makeEncryptedEnvelope(plainObj, passphrase, { saltLen = 16, ivLen = 12, tagLen = 16 } = {}) {
  const salt = randomBytes(16);
  const iv = randomBytes(12);
  const key = scryptSync(passphrase, salt, 32, { N: 16384, r: 8, p: 1 });
  const cipher = createCipheriv('aes-256-gcm', key, iv);
  const ciphertext = Buffer.concat([cipher.update(Buffer.from(JSON.stringify(plainObj), 'utf8')), cipher.final()]);
  const tag = cipher.getAuthTag();
  return {
    format: 'agentbox-profile',
    version: 1,
    encrypted: true,
    kdf: 'scrypt',
    cipher: 'aes-256-gcm',
    exportedAt: plainObj.exportedAt,
    fileCount: Object.keys(plainObj.files ?? {}).length,
    salt: salt.subarray(0, saltLen).toString('base64'),
    iv: iv.subarray(0, ivLen).toString('base64'),
    authTag: tag.subarray(0, tagLen).toString('base64'),
    ciphertext: ciphertext.toString('base64'),
  };
}

// ── C1, M1, M2: Portable profile export/import & envelope validation ─────────

test('C1/M1/M2: portable profile enforces whitelist, symlink rejection, export roots, 0600/0700 perms, corrected paths, and AES-GCM lengths', async t => {
  const { root, homeDir, dataRoot } = withTempEnv(t);
  const outsideDir = join(root, 'outside');
  mkdirSync(outsideDir, { recursive: true });
  writeFileSync(join(outsideDir, 'victim.txt'), 'original', 'utf8');

  // Populate the 4 corrected PORTABLE_SINGLE_FILES paths.
  const correctedPaths = [
    '.dsh-go/agents/skills-state.json',
    '.dsh-go/agents/cli-policy.json',
    '.dsh-go/agents/agentbox-context-prefs.json',
    '.dsh/profiles/acp/cordis.patch.yml',
  ];
  for (const rel of correctedPaths) {
    const full = join(homeDir, rel);
    mkdirSync(join(full, '..'), { recursive: true });
    writeFileSync(full, rel.endsWith('.json') ? '{"ok":true}\n' : '- id: acp\n', 'utf8');
  }
  mkdirSync(join(homeDir, '.dsh/skills/demo'), { recursive: true });
  writeFileSync(join(homeDir, '.dsh/skills/demo/SKILL.md'), '---\nname: demo\n---\nbody\n', 'utf8');

  // Place symlinks that attempt escape.
  symlinkSync(outsideDir, join(homeDir, '.dsh/skills/escape-link'));
  symlinkSync(join(outsideDir, 'victim.txt'), join(homeDir, 'GEMINI.md'));

  const io = makeRouterIo();
  const ops = createAgentBoxOpsRoutes({ dataRoot, getHub: () => null, ...io });

  // Export to arbitrary absolute path must return 400.
  let res = mockRes();
  await ops.handle({ method: 'POST', _body: { destPath: join(outsideDir, 'leak.json') } }, res, '/dsh-go/v1/ecosystem/profile/export', new URL('http://localhost/x'));
  assert.equal(res.status, 400);

  // Export with .. must return 400.
  res = mockRes();
  await ops.handle({ method: 'POST', _body: { destPath: join(dataRoot, 'exports', '..', 'leak.json') } }, res, '/dsh-go/v1/ecosystem/profile/export', new URL('http://localhost/x'));
  assert.equal(res.status, 400);

  // Valid export using sanitized basename under allowed root.
  const exportPath = join(dataRoot, 'exports', 'ok-profile.json');
  res = mockRes();
  await ops.handle({ method: 'POST', _body: { destPath: exportPath, sanitize: true } }, res, '/dsh-go/v1/ecosystem/profile/export', new URL('http://localhost/x'));
  assert.equal(res.status, 200);
  assert.equal(fileMode(exportPath), 0o600);
  const exported = JSON.parse(readFileSync(exportPath, 'utf8'));
  for (const rel of correctedPaths) {
    assert.ok(Object.hasOwn(exported.files, rel), `missing corrected path ${rel}`);
  }
  // GEMINI.md was a symlink, must not have been exported.
  assert.equal(Object.hasOwn(exported.files, 'GEMINI.md'), false);

  // Import containing disallowed paths, traversal, and symlink targets.
  const importPath = join(root, 'malicious-import.json');
  writeFileSync(importPath, JSON.stringify({
    format: 'agentbox-profile',
    version: 1,
    encrypted: false,
    files: {
      '.ssh/authorized_keys': 'evil',
      '.dsh/skills/../escape.txt': 'evil',
      '.dsh/skills/escape-link/pwn.txt': 'evil',
      'GEMINI.md': 'overwrite-victim',
      '.dsh/skills/demo/SKILL.md': '---\nname: demo\n---\nupdated\n',
      '.dsh-go/agents/cli-policy.json': '{"agyAutoUpdateDisabled":true}\n',
    },
  }), 'utf8');

  res = mockRes();
  await ops.handle({ method: 'POST', _body: { path: importPath } }, res, '/dsh-go/v1/ecosystem/profile/import', new URL('http://localhost/x'));
  assert.equal(res.status, 200);
  assert.equal(res.body.restoredCount, 2);
  assert.equal(existsSync(join(homeDir, '.ssh/authorized_keys')), false);
  assert.equal(existsSync(join(outsideDir, 'pwn.txt')), false);
  assert.equal(readFileSync(join(outsideDir, 'victim.txt'), 'utf8'), 'original');
  assert.equal(fileMode(join(homeDir, '.dsh/skills/demo/SKILL.md')), 0o600);
  assert.equal(fileMode(res.body.backupDir), 0o700);
  assert.equal(fileMode(join(res.body.backupDir, '.dsh/skills/demo/SKILL.md')), 0o600);

  // M2: Reject short salt/iv/authTag in encrypted envelope with 400.
  for (const opts of [{ saltLen: 8 }, { ivLen: 8 }, { tagLen: 8 }]) {
    const badEnvPath = join(root, `bad-${JSON.stringify(opts).replace(/[^a-z0-9]/gi, '')}.json`);
    writeFileSync(badEnvPath, JSON.stringify(makeEncryptedEnvelope({
      format: 'agentbox-profile', version: 1, encrypted: false, exportedAt: new Date().toISOString(), files: {},
    }, 'secret123', opts)), 'utf8');
    res = mockRes();
    await ops.handle({ method: 'POST', _body: { path: badEnvPath, passphrase: 'secret123' } }, res, '/dsh-go/v1/ecosystem/profile/import', new URL('http://localhost/x'));
    assert.equal(res.status, 400, `expected 400 for ${JSON.stringify(opts)}`);
  }
});

// ── C2: Prototype pollution guard in agentbox-context.js ─────────────────────

test('C2: updatePiModelContextWindow rejects prototype keys and invalid characters', t => {
  const { homeDir } = withTempEnv(t);
  for (const bad of ['__proto__', 'constructor', 'prototype', 'a;b', 'a b', 'x'.repeat(129), '']) {
    assert.throws(() => updatePiModelContextWindow({ provider: bad, modelId: 'm1', contextWindow: 32_000, homeDir }));
    assert.throws(() => updatePiModelContextWindow({ provider: 'openai', modelId: bad, contextWindow: 32_000, homeDir }));
  }
  const models = updatePiModelContextWindow({ provider: 'openai:custom', modelId: 'gpt-4.1/test', contextWindow: 64_000, homeDir });
  assert.equal(models.length, 1);
  assert.equal(models[0].contextWindow, 64_000);
  assert.equal({}.polluted, undefined);
});

// ── H1: compat-llm.js lifecycle, envelope, delta, permission, turn.end ──────

test('H1: compat-llm handles hub.attach envelope, delta.text, sync respondPermission, turn.end failure, and res close cleanup', async () => {
  let listener = null;
  let detached = 0;
  let closed = 0;
  let cancelled = 0;
  let permissionArgs = null;

  const hub = {
    async listSnapshot() {
      return { backends: [{ id: 'acp:mcode', installed: true, signInMissing: false }] };
    },
    async start() { return 'acp:mcode/s1'; },
    attach(_key, fn) {
      listener = fn;
      return { detach() { detached += 1; } };
    },
    respondPermission(key, reqId, decision) {
      permissionArgs = { key, reqId, decision };
      return {};
    },
    async submit() {
      queueMicrotask(() => {
        listener({ op: 'events', events: [
          { type: 'permission.request', request: { requestId: 'perm-1' } },
          { type: 'assistant.delta', delta: { kind: 'text', text: 'Hello ' } },
          { type: 'assistant.delta', text: 'World' },
          { type: 'turn.end', reason: { kind: 'completed' } },
        ] });
      });
      return { accepted: true };
    },
    async cancel() { cancelled += 1; },
    async close() { closed += 1; },
  };

  const io = makeRouterIo();
  const routes = createCompatLlmRoutes({ getHub: () => hub, ...io });
  const req = { method: 'POST', _body: { model: 'auto', stream: false, messages: [{ role: 'user', content: 'hi' }] }, once() { throw new Error('must listen on res, not req'); } };
  const res = mockRes();
  await routes.handle(req, res, '/dsh-go/v1/compat/v1/chat/completions');
  assert.equal(res.status, 200);
  assert.equal(res.body.choices[0].message.content, 'Hello World');
  assert.deepEqual(permissionArgs, { key: 'acp:mcode/s1', reqId: 'perm-1', decision: { kind: 'reject', message: 'Pure chat mode' } });
  assert.equal(detached, 1);
  assert.equal(closed, 1);

  // turn.end with reason.kind === 'failed' returns error.
  hub.submit = async () => {
    queueMicrotask(() => {
      listener({ op: 'events', events: [{ type: 'turn.end', reason: { kind: 'failed', message: 'boom' } }] });
    });
    return { accepted: true };
  };
  const failRes = mockRes();
  await routes.handle(req, failRes, '/dsh-go/v1/compat/v1/chat/completions');
  assert.equal(failRes.status, 502);
  assert.match(failRes.body.error.message, /boom/);

  // Client disconnect via res 'close' cancels and cleans up without throwing.
  hub.submit = async () => new Promise(() => {});
  const discRes = mockRes();
  const pending = routes.handle(req, discRes, '/dsh-go/v1/compat/v1/chat/completions');
  await new Promise(r => setImmediate(r));
  discRes.emitCloseWithoutEnd();
  assert.equal(cancelled, 1);
  assert.equal(detached, 3);
  await Promise.race([pending, new Promise(r => setTimeout(r, 50))]);

  // Rejected submit() after donePromise rejects must not leave unhandled rejection.
  let unhandled = null;
  const onUnhandled = err => { unhandled = err; };
  process.once('unhandledRejection', onUnhandled);
  hub.submit = async () => {
    listener({ op: 'closed', reason: 'died' });
    throw new Error('submit failed');
  };
  const rejRes = mockRes();
  await routes.handle(req, rejRes, '/dsh-go/v1/compat/v1/chat/completions');
  await new Promise(r => setTimeout(r, 20));
  process.removeListener('unhandledRejection', onUnhandled);
  assert.equal(unhandled, null);
  assert.equal(rejRes.status, 502);
});

// ── H2 & M4: probeStdioMcp EPIPE safety, remoteControl missing/ENOENT, CLI lock/rollback, redaction, context-config ──

test('H2/M4: ops handles broken stdio MCP pipe, missing agy, single-flight rollback, cmdline redaction, bounded HTTP probe, and invalid backend', async t => {
  const { homeDir, dataRoot } = withTempEnv(t);
  const prevPath = process.env.PATH;
  const emptyBin = join(dataRoot, 'empty-bin');
  mkdirSync(emptyBin, { recursive: true });

  // Redaction check.
  const redacted = redactCmdline('node app.js --token=abc123 --api-key xyz789 Authorization: Bearer secret123 MY_SECRET=topsecret sk-1234567890abcdef');
  assert.doesNotMatch(redacted, /abc123|xyz789|secret123|topsecret|sk-1234567890abcdef/);
  assert.match(redacted, /\[REDACTED\]/);

  // Bounded HTTP MCP SSE probe (stops at first JSON-RPC frame).
  let sseAborted = false;
  const mcpServer = createServer((req, res) => {
    if (req.url === '/sse-mcp') {
      res.writeHead(200, { 'content-type': 'text/event-stream' });
      res.write('data: {"jsonrpc":"2.0","id":1,"result":{"serverInfo":{"name":"tiny"}}}\n\n');
      const iv = setInterval(() => {
        if (res.destroyed || res.writableEnded) { clearInterval(iv); sseAborted = true; return; }
        res.write('data: ' + 'x'.repeat(32768) + '\n\n');
      }, 10);
      req.on('close', () => { clearInterval(iv); sseAborted = true; });
      return;
    }
    res.writeHead(200, { 'content-type': 'application/json' });
    res.end('x'.repeat(600_000));
  });
  await new Promise(resolve => mcpServer.listen(0, '127.0.0.1', resolve));
  t.after(() => mcpServer.close());
  const port = mcpServer.address().port;

  // Store one SSE MCP, one huge HTTP MCP, and one immediately-exiting stdio MCP.
  writeFileSync(join(dataRoot, 'mcp-servers.json'), JSON.stringify({
    v: 1,
    servers: {
      sseSrv: { transport: 'http', url: `http://127.0.0.1:${port}/sse-mcp`, enabled: true },
      hugeSrv: { transport: 'http', url: `http://127.0.0.1:${port}/huge`, enabled: true },
      exitSrv: { transport: 'stdio', command: process.execPath, args: ['-e', 'process.exit(1)'], enabled: true },
    },
  }), 'utf8');

  let closeAllCalled = 0;
  let releaseCloseAll;
  const closeGate = new Promise(r => { releaseCloseAll = r; });
  const fakeHub = {
    async closeAll(id) {
      if (id === 'acp:agy') { closeAllCalled += 1; await closeGate; }
      return { closed: 1 };
    },
  };

  // Point agyRelease.dir at temp dir for rollback test.
  const prevAgyDir = agyRelease.dir;
  const agyDir = join(dataRoot, 'agy-bin');
  mkdirSync(agyDir, { recursive: true });
  writeFileSync(join(agyDir, 'agy'), '#!/bin/sh\necho 2.0.0\n', { mode: 0o755 });
  writeFileSync(join(agyDir, 'agy.old'), '#!/bin/sh\necho 1.9.0\n', { mode: 0o755 });
  agyRelease.dir = agyDir;
  t.after(() => { agyRelease.dir = prevAgyDir; });

  const io = makeRouterIo();
  const ops = createAgentBoxOpsRoutes({
    dataRoot,
    getHub: () => fakeHub,
    resolveEnv: async () => ({ ...process.env, PATH: emptyBin }),
    ...io,
  });

  // Health probe completes cleanly without EPIPE crash or unbounded read.
  const healthRes = mockRes();
  await ops.handle({ method: 'POST', _body: {} }, healthRes, '/dsh-go/v1/ecosystem/mcp/health', new URL('http://localhost/x'));
  assert.equal(healthRes.status, 200);
  assert.equal(healthRes.body.results.sseSrv.ok, true);
  assert.equal(healthRes.body.results.sseSrv.detail, 'tiny');
  assert.equal(healthRes.body.results.exitSrv.ok, false);
  assert.equal(healthRes.body.results.hugeSrv.ok, true);

  // Remote Control status defaults dangerouslySkipPermissions to false.
  const rcStatusRes = mockRes();
  await ops.handle({ method: 'GET' }, rcStatusRes, '/dsh-go/v1/ecosystem/remote-control/status', new URL('http://localhost/x'));
  assert.equal(rcStatusRes.status, 200);
  assert.equal(rcStatusRes.body.dangerouslySkipPermissions, false);

  // Remote Control missing/non-executable agy returns error instead of crashing.
  process.env.PATH = emptyBin;
  const prevAgyPath = agyRelease.dir;
  try {
    const rcRes = mockRes();
    await ops.handle({ method: 'POST', _body: {} }, rcRes, '/dsh-go/v1/ecosystem/remote-control/start', new URL('http://localhost/x'));
    assert.equal(rcRes.status, 500);
    assert.match(rcRes.body.error.message, /agy|启动|未检测/);
  } finally {
    process.env.PATH = prevPath;
    agyRelease.dir = prevAgyPath;
  }

  // Concurrent /cli/rollback & /cli/update return 409 busy; rollback closes warm acp:agy pool.
  const rb1Res = mockRes();
  const rb1 = ops.handle({ method: 'POST', _body: {} }, rb1Res, '/dsh-go/v1/ecosystem/cli/rollback', new URL('http://localhost/x'));
  await new Promise(r => setImmediate(r));
  const updRes = mockRes();
  await ops.handle({ method: 'POST', _body: { agent: 'acp:agy' } }, updRes, '/dsh-go/v1/ecosystem/cli/update', new URL('http://localhost/x'));
  assert.equal(updRes.status, 409);
  releaseCloseAll();
  await rb1;
  assert.equal(rb1Res.status, 200);
  assert.equal(closeAllCalled, 1);

  // /context-config rejects .. / . / slash backend ids with 400.
  for (const bad of ['..', '.', 'acp/bad']) {
    const ctxRes = mockRes();
    await ops.handle(
      { method: 'GET' },
      ctxRes,
      '/dsh-go/v1/ecosystem/context-config',
      new URL(`http://localhost/dsh-go/v1/ecosystem/context-config?backend=${encodeURIComponent(bad)}`),
    );
    assert.equal(ctxRes.status, 400, `expected 400 for backend=${bad}`);
  }
});

// ── H3 & M6: ecosystem.js validation, SQLite tx, skill rename, MCP suppression, agy cache ──

test('H3/M6: ecosystem validates local-ext & CLI flags, guards prototype keys, preserves skill assets, suppresses deleted native MCP, caches agy plugin list, and writes 0600', async t => {
  const { homeDir, dataRoot } = withTempEnv(t);
  const binDir = join(dataRoot, 'bin');
  const countFile = join(dataRoot, 'agy-calls.txt');
  mkdirSync(binDir, { recursive: true });
  writeFileSync(
    join(binDir, 'agy'),
    `#!/bin/sh\necho x >> "${countFile}"\necho '[{"id":"demo","name":"Demo","enabled":true}]'\n`,
    { mode: 0o755 },
  );

  // Native Codex MCP config.
  mkdirSync(join(homeDir, '.codex'), { recursive: true });
  writeFileSync(join(homeDir, '.codex/config.toml'), '[mcp_servers.codex-one]\ncommand = "echo"\n', 'utf8');

  const io = makeRouterIo();
  const eco = createEcosystemRoutes({
    dataRoot,
    getHub: () => null,
    resolveEnv: async () => ({ ...process.env, PATH: binDir }),
    ...io,
  });

  // H3: reject local-ext traversal and CLI flags.
  for (const badId of ['local-ext:.', 'local-ext:..', 'local-ext:a/b', 'local-ext:a\0b', '--evil', '-x', '__proto__']) {
    const r1 = mockRes();
    await eco.handle({ method: 'POST', _body: { agent: 'acp:pi', id: badId, enabled: false } }, r1, '/dsh-go/v1/ecosystem/plugins/toggle', new URL('http://localhost/x'));
    assert.equal(r1.status, 500, `expected toggle rejection for ${badId}`);
    const r2 = mockRes();
    await eco.handle({ method: 'POST', _body: { agent: 'acp:pi', id: badId } }, r2, '/dsh-go/v1/ecosystem/plugins/remove', new URL('http://localhost/x'));
    assert.equal(r2.status, 500, `expected remove rejection for ${badId}`);
  }
  const badInstall = mockRes();
  await eco.handle({ method: 'POST', _body: { agent: 'acp:agy', spec: '--flag-inject' } }, badInstall, '/dsh-go/v1/ecosystem/plugins/install', new URL('http://localhost/x'));
  assert.equal(badInstall.status, 500);

  // Reject __proto__ in builtin MCP overrides.
  const protoToggle = mockRes();
  await eco.handle({ method: 'POST', _body: { name: '__proto__', origin: 'builtin', enabled: false } }, protoToggle, '/dsh-go/v1/ecosystem/mcp/toggle', new URL('http://localhost/x'));
  assert.equal(protoToggle.status, 400);

  // M1: builtin overrides file written with 0600.
  const okToggle = mockRes();
  await eco.handle({ method: 'POST', _body: { name: 'peers', origin: 'builtin', enabled: false } }, okToggle, '/dsh-go/v1/ecosystem/mcp/toggle', new URL('http://localhost/x'));
  assert.equal(okToggle.status, 200);
  assert.equal(fileMode(join(dataRoot, 'mcp-builtin-overrides.json')), 0o600);

  // M6: saveSkill preserves bundled helper scripts when toggling enabled.
  const skillActive = join(homeDir, '.dsh/skills/my-skill');
  mkdirSync(skillActive, { recursive: true });
  writeFileSync(join(skillActive, 'SKILL.md'), '---\nname: my-skill\n---\nold\n', 'utf8');
  writeFileSync(join(skillActive, 'helper.sh'), '#!/bin/sh\necho hi\n', 'utf8');
  const saveRes = mockRes();
  await eco.handle({ method: 'POST', _body: { scope: 'acp:dsh', slug: 'my-skill', name: 'my-skill', content: 'new body', enabled: false } }, saveRes, '/dsh-go/v1/ecosystem/skills/save', new URL('http://localhost/x'));
  assert.equal(saveRes.status, 200);
  assert.equal(existsSync(join(homeDir, '.dsh/skills-disabled/my-skill/helper.sh')), true);

  // M6: deleted Codex native MCP does not resurrect on GET /mcp.
  const list1 = mockRes();
  await eco.handle({ method: 'GET' }, list1, '/dsh-go/v1/ecosystem/mcp', new URL('http://localhost/x'));
  assert.ok(list1.body.servers.some(s => s.name === 'codex-one'));
  const delRes = mockRes();
  await eco.handle({ method: 'POST', _body: { name: 'codex-one' } }, delRes, '/dsh-go/v1/ecosystem/mcp/delete', new URL('http://localhost/x'));
  assert.equal(delRes.status, 200);
  const list2 = mockRes();
  await eco.handle({ method: 'GET' }, list2, '/dsh-go/v1/ecosystem/mcp', new URL('http://localhost/x'));
  assert.equal(list2.body.servers.some(s => s.name === 'codex-one'), false);

  // M6: agy plugin list cached within TTL.
  const p1 = mockRes();
  await eco.handle({ method: 'GET' }, p1, '/dsh-go/v1/ecosystem/plugins', new URL('http://localhost/dsh-go/v1/ecosystem/plugins?agent=acp:agy'));
  const p2 = mockRes();
  await eco.handle({ method: 'GET' }, p2, '/dsh-go/v1/ecosystem/plugins', new URL('http://localhost/dsh-go/v1/ecosystem/plugins?agent=acp:agy'));
  assert.equal(p1.status, 200);
  assert.equal(p2.status, 200);
  assert.equal(readFileSync(countFile, 'utf8').trim().split('\n').length, 1);

  // M6: SQLite transactional update when toggling mcode official plugin.
  const { DatabaseSync } = await import('node:sqlite');
  const dbDir = join(homeDir, '.minimax/v2/sqlite');
  mkdirSync(dbDir, { recursive: true });
  const dbPath = join(dbDir, 'runtime-state.sqlite');
  const db = new DatabaseSync(dbPath);
  db.exec('CREATE TABLE local_runtime_plugin_official_state (principal_id TEXT, deployment TEXT, state_json TEXT, updated_at_ms INTEGER);');
  db.prepare('INSERT INTO local_runtime_plugin_official_state VALUES (?, ?, ?, ?)').run(
    'p1', 'prod', JSON.stringify({ installations: [{ name: 'pdf', enabled: true, installed: true, package: { version: '1.0.0' } }] }), 1,
  );
  db.close();
  const mcRes = mockRes();
  await eco.handle({ method: 'POST', _body: { agent: 'acp:mcode', id: 'pdf@official', enabled: false } }, mcRes, '/dsh-go/v1/ecosystem/plugins/toggle', new URL('http://localhost/x'));
  assert.equal(mcRes.status, 200);
  const dbCheck = new DatabaseSync(dbPath, { readOnly: true });
  const row = dbCheck.prepare('SELECT state_json FROM local_runtime_plugin_official_state').get();
  dbCheck.close();
  assert.equal(JSON.parse(row.state_json).installations[0].enabled, false);
});

// ── H5: agentbox-workspaces.js case preservation & realpath containment ──────

test('H5: workspace-files preserves dirPrefix case and rejects symlink escaping root', async t => {
  const { root, dataRoot } = withTempEnv(t);
  const ws = join(root, 'ws');
  const outside = join(root, 'outside');
  mkdirSync(join(ws, 'MixedCase', 'SubDir'), { recursive: true });
  mkdirSync(outside, { recursive: true });
  writeFileSync(join(ws, 'MixedCase', 'SubDir', 'Hello.txt'), 'ok', 'utf8');
  writeFileSync(join(outside, 'secret.txt'), 'secret', 'utf8');
  symlinkSync(outside, join(ws, 'EscapeLink'));

  const io = makeRouterIo();
  const routes = createAgentBoxWorkspaceRoutes({ dataRoot, ...io });

  const okRes = mockRes();
  await routes.handle(
    { method: 'GET' },
    okRes,
    '/dsh-go/v1/ecosystem/workspace-files',
    new URL(`http://localhost/dsh-go/v1/ecosystem/workspace-files?cwd=${encodeURIComponent(ws)}&q=${encodeURIComponent('MixedCase/SubDir/he')}`),
  );
  assert.equal(okRes.status, 200);
  assert.deepEqual(okRes.body.files, [{ path: 'MixedCase/SubDir/Hello.txt', kind: 'file' }]);

  const escRes = mockRes();
  await routes.handle(
    { method: 'GET' },
    escRes,
    '/dsh-go/v1/ecosystem/workspace-files',
    new URL(`http://localhost/dsh-go/v1/ecosystem/workspace-files?cwd=${encodeURIComponent(ws)}&q=${encodeURIComponent('EscapeLink/')}`),
  );
  assert.equal(escRes.status, 200);
  assert.deepEqual(escRes.body.files, []);
});

// ── H6: agentbox-mentions.js ReDoS fix ───────────────────────────────────────

test('H6: parseSessionMentions avoids ReDoS on pathological backslashes while parsing valid escaped labels', () => {
  const t0 = Date.now();
  const pathological = `@[${'\\'.repeat(40)}](dsh-session:invalid`;
  const r = parseSessionMentions(pathological);
  assert.ok(Date.now() - t0 < 200);
  assert.equal(r.mentions.length, 0);

  const payload = Buffer.from(JSON.stringify('sess-1'), 'utf8').toString('base64url').replace(/=+$/, '');
  const valid = parseSessionMentions(`Check @[a\\]b](dsh-session:${payload}) please`);
  assert.equal(valid.mentions.length, 1);
  assert.equal(valid.mentions[0].label, 'a]b');
  assert.equal(valid.displayText, 'Check @a]b please');
});

// ── H7 & L3: agentbox-acp-pool.js sibling exit notification & replay cap ─────

test('H7/L3: AcpConnectionPool notifies remaining handles on _evictEntry and caps replayOnWarm updates', async () => {
  const pool = new AcpConnectionPool({ idleMs: 60_000 });
  let mux;
  const spawn = (_launch, handlers) => {
    mux = handlers;
    return {
      alive: true,
      request: async (method, params) => {
        if (method === 'session/load') {
          for (let i = 0; i < 2500; i += 1) {
            mux.notification('session/update', { sessionId: params.sessionId, update: { sessionUpdate: 'agent_message_chunk', content: { type: 'text', text: 'a' } } });
          }
          return {};
        }
        return {};
      },
      notify() {},
      close: async () => {},
      finish() {},
    };
  };
  const exits = [];
  const baseArgs = {
    backendId: 'acp:agy',
    launch: { command: 'agy', args: ['acp'], env: {} },
    spawn,
    initialize: async () => ({ agentCapabilities: { loadSession: true } }),
  };
  const a = await pool.acquire({ ...baseArgs, sessionId: 's1', handlers: { notification() {}, request: async () => ({}), stderr() {}, exit: info => exits.push(['s1', info]) } });
  const b = await pool.acquire({ ...baseArgs, sessionId: 's2', handlers: { notification() {}, request: async () => ({}), stderr() {}, exit: info => exits.push(['s2', info]) } });

  // L3: replayOnWarm caps at 2000 items.
  const updates = await pool.replayOnWarm({ backendId: 'acp:agy', sessionId: 'replay-s3', cwd: '/tmp' });
  assert.equal(updates.length, 2000);

  // H7: closing handle a evicts entry and notifies remaining sibling b.
  await a.handle.close();
  assert.equal(exits.length, 1);
  assert.equal(exits[0][0], 's2');
  assert.equal(exits[0][1].expected, true);
  assert.equal(b.handle.alive, false);
});

// ── H8 & M7: hub.js uninstall job tracking, disposed before open, allowPeerMcp ─

test('H4/H8/M7: AgentHub gates peer MCP, fences concurrent install/uninstall, and checks disposed before backend.open', async t => {
  const { dataRoot } = withTempEnv(t);
  let openCalls = 0;
  let releaseOpen;
  const openGate = new Promise(r => { releaseOpen = r; });
  const seenServers = [];
  const hub = new AgentHub({
    dataRoot,
    peers: [],
    allowPeerMcp: backendId => backendId !== 'acp:agy',
    load: async () => ({
      claudeBackend: {
        id: 'claude',
        descriptor: { label: 'Claude' },
        async open(_target, host) {
          seenServers.push(['claude', host.mcpServers ?? []]);
          openCalls += 1;
          return { ref: { backendId: 'claude', sessionId: `c${openCalls}` }, cwd: '/tmp', status: 'idle', capabilities: {}, history: async () => [], subscribe: () => () => {}, dispose: async () => {} };
        },
      },
      codexBackend: { id: 'codex', descriptor: { label: 'Codex' }, open: async () => { throw new Error('unused'); } },
      ACP_PRESETS: [{ key: 'agy', label: 'Agy', command: 'agy', args: ['acp'] }],
      createAcpBackend: () => ({
        id: 'acp:agy',
        descriptor: { label: 'Agy' },
        async open(_target, host) {
          seenServers.push(['acp:agy', host.mcpServers ?? []]);
          await openGate;
          return { ref: { backendId: 'acp:agy', sessionId: 'a1' }, cwd: '/tmp', status: 'idle', capabilities: {}, history: async () => [], subscribe: () => () => {}, dispose: async () => {} };
        },
      }),
    }),
  });
  t.after(() => hub.dispose());

  // H4: claude receives peers MCP, acp:agy does not.
  await hub.start({ backendId: 'claude', target: { kind: 'create', cwd: '/tmp' } });
  assert.ok(seenServers[0][1].some(s => s.name === 'peers'));
  const agyStart = hub.start({ backendId: 'acp:agy', target: { kind: 'create', cwd: '/tmp' } });
  await new Promise(r => setTimeout(r, 20));
  assert.equal(seenServers[1][1].some(s => s.name === 'peers'), false);
  releaseOpen();
  await agyStart;

  // M7: dispose during start before backend.open() throws disposed without calling open().
  let slowOpenCalled = false;
  const hub2 = new AgentHub({
    dataRoot,
    mcpServers: async () => {
      await new Promise(r => setTimeout(r, 30));
      return [];
    },
    load: async () => ({
      claudeBackend: {
        id: 'claude',
        descriptor: { label: 'Claude' },
        async open() { slowOpenCalled = true; throw new Error('should not be called'); },
      },
      codexBackend: { id: 'codex', descriptor: { label: 'Codex' } },
      ACP_PRESETS: [],
    }),
  });
  const pendingStart = hub2.start({ backendId: 'claude', target: { kind: 'create', cwd: '/tmp' } });
  await new Promise(r => setTimeout(r, 10));
  await hub2.dispose();
  await assert.rejects(pendingStart, { code: 'disposed' });
  assert.equal(slowOpenCalled, false);
});

// ── H9 & M1: agentbox-migrations.js ──────────────────────────────────────────

test('H9/M1: runAgentBoxMigrations backs up flat protected files at prevVersion 0 with 0700/0600 perms and does not advance schemaVersion on error', async t => {
  const { dataRoot } = withTempEnv(t);
  writeFileSync(join(dataRoot, 'mcp-servers.json'), '{"v":1,"servers":{}}\n', { mode: 0o644 });
  writeFileSync(join(dataRoot, 'skills-state.json'), '{}\n', { mode: 0o644 });
  writeFileSync(join(dataRoot, 'session-settings.json'), '{"idleMinutes":10,"maxLive":2}\n', { mode: 0o644 });

  await runAgentBoxMigrations(dataRoot, { appVersion: '2.0.0' });
  const schema = JSON.parse(readFileSync(join(dataRoot, 'agentbox-schema.json'), 'utf8'));
  assert.equal(schema.schemaVersion, AGENTBOX_SCHEMA_VERSION);
  assert.equal(schema.history[0].from, 0);
  assert.ok(schema.history[0].backedUp >= 3);
  assert.equal(fileMode(join(dataRoot, 'migrations-backup')), 0o700);
  const snapDir = (await import('node:fs')).readdirSync(join(dataRoot, 'migrations-backup'))[0];
  assert.equal(fileMode(join(dataRoot, 'migrations-backup', snapDir)), 0o700);
  assert.equal(fileMode(join(dataRoot, 'migrations-backup', snapDir, 'mcp-servers.json')), 0o600);
  assert.equal(fileMode(join(dataRoot, 'migrations-backup', snapDir, 'skills-state.json')), 0o600);

  // If migration step fails (read-only dataRoot when renaming session-settings.json), schemaVersion must NOT advance.
  const failRoot = join(dataRoot, 'fail-mig');
  mkdirSync(failRoot, { recursive: true });
  writeFileSync(join(failRoot, 'agentbox-schema.json'), JSON.stringify({ schemaVersion: 1 }), 'utf8');
  writeFileSync(join(failRoot, 'session-settings.json'), '{"idleMinutes":10,"maxLive":2}\n', 'utf8');
  if (typeof process.getuid === 'function' && process.getuid() !== 0) {
    chmodSync(failRoot, 0o500);
    try {
      await assert.rejects(() => runAgentBoxMigrations(failRoot, { appVersion: '2.0.0' }));
      const after = JSON.parse(readFileSync(join(failRoot, 'agentbox-schema.json'), 'utf8'));
      assert.equal(after.schemaVersion, 1);
    } finally {
      chmodSync(failRoot, 0o700);
    }
  }
});

// ── M3: terminal.js concurrent create re-check & UTF-8 byte truncation ───────

test('M3: terminal create re-checks id and MAX_TERMINALS after async resolveEnv', async () => {
  let releaseEnv;
  const envGate = new Promise(r => { releaseEnv = r; });
  const io = makeRouterIo();
  const routes = createTerminalRoutes({
    resolveEnv: () => envGate.then(() => process.env),
    ...io,
  });
  const calls = Array.from({ length: 10 }, (_, i) => {
    const res = mockRes();
    return {
      res,
      promise: routes.handle({ method: 'POST', _body: { id: `t-${i}`, cwd: tmpdir() } }, res, `${TERMINAL_PREFIX}/create`),
    };
  });
  await new Promise(r => setImmediate(r));
  releaseEnv();
  await Promise.all(calls.map(c => c.promise));
  const okCount = calls.filter(c => c.res.status === 200).length;
  const limitCount = calls.filter(c => c.res.status === 409).length;
  assert.equal(okCount, 8);
  assert.equal(limitCount, 2);
  routes.dispose();
});

// ── M5: agentbox-telemetry.js counters & bounded multi-frame zstd ────────────

test('M5: usage ledger uses char counters without streamedText and reads multi-frame zstd with 16 MiB cap', t => {
  const { homeDir, dataRoot } = withTempEnv(t);
  const ledger = new AgentBoxUsageLedger(dataRoot);
  const live = { key: 'acp:agy/s1', backendId: 'acp:agy', model: 'gemini' };
  const now = Date.now();
  ledger.observe(live, [
    { type: 'turn.start', turn: 1, time: now - 1000 },
    { type: 'assistant.delta', attemptId: 'a1', time: now - 500, delta: { kind: 'text', text: '你好世界Hello' } },
    { type: 'turn.end', turn: 1, time: now },
  ]);
  const stats = ledger.query({ days: 1 });
  assert.equal(stats.today.output, Math.round(4 * 0.65 + 5 * 0.27));
  assert.equal(stats.today.estimatedTurns, 1);

  // Multi-frame zstd session log.
  const sessDir = join(homeDir, '.dsh/sessions/proj/sess1');
  mkdirSync(sessDir, { recursive: true });
  const zstdPath = join(sessDir, 'session.v4.jsonl.zstd');
  const f1 = zstdCompressSync(Buffer.from(JSON.stringify({ type: 'assistant/message', seq: 1, data: { usage: { input_tokens: 10, output_tokens: 5 } } }) + '\n'));
  const f2 = zstdCompressSync(Buffer.from(JSON.stringify({ type: 'assistant/message', seq: 2, data: { usage: { input_tokens: 20, output_tokens: 7 } } }) + '\n'));
  writeFileSync(zstdPath, Buffer.concat([f1, f2]));

  const reader = createExternalTurnTelemetryReader('dsh', { sessionId: 'sess1', homeDir });
  const turn = reader.readTurn();
  assert.equal(turn.usage.input, 30);
  assert.equal(turn.usage.output, 12);

  // Oversized zstd (> 16 MiB decompressed) safely returns null (empty events).
  const big = Buffer.alloc(17 * 1024 * 1024, 0x61); // compresses tiny
  writeFileSync(zstdPath, zstdCompressSync(big));
  const reader2 = createExternalTurnTelemetryReader('dsh', { sessionId: 'sess1', homeDir });
  assert.equal(reader2.readTurn(), null);
});

// ── L1: server.js HTTP 413 for oversized JSON & peer MCP override wiring ─────

test('L1/H4: startAgentHost maps oversized JSON body to HTTP 413 across routes', async t => {
  const { dataRoot } = withTempEnv(t);
  const host = await startAgentHost({
    dataRoot,
    port: 0,
    gateway: { listen: { host: '127.0.0.1', port: 0 } },
  });
  t.after(() => host.close());
  const parsed = new URL(host.url);
  const token = parsed.searchParams.get('token');
  const base = `${parsed.protocol}//${parsed.host}`;

  const r1 = await fetch(`${base}/dsh-go/v1/agent-host`, {
    method: 'POST',
    headers: { authorization: `Bearer ${token}`, 'content-type': 'application/json' },
    body: JSON.stringify({ action: 'x'.repeat(8192) }),
  });
  assert.equal(r1.status, 413);

  const r2 = await fetch(`${base}/dsh-go/v1/ecosystem/cli/lock`, {
    method: 'POST',
    headers: { authorization: `Bearer ${token}`, 'content-type': 'application/json' },
    body: JSON.stringify({ pad: 'y'.repeat(16384) }),
  });
  assert.equal(r2.status, 413);
});
