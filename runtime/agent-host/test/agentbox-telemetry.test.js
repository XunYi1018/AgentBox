import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { zstdCompressSync } from 'node:zlib';

import {
  AgentBoxUsageLedger,
  acpSteerMode,
  canNativeAcpSteer,
  createExternalTurnTelemetryReader,
  dshProjectKey,
  enrichAcpToolInput,
  estimateTextTokens,
  extractAcpFallbackDiffs,
  extractAcpPath,
  extractAcpPromptMetaDurationMs,
  extractAcpUsageUpdate,
  inferAcpToolKind,
  mergeNormalizedUsage,
  normalizeAcpPromptUsage,
  parseAgyUsageJson,
  parseMcodeRemainsJson,
  queryAgentQuota,
  queryAgyQuota,
  queryMcodeQuota,
  queryUsageStats,
  readMcodeAuthToken,
  resolveEffectiveDecodingMs,
  sendNativeAcpSteer,
} from '../lib/agentbox-telemetry.js';
import { AgentHub } from '../lib/agents/hub.js';
import { createCompatLlmRoutes } from '../lib/compat-llm.js';
import { wrapBuiltinMcpProvider } from '../lib/ecosystem.js';

test('官方运行中插话路由：Antigravity 走官方并发 session/prompt 且严禁自定义 RPC', async () => {
  assert.equal(acpSteerMode('agy'), 'agy-prompt');
  assert.equal(acpSteerMode('mcode'), 'mcode-rpc');
  assert.equal(acpSteerMode('pi'), 'pi-rpc');
  assert.equal(acpSteerMode('dsh'), 'queue');
  assert.equal(canNativeAcpSteer('agy'), true);
  assert.equal(canNativeAcpSteer('mcode'), true);
  assert.equal(canNativeAcpSteer('pi'), true);
  assert.equal(canNativeAcpSteer('dsh'), false);

  // sendNativeAcpSteer 严禁向 Antigravity 发送非标准 RPC（agy 仅由 openAcpSession 走官方 session/prompt）
  let called = 0;
  const conn = {
    async request() {
      called += 1;
      return { outcome: 'injected' };
    },
  };
  const res = await sendNativeAcpSteer({
    agentKey: 'agy',
    connection: conn,
    sessionId: 'sess-agy',
    input: { text: '顺便看下日志', clientMessageId: 'm1' },
    promptBlocks: async () => [{ type: 'text', text: '顺便看下日志' }],
  });
  assert.deepEqual(res, { accepted: false, fallbackQueue: true });
  assert.equal(called, 0, '严禁向 Antigravity 发送任何非标准 RPC');
});

test('MiniMax Code 与 Pi Agent 官方原生插话 RPC 及安全降级', async () => {
  const mcodeCalls = [];
  const mcodeRes = await sendNativeAcpSteer({
    agentKey: 'mcode',
    connection: {
      async request(method, params) {
        mcodeCalls.push({ method, params });
        return { ok: true };
      },
    },
    sessionId: 'm-1',
    input: { text: '优先修复单测', clientMessageId: 'cid-1' },
  });
  assert.deepEqual(mcodeRes, { accepted: true, injected: true });
  assert.deepEqual(mcodeCalls, [
    {
      method: 'mcode/session/steer',
      params: { sessionId: 'm-1', text: '优先修复单测', clientRequestId: 'cid-1' },
    },
  ]);

  const piCalls = [];
  const piInjected = await sendNativeAcpSteer({
    agentKey: 'pi',
    connection: {
      async request(method, params) {
        piCalls.push({ method, params });
        return { outcome: 'injected' };
      },
    },
    sessionId: 'pi-1',
    input: { text: '顺便检查边界条件' },
    promptBlocks: async input => [{ type: 'text', text: input.text }],
  });
  assert.deepEqual(piInjected, { accepted: true, injected: true });
  assert.equal(piCalls[0].method, '_session/steering');
  assert.deepEqual(piCalls[0].params._meta, { steering: { idleBehavior: 'promptRequired' } });

  const piFallback = await sendNativeAcpSteer({
    agentKey: 'pi',
    connection: { async request() { return { outcome: 'promptRequired' }; } },
    sessionId: 'pi-1',
    input: { text: '回合已结束' },
    promptBlocks: async input => [{ type: 'text', text: input.text }],
  });
  assert.deepEqual(piFallback, { accepted: false, fallbackQueue: true });
});

