// Agent 零消耗自动唤醒、手动唤醒、休眠不重拉、并发 send 合并与 UI 胶囊测试。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/state/agent_backend_state.dart';
import 'package:dsh_app/state/agent_transcript_cache.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/ui/chat/agent/agent_wake_capsule.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../chat/support/harness.dart' show testTheme;

class _WakeSocket extends StreamView<dynamic> implements WebSocket {
  _WakeSocket(_FakeWakeServer host) : this._(host, StreamController<dynamic>());
  _WakeSocket._(this.host, this.incoming) : super(incoming.stream);

  final _FakeWakeServer host;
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

class _FakeWakeServer {
  final requests = <Map<String, Object?>>[];
  final handlers = <String, void Function(Map<String, Object?> req, _WakeSocket socket)>{};
  _WakeSocket? lastSocket;

  DshClient client() => DshClient(_FakeWakeConn(this));
}

class _FakeWakeConn extends DshConnection {
  _FakeWakeConn(this.server) : super(Uri.parse('http://127.0.0.1:9'));
  final _FakeWakeServer server;

  @override
  Future<WebSocket> connectWebSocket(String path, {Duration? timeout}) async =>
      server.lastSocket = _WakeSocket(server);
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

class _FakeWakeChat extends AgentChatController {
  _FakeWakeChat(this._initial);
  final AgentChatView _initial;
  int wakeCalls = 0;

  @override
  AgentChatView build() => _initial;

  @override
  Future<bool> wake({bool silent = false}) async {
    wakeCalls++;
    return true;
  }
}

Map<String, Object?> _attachment(
  String backend,
  String sessionId, {
  String cwd = '/work',
  List<Map<String, Object?>> events = const [],
}) => {
  'key': '$backend/$sessionId',
  'backendId': backend,
  'sessionId': sessionId,
  'cwd': cwd,
  'status': 'idle',
  'capabilities': {
    'permissions': true,
    'models': {
      'current': 'gemini-3-pro',
      'options': [
        {'id': 'gemini-3-pro', 'label': 'Gemini 3 Pro'},
      ],
    },
  },
  'events': events,
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    AgentAutoWakeController.resetCache();
  });

  test('AgentAutoWakeController defaults to true and persists changes', () async {
    SharedPreferences.setMockInitialValues({});
    expect(await readAgentAutoWake(), isTrue);

    final container = ProviderContainer();
    addTearDown(container.dispose);
    expect(container.read(agentAutoWakeProvider), isTrue);

    await container.read(agentAutoWakeProvider.notifier).set(false);
    expect(container.read(agentAutoWakeProvider), isFalse);
    expect(await readAgentAutoWake(), isFalse);

    await container.read(agentAutoWakeProvider.notifier).set(true);
    expect(container.read(agentAutoWakeProvider), isTrue);
    expect(await readAgentAutoWake(), isTrue);
  });

  test('auto-wake pre-warms a fresh new chat with 0 messages and does not remember until send', () async {
    const host = HostRef.ssh('pc-wake-fresh');
    final tempDir = await Directory.systemTemp.createTemp('agent_wake_fresh_');
    addTearDown(() => tempDir.delete(recursive: true));
    SharedPreferences.setMockInitialValues({});

    final server = _FakeWakeServer();
    server.handlers['open'] = (req, s) => s.push({
      'id': req['id'],
      'ok': true,
      'result': _attachment('acp:agy', 's-prewarm'),
    });
    server.handlers['submit'] = (req, s) => s.push({'id': req['id'], 'ok': true, 'result': {'accepted': true}});

    final client = server.client();
    addTearDown(client.close);

    final container = ProviderContainer(
      overrides: [
        activeHostProvider.overrideWith(() => _FixedHost(host)),
        agentBackendChoiceProvider.overrideWith(() => _FixedChoice('acp:agy')),
        agentTranscriptCacheProvider.overrideWithValue(AgentTranscriptCache(root: () async => tempDir)),
        activeConnectionProvider.overrideWithValue(
          AsyncData<HostConnection?>(
            HostConnection(client: client, isLocal: false, kind: HostKind.ssh, hostId: 'pc-wake-fresh'),
          ),
        ),
      ],
    );
    addTearDown(container.dispose);

    final sub = container.listen(agentChatProvider, (_, _) {});
    addTearDown(sub.close);
    await Future<void>.delayed(const Duration(milliseconds: 60));

    final view = container.read(agentChatProvider);
    expect(view.started, isTrue);
    expect(view.sessionId, 's-prewarm');
    expect(server.requests.where((r) => r['op'] == 'open'), hasLength(1));
    expect((server.requests.singleWhere((r) => r['op'] == 'open')['target'] as Map)['kind'], 'create');
    // 零消耗预热：绝不发任何 submit 消息。
    expect(server.requests.where((r) => r['op'] == 'submit'), isEmpty);

    // 空白预热会话在真正发消息前不写入 agent_session 持久化，防止留下空历史。
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('agent_session.ssh.pc-wake-fresh.acp:agy'), isNull);

    // 真正发送第一条消息后立即持久化，且复用已预热的同一会话（不重复 open）。
    expect(await container.read(agentChatProvider.notifier).send('hello world'), isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(server.requests.where((r) => r['op'] == 'open'), hasLength(1));
    expect(server.requests.where((r) => r['op'] == 'submit'), hasLength(1));
    expect(prefs.getString('agent_session.ssh.pc-wake-fresh.acp:agy'), contains('s-prewarm'));
  });

