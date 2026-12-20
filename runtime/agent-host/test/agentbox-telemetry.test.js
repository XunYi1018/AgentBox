import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

import {
  AgentBoxUsageLedger,
  canNativeAcpSteer,
  enrichAcpToolInput,
  estimateTextTokens,
  extractAcpFallbackDiffs,
  extractAcpPath,
  inferAcpToolKind,
  normalizeAcpPromptUsage,
  queryUsageStats,
  sendNativeAcpSteer,
} from '../lib/agentbox-telemetry.js';
import { AgentHub } from '../lib/agents/hub.js';

test('Antigravity (acp:agy) 绝对无侵入守卫：严禁原生 RPC 注入或探测', async () => {
  assert.equal(canNativeAcpSteer('agy', { agentCapabilities: { steer: true } }), false);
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
  assert.equal(canNativeAcpSteer('mcode'), true);
  assert.equal(canNativeAcpSteer('pi'), true);
  assert.equal(canNativeAcpSteer('dsh'), false);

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
  // DSH ACP: kind="other", title="edit" / "write"
  assert.equal(
    inferAcpToolKind({ kind: 'other', title: 'edit', rawInput: { file_path: '/root/a.dart', old_string: 'x', new_string: 'y' } }, ['other', {}])[0],
    'Edit',
  );
  assert.equal(
    inferAcpToolKind({ kind: 'other', title: 'write', rawInput: { file_path: '/root/b.dart', content: 'hi' } }, ['other', {}])[0],
    'Write',
  );
  // Antigravity: write_to_file / multi_replace_file_content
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

test('Token 归一化、估算与持久化用量账本（含内存即时查询与清空一致性）', () => {
  assert.deepEqual(
    normalizeAcpPromptUsage({
      inputTokens: 1200,
      outputTokens: 300,
      cachedReadTokens: 800,
      thoughtTokens: 90,
    }),
    { input: 1200, output: 300, cacheRead: 800, reasoning: 90 },
  );
  assert.ok(estimateTextTokens('你好世界 hello world') > 0);

  const dir = mkdtempSync(join(tmpdir(), 'agentbox-ledger-'));
  try {
    const ledger = new AgentBoxUsageLedger(dir);
    const liveAgy = { key: 'acp:agy/s1', backendId: 'acp:agy', model: 'gemini-4-neon' };
    const t0 = Date.now() - 5000;
    ledger.observe(liveAgy, [
      { type: 'turn.start', turn: 1, time: t0 },
      { type: 'assistant.attempt.start', attemptId: 'a1', turn: 1, time: t0 + 100 },
      { type: 'assistant.delta', attemptId: 'a1', turn: 1, time: t0 + 500, delta: { kind: 'text', text: '正在修改文件' } },
      { type: 'assistant.message', attemptId: 'a1', turn: 1, time: t0 + 1500, firstTokenTime: t0 + 500, lastTokenTime: t0 + 1500 },
      { type: 'tool.call', callId: 'c1', turn: 1, name: 'Edit', argsJson: JSON.stringify({ file_path: '/root/a.dart' }), time: t0 + 1600 },
      { type: 'tool.result', callId: 'c1', turn: 1, isError: false, presentation: { card: 'diff', diffs: [{ path: '/root/a.dart', oldText: '1', newText: '2' }] }, time: t0 + 1800 },
      { type: 'assistant.attempt.start', attemptId: 'a2', turn: 1, time: t0 + 1900 },
      { type: 'assistant.delta', attemptId: 'a2', turn: 1, time: t0 + 2000, delta: { kind: 'text', text: '已完成全部修改。' } },
      { type: 'assistant.message', attemptId: 'a2', turn: 1, time: t0 + 3000, firstTokenTime: t0 + 2000, lastTokenTime: t0 + 3000 },
      { type: 'usage', turn: 1, time: t0 + 3100, usage: { input: 2000, output: 200, cacheRead: 1000, reasoning: 50 } },
      { type: 'turn.end', turn: 1, time: t0 + 3100, usage: { input: 2000, output: 200, cacheRead: 1000, reasoning: 50 } },
    ]);

    // 不等待 500ms debounce，query() 必须立即可见且同时已刷盘
    const stats = ledger.query({ days: 7 });
    assert.equal(stats.today.turns, 1);
    assert.equal(stats.today.steps, 2);
    assert.equal(stats.today.toolCalls, 1);
    assert.equal(stats.today.changedFiles, 1);
    assert.equal(stats.today.input, 2000);
    assert.equal(stats.today.output, 200);
    assert.equal(stats.today.cacheRead, 1000);
    assert.equal(stats.today.reasoning, 50);
    assert.equal(stats.today.total, 3200);
    assert.equal(stats.today.exactTurns, 1);
    assert.equal(stats.today.estimatedTurns, 0);
    assert.equal(stats.today.tokensPerSec, 100); // 200 tokens / 2.0s decoding
    assert.equal(stats.byBackend.allTime[0].key, 'acp:agy');
    assert.equal(stats.byModel[0].model, 'gemini-4-neon');

    // 从磁盘重新读取一致
    const onDisk = queryUsageStats(dir, { days: 7 });
    assert.equal(onDisk.allTime.total, 3200);

    // 清空后再写入新轮次，严禁复活旧数据
    assert.deepEqual(ledger.reset(), { ok: true });
    assert.equal(ledger.query({ days: 7 }).allTime.total, 0);
    ledger.observe({ key: 'acp:dsh/s2', backendId: 'acp:dsh', model: 'deepseek-chat' }, [
      { type: 'turn.start', turn: 1, time: t0 + 4000 },
      { type: 'assistant.delta', attemptId: 'b1', turn: 1, time: t0 + 4100, delta: { kind: 'text', text: '测试估算输出内容' } },
      { type: 'context.usage', used: 500, max: 128000 },
      { type: 'turn.end', turn: 1, time: t0 + 4600 },
    ]);
    const afterReset = ledger.query({ days: 7 });
    assert.equal(afterReset.allTime.turns, 1);
    assert.equal(afterReset.allTime.estimatedTurns, 1);
    assert.equal(afterReset.byBackend.allTime.length, 1);
    assert.equal(afterReset.byBackend.allTime[0].key, 'acp:dsh');
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test('AgentHub: acp:agy 无侵入优先插队与撤销 + acp:mcode 原生运行中插话', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'agentbox-hub-'));
  let agySubmits = [];
  let mcodeSubmits = [];
  let agyListener;
  const makeFakeSession = backendId => {
    if (backendId === 'acp:agy') {
      return {
        ref: { backendId, sessionId: 'agy-1', cwd: dir },
        status: 'running',
        capabilities: { steer: false },
        async history() { return []; },
        subscribe(fn) { agyListener = fn; return () => {}; },
        async submit(input, placement) {
          agySubmits.push({ input, placement });
          return { accepted: true };
        },
        async dispose() {},
      };
    }
    return {
      ref: { backendId, sessionId: 'mcode-1', cwd: dir },
      status: 'running',
      capabilities: { steer: true },
      async history() { return []; },
      subscribe() { return () => {}; },
      async submit(input, placement) {
        mcodeSubmits.push({ input, placement });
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

  const hub = new AgentHub({ dataRoot: dir, load: async () => fakeVendor });
  try {
    const agyKey = await hub.start({ backendId: 'acp:agy', target: { kind: 'create', cwd: dir } });
    const agyCaps = await hub.capabilities(agyKey);
    assert.equal(agyCaps.steer, false);
    assert.equal(agyCaps.queues, true);

    const pushed = [];
    const attached = hub.attach(agyKey, msg => {
      if (msg.op === 'events') pushed.push(...msg.events);
    });
    try {
      await hub.submit(agyKey, { text: '排队消息 1', clientMessageId: 'q1' }, 'followup');
      await hub.submit(agyKey, { text: '紧急插话 1', clientMessageId: 's1' }, 'steer');
      await hub.submit(agyKey, { text: '紧急插话 2', clientMessageId: 's2' }, 'steer');
      // 严禁在 running 状态下直接把 steer 打给 agy
      assert.equal(agySubmits.length, 0);

      const pendingEvents = pushed.filter(e => e.type === 'pending.changed');
      const latest = pendingEvents.at(-1);
      assert.deepEqual(
        latest.items.map(i => [i.id, i.placement]),
        [['s1', 'steer'], ['s2', 'steer'], ['q1', 'followup']],
      );

      // 一键撤销 s1
      assert.deepEqual(hub.dequeue(agyKey, 's1'), { removed: true });
      const afterDequeue = pushed.filter(e => e.type === 'pending.changed').at(-1);
      assert.deepEqual(
        afterDequeue.items.map(i => [i.id, i.placement]),
        [['s2', 'steer'], ['q1', 'followup']],
      );
      assert.deepEqual(hub.dequeue(agyKey, 'non-existent'), { removed: false });
    } finally {
      attached.detach();
    }

    // MiniMax Code 原生 steer：运行中直接走 session.submit(input, 'steer')
    const mcodeKey = await hub.start({ backendId: 'acp:mcode', target: { kind: 'create', cwd: dir } });
    const mcodeCaps = await hub.capabilities(mcodeKey);
    assert.equal(mcodeCaps.steer, true);
    const mcodeReceipt = await hub.submit(mcodeKey, { text: '立即补充要求', clientMessageId: 'ms1' }, 'steer');
    assert.equal(mcodeReceipt.accepted, true);
    assert.equal(mcodeSubmits.length, 1);
    assert.equal(mcodeSubmits[0].placement, 'steer');
    assert.equal(mcodeSubmits[0].input.text, '立即补充要求');
    assert.ok(agyListener !== undefined);
  } finally {
    await hub.dispose();
    rmSync(dir, { recursive: true, force: true });
  }
});