test('被动 ACP 工具归一化、路径抽取与结构化 Diff 补齐（覆盖 DSH / Antigravity）', () => {
  assert.equal(
    inferAcpToolKind({ kind: 'other', title: 'edit', rawInput: { file_path: '/root/a.dart', old_string: 'x', new_string: 'y' } }, ['other', {}])[0],
    'Edit',
  );
  assert.equal(
    inferAcpToolKind({ kind: 'other', title: 'write', rawInput: { file_path: '/root/b.dart', content: 'hi' } }, ['other', {}])[0],
    'Write',
  );
  const agyWrite = {
    kind: 'edit',
    title: 'write_to_file',
    rawInput: { TargetFile: '/root/workspace/main.dart', CodeContent: 'void main() {}\n', Overwrite: true },
  };
  assert.equal(inferAcpToolKind(agyWrite, ['Edit', {}])[0], 'Write');
  assert.equal(extractAcpPath(agyWrite), '/root/workspace/main.dart');
  const enriched = enrichAcpToolInput(agyWrite, agyWrite.rawInput);
  assert.equal(enriched.file_path, '/root/workspace/main.dart');
  assert.equal(enriched.content, 'void main() {}\n');
  assert.deepEqual(extractAcpFallbackDiffs(agyWrite, []), [
    { path: '/root/workspace/main.dart', oldText: null, newText: 'void main() {}\n' },
  ]);

  const agyMulti = {
    kind: 'other',
    title: 'multi_replace_file_content',
    rawInput: {
      TargetFile: 'file:///root/workspace/app.dart',
      ReplacementChunks: [
        { TargetContent: 'a = 1', ReplacementContent: 'a = 2' },
        { TargetContent: 'b = 3', ReplacementContent: 'b = 4' },
      ],
    },
  };
  assert.equal(inferAcpToolKind(agyMulti, ['other', {}])[0], 'Edit');
  assert.equal(extractAcpPath(agyMulti), '/root/workspace/app.dart');
  assert.equal(extractAcpFallbackDiffs(agyMulti, []).length, 2);
});

test('Token/缓存归一化、agy usage_update 提取与解码时长物理合理性校验', () => {
  // 非包含式 inputTokens（agy acp / dsh / mcode / pi）
  assert.deepEqual(
    normalizeAcpPromptUsage({
      inputTokens: 1200,
      outputTokens: 300,
      cachedReadTokens: 800,
      thoughtTokens: 90,
      totalTokens: 2300,
    }),
    { input: 1200, output: 300, cacheRead: 800, reasoning: 90 },
  );
  // 包含式 input_tokens（input + output === total 且 cacheRead > 0）：自动扣减避免重复计入
  assert.deepEqual(
    normalizeAcpPromptUsage({
      input_tokens: 10415,
      output_tokens: 657,
      thinking_tokens: 616,
      cache_read_tokens: 8113,
      total_tokens: 11072,
    }),
    { input: 2302, output: 657, cacheRead: 8113, reasoning: 616 },
  );

  // 官方 agy acp usage_update._meta.antigravity.turnUsage
  assert.deepEqual(
    extractAcpUsageUpdate({
      sessionUpdate: 'usage_update',
      used: 16915,
      size: 1048576,
      _meta: {
        antigravity: {
          turnUsage: {
            inputTokens: 5828,
            outputTokens: 1087,
            cachedReadTokens: 10000,
            cachedWriteTokens: 0,
            thoughtTokens: 947,
            totalTokens: 16915,
          },
        },
      },
    }),
    { input: 5828, output: 1087, cacheRead: 10000, cacheWrite: 0, reasoning: 947 },
  );

  assert.deepEqual(
    mergeNormalizedUsage({ input: 100, output: 20, cacheRead: 500 }, { input: 50, output: 30, cacheRead: 600 }),
    { input: 150, output: 50, cacheRead: 1100 },
  );

  // mcode _meta.durationMs
  assert.equal(
    extractAcpPromptMetaDurationMs({ _meta: { 'minimax-code/turn': { durationMs: 4200 } } }),
    4200,
  );

  // 正常流式 delta 优先
  assert.equal(resolveEffectiveDecodingMs({ deltaMs: 4000, activeModelMs: 9000, outputTokens: 200 }), 4000);
  // 多步工具回合中短尾 569ms / 2733 tokens = 4803 t/s（失真）→ 回退至无工具阻塞的 activeModelMs
  assert.equal(resolveEffectiveDecodingMs({ deltaMs: 569, activeModelMs: 28000, outputTokens: 2733 }), 28000);
  // 单 chunk deltaMs = 0 → 回退至 providerDurationMs
  assert.equal(resolveEffectiveDecodingMs({ deltaMs: 0, providerDurationMs: 1813, activeModelMs: 3000, outputTokens: 332 }), 1813);

  assert.ok(estimateTextTokens('你好世界 hello world') > 0);
});

