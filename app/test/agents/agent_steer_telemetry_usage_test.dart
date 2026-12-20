// v2.2.8 单元测试与组件测试：
// 1. 「插话」默认模式持久化、Antigravity 无侵入优先插队与一键撤销、MiniMax Code 原生插话
// 2. 「步骤」、「改动文件」、「tokens/秒」在实时流式、多步工具与缓存回放下的恢复与准确性
// 3. 「本对话用量」与「全 Agent 累计统计」看板渲染与切换
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/state/agent_backend_state.dart';
import 'package:dsh_app/state/agent_transcript_cache.dart';
import 'package:dsh_app/state/chat_state.dart' show SendMode;
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/ui/chat/agent/agent_docks.dart';
import 'package:dsh_app/ui/chat/run_info.dart' show speedFigure, tracesTokensPerSecond;
import 'package:dsh_app/ui/chat/turn_summary.dart' show sessionChangesOf;
import 'package:dsh_app/ui/ecosystem/agent_usage_ledger_card.dart';
import 'package:dsh_app/ui/ecosystem/agy_quota_card.dart';
import 'package:dsh_app/ui/session/agent_conversation_panel.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../chat/support/harness.dart' show testTheme;

class _FakeSocket extends StreamView<dynamic> implements WebSocket {
  _FakeSocket(_FakeServer host) : this._(host, StreamController<dynamic>());
  _FakeSocket._(this.host, this.incoming) : super(incoming.stream);

  final _FakeServer host;
  final StreamController<dynamic> incoming;

  void push(Map<String, Object?> frame) {
    if (!incoming.isClosed) incoming.add(jsonEncode(frame));
  }

  @override
  void add(dynamic data) {
    final req = jsonDecode(data as String) as Map<String, Object?>;
    host.requests.add(req);
    final op = req['op'];
    if (op == 'link') {
      push({
        'id': req['id'],
        'ok': false,
        'error': {'code': 'unknown-op', 'message': 'no links'},
      });
      return;
    }
    final handler = host.handlers[op];
    if (handler != null) {
      handler(req, this);
    } else {
      push({'id': req['id'], 'ok': true, 'result': <String, Object?>{}});
    }
  }

  @override
  Future<void> close([int? code, String? reason]) async {
    if (!incoming.isClosed) unawaited(incoming.close());
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeServer {
  final requests = <Map<String, Object?>>[];
  final handlers = <String, void Function(Map<String, Object?> req, _FakeSocket socket)>{};
  _FakeSocket? lastSocket;

  DshClient client() => DshClient(_FakeConn(this));
}

class _FakeConn extends DshConnection {
  _FakeConn(this.server) : super(Uri.parse('http://127.0.0.1:9'));
  final _FakeServer server;

  @override
  Future<WebSocket> connectWebSocket(String path, {Duration? timeout}) async =>
      server.lastSocket = _FakeSocket(server);
}

class _FixedChoice extends AgentBackendChoiceController {
  _FixedChoice(this._backend);
  final String _backend;
  @override
  String? build() => _backend;
}

class _FixedHost extends ActiveHostController {
  _FixedHost(this._host);
  final HostRef _host;
  @override
  HostRef build() => _host;
}

class _FakeChatController extends AgentChatController {
  _FakeChatController(this._initial);
  final AgentChatView _initial;
  final cancelledIds = <String>[];

  @override
  AgentChatView build() => _initial;

  @override
  Future<bool> cancelQueued(String clientMessageId) async {
    cancelledIds.add(clientMessageId);
    return true;
  }
}

Widget _wrapApp(Widget child, {required List<dynamic> overrides}) => ProviderScope(
  overrides: overrides.cast(),
  child: MaterialApp(
    locale: const Locale('zh'),
    supportedLocales: L10n.supportedLocales,
    localizationsDelegates: const [
      L10n.delegate,
      GlobalMaterialLocalizations.delegate,
      GlobalWidgetsLocalizations.delegate,
      GlobalCupertinoLocalizations.delegate,
    ],
    theme: testTheme(Brightness.light),
    home: Scaffold(body: child),
  ),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    AgentAutoWakeController.resetCache();
    AgentBusySendModeController.resetCache();
  });

