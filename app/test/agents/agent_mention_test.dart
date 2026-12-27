// Verifies `@history-session` and `@file` mention discovery & insertion for external
// agents (including Antigravity `acp:agy`) via AgentMentionSource + MentionPickerController.
import 'dart:convert';
import 'dart:typed_data';

import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/state/mention_state.dart';
import 'package:dsh_app/ui/chat/agent/agent_mention_source.dart';
import 'package:dsh_app/ui/chat/mention/mention_controller.dart';
import 'package:dsh_app/ui/chat/mention/mention_syntax.dart';
import 'package:dsh_app/ui/chat/mention/mention_text_controller.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

class _StubHttpConnection extends DshConnection {
  _StubHttpConnection(this.files) : super(Uri.parse('http://127.0.0.1:9'));
  final List<Map<String, Object?>> files;

  @override
  Future<DshHttpResponse> get(
    String path, {
    Map<String, String>? query,
    Map<String, String>? headers,
    Duration? timeout,
    bool followRedirects = true,
    int? maxResponseBytes,
  }) async {
    expect(path, '/dsh-go/v1/ecosystem/workspace-files');
    expect(path, isNot(contains('?')));
    final q = (query?['q'] ?? '').trim().toLowerCase();
    final matched = q.isEmpty
        ? files
        : files.where((f) => (f['path'] as String? ?? '').toLowerCase().contains(q)).toList();
    return DshHttpResponse(
      200,
      'application/json',
      Uint8List.fromList(utf8.encode(jsonEncode({'files': matched}))),
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    AppLocale.use(AppLocale.zhCN);
  });

  test('AgentMentionSource lists Antigravity history sessions & workspace files and inserts atomic chips', () async {
    final client = DshClient(
      _StubHttpConnection(const [
        {'path': 'lib/main.dart', 'kind': 'file'},
        {'path': 'lib/ui', 'kind': 'directory'},
      ]),
    );
    addTearDown(client.close);

    final catalog = [
      AgentSessionSummary(
        id: 'agy-current',
        title: '当前 Antigravity 对话',
        cwd: '/work/app',
        updatedAt: DateTime(2026, 12, 22, 12, 0),
      ),
      AgentSessionSummary(
        id: 'agy-hist-1',
        title: '修复 OAuth 登录问题',
        cwd: '/work/app',
        updatedAt: DateTime(2026, 12, 22, 11, 0),
      ),
      AgentSessionSummary(
        id: 'agy-hist-2',
        title: '重构路由与状态管理',
        cwd: '/work/other',
        updatedAt: DateTime(2026, 12, 22, 10, 0),
      ),
    ];

    final source = AgentMentionSource(
      client: client,
      backendId: 'acp:agy',
      readCwd: () => '/work/app',
      readSessions: () async => catalog,
    );

    final input = MentionTextController();
    addTearDown(input.dispose);
    final picker = MentionPickerController(
      input: input,
      source: () => source,
      sessionId: () => 'agy-current',
      localSessions: () async => [
        for (final s in catalog)
          if (s.id != 'agy-current')
            SessionSummary(
              sessionId: s.id,
              updatedAt: s.updatedAt!,
              running: false,
              blank: false,
              agentAvailable: true,
              cwd: s.cwd,
              projections: SessionProjections(0, {'title': s.title}),
            ),
      ],
      recents: MentionRecents(persist: false),
      debounce: Duration.zero,
    );
    addTearDown(picker.dispose);

    // Typing `@` opens picker with workspace files and Antigravity history (excluding current).
    input.value = const TextEditingValue(text: '参考 @', selection: TextSelection.collapsed(offset: 4));
    await Future<void>.delayed(const Duration(milliseconds: 30));

    expect(picker.isOpen, isTrue);
    final items = picker.items;
    expect(items.any((i) => i.sessionId == 'agy-current'), isFalse);
    expect(items.any((i) => i.sessionId == 'agy-hist-1' && i.label == '修复 OAuth 登录问题'), isTrue);
    expect(items.any((i) => i.sessionId == 'agy-hist-2' && i.label == '重构路由与状态管理'), isTrue);
    expect(items.any((i) => i.path == 'lib/main.dart'), isTrue);

    // Narrowing with `@OAuth` highlights the matching Antigravity session; pick inserts canonical mention.
    input.value = const TextEditingValue(text: '参考 @OAuth', selection: TextSelection.collapsed(offset: 9));
    await Future<void>.delayed(const Duration(milliseconds: 30));

    expect(picker.highlightedItem?.sessionId, 'agy-hist-1');
    expect(picker.pickHighlighted(), isTrue);

    final expectedUri = encodeSessionReferenceUri('agy-hist-1');
    expect(input.text, '参考 @[修复 OAuth 登录问题]($expectedUri) ');
    expect(input.tokens, hasLength(1));
    expect(input.tokens.single.kind, MentionKind.session);
    expect(input.tokens.single.label, '修复 OAuth 登录问题');
    expect(MentionLabels.all, contains('修复 OAuth 登录问题'));
  });
}