test('DSH 与 Pi 只读落盘遥测回补（完整恢复 cacheRead 与真实 tokens/s，恢复会话不重复入账）', () => {
  const fakeHome = mkdtempSync(join(tmpdir(), 'agentbox-ext-telemetry-'));
  try {
    // 1) DSH session.v4.jsonl.zstd
    const cwd = '/sdcard/Antigravity';
    const dshSessId = 'e5c5e9fa-c04a-4633-8390-914240b7ae96';
    const dshDir = join(fakeHome, '.dsh', 'sessions', dshProjectKey(cwd), dshSessId);
    mkdirSync(dshDir, { recursive: true });
    const dshLines = [
      JSON.stringify({
        type: 'assistant/message',
        seq: 10,
        data: {
          turn: 1,
          step: 1,
          usage: { inputTokens: 1000, outputTokens: 100, cacheReadTokens: 5000, totalTokens: 6100 },
          stream: [{ type: 'chunk', time: 1000 }, { type: 'chunk', time: 2000 }],
        },
      }),
      JSON.stringify({
        type: 'assistant/message',
        seq: 20,
        data: {
          turn: 2,
          step: 1,
          usage: { inputTokens: 93, outputTokens: 332, cacheReadTokens: 110464, totalTokens: 110889 },
          stream: [
            { type: 'chunk', time: 1797784941067 },
            { type: 'reasoning-chunks', time0: 1797784941068, dt: [201, 203, 195, 161] },
            { type: 'chunk', time: 1797784942880 },
          ],
        },
      }),
      JSON.stringify({
        type: 'assistant/message',
        seq: 25,
        data: {
          turn: 2,
          step: 2,
          usage: { inputTokens: 149, outputTokens: 304, cacheReadTokens: 110848, totalTokens: 111301 },
          stream: [
            { type: 'chunk', time: 1797784943927 },
            { type: 'chunk', time: 1797784945573 },
          ],
        },
      }),
    ];
    // 先仅写 turn 1 模拟 resume 时的旧历史，seed 后再追加 turn 2
    writeFileSync(join(dshDir, 'session.v4.jsonl.zstd'), zstdCompressSync(Buffer.from(`${dshLines[0]}\n`, 'utf8')));
    const dshReader = createExternalTurnTelemetryReader('dsh', { sessionId: dshSessId, cwd, homeDir: fakeHome });
    dshReader.seed();
    assert.equal(dshReader.readTurn(), null, 'seed 后无新增步骤不应重复计数');

    writeFileSync(join(dshDir, 'session.v4.jsonl.zstd'), zstdCompressSync(Buffer.from(`${dshLines.join('\n')}\n`, 'utf8')));
    const dshTurn2 = dshReader.readTurn();
    assert.deepEqual(dshTurn2, {
      usage: { input: 242, output: 636, cacheRead: 221312 },
      decodingMs: (1797784942880 - 1797784941067) + (1797784945573 - 1797784943927),
    });
    assert.equal(dshReader.readTurn(), null);

    // 2) Pi session jsonl
    const piSessId = '01a28ec4-e7e5-7475-92c8-c8f5840dcf65';
    const piDir = join(fakeHome, '.pi', 'agent', 'sessions', '--root-workspace--');
    mkdirSync(piDir, { recursive: true });
    const piFile = join(piDir, `2026-12-19T14-46-38-822Z_${piSessId}.jsonl`);
    const piLine1 = JSON.stringify({
      type: 'message',
      id: 'old-1',
      message: {
        role: 'assistant',
        usage: { input: 500, output: 10, cacheRead: 100, cacheWrite: 0, reasoning: 0, cost: { total: 0.001 } },
        durationMs: 500,
      },
    });
    const piLine2 = JSON.stringify({
      type: 'message',
      id: 'new-2',
      message: {
        role: 'assistant',
        usage: { input: 1200, output: 240, cacheRead: 18000, cacheWrite: 300, reasoning: 60, cost: { total: 0.012 } },
        durationMs: 2400,
      },
    });
    writeFileSync(piFile, `${piLine1}\n`, 'utf8');
    const piReader = createExternalTurnTelemetryReader('pi', { sessionId: piSessId, cwd: '/root/workspace', homeDir: fakeHome });
    piReader.seed();
    assert.equal(piReader.readTurn(), null);

    writeFileSync(piFile, `${piLine1}\n${piLine2}\n`, 'utf8');
    const piTurn = piReader.readTurn();
    assert.deepEqual(piTurn, {
      usage: { input: 1200, output: 240, cacheRead: 18000, cacheWrite: 300, reasoning: 60 },
      decodingMs: 2400,
      costDelta: 0.012,
    });
  } finally {
    rmSync(fakeHome, { recursive: true, force: true });
  }
});