  group('遥测修复：步骤、改动文件与 tokens/秒', () {
    test('多步 ACP 回合（含工具执行间隔）精确计算步骤、改动文件与扣除工具等待的 tokens/秒', () {
      const t0 = 1_700_000_000_000;
      final transcript = AgentTranscript()
        ..reset([
          {'type': 'session.ready', 'model': 'gemini-4-neon', 'contextWindow': 512000},
          {'type': 'turn.start', 'turn': 1, 'origin': 'user', 'time': t0},
          {'type': 'user.message', 'id': 'u1', 'seq': 1, 'time': t0, 'source': 'user', 'text': '改一下 main.dart'},
          {'type': 'assistant.attempt.start', 'attemptId': 'a1', 'turn': 1, 'step': 1, 'time': t0 + 100},
          {
            'type': 'assistant.delta',
            'attemptId': 'a1',
            'turn': 1,
            'time': t0 + 500,
            'delta': {'kind': 'text', 'text': '我来修改 '},
          },
          {
            'type': 'assistant.message',
            'attemptId': 'a1',
            'seq': 2,
            'turn': 1,
            'time': t0 + 1500,
            'firstTokenTime': t0 + 500,
            'lastTokenTime': t0 + 1500,
            'blocks': [
              {'type': 'text', 'text': '我来修改 main.dart'},
            ],
          },
          // 工具耗时 5000ms，不能计入模型解码时间
          {
            'type': 'tool.call',
            'callId': 'c1',
            'seq': 3,
            'turn': 1,
            'name': 'replace_file_content',
            'argsJson': jsonEncode({
              'TargetFile': '/root/workspace/lib/main.dart',
              'TargetContent': 'old()',
              'ReplacementContent': 'fresh()',
            }),
            'time': t0 + 1600,
          },
          {
            'type': 'tool.result',
            'callId': 'c1',
            'seq': 4,
            'turn': 1,
            'isError': false,
            'text': 'ok',
            'time': t0 + 6600,
          },
          {'type': 'assistant.attempt.start', 'attemptId': 'a2', 'turn': 1, 'step': 2, 'time': t0 + 6700},
          {
            'type': 'assistant.delta',
            'attemptId': 'a2',
            'turn': 1,
            'time': t0 + 7000,
            'delta': {'kind': 'text', 'text': '已修改完成'},
          },
          {
            'type': 'assistant.message',
            'attemptId': 'a2',
            'seq': 5,
            'turn': 1,
            'time': t0 + 8000,
            'firstTokenTime': t0 + 7000,
            'lastTokenTime': t0 + 8000,
            'blocks': [
              {'type': 'text', 'text': '已修改完成'},
            ],
          },
          {'type': 'context.usage', 'used': 36000, 'max': 512000},
          {
            'type': 'usage',
            'seq': 6,
            'turn': 1,
            'time': t0 + 8100,
            'usage': {'input': 3000, 'output': 200, 'cacheRead': 2000, 'reasoning': 40},
          },
          {
            'type': 'turn.end',
            'turn': 1,
            'time': t0 + 8100,
            'reason': {'kind': 'completed'},
            'usage': {'input': 3000, 'output': 200, 'cacheRead': 2000, 'reasoning': 40},
          },
        ]);

      expect(transcript.turns, hasLength(1));
      final turn = transcript.turns.single;
      expect(turn.steps, 2, reason: '两轮模型响应应计为 2 步');
      expect(turn.usage.input, 5000);
      expect(turn.usage.output, 200);
      expect(turn.usage.reasoning, 40);
      expect(transcript.hasExactUsage, isTrue);
      expect(transcript.hasEstimatedUsage, isFalse);

      // 解码时间 = (1500 - 500) + (8000 - 7000) = 2000ms => 200 / 2.0 = 100.0 tokens/s
      final speed = tracesTokensPerSecond(transcript.turns);
      expect(speed, isNotNull);
      expect(speed!, closeTo(100.0, 0.5));
      expect(speedFigure(speed), '100');

      final changes = sessionChangesOf(transcript.items.whereType<ToolChatItem>());
      expect(changes, hasLength(1));
      expect(changes.single.shownPath, 'lib/main.dart');
      expect(changes.single.added, 1);
      expect(changes.single.removed, 1);
    });

    test('缓存回放（无 delta）与无内联 diff 的写文件工具仍可恢复 tokens/秒 与 改动文件', () {
      const t0 = 1_700_000_010_000;
      final transcript = AgentTranscript()
        ..reset([
          {'type': 'turn.start', 'turn': 1, 'time': t0},
          {
            'type': 'tool.call',
            'callId': 'w1',
            'seq': 1,
            'turn': 1,
            'name': 'write',
            'argsJson': jsonEncode({'file_path': '/root/workspace/notes.md'}),
            'time': t0 + 100,
          },
          {
            'type': 'tool.result',
            'callId': 'w1',
            'seq': 2,
            'turn': 1,
            'isError': false,
            'text': 'written',
            'time': t0 + 200,
          },
          {
            'type': 'assistant.message',
            'attemptId': 'r1',
            'seq': 3,
            'turn': 1,
            'time': t0 + 2200,
            'firstTokenTime': t0 + 1200,
            'lastTokenTime': t0 + 2200,
            'blocks': [
              {'type': 'text', 'text': '已写入 notes.md'},
            ],
          },
          {
            'type': 'turn.end',
            'turn': 1,
            'time': t0 + 2200,
            'reason': {'kind': 'completed'},
            'usage': {'input': 800, 'output': 60, 'estimated': true},
          },
        ]);

      expect(transcript.turns.single.steps, greaterThanOrEqualTo(1));
      expect(transcript.hasEstimatedUsage, isTrue);
      expect(tracesTokensPerSecond(transcript.turns), closeTo(60.0, 0.5));
      final changes = sessionChangesOf(transcript.items.whereType<ToolChatItem>());
      expect(changes, hasLength(1));
      expect(changes.single.shownPath, 'notes.md');
    });

    test('单 chunk 提交（如 DSH ACP）采纳后端回补的 decodingMs 与 cacheRead，恢复精确缓存命中率与 tokens/秒', () {
      const t0 = 1_700_000_020_000;
      final transcript = AgentTranscript()
        ..reset([
          {'type': 'session.ready', 'model': 'DeepSeek-Flash', 'contextWindow': 1048576},
          {'type': 'turn.start', 'turn': 1, 'time': t0},
          {'type': 'assistant.attempt.start', 'attemptId': 'd1', 'turn': 1, 'step': 1, 'time': t0 + 100},
          // 模拟 DSH ACP 单块提交导致 firstTokenTime == lastTokenTime
          {
            'type': 'assistant.message',
            'attemptId': 'd1',
            'seq': 1,
            'turn': 1,
            'time': t0 + 2600,
            'firstTokenTime': t0 + 2600,
            'lastTokenTime': t0 + 2600,
            'blocks': [
              {'type': 'text', 'text': '完整分析报告'},
            ],
          },
          {
            'type': 'usage',
            'seq': 2,
            'turn': 1,
            'time': t0 + 2650,
            'decodingMs': 2500,
            'usage': {'input': 1335, 'output': 500, 'cacheRead': 132864},
          },
          {
            'type': 'turn.end',
            'turn': 1,
            'time': t0 + 2650,
            'decodingMs': 2500,
            'reason': {'kind': 'completed'},
            'usage': {'input': 1335, 'output': 500, 'cacheRead': 132864},
          },
        ]);

      final turn = transcript.turns.single;
      expect(turn.usage.cacheRead, 132864);
      expect(turn.usage.cacheHitRate, closeTo(132864 / (1335 + 132864), 0.001));
      // 500 tokens / 2.5s = 200 tokens/s
      expect(tracesTokensPerSecond(transcript.turns), closeTo(200.0, 0.5));
    });
  });