  test('auto-wake resumes an asleep historical chat automatically without sending hi', () async {
    const host = HostRef.ssh('pc-wake-hist');
    final tempDir = await Directory.systemTemp.createTemp('agent_wake_hist_');
    addTearDown(() => tempDir.delete(recursive: true));

    SharedPreferences.setMockInitialValues({
      'agent_session.ssh.pc-wake-hist.acp:mcode': jsonEncode({
        'sessionId': 's-hist',
        'cwd': '/work',
        'title': 'Old Task',
      }),
    });

    final cache = AgentTranscriptCache(root: () async => tempDir);
    cache.write('ssh.pc-wake-hist', 'acp:mcode/s-hist', [
      {'type': 'user.message', 'id': 'u1', 'seq': 1, 'time': 1, 'source': 'user', 'text': 'prev', 'blocks': <Object?>[]},
    ]);

    final server = _FakeWakeServer();
    server.handlers['attach'] = (req, s) => s.push({
      'id': req['id'],
      'ok': false,
      'error': {'code': 'not-live', 'message': 'session closed'},
    });
    server.handlers['open'] = (req, s) => s.push({
      'id': req['id'],
      'ok': true,
      'result': _attachment(
        'acp:mcode',
        's-hist',
        events: [
          {'type': 'user.message', 'id': 'u1', 'seq': 1, 'time': 1, 'source': 'user', 'text': 'prev', 'blocks': <Object?>[]},
        ],
      ),
    });

    final client = server.client();
    addTearDown(client.close);

    final container = ProviderContainer(
      overrides: [
        activeHostProvider.overrideWith(() => _FixedHost(host)),
        agentBackendChoiceProvider.overrideWith(() => _FixedChoice('acp:mcode')),
        agentTranscriptCacheProvider.overrideWithValue(cache),
        activeConnectionProvider.overrideWithValue(
          AsyncData<HostConnection?>(
            HostConnection(client: client, isLocal: false, kind: HostKind.ssh, hostId: 'pc-wake-hist'),
          ),
        ),
      ],
    );
    addTearDown(container.dispose);

    final sub = container.listen(agentChatProvider, (_, _) {});
    addTearDown(sub.close);
    await Future<void>.delayed(const Duration(milliseconds: 60));

    final view = container.read(agentChatProvider);
    expect(view.started, isTrue);
    expect(view.asleep, isFalse);
    expect(view.sessionId, 's-hist');
    final openReq = server.requests.singleWhere((r) => r['op'] == 'open');
    expect((openReq['target'] as Map)['kind'], 'resume');
    expect(server.requests.where((r) => r['op'] == 'submit'), isEmpty);

    // 当服务端主动关闭（手动休眠）后，不陷入自动重拉循环，保持休眠并可手动唤醒。
    server.lastSocket!.push({'op': 'closed', 'key': 'acp:mcode/s-hist'});
    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(container.read(agentChatProvider).asleep, isTrue);
    expect(server.requests.where((r) => r['op'] == 'open'), hasLength(1));

    // 用户手动点击「唤醒」后立即恢复。
    expect(await container.read(agentChatProvider.notifier).wake(), isTrue);
    expect(container.read(agentChatProvider).started, isTrue);
    expect(server.requests.where((r) => r['op'] == 'open'), hasLength(2));
  });