test('Antigravity 官方 `agy usage --json` 余量额度解析与异常状态处理', async () => {
  const sampleStdout = JSON.stringify({
    conversation_id: '',
    status: 'SUCCESS',
    command: {
      name: 'usage',
      data: {
        description: 'Within each group, models share a weekly limit and a 5-hour limit.',
        groups: [
          {
            name: 'Gemini Models',
            description: 'Models within this group: Gemini Neon, Gemini Carbon',
            buckets: [
              {
                id: 'gemini-weekly',
                name: 'Weekly Limit Remaining',
                window: 'weekly',
                remaining_fraction: 0.69037,
                reset_time: '2026-12-27T03:05:00Z',
              },
              {
                id: 'gemini-5h',
                name: 'Five Hour Limit Remaining',
                window: '5h',
                remaining_fraction: 0.55571,
                reset_time: '2026-12-20T20:47:11Z',
              },
            ],
          },
          {
            name: 'Claude and GPT models',
            description: 'Models within this group: Claude Opus 5.5, Claude Sonnet 5.5',
            buckets: [
              { id: '3p-5h', name: 'Five Hour Limit Remaining', window: '5h', remaining_fraction: 1 },
            ],
          },
        ],
      },
    },
  });

  const parsed = parseAgyUsageJson(sampleStdout);
  assert.equal(parsed.ok, true);
  assert.equal(parsed.groups.length, 2);
  // 5h 窗口排序在 weekly 之前
  assert.equal(parsed.groups[0].buckets[0].id, 'gemini-5h');
  assert.equal(parsed.groups[0].buckets[0].remainingFraction, 0.55571);
  assert.equal(parsed.groups[0].buckets[1].id, 'gemini-weekly');
  assert.equal(parsed.groups[0].buckets[1].resetTime, '2026-12-27T03:05:00Z');

  // queryAgyQuota 严格传递官方 ['usage', '--json'] 参数
  const calls = [];
  const res = await queryAgyQuota({
    agyBin: '/usr/local/bin/agy',
    execFileFn: async (bin, args) => {
      calls.push({ bin, args });
      return { stdout: sampleStdout, stderr: '' };
    },
  });
  assert.equal(res.ok, true);
  assert.deepEqual(calls, [{ bin: '/usr/local/bin/agy', args: ['usage', '--json'] }]);

  // 未登录诊断
  const unauth = await queryAgyQuota({
    agyBin: '/usr/local/bin/agy',
    execFileFn: async () => {
      const e = new Error('You are not logged into Antigravity.');
      e.stderr = 'You are not logged into Antigravity.';
      throw e;
    },
  });
  assert.equal(unauth.ok, false);
  assert.equal(unauth.status, 'not-signed-in');
});

