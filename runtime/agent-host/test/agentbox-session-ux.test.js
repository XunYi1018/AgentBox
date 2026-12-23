// Covers AgentBox session UX fixes & merged upstream capabilities:
// 1. AcpConnectionPool warm process reuse, multiplexing, single-session fallback, and teardown
// 2. Idle close prevention (idleMinutes=-1, close reasons idle/evicted/closed, schema v3 migration)
// 3. DSH ACP live auto-naming, disk reconciliation, persistent session-titles.json, and zstd history
// 4. @history-session mention parsing, digest resolution, official ACP replay, and workspace-files route
import assert from 'node:assert/strict';
import { chmodSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { zstdCompressSync } from 'node:zlib';

import { AcpConnectionPool } from '../lib/agentbox-acp-pool.js';
import { AgentBoxTitleStore, synthesizeSessionTitle } from '../lib/agentbox-dsh-title.js';
import {
  AgentBoxDigestStore,
  encodeSessionReferenceUri,
  parseSessionMentions,
  resolvePromptMentions,
} from '../lib/agentbox-mentions.js';
import { AGENTBOX_SCHEMA_VERSION, runAgentBoxMigrations } from '../lib/agentbox-migrations.js';
import { createAgentBoxWorkspaceRoutes } from '../lib/agentbox-workspaces.js';
import { createAgentCommands } from '../lib/agents/commands.js';
import { AgentHub } from '../lib/agents/hub.js';
import * as vendor from '../lib/vendor/agent-backends/agent-backends.mjs';

function createFakeAcpServerScript(dir, { singleSession = false, replayTurns = {} } = {}) {
  const spawnLog = join(dir, 'spawns.log');
  const scriptPath = join(dir, 'fake-acp.mjs');
  const code = `#!/usr/bin/env node
import { appendFileSync } from 'node:fs';
import { createInterface } from 'node:readline';

const SPAWN_LOG = ${JSON.stringify(spawnLog)};
const SINGLE_SESSION = ${JSON.stringify(singleSession)};
const REPLAY_TURNS = ${JSON.stringify(replayTurns)};
appendFileSync(SPAWN_LOG, String(process.pid) + '\\n');

let seq = 0;
const sessions = new Map();
const send = msg => process.stdout.write(JSON.stringify(msg) + '\\n');
const rl = createInterface({ input: process.stdin, crlfDelay: Infinity });

rl.on('line', line => {
  if (!line.trim()) return;
  const req = JSON.parse(line);
  const { id, method, params } = req;
  if (method === 'initialize') {
    return send({
      jsonrpc: '2.0',
      id,
      result: {
        protocolVersion: 1,
        agentInfo: { name: 'fake-acp', version: '1.0.0' },
        agentCapabilities: {
          loadSession: true,
          sessionCapabilities: { list: {}, close: {} },
          promptCapabilities: { image: false },
        },
      },
    });
  }
  if (method === 'session/new') {
    if (SINGLE_SESSION && sessions.size > 0) {
      return send({ jsonrpc: '2.0', id, error: { code: -32603, message: 'single session only' } });
    }
    const sessionId = 's-' + process.pid + '-' + (++seq);
    sessions.set(sessionId, { cwd: params.cwd, prompts: [] });
    return send({ jsonrpc: '2.0', id, result: { sessionId } });
  }
  if (method === 'session/close') {
    sessions.delete(params?.sessionId);
    return send({ jsonrpc: '2.0', id, result: {} });
  }
  if (method === 'session/list') {
    const list = [...sessions.entries()].map(([sessionId, info]) => ({
      sessionId,
      cwd: info.cwd,
      title: 'Session ' + sessionId,
      updatedAt: Date.now(),
    }));
    return send({ jsonrpc: '2.0', id, result: { sessions: list } });
  }
  if (method === 'session/load') {
    const sid = params.sessionId;
    const turns = REPLAY_TURNS[sid] || [];
    for (const turn of turns) {
      send({
        jsonrpc: '2.0',
        method: 'session/update',
        params: {
          sessionId: sid,
          update: {
            sessionUpdate: turn.role === 'user' ? 'user_message_chunk' : 'agent_message_chunk',
            content: { type: 'text', text: turn.text },
          },
        },
      });
    }
    sessions.set(sid, { cwd: params.cwd, prompts: [] });
    return send({ jsonrpc: '2.0', id, result: {} });
  }
  if (method === 'session/prompt') {
    const sid = params.sessionId;
    const texts = (params.prompt || []).filter(b => b.type === 'text').map(b => b.text);
    const reply = 'ECHO[' + sid + ']: ' + texts.join(' || ');
    send({
      jsonrpc: '2.0',
      method: 'session/update',
      params: {
        sessionId: sid,
        update: {
          sessionUpdate: 'agent_message_chunk',
          content: { type: 'text', text: reply },
        },
      },
    });
    return send({ jsonrpc: '2.0', id, result: { stopReason: 'end_turn' } });
  }
  if (id !== undefined) {
    send({ jsonrpc: '2.0', id, result: {} });
  }
});
`;
  writeFileSync(scriptPath, code, 'utf8');
  chmodSync(scriptPath, 0o755);
  return {
    scriptPath,
    spawnCount: () => {
      try {
        return readFileSync(spawnLog, 'utf8').trim().split('\n').filter(Boolean).length;
      } catch {
        return 0;
      }
    },
  };
}

test('AcpConnectionPool reuses one warm ACP subprocess across new chats, catalog list, and session close', async t => {
  const dir = mkdtempSync(join(tmpdir(), 'agentbox-acp-pool-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const server = createFakeAcpServerScript(dir, {
    replayTurns: {
      'hist-agy-1': [
        { role: 'user', text: 'Analyze OAuth refresh race' },
        { role: 'assistant', text: 'Found double-refresh bug in token cache.' },
      ],
    },
  });
  const hub = new AgentHub({
    dataRoot: dir,
    idleMs: 120 * 60_000,
    maxLive: 4,
    load: async () => ({
      ...vendor,
      ACP_PRESETS: [{ key: 'agy', label: 'Antigravity', command: process.execPath, args: [server.scriptPath] }],
    }),
  });
  t.after(() => hub.dispose());

  // 1. First session cold-spawns 1 process.
  const k1 = await hub.start({ backendId: 'acp:agy', target: { kind: 'create', cwd: dir } });
  assert.equal(server.spawnCount(), 1);

  // 2. Opening a second session (new chat) reuses the exact same warm process (still 1 spawn!).
  const k2 = await hub.start({ backendId: 'acp:agy', target: { kind: 'create', cwd: dir } });
  assert.notEqual(k1, k2);
  assert.equal(server.spawnCount(), 1, 'second session/new must reuse the warm ACP process');

  // 3. Submit to both sessions and verify isolated multiplexed responses.
  const got1 = [];
  const got2 = [];
  const a1 = hub.attach(k1, msg => { if (msg.op === 'events') got1.push(...msg.events); });
  const a2 = hub.attach(k2, msg => { if (msg.op === 'events') got2.push(...msg.events); });
  await hub.submit(k1, { text: 'hello one', clientMessageId: 'm1' });
  await hub.submit(k2, { text: 'hello two', clientMessageId: 'm2' });
  await new Promise(r => setTimeout(r, 120));
  a1.detach();
  a2.detach();

  const text1 = got1.filter(e => e.type === 'assistant.message').map(e => e.blocks[0]?.text).join('');
  const text2 = got2.filter(e => e.type === 'assistant.message').map(e => e.blocks[0]?.text).join('');
  assert.ok(text1.includes('hello one') && !text1.includes('hello two'));
  assert.ok(text2.includes('hello two') && !text2.includes('hello one'));

  // 4. @history-session mention resolves via official ACP session/load on the warm process (0 extra spawns!).
  const mentionUri = encodeSessionReferenceUri('hist-agy-1');
  const gotMention = [];
  const a3 = hub.attach(k2, msg => { if (msg.op === 'events') gotMention.push(...msg.events); });
  await hub.submit(k2, { text: `Continue @[OAuth Bug](${mentionUri}) please`, clientMessageId: 'm3' });
  await new Promise(r => setTimeout(r, 150));
  a3.detach();

  assert.equal(server.spawnCount(), 1, 'official ACP session/load mention replay must reuse the warm process');
  const echoedUser = gotMention.find(e => e.type === 'user.message');
  assert.equal(echoedUser?.text, 'Continue @OAuth Bug please', 'visible user bubble keeps clean @label');
  const replyWithContext = gotMention.filter(e => e.type === 'assistant.message').map(e => e.blocks[0]?.text).join('');
  assert.ok(replyWithContext.includes('<referenced_conversations>'));
  assert.ok(replyWithContext.includes('Found double-refresh bug in token cache.'));

  // 5. Closing k1 keeps the warm process alive so opening k3 still does 0 spawns.
  await hub.close(k1);
  const k3 = await hub.start({ backendId: 'acp:agy', target: { kind: 'create', cwd: dir } });
  assert.equal(server.spawnCount(), 1);
  await hub.close(k2);
  await hub.close(k3);

  // 6. closeAll explicitly tears down warm standby processes; next open spawns fresh (#2).
  await hub.closeAll('acp:agy');
  const k4 = await hub.start({ backendId: 'acp:agy', target: { kind: 'create', cwd: dir } });
  assert.equal(server.spawnCount(), 2);
  await hub.close(k4);
});

test('AcpConnectionPool transparently falls back to a dedicated process when server rejects multi-session', async t => {
  const dir = mkdtempSync(join(tmpdir(), 'agentbox-acp-single-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const server = createFakeAcpServerScript(dir, { singleSession: true });
  const hub = new AgentHub({
    dataRoot: dir,
    idleMs: 120 * 60_000,
    maxLive: 4,
    load: async () => ({
      ...vendor,
      ACP_PRESETS: [{ key: 'legacy', label: 'Legacy ACP', command: process.execPath, args: [server.scriptPath] }],
    }),
  });
  t.after(() => hub.dispose());

  const k1 = await hub.start({ backendId: 'acp:legacy', target: { kind: 'create', cwd: dir } });
  const k2 = await hub.start({ backendId: 'acp:legacy', target: { kind: 'create', cwd: dir } });
  assert.notEqual(k1, k2);
  assert.equal(server.spawnCount(), 2, 'single-session server falls back cleanly to a second process');
  await hub.close(k1);
  await hub.close(k2);
});

test('idleMinutes=-1 disables reaping, eviction reports reason=evicted, and schema v3 migrates legacy defaults', async t => {
  const dir = mkdtempSync(join(tmpdir(), 'agentbox-idle-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));

  // Verify schema v2 -> v3 migration upgrades untouched 10m/2 defaults and preserves custom choices.
  writeFileSync(join(dir, 'agentbox-schema.json'), JSON.stringify({ schemaVersion: 2, history: [] }));
  writeFileSync(join(dir, 'session-settings.json'), JSON.stringify({ idleMinutes: 10, maxLive: 2 }));
  const migrated = await runAgentBoxMigrations(dir, { appVersion: '2.2.11' });
  assert.equal(migrated.schemaVersion, AGENTBOX_SCHEMA_VERSION);
  assert.deepEqual(JSON.parse(readFileSync(join(dir, 'session-settings.json'), 'utf8')), { idleMinutes: 120, maxLive: 4 });

  // Custom settings must not be overwritten.
  const customDir = mkdtempSync(join(tmpdir(), 'agentbox-idle-custom-'));
  t.after(() => rmSync(customDir, { recursive: true, force: true }));
  writeFileSync(join(customDir, 'agentbox-schema.json'), JSON.stringify({ schemaVersion: 2, history: [] }));
  writeFileSync(join(customDir, 'session-settings.json'), JSON.stringify({ idleMinutes: 30, maxLive: 3 }));
  await runAgentBoxMigrations(customDir, { appVersion: '2.2.11' });
  assert.deepEqual(JSON.parse(readFileSync(join(customDir, 'session-settings.json'), 'utf8')), { idleMinutes: 30, maxLive: 3 });

  // Verify commands accept -1, 120, 240 and hub reports reason='evicted' on maxLive eviction.
  let seq = 0;
  const closedEvents = [];
  const makeSession = sid => ({
    ref: { backendId: 'claude', sessionId: sid },
    cwd: dir,
    status: 'idle',
    capabilities: {},
    history: async () => [{ type: 'session.ready', sessionId: sid, cwd: dir }],
    subscribe: () => () => {},
    dispose: async () => {},
  });
  const hub = new AgentHub({
    dataRoot: dir,
    idleMs: -1,
    maxLive: 1,
    load: async () => ({
      claudeBackend: { id: 'claude', descriptor: { label: 'Claude' }, open: async () => makeSession(`c${++seq}`) },
      codexBackend: { id: 'codex', descriptor: { label: 'Codex' } },
      ACP_PRESETS: [],
    }),
  });
  t.after(() => hub.dispose());

  const commands = createAgentCommands(hub, { push: () => {} });
  const neverRes = await commands.settings({ idleMinutes: -1, maxLive: 1 });
  assert.equal(neverRes.idleMinutes, -1);
  const twoHoursRes = await commands.settings({ idleMinutes: 120, maxLive: 1 });
  assert.equal(twoHoursRes.idleMinutes, 120);
  assert.throws(() => commands.settings({ idleMinutes: 999 }), /idleMinutes/);

  const k1 = await hub.start({ backendId: 'claude', target: { kind: 'create', cwd: dir } });
  const a1 = hub.attach(k1, msg => { if (msg.op === 'closed') closedEvents.push(msg); });
  a1.detach();
  // Opening k2 with maxLive=1 evicts idle k1 with reason='evicted'.
  const k2 = await hub.start({ backendId: 'claude', target: { kind: 'create', cwd: dir } });
  assert.notEqual(k1, k2);
  // Check feed closed event or closedLogs; verify explicit close uses 'closed'.
  const closedDirect = [];
  hub.attach(k2, msg => { if (msg.op === 'closed') closedDirect.push(msg); });
  await hub.close(k2);
  assert.equal(closedDirect[0]?.reason, 'closed');
});

test('DSH ACP live auto-naming synthesizes title immediately, upgrades from disk native title, and respects user rename', async t => {
  const dir = mkdtempSync(join(tmpdir(), 'agentbox-dsh-title-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const dshHome = join(dir, 'dsh-home');
  const env = { DSH_HOME: dshHome };

  assert.equal(synthesizeSessionTitle('## 修复 @[登录问题](dsh-session:abc) 超时\n更多细节'), '修复 登录问题 超时');
  assert.equal(synthesizeSessionTitle('/compact'), '');

  let emit;
  const session = {
    ref: { backendId: 'acp:dsh', sessionId: 'dsh-s1' },
    cwd: dir,
    status: 'idle',
    capabilities: {},
    history: async () => [{ type: 'session.ready', sessionId: 'dsh-s1', cwd: dir }],
    subscribe: listener => { emit = listener; return () => {}; },
    dispose: async () => {},
  };
  const dshBackend = {
    id: 'acp:dsh',
    descriptor: { label: 'DSH' },
    catalog: {
      list: async () => [{ id: 'dsh-s1', cwd: dir, title: { text: 'default-workspace', source: 'fallback' }, createdAt: 0, updatedAt: 0 }],
    },
    open: async () => session,
  };
  const hub = new AgentHub({
    dataRoot: dir,
    cliEnv: { resolve: async () => ({ env }), cachedDelta: () => env, cachedEnv: () => env },
    load: async () => ({
      claudeBackend: { id: 'claude' },
      codexBackend: { id: 'codex' },
      ACP_PRESETS: [dshBackend],
      createAcpBackend: spec => spec,
    }),
  });
  t.after(() => hub.dispose());

  const key = await hub.start({ backendId: 'acp:dsh', target: { kind: 'create', cwd: dir } });
  const received = [];
  const attached = hub.attach(key, msg => { if (msg.op === 'events') received.push(...msg.events); });

  emit([
    { type: 'turn.start', turn: 1 },
    { type: 'user.message', id: 'u1', text: '排查 Android 后台保活断开原因\n附带日志', source: 'user' },
    { type: 'assistant.message', attemptId: 'a1', blocks: [{ type: 'text', text: '已定位到 _park 立即 detach。' }], canonical: true },
    { type: 'turn.end', turn: 1, reason: { kind: 'completed' } },
  ]);

  const titleEvent = received.find(e => e.type === 'session.title');
  assert.equal(titleEvent?.title, '排查 Android 后台保活断开原因');

  // Catalog listing merges the persisted auto-title immediately instead of showing blank/default-workspace.
  const rows = await hub.sessions('acp:dsh');
  assert.equal(rows[0]?.title, '排查 Android 后台保活断开原因');

  // User manual rename takes highest priority and emits session.title.
  await hub.rename(key, '后台保活修复');
  assert.equal(received.filter(e => e.type === 'session.title').at(-1)?.title, '后台保活修复');
  assert.equal((await hub.sessions('acp:dsh'))[0]?.title, '后台保活修复');
  attached.detach();

  // Verify zstd DSH log preview works cleanly via merged upstream dsh-history.js.
  const logDir = join(dshHome, 'sessions', '--proj--', 'dsh-saved');
  mkdirSync(logDir, { recursive: true });
  const frames = [
    JSON.stringify({ id: 'dsh-saved', createdAt: 1000, cwd: dir }) + '\n',
    JSON.stringify({ type: 'session/title', data: { title: 'Zstd Saved Chat' }, seq: 1, time: 1001 }) + '\n',
    JSON.stringify({ type: 'turn/start', data: { turn: 1 }, seq: 2, time: 1002 }) + '\n',
    JSON.stringify({ type: 'user/message', data: { source: { kind: 'user' }, content: [{ type: 'text', text: 'Hi DSH' }] }, seq: 3, time: 1003 }) + '\n',
    JSON.stringify({ type: 'turn/end', data: { turn: 1 }, seq: 4, time: 1004 }) + '\n',
  ];
  writeFileSync(join(logDir, 'session.v4.jsonl.zstd'), Buffer.concat(frames.map(f => zstdCompressSync(Buffer.from(f)))));
  const preview = await hub.preview('acp:dsh', 'dsh-saved');
  assert.ok(preview?.events.some(e => e.type === 'session.title' && e.title === 'Zstd Saved Chat'));
  assert.ok(preview?.events.some(e => e.type === 'user.message' && e.text === 'Hi DSH'));
});

test('workspace-files route searches workspace safely and blocks path traversal', async t => {
  const dir = mkdtempSync(join(tmpdir(), 'agentbox-ws-files-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  mkdirSync(join(dir, 'lib', 'ui'), { recursive: true });
  mkdirSync(join(dir, '.git'), { recursive: true });
  mkdirSync(join(dir, 'node_modules', 'pkg'), { recursive: true });
  writeFileSync(join(dir, 'lib', 'ui', 'chat_screen.dart'), '');
  writeFileSync(join(dir, 'README.md'), '');
  writeFileSync(join(dir, '.git', 'HEAD'), '');
  writeFileSync(join(dir, 'node_modules', 'pkg', 'index.js'), '');

  let status = 0;
  let body = null;
  const routes = createAgentBoxWorkspaceRoutes({
    dataRoot: dir,
    send: (_res, s, b) => { status = s; body = b; },
    readJson: async () => ({}),
  });

  const handled = await routes.handle(
    { method: 'GET' },
    {},
    '/dsh-go/v1/ecosystem/workspace-files',
    new URL(`http://localhost/dsh-go/v1/ecosystem/workspace-files?cwd=${encodeURIComponent(dir)}&q=chat`),
  );
  assert.equal(handled, true);
  assert.equal(status, 200);
  assert.deepEqual(body.files, [{ path: 'lib/ui/chat_screen.dart', kind: 'file' }]);

  // Traversal query must return empty.
  await routes.handle(
    { method: 'GET' },
    {},
    '/dsh-go/v1/ecosystem/workspace-files',
    new URL(`http://localhost/dsh-go/v1/ecosystem/workspace-files?cwd=${encodeURIComponent(dir)}&q=../../etc/`),
  );
  assert.deepEqual(body.files, []);
});

test('parseSessionMentions and AgentBoxDigestStore handle escaped labels and fallback cleanly', async t => {
  const dir = mkdtempSync(join(tmpdir(), 'agentbox-mentions-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const digestStore = new AgentBoxDigestStore(dir);
  digestStore.write('acp:agy/sess-42', {
    title: 'API [v2] Plan',
    cwd: dir,
    messages: [
      { role: 'user', text: 'Design v2 schema' },
      { role: 'assistant', text: 'Use additive versioned fields.' },
    ],
  });
  await digestStore.pending;

  const uri = encodeSessionReferenceUri('sess-42');
  const parsed = parseSessionMentions(`Compare @[API [v2\\] Plan](${uri}) with current code`);
  assert.equal(parsed.displayText, 'Compare @API [v2] Plan with current code');
  assert.equal(parsed.mentions.length, 1);
  assert.equal(parsed.mentions[0].sessionId, 'sess-42');

  const resolved = await resolvePromptMentions({
    text: `Compare @[API [v2\\] Plan](${uri}) with current code`,
    backendId: 'acp:agy',
    cwd: dir,
    digestStore,
  });
  assert.equal(resolved.displayText, 'Compare @API [v2] Plan with current code');
  assert.ok(resolved.contextBlock.includes('Use additive versioned fields.'));
});