  test('manual wake works on fresh chat when auto-wake is disabled and coalesces concurrent send', () async {
    const host = HostRef.ssh('pc-wake-manual');
    final tempDir = await Directory.systemTemp.createTemp('agent_wake_manual_');
    addTearDown(() => tempDir.delete(recursive: true));

    SharedPreferences.setMockInitialValues({agentAutoWakePrefsKey: false});

    final openGate = Completer<void>();
    final server = _FakeWakeServer();
    server.handlers['open'] = (req, s) {
      unawaited(
        openGate.future.then((_) {
          s.push({'id': req['id'], 'ok': true, 'result': _attachment('acp:pi', 's-coalesce')});
        }),
      );
    };
    server.handlers['submit'] = (req, s) => s.push({'id': req['id'], 'ok': true, 'result': {'accepted': true}});

    final client = server.client();
    addTearDown(client.close);

    final container = ProviderContainer(
      overrides: [
        activeHostProvider.overrideWith(() => _FixedHost(host)),
        agentBackendChoiceProvider.overrideWith(() => _FixedChoice('acp:pi')),
        agentTranscriptCacheProvider.overrideWithValue(AgentTranscriptCache(root: () async => tempDir)),
        activeConnectionProvider.overrideWithValue(
          AsyncData<HostConnection?>(
            HostConnection(client: client, isLocal: false, kind: HostKind.ssh, hostId: 'pc-wake-manual'),
          ),
        ),
      ],
    );
    addTearDown(container.dispose);

    final sub = container.listen(agentChatProvider, (_, _) {});
    addTearDown(sub.close);
    await Future<void>.delayed(const Duration(milliseconds: 50));

    // 关闭自动唤醒时保持冷态，不提前建会话。
    expect(container.read(agentChatProvider).started, isFalse);
    expect(server.requests.where((r) => r['op'] == 'open'), isEmpty);

    // 手动触发唤醒期间同时发起 send()：二者合并复用同一个 open 请求。
    final notifier = container.read(agentChatProvider.notifier);
    final wakeFuture = notifier.wake();
    await Future<void>.delayed(const Duration(milliseconds: 10));
    final sendFuture = notifier.send('run now');
    await Future<void>.delayed(const Duration(milliseconds: 10));
    openGate.complete();

    expect(await wakeFuture, isTrue);
    expect(await sendFuture, isTrue);
    expect(server.requests.where((r) => r['op'] == 'open'), hasLength(1));
    expect(server.requests.where((r) => r['op'] == 'submit'), hasLength(1));
  });