test('持久化用量账本（支持显式 decodingMs 回报与实时清空一致）', () => {
  const dir = mkdtempSync(join(tmpdir(), 'agentbox-ledger-'));
  try {
    const ledger = new AgentBoxUsageLedger(dir);
    const liveDsh = { key: 'acp:dsh/s1', backendId: 'acp:dsh', model: 'DeepSeek-Flash' };
    const t0 = Date.now() - 5000;
    ledger.observe(liveDsh, [
      { type: 'turn.start', turn: 1, time: t0 },
      { type: 'assistant.attempt.start', attemptId: 'a1', turn: 1, time: t0 + 100 },
      { type: 'assistant.delta', attemptId: 'a1', turn: 1, time: t0 + 2500, delta: { kind: 'text', text: '单块提交回复' } },
      { type: 'assistant.message', attemptId: 'a1', turn: 1, time: t0 + 2500, firstTokenTime: t0 + 2500, lastTokenTime: t0 + 2500 },
      { type: 'usage', turn: 1, time: t0 + 2600, decodingMs: 2000, usage: { input: 200, output: 300, cacheRead: 19800 } },
      { type: 'turn.end', turn: 1, time: t0 + 2600, decodingMs: 2000, usage: { input: 200, output: 300, cacheRead: 19800 } },
    ]);

    const stats = ledger.query({ days: 7 });
    assert.equal(stats.today.cacheRead, 19800);
    assert.equal(stats.today.cacheHitRate, 0.99);
    assert.equal(stats.today.tokensPerSec, 150); // 300 / 2.0s
    assert.equal(stats.today.exactTurns, 1);

    const onDisk = queryUsageStats(dir, { days: 7 });
    assert.equal(onDisk.allTime.cacheRead, 19800);

    assert.deepEqual(ledger.reset(), { ok: true });
    assert.equal(ledger.query({ days: 7 }).allTime.total, 0);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test('AgentHub: Antigravity 官方原生运行中插话（即使存在 followup 排队也不阻塞）与 DSH 优先插队', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'agentbox-hub-'));
  const agySubmits = [];
  const dshSubmits = [];
  let dshListener;
  const makeFakeSession = backendId => {
    if (backendId === 'acp:dsh') {
      return {
        ref: { backendId, sessionId: 'dsh-1', cwd: dir },
        status: 'running',
        capabilities: { steer: false },
        async history() { return []; },
        subscribe(fn) { dshListener = fn; return () => {}; },
        async submit(input, placement) {
          dshSubmits.push({ input, placement });
          return { accepted: true };
        },
        async dispose() {},
      };
    }
    return {
      ref: { backendId, sessionId: 'agy-1', cwd: dir },
      status: 'running',
      capabilities: { steer: true },
      async history() { return []; },
      subscribe() { return () => {}; },
      async submit(input, placement) {
        agySubmits.push({ input, placement });
        return { accepted: true, steered: placement === 'steer' };
      },
      async dispose() {},
    };
  };
  const fakeVendor = {
    ACP_PRESETS: [{ key: 'agy', label: 'Antigravity', command: 'agy', args: ['acp'] }],
    claudeBackend: { id: 'claude', label: 'Claude', detect: async () => ({ installed: false }), open: async () => makeFakeSession('claude') },
    codexBackend: { id: 'codex', label: 'Codex', detect: async () => ({ installed: false }), open: async () => makeFakeSession('codex') },
    createAcpBackend: spec => ({
      id: `acp:${spec.key}`,
      label: spec.label,
      kind: 'acp',
      detect: async () => ({ installed: true }),
      open: async () => makeFakeSession(`acp:${spec.key}`),
    }),
  };

  const hub = new AgentHub({ dataRoot: dir, load: async () => fakeVendor, peers: [] });
  try {
    // 1) Antigravity：先排队一条 followup，再发一条 steer → steer 仍直接进入运行中会话而非卡在队列！
    const agyKey = await hub.start({ backendId: 'acp:agy', target: { kind: 'create', cwd: dir } });
    const agyCaps = await hub.capabilities(agyKey);
    assert.equal(agyCaps.steer, true);

    await hub.submit(agyKey, { text: '本轮后再做的事', clientMessageId: 'f-agy' }, 'followup');
    const steerRes = await hub.submit(agyKey, { text: '立刻修正方向', clientMessageId: 's-agy' }, 'steer');
    assert.equal(steerRes.accepted, true);
    assert.equal(agySubmits.length, 1);
    assert.equal(agySubmits[0].placement, 'steer');
    assert.equal(agySubmits[0].input.text, '立刻修正方向');

    // 2) DSH ACP（上游单回合互斥）：steer 排在 followup 之前且支持撤销
    const dshKey = await hub.start({ backendId: 'acp:dsh', target: { kind: 'create', cwd: dir } });
    const dshCaps = await hub.capabilities(dshKey);
    assert.equal(dshCaps.steer, false);
    assert.equal(dshCaps.queues, true);

    const pushed = [];
    const attached = hub.attach(dshKey, msg => {
      if (msg.op === 'events') pushed.push(...msg.events);
    });
    await hub.submit(dshKey, { text: '普通排队消息', clientMessageId: 'f1' }, 'followup');
    await hub.submit(dshKey, { text: '紧要插话内容', clientMessageId: 's1' }, 'steer');
    assert.equal(dshSubmits.length, 0);
    const pendingEvents = pushed.filter(e => e.type === 'pending.changed');
    const latestPending = pendingEvents.at(-1);
    assert.deepEqual(
      latestPending.items.map(i => [i.id, i.placement]),
      [['s1', 'steer'], ['f1', 'followup']],
    );

    const dequeued = hub.dequeue(dshKey, 's1');
    assert.deepEqual(dequeued, { removed: true });
    attached.detach();
    assert.ok(typeof dshListener === 'function');
  } finally {
    await hub.dispose();
    rmSync(dir, { recursive: true, force: true });
  }
});