  group('运行中插话状态与协议', () {
    test('AgentBusySendModeController 默认为插话并持久化切换', () async {
      SharedPreferences.setMockInitialValues({});
      final container = ProviderContainer();
      addTearDown(container.dispose);
      expect(container.read(agentBusySendModeProvider), SendMode.steer);

      await container.read(agentBusySendModeProvider.notifier).set(SendMode.queue);
      expect(container.read(agentBusySendModeProvider), SendMode.queue);

      AgentBusySendModeController.resetCache();
      final c2 = ProviderContainer();
      addTearDown(c2.dispose);
      final sub = c2.listen(agentBusySendModeProvider, (_, _) {});
      addTearDown(sub.close);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(c2.read(agentBusySendModeProvider), SendMode.queue);
    });

    test('acp:agy 运行中插话走官方并发 session/prompt（nativeSteersWhileRunning=true）且支持排队撤销', () async {
      const host = HostRef.ssh('steer-agy');
      final tempDir = await Directory.systemTemp.createTemp('agent_steer_');
      addTearDown(() => tempDir.delete(recursive: true));
      SharedPreferences.setMockInitialValues({agentAutoWakePrefsKey: true});

      final server = _FakeServer();
      server.handlers['open'] = (req, socket) {
        socket.push({
          'id': req['id'],
          'ok': true,
          'result': {
            'key': 'acp:agy/s1',
            'backendId': 'acp:agy',
            'sessionId': 's1',
            'cwd': '/work',
            'status': 'running',
            'capabilities': {'queues': true, 'steer': true},
            'events': [
              {'type': 'turn.start', 'turn': 1, 'time': 1000},
              {'type': 'session.status', 'status': 'running'},
            ],
          },
        });
      };
      server.handlers['submit'] = (req, socket) {
        socket.push({'id': req['id'], 'ok': true, 'result': {'accepted': true}});
      };
      server.handlers['dequeue'] = (req, socket) {
        socket.push({'id': req['id'], 'ok': true, 'result': {'removed': true}});
      };

      final client = server.client();
      addTearDown(client.close);
      final conn = HostConnection(client: client, isLocal: false, kind: HostKind.ssh, hostId: 'steer-agy');
      final container = ProviderContainer(
        overrides: [
          activeHostProvider.overrideWith(() => _FixedHost(host)),
          agentBackendChoiceProvider.overrideWith(() => _FixedChoice('acp:agy')),
          agentBackendsConnectionProvider.overrideWithValue(conn),
          agentTranscriptCacheProvider.overrideWithValue(AgentTranscriptCache(root: () async => tempDir)),
        ],
      );
      addTearDown(container.dispose);

      container.read(agentChatProvider);
      await Future<void>.delayed(const Duration(milliseconds: 40));

      final view = container.read(agentChatProvider);
      expect(view.running, isTrue);
      expect(view.nativeSteersWhileRunning, isTrue, reason: 'Antigravity 官方 agy acp 支持并发 session/prompt 直接运行中插话');
      expect(view.steersWhileRunning, isTrue);

      final ok = await container.read(agentChatProvider.notifier).send('顺便把文档也改一下', steer: true);
      expect(ok, isTrue);
      final submitReq = server.requests.lastWhere((r) => r['op'] == 'submit');
      expect(submitReq['placement'], 'steer');

      final removed = await container.read(agentChatProvider.notifier).cancelQueued('m-test');
      expect(removed, isTrue);
      final dequeueReq = server.requests.lastWhere((r) => r['op'] == 'dequeue');
      expect(dequeueReq['clientMessageId'], 'm-test');
    });
  });