  testWidgets('AgentWakeCapsule renders cold/asleep/waking states and hides when started', (tester) async {
    final cold = AgentChatView(backendId: 'acp:agy', connected: true);
    final fake = _FakeWakeChat(cold);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [agentChatProvider.overrideWith(() => fake)],
        child: MaterialApp(
          theme: testTheme(Brightness.light),
          locale: AppLocale.zhCN,
          supportedLocales: AppLocale.supported,
          localizationsDelegates: const [L10n.delegate, ...GlobalMaterialLocalizations.delegates],
          home: Scaffold(
            body: Center(child: AgentWakeCapsule(view: cold, label: 'Antigravity')),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.byKey(const ValueKey('agent-wake-capsule')), findsOneWidget);
    expect(find.text('唤醒 Antigravity'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('agent-wake-capsule')));
    await tester.pump();
    expect(fake.wakeCalls, 1);

    // 已就绪状态自动隐藏胶囊。
    final awake = AgentChatView(
      backendId: 'acp:agy',
      connected: true,
      session: const AgentLiveSession(
        key: 'acp:agy/s1',
        backendId: 'acp:agy',
        sessionId: 's1',
        cwd: '/work',
        status: 'idle',
      ),
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [agentChatProvider.overrideWith(() => fake)],
        child: MaterialApp(
          theme: testTheme(Brightness.light),
          locale: AppLocale.zhCN,
          supportedLocales: AppLocale.supported,
          localizationsDelegates: const [L10n.delegate, ...GlobalMaterialLocalizations.delegates],
          home: Scaffold(
            body: Center(child: AgentWakeCapsule(view: awake, label: 'Antigravity')),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.byKey(const ValueKey('agent-wake-capsule')), findsNothing);
  });

  test('newChat reuses woken blank session in same cwd and keeps agent awake after history even when autoWake=false', () async {
    const host = HostRef.ssh('pc-wake-newchat');
    final tempDir = await Directory.systemTemp.createTemp('agent_wake_newchat_');
    addTearDown(() => tempDir.delete(recursive: true));
    SharedPreferences.setMockInitialValues({agentAutoWakePrefsKey: false});

    var seq = 0;
    final server = _FakeWakeServer();
    server.handlers['open'] = (req, s) => s.push({
      'id': req['id'],
      'ok': true,
      'result': _attachment('acp:agy', 's-${++seq}', cwd: '/work'),
    });
    server.handlers['submit'] = (req, s) {
      s.push({'id': req['id'], 'ok': true, 'result': {'accepted': true}});
      s.push({
        'op': 'events',
        'key': req['key'],
        'events': [
          {
            'type': 'user.message',
            'id': req['clientMessageId'],
            'seq': 1,
            'time': 1,
            'source': 'user',
            'text': req['text'],
            'blocks': <Object?>[],
          },
        ],
      });
    };

    final client = server.client();
    addTearDown(client.close);

    final container = ProviderContainer(
      overrides: [
        activeHostProvider.overrideWith(() => _FixedHost(host)),
        agentBackendChoiceProvider.overrideWith(() => _FixedChoice('acp:agy')),
        agentTranscriptCacheProvider.overrideWithValue(AgentTranscriptCache(root: () async => tempDir)),
        activeConnectionProvider.overrideWithValue(
          AsyncData<HostConnection?>(
            HostConnection(client: client, isLocal: false, kind: HostKind.ssh, hostId: 'pc-wake-newchat'),
          ),
        ),
      ],
    );
    addTearDown(container.dispose);

    final sub = container.listen(agentChatProvider, (_, _) {});
    addTearDown(sub.close);
    await Future<void>.delayed(const Duration(milliseconds: 30));

    // Manual wake once -> s-1 (blank).
    final notifier = container.read(agentChatProvider.notifier);
    expect(await notifier.wake(), isTrue);
    expect(container.read(agentChatProvider).sessionId, 's-1');
    expect(server.requests.where((r) => r['op'] == 'open'), hasLength(1));

    // Clicking newChat while already on woken 0-message blank session in same cwd is a no-op!
    await notifier.newChat();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(container.read(agentChatProvider).sessionId, 's-1');
    expect(server.requests.where((r) => r['op'] == 'open'), hasLength(1));
    expect(server.requests.where((r) => r['op'] == 'close'), isEmpty);

    // Send a message so s-1 now has history, then click newChat():
    // even with autoWake=false, because the agent was ALREADY awake, newChat opens s-2 directly!
    expect(await notifier.send('first prompt'), isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await notifier.newChat();
    await Future<void>.delayed(const Duration(milliseconds: 40));

    expect(container.read(agentChatProvider).started, isTrue);
    expect(container.read(agentChatProvider).sessionId, 's-2');
    expect(server.requests.where((r) => r['op'] == 'open'), hasLength(2));
    expect(server.requests.where((r) => r['op'] == 'detach'), hasLength(1));
  });

  test('brief background pause within parkGraceDelay does not detach; involuntary idle close stays auto-wakeable', () async {
    const host = HostRef.ssh('pc-wake-park');
    final tempDir = await Directory.systemTemp.createTemp('agent_wake_park_');
    addTearDown(() => tempDir.delete(recursive: true));
    SharedPreferences.setMockInitialValues({});

    final prevGrace = AgentChatController.parkGraceDelay;
    AgentChatController.parkGraceDelay = const Duration(milliseconds: 120);
    addTearDown(() => AgentChatController.parkGraceDelay = prevGrace);

    var openCount = 0;
    final server = _FakeWakeServer();
    server.handlers['attach'] = (req, s) => s.push({
      'id': req['id'],
      'ok': false,
      'error': {'code': 'not-live', 'message': 'session closed'},
    });
    server.handlers['open'] = (req, s) => s.push({
      'id': req['id'],
      'ok': true,
      'result': _attachment(
        'acp:agy',
        's-park',
        events: [
          {'type': 'user.message', 'id': 'u1', 'seq': 1, 'time': 1, 'source': 'user', 'text': 'hi', 'blocks': <Object?>[]},
        ],
      )..['__openCount'] = ++openCount,
    });

    final client = server.client();
    addTearDown(client.close);

    final container = ProviderContainer(
      overrides: [
        activeHostProvider.overrideWith(() => _FixedHost(host)),
        agentBackendChoiceProvider.overrideWith(() => _FixedChoice('acp:agy')),
        agentBackendsProvider.overrideWith(
          (ref) async => const AgentBackendsSnapshot(
            backends: [
              AgentBackendInfo(
                id: 'acp:agy',
                label: 'Antigravity',
                acp: true,
                installed: true,
                auth: 'ok',
                resumable: true,
              ),
            ],
            live: [],
          ),
        ),
        agentTranscriptCacheProvider.overrideWithValue(AgentTranscriptCache(root: () async => tempDir)),
        activeConnectionProvider.overrideWithValue(
          AsyncData<HostConnection?>(
            HostConnection(client: client, isLocal: false, kind: HostKind.ssh, hostId: 'pc-wake-park'),
          ),
        ),
      ],
    );
    addTearDown(container.dispose);

    final sub = container.listen(agentChatProvider, (_, _) {});
    addTearDown(sub.close);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(container.read(agentChatProvider).started, isTrue);

    final binding = TestWidgetsFlutterBinding.instance;
    void goBackground() {
      binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    }
    void goForeground() {
      binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    }
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    addTearDown(() => binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed));

    // Pause and resume within 40ms (< 120ms grace): must NOT send detach!
    goBackground();
    await Future<void>.delayed(const Duration(milliseconds: 40));
    goForeground();
    await Future<void>.delayed(const Duration(milliseconds: 140));
    expect(server.requests.where((r) => r['op'] == 'detach'), isEmpty);

    // Pause and wait past 120ms grace: now detaches cleanly.
    goBackground();
    await Future<void>.delayed(const Duration(milliseconds: 160));
    expect(server.requests.where((r) => r['op'] == 'detach'), hasLength(1));

    // Suppose Host reaped it with reason='idle' while away, then user returns -> auto-wakes cleanly!
    server.lastSocket!.push({'op': 'closed', 'key': 'acp:agy/s-park', 'reason': 'idle'});
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(container.read(agentChatProvider).asleep, isTrue);

    goForeground();
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(container.read(agentChatProvider).started, isTrue);
    expect(openCount, 2);
  });

  test('agentNewChatCwdProvider listener tracks wake before close so concurrent send waits (H2)', () async {
    const host = HostRef.ssh('pc-wake-h2-cwd');
    final tempDir = await Directory.systemTemp.createTemp('agent_wake_h2_cwd_');
    addTearDown(() => tempDir.delete(recursive: true));
    SharedPreferences.setMockInitialValues({agentAutoWakePrefsKey: false});

    var seq = 0;
    final closeGate = Completer<void>();
    final server = _FakeWakeServer();
    server.handlers['open'] = (req, s) => s.push({
      'id': req['id'],
      'ok': true,
      'result': _attachment('acp:agy', 's-${++seq}', cwd: seq == 1 ? '/old' : '/new'),
    });
    server.handlers['close'] = (req, s) {
      unawaited(closeGate.future.then((_) => s.push({'id': req['id'], 'ok': true, 'result': <String, Object?>{}})));
    };
    server.handlers['submit'] = (req, s) => s.push({'id': req['id'], 'ok': true, 'result': {'accepted': true}});

    final client = server.client();
    addTearDown(client.close);

    final cwdProvider = NotifierProvider<_MutableCwd, String?>(() => _MutableCwd('/old'));
    final container = ProviderContainer(
      overrides: [
        activeHostProvider.overrideWith(() => _FixedHost(host)),
        agentBackendChoiceProvider.overrideWith(() => _FixedChoice('acp:agy')),
        agentNewChatCwdProvider.overrideWith((ref) => ref.watch(cwdProvider)),
        agentTranscriptCacheProvider.overrideWithValue(AgentTranscriptCache(root: () async => tempDir)),
        activeConnectionProvider.overrideWithValue(
          AsyncData<HostConnection?>(
            HostConnection(client: client, isLocal: false, kind: HostKind.ssh, hostId: 'pc-wake-h2-cwd'),
          ),
        ),
      ],
    );
    addTearDown(container.dispose);

    final sub = container.listen(agentChatProvider, (_, _) {});
    addTearDown(sub.close);
    await Future<void>.delayed(const Duration(milliseconds: 20));

    final notifier = container.read(agentChatProvider.notifier);
    expect(await notifier.wake(), isTrue);
    expect(container.read(agentChatProvider).sessionId, 's-1');

    // Change cwd so listener must close the blank s-1 before creating s-2.
    container.read(cwdProvider.notifier).set('/new');
    await Future<void>.delayed(Duration.zero);
    final sendFuture = notifier.send('hello after close');
    await Future<void>.delayed(const Duration(milliseconds: 20));
    // While close is in flight, send must wait on _wakingFuture instead of opening early.
    expect(server.requests.where((r) => r['op'] == 'open'), hasLength(1));

    closeGate.complete();
    expect(await sendFuture, isTrue);
    expect(server.requests.where((r) => r['op'] == 'open'), hasLength(2));
    expect(server.requests.where((r) => r['op'] == 'submit'), hasLength(1));
  });

  test('newChat tracks wake before close so concurrent send creates only one session (H2)', () async {
    const host = HostRef.ssh('pc-wake-h2-newchat');
    final tempDir = await Directory.systemTemp.createTemp('agent_wake_h2_newchat_');
    addTearDown(() => tempDir.delete(recursive: true));
    SharedPreferences.setMockInitialValues({agentAutoWakePrefsKey: false});

    var seq = 0;
    final closeGate = Completer<void>();
    final server = _FakeWakeServer();
    server.handlers['open'] = (req, s) => s.push({
      'id': req['id'],
      'ok': true,
      'result': _attachment('acp:agy', 's-${++seq}', cwd: '/old'),
    });
    server.handlers['close'] = (req, s) {
      unawaited(closeGate.future.then((_) => s.push({'id': req['id'], 'ok': true, 'result': <String, Object?>{}})));
    };
    server.handlers['submit'] = (req, s) => s.push({'id': req['id'], 'ok': true, 'result': {'accepted': true}});

    final client = server.client();
    addTearDown(client.close);

    final container = ProviderContainer(
      overrides: [
        activeHostProvider.overrideWith(() => _FixedHost(host)),
        agentBackendChoiceProvider.overrideWith(() => _FixedChoice('acp:agy')),
        agentNewChatCwdProvider.overrideWithValue('/new'),
        agentTranscriptCacheProvider.overrideWithValue(AgentTranscriptCache(root: () async => tempDir)),
        activeConnectionProvider.overrideWithValue(
          AsyncData<HostConnection?>(
            HostConnection(client: client, isLocal: false, kind: HostKind.ssh, hostId: 'pc-wake-h2-newchat'),
          ),
        ),
      ],
    );
    addTearDown(container.dispose);

    final sub = container.listen(agentChatProvider, (_, _) {});
    addTearDown(sub.close);
    await Future<void>.delayed(const Duration(milliseconds: 20));

    final notifier = container.read(agentChatProvider.notifier);
    expect(await notifier.wake(), isTrue);
    expect(container.read(agentChatProvider).sessionId, 's-1');

    // newChat() sees targetCwd '/new' != session.cwd '/old' and awaits close(s-1).
    final newChatFuture = notifier.newChat();
    final sendFuture = notifier.send('hello during newChat');
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(server.requests.where((r) => r['op'] == 'open'), hasLength(1));

    closeGate.complete();
    await newChatFuture;
    expect(await sendFuture, isTrue);
    expect(server.requests.where((r) => r['op'] == 'open'), hasLength(2));
    expect(server.requests.where((r) => r['op'] == 'submit'), hasLength(1));
  });

  test('resume tracks wake synchronously so concurrent send coalesces into one open (H2)', () async {
    const host = HostRef.ssh('pc-wake-h2-resume');
    final tempDir = await Directory.systemTemp.createTemp('agent_wake_h2_resume_');
    addTearDown(() => tempDir.delete(recursive: true));
    SharedPreferences.setMockInitialValues({agentAutoWakePrefsKey: false});

    final openGate = Completer<void>();
    final server = _FakeWakeServer();
    server.handlers['attach'] = (req, s) => s.push({
      'id': req['id'],
      'ok': false,
      'error': {'code': 'not-live', 'message': 'closed'},
    });
    server.handlers['open'] = (req, s) {
      unawaited(
        openGate.future.then((_) {
          s.push({'id': req['id'], 'ok': true, 'result': _attachment('acp:agy', 's-resumed')});
        }),
      );
    };
    server.handlers['submit'] = (req, s) => s.push({'id': req['id'], 'ok': true, 'result': {'accepted': true}});

    final client = server.client();
    addTearDown(client.close);

    final container = ProviderContainer(
      overrides: [
        activeHostProvider.overrideWith(() => _FixedHost(host)),
        agentBackendChoiceProvider.overrideWith(() => _FixedChoice('acp:agy')),
        agentTranscriptCacheProvider.overrideWithValue(AgentTranscriptCache(root: () async => tempDir)),
        activeConnectionProvider.overrideWithValue(
          AsyncData<HostConnection?>(
            HostConnection(client: client, isLocal: false, kind: HostKind.ssh, hostId: 'pc-wake-h2-resume'),
          ),
        ),
      ],
    );
    addTearDown(container.dispose);

    final sub = container.listen(agentChatProvider, (_, _) {});
    addTearDown(sub.close);
    await Future<void>.delayed(const Duration(milliseconds: 20));

    final notifier = container.read(agentChatProvider.notifier);
    final resumeFuture = notifier.resume(
      const AgentSessionSummary(id: 's-resumed', title: 'Resumed', cwd: '/work'),
    );
    final sendFuture = notifier.send('coalesced');
    await Future<void>.delayed(const Duration(milliseconds: 30));
    openGate.complete();

    await resumeFuture;
    expect(await sendFuture, isTrue);
    final opens = server.requests.where((r) => r['op'] == 'open').toList();
    expect(opens, hasLength(1));
    expect((opens.single['target'] as Map)['kind'], 'resume');
    expect(server.requests.where((r) => r['op'] == 'submit'), hasLength(1));
  });

  test('_completePark marks parked and cancels retry timer even if connection dropped (M4)', () async {
    const host = HostRef.ssh('pc-wake-m4');
    final tempDir = await Directory.systemTemp.createTemp('agent_wake_m4_');
    addTearDown(() => tempDir.delete(recursive: true));
    SharedPreferences.setMockInitialValues({agentAutoWakePrefsKey: false});

    final prevGrace = AgentChatController.parkGraceDelay;
    AgentChatController.parkGraceDelay = const Duration(milliseconds: 80);
    addTearDown(() => AgentChatController.parkGraceDelay = prevGrace);

    final server = _FakeWakeServer();
    server.handlers['open'] = (req, s) => s.push({
      'id': req['id'],
      'ok': true,
      'result': _attachment('acp:agy', 's-m4'),
    });
    server.handlers['attach'] = (req, s) => s.push({
      'id': req['id'],
      'ok': true,
      'result': _attachment('acp:agy', 's-m4'),
    });

    final client = server.client();
    addTearDown(client.close);

    final container = ProviderContainer(
      overrides: [
        activeHostProvider.overrideWith(() => _FixedHost(host)),
        agentBackendChoiceProvider.overrideWith(() => _FixedChoice('acp:agy')),
        agentTranscriptCacheProvider.overrideWithValue(AgentTranscriptCache(root: () async => tempDir)),
        activeConnectionProvider.overrideWithValue(
          AsyncData<HostConnection?>(
            HostConnection(client: client, isLocal: false, kind: HostKind.ssh, hostId: 'pc-wake-m4'),
          ),
        ),
      ],
    );
    addTearDown(container.dispose);

    final sub = container.listen(agentChatProvider, (_, _) {});
    addTearDown(sub.close);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(await container.read(agentChatProvider.notifier).wake(), isTrue);

    final binding = TestWidgetsFlutterBinding.instance;
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    addTearDown(() => binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed));

    // Start park grace while connected, then drop connection before grace completes.
    binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    unawaited(server.lastSocket!.close());
    await Future<void>.delayed(const Duration(milliseconds: 2200));

    // Neither detach (offline) nor background retry attach (timer canceled) should have fired.
    expect(server.requests.where((r) => r['op'] == 'detach'), isEmpty);
    expect(server.requests.where((r) => r['op'] == 'attach'), isEmpty);
  });

  test('manual wake promotion during silent auto-wake surfaces _open failure (L2)', () async {
    const host = HostRef.ssh('pc-wake-l2');
    final tempDir = await Directory.systemTemp.createTemp('agent_wake_l2_');
    addTearDown(() => tempDir.delete(recursive: true));

    SharedPreferences.setMockInitialValues({
      'agent_session.ssh.pc-wake-l2.acp:agy': jsonEncode({
        'sessionId': 's-l2',
        'cwd': '/work',
        'title': 'Task L2',
      }),
    });

    final cache = AgentTranscriptCache(root: () async => tempDir);
    cache.write('ssh.pc-wake-l2', 'acp:agy/s-l2', [
      {'type': 'user.message', 'id': 'u1', 'seq': 1, 'time': 1, 'source': 'user', 'text': 'prev', 'blocks': <Object?>[]},
    ]);

    final openGate = Completer<void>();
    final server = _FakeWakeServer();
    server.handlers['attach'] = (req, s) => s.push({
      'id': req['id'],
      'ok': false,
      'error': {'code': 'not-live', 'message': 'closed'},
    });
    server.handlers['open'] = (req, s) {
      unawaited(
        openGate.future.then((_) {
          s.push({
            'id': req['id'],
            'ok': false,
            'error': {'code': 'failed', 'message': 'boom'},
          });
        }),
      );
    };

    final client = server.client();
    addTearDown(client.close);

    final container = ProviderContainer(
      overrides: [
        activeHostProvider.overrideWith(() => _FixedHost(host)),
        agentBackendChoiceProvider.overrideWith(() => _FixedChoice('acp:agy')),
        agentTranscriptCacheProvider.overrideWithValue(cache),
        activeConnectionProvider.overrideWithValue(
          AsyncData<HostConnection?>(
            HostConnection(client: client, isLocal: false, kind: HostKind.ssh, hostId: 'pc-wake-l2'),
          ),
        ),
      ],
    );
    addTearDown(container.dispose);

    final sub = container.listen(agentChatProvider, (_, _) {});
    addTearDown(sub.close);
    await Future<void>.delayed(const Duration(milliseconds: 30));

    // Promote in-flight silent auto-wake to manual wake, then fail the open request.
    final manual = container.read(agentChatProvider.notifier).wake();
    openGate.complete();
    expect(await manual, isFalse);

    final view = container.read(agentChatProvider);
    expect(view.error, contains('boom'));
    expect(view.retryable, isTrue);
  });

  test('involuntary agent-backends/not-live error keeps session auto-wakeable (L3)', () async {
    const host = HostRef.ssh('pc-wake-l3');
    final tempDir = await Directory.systemTemp.createTemp('agent_wake_l3_');
    addTearDown(() => tempDir.delete(recursive: true));
    SharedPreferences.setMockInitialValues({});

    final prevGrace = AgentChatController.parkGraceDelay;
    AgentChatController.parkGraceDelay = const Duration(milliseconds: 40);
    addTearDown(() => AgentChatController.parkGraceDelay = prevGrace);

    var openCount = 0;
    final server = _FakeWakeServer();
    server.handlers['attach'] = (req, s) => s.push({
      'id': req['id'],
      'ok': false,
      'error': {'code': 'not-live', 'message': 'evicted'},
    });
    server.handlers['open'] = (req, s) => s.push({
      'id': req['id'],
      'ok': true,
      'result': _attachment(
        'acp:agy',
        's-l3',
        events: [
          {'type': 'user.message', 'id': 'u1', 'seq': 1, 'time': 1, 'source': 'user', 'text': 'hi', 'blocks': <Object?>[]},
        ],
      )..['__openCount'] = ++openCount,
    });
    server.handlers['mode'] = (req, s) => s.push({
      'id': req['id'],
      'ok': false,
      'error': {'code': 'not-live', 'message': 'evicted'},
    });

    final client = server.client();
    addTearDown(client.close);

    final container = ProviderContainer(
      overrides: [
        activeHostProvider.overrideWith(() => _FixedHost(host)),
        agentBackendChoiceProvider.overrideWith(() => _FixedChoice('acp:agy')),
        agentBackendsProvider.overrideWith(
          (ref) async => const AgentBackendsSnapshot(
            backends: [
              AgentBackendInfo(
                id: 'acp:agy',
                label: 'Antigravity',
                acp: true,
                installed: true,
                auth: 'ok',
                resumable: true,
              ),
            ],
            live: [],
          ),
        ),
        agentTranscriptCacheProvider.overrideWithValue(AgentTranscriptCache(root: () async => tempDir)),
        activeConnectionProvider.overrideWithValue(
          AsyncData<HostConnection?>(
            HostConnection(client: client, isLocal: false, kind: HostKind.ssh, hostId: 'pc-wake-l3'),
          ),
        ),
      ],
    );
    addTearDown(container.dispose);

    final sub = container.listen(agentChatProvider, (_, _) {});
    addTearDown(sub.close);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(openCount, 1);
    expect(container.read(agentChatProvider).started, isTrue);

    final binding = TestWidgetsFlutterBinding.instance;
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    addTearDown(() => binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed));

    // Park past grace delay so _parked is true when returning to foreground.
    binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(server.requests.where((r) => r['op'] == 'detach'), hasLength(1));

    // mode returns not-live -> involuntary close must NOT suppress auto-wake.
    await container.read(agentChatProvider.notifier).setMode('bypass');
    expect(container.read(agentChatProvider).asleep, isTrue);

    // App foreground triggers _attachAgain -> should auto-wake again (openCount == 2).
    binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(openCount, 2);
    expect(container.read(agentChatProvider).started, isTrue);
  });
}

class _MutableCwd extends Notifier<String?> {
  _MutableCwd(this._initial);
  final String? _initial;

  @override
  String? build() => _initial;

  void set(String? next) => state = next;
}