test('端到端 openAcpSession: 官方 agy acp 并发 session/prompt 直接插入当前回合且不提前结束', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'agentbox-agy-e2e-'));
  const mockAgyPath = join(dir, 'mock-agy-acp.mjs');
  writeFileSync(
    mockAgyPath,
    `import { createInterface } from 'node:readline';
const rl = createInterface({ input: process.stdin });
const send = obj => process.stdout.write(JSON.stringify(obj) + '\\n');
let activePromptId = null;
rl.on('line', line => {
  if (!line.trim()) return;
  const msg = JSON.parse(line);
  if (msg.method === 'initialize') {
    send({
      jsonrpc: '2.0',
      id: msg.id,
      result: {
        protocolVersion: 1,
        agentInfo: { name: 'Antigravity ACP Server', version: '1.6.1' },
        agentCapabilities: {
          promptCapabilities: { image: true, audio: true, embeddedContext: true },
          _meta: { antigravity: { turnUsage: true } },
        },
        authMethods: [
          { id: 'oauth-personal', name: 'Continue with Google' },
          { id: 'gemini-api-key', name: 'Gemini API key' },
        ],
      },
    });
    return;
  }
  if (msg.method === 'authenticate') {
    send({ jsonrpc: '2.0', id: msg.id, result: {} });
    return;
  }
  if (msg.method === 'session/new') {
    send({ jsonrpc: '2.0', id: msg.id, result: { sessionId: 'agy-e2e-1' } });
    return;
  }
  if (msg.method === 'session/prompt') {
    if (activePromptId !== null) {
      // 官方 agy acp 并发转向行为：旧 prompt 立刻返回无 usage 的 end_turn，回合转交新 prompt
      const prevId = activePromptId;
      activePromptId = msg.id;
      send({ jsonrpc: '2.0', id: prevId, result: { stopReason: 'end_turn' } });
      setTimeout(() => {
        send({
          jsonrpc: '2.0',
          method: 'session/update',
          params: {
            sessionId: 'agy-e2e-1',
            update: { sessionUpdate: 'agent_message_chunk', content: { type: 'text', text: '已结合插话完成处理' } },
          },
        });
        send({
          jsonrpc: '2.0',
          method: 'session/update',
          params: {
            sessionId: 'agy-e2e-1',
            update: {
              sessionUpdate: 'usage_update',
              used: 15000,
              size: 1048576,
              _meta: {
                antigravity: {
                  turnUsage: {
                    inputTokens: 2000,
                    outputTokens: 200,
                    cachedReadTokens: 12000,
                    thoughtTokens: 80,
                    totalTokens: 14200,
                  },
                },
              },
            },
          },
        });
        send({
          jsonrpc: '2.0',
          id: activePromptId,
          result: {
            stopReason: 'end_turn',
            usage: {
              inputTokens: 2000,
              outputTokens: 200,
              cachedReadTokens: 12000,
              thoughtTokens: 80,
              totalTokens: 14200,
            },
          },
        });
        activePromptId = null;
      }, 260);
      return;
    }
    activePromptId = msg.id;
    send({
      jsonrpc: '2.0',
      method: 'session/update',
      params: {
        sessionId: 'agy-e2e-1',
        update: { sessionUpdate: 'agent_thought_chunk', content: { type: 'text', text: '正在执行第 1 步...' } },
      },
    });
  }
});
`,
    'utf8',
  );

  const vendor = await import('../lib/vendor/agent-backends/agent-backends.mjs');
  const backend = vendor.createAcpBackend({
    key: 'agy',
    label: 'Antigravity',
    command: process.execPath,
    args: [mockAgyPath],
  });
  const session = await backend.open(
    { kind: 'create', cwd: dir },
    { cwd: dir, dataDir: dir, locale: () => 'zh', debug() {}, warn() {}, stderr() {} },
  );
  const events = [];
  const unsub = session.subscribe(batch => events.push(...batch));
  try {
    assert.equal(session.capabilities.steer, true);
    const first = await session.submit({ text: '写一段总结', clientMessageId: 'u-1' }, 'turn');
    assert.equal(first.accepted, true);
    await new Promise(r => setTimeout(r, 80));
    assert.equal(session.status, 'running');

    // 在第 1 轮运行中直接插话（官方并发 session/prompt）
    const steered = await session.submit({ text: '加上关键词 SILVERMOON', clientMessageId: 'u-steer' }, 'steer');
    assert.deepEqual(steered, { accepted: true, steered: true });
    // 交接后立即检查：回合仍处于 running，绝不能被旧 prompt 的 end_turn 提前关闭！
    await new Promise(r => setTimeout(r, 60));
    assert.equal(session.status, 'running');
    assert.equal(events.filter(e => e.type === 'turn.end').length, 0);

    // 等待最终完成
    const deadline = Date.now() + 3000;
    while (session.status !== 'idle' && Date.now() < deadline) {
      await new Promise(r => setTimeout(r, 30));
    }
    assert.equal(session.status, 'idle');
    const turnEnds = events.filter(e => e.type === 'turn.end');
    assert.equal(turnEnds.length, 1, '整个插话过程只应结算为同一个完整回合');
    assert.equal(turnEnds[0].usage.cacheRead, 12000);
    assert.equal(turnEnds[0].usage.output, 200);
    assert.ok(turnEnds[0].decodingMs >= 200, `应计算出有效 decodingMs，实际为 ${turnEnds[0].decodingMs}`);
    assert.ok(events.some(e => e.type === 'user.message' && e.source === 'steer' && e.id === 'u-steer'));
  } finally {
    unsub();
    await session.dispose();
    rmSync(dir, { recursive: true, force: true });
  }
});