  group('UI 组件验真：插话队列撤销、核心状态数字与用量统计看板', () {
    testWidgets('AgentQueuedSlot 区分标准 ACP 优先插话文案并提供一键撤销', (tester) async {
      final transcript = AgentTranscript()
        ..reset([
          {
            'type': 'pending.changed',
            'items': [
              {'id': 'q-steer-1', 'text': '记得先跑单测再打包', 'placement': 'steer'},
            ],
          },
        ]);
      final fake = _FakeChatController(
        AgentChatView(
          backendId: 'acp:agy',
          transcript: transcript,
          capabilities: const AgentSessionCapabilities(queues: true, steer: false),
        ),
      );
      await tester.pumpWidget(
        _wrapApp(
          Align(alignment: Alignment.bottomRight, child: AgentQueuedSlot(view: fake.build())),
          overrides: [agentChatProvider.overrideWith(() => fake)],
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('记得先跑单测再打包'), findsOneWidget);
      expect(find.text('插话 · 本轮结束后优先插入'), findsOneWidget);
      expect(find.text('撤销'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('queued-cancel-q-steer-1')));
      await tester.pump();
      expect(fake.cancelledIds, ['q-steer-1']);
    });

    testWidgets('AgentConversationPanel 展示非零步骤/改动文件/tokens/秒 与 用量标签页', (tester) async {
      const t0 = 1_700_000_000_000;
      final transcript = AgentTranscript()
        ..reset([
          {'type': 'session.ready', 'model': 'gemini-4-neon', 'contextWindow': 512000},
          {'type': 'turn.start', 'turn': 1, 'time': t0},
          {'type': 'assistant.attempt.start', 'attemptId': 'a1', 'turn': 1, 'time': t0 + 100},
          {
            'type': 'assistant.message',
            'attemptId': 'a1',
            'seq': 1,
            'turn': 1,
            'time': t0 + 1100,
            'firstTokenTime': t0 + 100,
            'lastTokenTime': t0 + 1100,
            'blocks': [
              {'type': 'text', 'text': '已完成修改'},
            ],
          },
          {
            'type': 'tool.call',
            'callId': 'e1',
            'seq': 2,
            'turn': 1,
            'name': 'edit',
            'argsJson': jsonEncode({'file_path': '/root/workspace/a.dart', 'old_string': 'a', 'new_string': 'b'}),
            'time': t0 + 1200,
          },
          {'type': 'tool.result', 'callId': 'e1', 'seq': 3, 'turn': 1, 'isError': false, 'text': 'ok', 'time': t0 + 1300},
          {'type': 'context.usage', 'used': 25600, 'max': 512000},
          {
            'type': 'usage',
            'seq': 4,
            'turn': 1,
            'time': t0 + 1400,
            'usage': {'input': 2000, 'output': 120, 'cacheRead': 1000},
          },
          {'type': 'turn.end', 'turn': 1, 'time': t0 + 1400, 'reason': {'kind': 'completed'}},
        ]);
      final view = AgentChatView(
        backendId: 'acp:agy',
        transcript: transcript,
        session: const AgentLiveSession(
          key: 'acp:agy/s1',
          backendId: 'acp:agy',
          sessionId: 's1',
          cwd: '/root/workspace',
          status: 'idle',
        ),
        capabilities: const AgentSessionCapabilities(queues: true),
      );
      final fake = _FakeChatController(view);
      final fakeStats = AgentUsageStatsSnapshot(
        updatedAt: t0 + 1400,
        todayKey: '2026-12-20',
        today: const AgentUsageBucket(
          turns: 3,
          steps: 5,
          changedFiles: 2,
          input: 12000,
          output: 1500,
          cacheRead: 8000,
          total: 21500,
          exactTurns: 3,
          decodingMs: 15000,
          outputForSpeed: 1500,
          cacheHitRate: 0.4,
          tokensPerSec: 100.0,
        ),
        last7d: const AgentUsageBucket(turns: 8, steps: 14, total: 86000, input: 60000, output: 6000, cacheRead: 20000),
        allTime: const AgentUsageBucket(turns: 20, steps: 42, total: 240000, input: 160000, output: 20000, cacheRead: 60000),
        byBackendToday: const [
          AgentUsageGroupEntry(
            key: 'acp:agy',
            bucket: AgentUsageBucket(
              turns: 2,
              steps: 3,
              changedFiles: 1,
              total: 14000,
              cacheRead: 8400,
              cacheHitRate: 0.72,
              tokensPerSec: 112.0,
            ),
          ),
          AgentUsageGroupEntry(
            key: 'acp:mcode',
            bucket: AgentUsageBucket(
              turns: 1,
              steps: 2,
              changedFiles: 1,
              total: 7500,
              cacheRead: 4200,
              cacheHitRate: 0.65,
              tokensPerSec: 84.0,
            ),
          ),
        ],
      );
      final fakeQuota = AgyQuotaSnapshot(
        ok: true,
        status: 'ok',
        fetchedAt: t0 + 1400,
        groups: [
          AgyQuotaGroup(
            name: 'Gemini Models',
            description: 'Models within this group: Gemini Neon, Gemini Carbon',
            buckets: [
              AgyQuotaBucket(
                id: 'gemini-5h',
                name: 'Five Hour Limit Remaining',
                window: '5h',
                remainingFraction: 0.56,
                resetTime: DateTime(2026, 12, 21, 4, 47),
              ),
              AgyQuotaBucket(
                id: 'gemini-weekly',
                name: 'Weekly Limit Remaining',
                window: 'weekly',
                remainingFraction: 0.69,
                resetTime: DateTime(2026, 12, 27, 11, 5),
              ),
            ],
          ),
          const AgyQuotaGroup(
            name: 'Claude and GPT models',
            description: 'Models within this group: Claude Opus 5.5, Claude Sonnet 5.5',
            buckets: [
              AgyQuotaBucket(id: '3p-5h', name: 'Five Hour Limit Remaining', window: '5h', remainingFraction: 1.0),
              AgyQuotaBucket(id: '3p-weekly', name: 'Weekly Limit Remaining', window: 'weekly', remainingFraction: 1.0),
            ],
          ),
        ],
      );

      await tester.pumpWidget(
        _wrapApp(
          const AgentConversationPanel(),
          overrides: [
            agentChatProvider.overrideWith(() => fake),
            agentUsageStatsProvider.overrideWith((ref) async => fakeStats),
            agyQuotaProvider.overrideWith((ref) async => fakeQuota),
          ],
        ),
      );
      await tester.pumpAndSettle();

      // 核心指标：步骤=1、改动文件=1、tokens/秒=120，及 Antigravity 余量概览行
      expect(find.byKey(const ValueKey('agent-overview-steps')), findsOneWidget);
      expect(find.descendant(of: find.byKey(const ValueKey('agent-overview-steps')), matching: find.text('1')), findsOneWidget);
      expect(find.descendant(of: find.byKey(const ValueKey('agent-overview-files')), matching: find.text('1')), findsOneWidget);
      expect(find.descendant(of: find.byKey(const ValueKey('agent-overview-speed')), matching: find.text('120')), findsOneWidget);
      expect(find.byKey(const ValueKey('agent-overview-agy-quota')), findsOneWidget);
      expect(find.textContaining('5h 剩余 56%'), findsOneWidget);

      // 切到「用量」标签页：展示本对话用量、Antigravity 余量额度卡片、全 Agent 累计统计（含各 Agent 缓存%）
      expect(find.byKey(const ValueKey('agent-pane-usage')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('agent-pane-usage')));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('agent-session-usage-card')), findsOneWidget);
      expect(find.byKey(const ValueKey('agy-quota-card')), findsOneWidget);
      expect(find.text('Antigravity 余量额度'), findsOneWidget);
      expect(find.text('Gemini 模型'), findsOneWidget);
      expect(find.text('Claude 与 GPT 模型'), findsOneWidget);
      expect(find.textContaining('剩余 56%'), findsOneWidget);
      expect(find.textContaining('剩余 69%'), findsOneWidget);
      expect(find.byKey(const ValueKey('agent-usage-ledger-card')), findsOneWidget);
      expect(find.text('全 Agent 累计统计'), findsOneWidget);
      expect(find.text('Antigravity'), findsOneWidget);
      expect(find.text('MiniMax Code'), findsOneWidget);
      expect(find.textContaining('缓存 72%'), findsOneWidget);
      expect(find.textContaining('后刷新'), findsWidgets);
    });

    test('formatRefreshCountdown 精确格式化多档剩余刷新倒计时', () {
      final base = DateTime(2026, 12, 21, 2, 0, 0);
      expect(formatRefreshCountdown(base.add(const Duration(days: 6, hours: 9)), now: base), '6天9小时后刷新');
      expect(formatRefreshCountdown(base.add(const Duration(hours: 2, minutes: 53)), now: base), '2小时53分后刷新');
      expect(formatRefreshCountdown(base.add(const Duration(minutes: 18)), now: base), '18分钟后刷新');
      expect(formatRefreshCountdown(base.add(const Duration(seconds: 30)), now: base), '即将刷新');
      expect(formatRefreshCountdown(base.subtract(const Duration(seconds: 5)), now: base), '已到刷新时间');
    });

    testWidgets('MiniMax Code 展示官方余量卡片（含不限量与刷新倒计时）且 Claude/Codex 限额展示剩余比例与刷新倒计时', (tester) async {
      final futureReset = DateTime.now().add(const Duration(hours: 2, minutes: 45));
      final futureWeekly = DateTime.now().add(const Duration(days: 6, hours: 10));
      final mmView = AgentChatView(
        backendId: 'acp:mcode',
        transcript: AgentTranscript()
          ..reset([
            {'type': 'session.ready', 'model': 'minimax/DeepSeek-Flash', 'contextWindow': 1000000},
            {
              'type': 'rate-limit',
              'info': {
                'windows': [
                  {'name': 'five_hour', 'utilization': 0.86, 'resetsAt': futureReset.millisecondsSinceEpoch},
                ],
              },
            },
          ]),
        session: const AgentLiveSession(
          key: 'acp:mcode/s2',
          backendId: 'acp:mcode',
          sessionId: 's2',
          cwd: '/root/workspace',
          status: 'idle',
        ),
        capabilities: const AgentSessionCapabilities(queues: true, steer: true),
      );
      final mmQuota = AgyQuotaSnapshot(
        ok: true,
        agent: 'acp:mcode',
        source: 'minimax coding_plan/remains',
        status: 'ok',
        fetchedAt: DateTime.now().millisecondsSinceEpoch,
        groups: [
          AgyQuotaGroup(
            name: 'MiniMax Token Plan',
            description: 'MiniMax Coding / Token Plan 通用模型额度',
            buckets: [
              AgyQuotaBucket(
                id: 'mcode-5h',
                name: 'Five Hour Limit Remaining',
                window: '5h',
                remainingFraction: 0.85,
                resetTime: futureReset,
              ),
              AgyQuotaBucket(
                id: 'mcode-weekly',
                name: 'Weekly Limit Remaining',
                window: 'weekly',
                remainingFraction: 1.0,
                unlimited: true,
                resetTime: futureWeekly,
              ),
            ],
          ),
        ],
      );

      await tester.pumpWidget(
        _wrapApp(
          const AgentConversationPanel(),
          overrides: [
            agentChatProvider.overrideWith(() => _FakeChatController(mmView)),
            agentUsageStatsProvider.overrideWith((ref) async => const AgentUsageStatsSnapshot()),
            agentQuotaProvider('acp:mcode').overrideWith((ref) async => mmQuota),
          ],
        ),
      );
      await tester.pumpAndSettle();

      // 概览页同时展示 MiniMax 余量概览行（含倒计时）与 rate-limit 剩余比例
      expect(find.byKey(const ValueKey('agent-overview-quota')), findsOneWidget);
      expect(find.text('MiniMax 余量额度'), findsOneWidget);
      expect(find.textContaining('5h 剩余 85%'), findsOneWidget);
      expect(find.textContaining('剩余 14%'), findsOneWidget);

      // 切到「用量」标签页验证 MiniMax 卡片与刷新倒计时
      await tester.tap(find.byKey(const ValueKey('agent-pane-usage')));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('agent-quota-card-acp:mcode')), findsOneWidget);
      expect(find.text('MiniMax Token Plan'), findsOneWidget);
      expect(find.text('剩余 85%'), findsOneWidget);
      expect(find.text('不限量'), findsOneWidget);
      expect(find.textContaining('后刷新'), findsWidgets);
      expect(find.textContaining('剩余 14% · 已用 86%'), findsOneWidget);
    });
  });
}