test('MiniMax Code 官方 Token Plan 余量额度解析、只读凭证加载与刷新倒计时计算', async () => {
  const now = Date.UTC(2026, 11, 20, 18, 0, 0); // 2026-12-20T18:00:00Z
  const raw = {
    model_remains: [
      {
        model_name: 'general',
        start_time: now - 7_200_000,
        end_time: now + 10_380_000, // 2h53m 后刷新
        remains_time: 10_380_000,
        current_interval_status: 1,
        current_interval_remaining_percent: 85,
        weekly_end_time: now + 597_600_000,
        weekly_remains_time: 597_600_000,
        current_weekly_status: 3, // 不限量
        current_weekly_remaining_percent: 100,
      },
      {
        model_name: 'video',
        end_time: now + 3_600_000,
        remains_time: 3_600_000,
        current_interval_status: 1,
        current_interval_total_count: 10,
        current_interval_usage_count: 7,
      },
    ],
    base_resp: { status_code: 0, status_msg: 'success' },
  };
  const parsed = parseMcodeRemainsJson(raw, { now, region: 'cn' });
  assert.equal(parsed.ok, true);
  assert.equal(parsed.agent, 'acp:mcode');
  assert.equal(parsed.groups.length, 2);
  const tp = parsed.groups[0];
  assert.equal(tp.name, 'MiniMax Token Plan');
  assert.equal(tp.buckets.length, 2);
  assert.equal(tp.buckets[0].window, '5h');
  assert.equal(tp.buckets[0].remainingFraction, 0.85);
  assert.equal(tp.buckets[0].unlimited, false);
  assert.equal(tp.buckets[0].remainsMs, 10_380_000);
  assert.equal(tp.buckets[0].resetTime, new Date(now + 10_380_000).toISOString());
  assert.equal(tp.buckets[1].window, 'weekly');
  assert.equal(tp.buckets[1].unlimited, true);
  assert.equal(parsed.groups[1].buckets[0].remainingAmount, 7);
  assert.equal(parsed.groups[1].buckets[0].limitAmount, 10);

  // 验证只读读取 ~/.minimax/auth/prod/cn/mcode-public/auth.json + queryAgentQuota 分发
  const fakeHome = mkdtempSync(join(tmpdir(), 'agentbox-mcode-auth-'));
  try {
    const nsDir = join(fakeHome, '.minimax', 'auth', 'prod', 'cn', 'mcode-public');
    mkdirSync(nsDir, { recursive: true });
    writeFileSync(join(nsDir, 'auth-state.json'), JSON.stringify({
      schemaVersion: 2,
      status: 'authenticated',
      region: 'cn',
      expiresAtMs: Date.now() + 3_600_000,
    }), 'utf8');
    writeFileSync(join(nsDir, 'auth.json'), JSON.stringify({
      schemaVersion: 1,
      records: { 'com.minimax.mcode.oauth.prod.cn\0abc': JSON.stringify({ accessToken: 'tok-test-123', expiresAtMs: Date.now() + 3_600_000 }) },
    }), 'utf8');

    const auth = readMcodeAuthToken({ homeDir: fakeHome, env: {} });
    assert.equal(auth.token, 'tok-test-123');
    assert.equal(auth.region, 'cn');
    assert.equal(auth.expired, false);

    let calledUrl = '';
    let calledAuth = '';
    const live = await queryAgentQuota('acp:mcode', {
      homeDir: fakeHome,
      env: {},
      fetchFn: async (u, init) => {
        calledUrl = String(u);
        calledAuth = init?.headers?.Authorization || '';
        return { ok: true, status: 200, json: async () => raw };
      },
    });
    assert.ok(calledUrl.startsWith('https://www.minimaxi.com/v1/api/openplatform/coding_plan/remains'));
    assert.equal(calledAuth, 'Bearer tok-test-123');
    assert.equal(live.ok, true);
    assert.equal(live.groups[0].buckets[0].remainingFraction, 0.85);
    assert.equal(live.groups[0].buckets[1].unlimited, true);
  } finally {
    rmSync(fakeHome, { recursive: true, force: true });
  }
});

test('Antigravity 纯官方桥梁隔离：内置 phone MCP 对 acp:agy 零注入 & 酒馆 auto 不默认选 acp:agy', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'agentbox-agy-guard-'));
  try {
    const wrapped = wrapBuiltinMcpProvider(dir, async () => [{ name: 'phone', command: 'node', args: ['relay.cjs'] }]);
    const forAgy = await wrapped('/work', 'k1', 'acp:agy');
    const forMcode = await wrapped('/work', 'k2', 'acp:mcode');
    assert.deepEqual(forAgy, [], 'Antigravity 不得自动注入宿主内置 phone MCP');
    assert.equal(forMcode.length, 1);

    // 验证酒馆 compat-llm auto 选择跳过 acp:agy
    let openedBackend = null;
    const fakeHub = {
      async listSnapshot() {
        return {
          backends: [
            { id: 'acp:agy', installed: true, signInMissing: false },
            { id: 'acp:mcode', installed: true, signInMissing: false },
          ],
        };
      },
      async start(opts) {
        openedBackend = opts.backendId;
        throw new Error('stop-after-select');
      },
    };
    let statusCode = 0;
    const routes = createCompatLlmRoutes({
      getHub: () => fakeHub,
      send: (_res, code) => { statusCode = code; },
      readJson: async () => ({ model: 'auto', stream: false, messages: [{ role: 'user', content: 'hi' }] }),
      error: (_res, code) => { statusCode = code; },
    });
    const fakeReq = { method: 'POST', once() {} };
    const fakeRes = { writableEnded: false, destroyed: false, setHeader() {}, writeHead() {}, write() {}, end() {} };
    await routes.handle(fakeReq, fakeRes, '/dsh-go/v1/compat/v1/chat/completions');
    assert.equal(openedBackend, 'acp:mcode', 'auto 模式应跳过 acp:agy 并优先选择其他已登录 Agent');
    assert.ok(statusCode >= 400);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});
