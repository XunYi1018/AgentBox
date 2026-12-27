// Layer-1 `@` mention adapter for external agents (Antigravity, DSH ACP, MiniMax,
// Claude, Codex, etc.), reusing DSH's MentionPickerController & MentionPicker UI.
import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../state/agent_backend_state.dart';
import '../../../state/mention_state.dart';
import '../../shell/drawer/agent_session_list.dart' show agentSessionTitle, agentSessionsProvider;

String _normalizeFolder(String? path) => (path ?? '').replaceAll(RegExp(r'[/\\]+$'), '');

/// Adapts external-agent session catalogs + AgentBox workspace file listing to
/// the shared [MentionSource] contract used by [MentionPickerController].
class AgentMentionSource implements MentionSource {
  AgentMentionSource({
    required this.client,
    required this.backendId,
    required this.readCwd,
    required this.readSessions,
  });

  final DshClient client;
  final String backendId;
  final String? Function() readCwd;
  final Future<List<AgentSessionSummary>> Function() readSessions;

  @override
  Future<List<FileReferenceCandidate>> files(String sessionId, String query) {
    final cwd = readCwd()?.trim() ?? '';
    if (cwd.isEmpty) return Future.value(const []);
    return client.agentWorkspaceFiles(cwd, query);
  }

  @override
  Future<List<SessionReferenceCandidate>> sessions(String sessionId, String query) async {
    final all = await readSessions();
    final currentCwd = _normalizeFolder(readCwd());
    final needle = query.trim().toLowerCase();
    final out = <SessionReferenceCandidate>[];
    for (final s in all) {
      if (s.id.isEmpty || s.id == sessionId) continue;
      final title = agentSessionTitle(s);
      if (needle.isNotEmpty) {
        final matches =
            title.toLowerCase().contains(needle) ||
            s.id.toLowerCase().contains(needle) ||
            s.cwd.toLowerCase().contains(needle);
        if (!matches) continue;
      }
      final sameWorkspace = currentCwd.isNotEmpty && _normalizeFolder(s.cwd) == currentCwd;
      out.add(
        SessionReferenceCandidate(
          sessionId: s.id,
          label: title,
          mention: formatSessionMention(s.id, title),
          sameWorkspace: sameWorkspace,
          createdAt: s.updatedAt ?? DateTime.fromMillisecondsSinceEpoch(0),
          cwd: s.cwd.isEmpty ? null : s.cwd,
        ),
      );
    }
    return out;
  }

  @override
  Future<List<SessionSummary>> allSessions() async {
    final all = await readSessions();
    final epoch = DateTime.fromMillisecondsSinceEpoch(0);
    return [
      for (final s in all)
        if (s.id.isNotEmpty)
          SessionSummary(
            sessionId: s.id,
            updatedAt: s.updatedAt ?? epoch,
            running: false,
            blank: false,
            agentAvailable: true,
            cwd: s.cwd.isEmpty ? null : s.cwd,
            projections: SessionProjections(0, {'title': agentSessionTitle(s)}),
          ),
    ];
  }
}

/// Fetches the active external agent's historical + live sessions, triggering an
/// on-demand catalog load if the drawer hasn't been opened yet.
Future<List<AgentSessionSummary>> readAgentMentionCatalog(WidgetRef ref, String backendId) async {
  if (backendId.isEmpty) return const [];
  final state = ref.read(agentSessionsProvider(null));
  if (!state.loaded) {
    try {
      await ref.read(agentSessionsProvider(null).notifier).refresh().timeout(const Duration(seconds: 6));
    } catch (_) {}
    if (!ref.context.mounted) return const [];
  }
  final refreshed = ref.read(activeAgentBackendProvider) == backendId
      ? ref.read(agentSessionsProvider(null)).sessions
      : const <AgentSessionSummary>[];
  final live = ref.read(agentBackendsProvider).value?.live ?? const <AgentLiveSession>[];
  final byId = <String, AgentSessionSummary>{};
  for (final s in refreshed) {
    if (s.id.isNotEmpty) byId[s.id] = s;
  }
  for (final l in live) {
    if (l.backendId != backendId || l.sessionId.isEmpty) continue;
    final prev = byId[l.sessionId];
    final liveTitle = (l.title ?? '').trim();
    byId[l.sessionId] = AgentSessionSummary(
      id: l.sessionId,
      title: liveTitle.isNotEmpty ? liveTitle : (prev?.title ?? ''),
      cwd: l.cwd.isNotEmpty ? l.cwd : (prev?.cwd ?? ''),
      updatedAt: l.lastActive ?? prev?.updatedAt ?? l.startedAt,
      model: l.model ?? prev?.model,
    );
  }
  final merged = byId.values.toList()
    ..sort((a, b) => (b.updatedAt ?? DateTime(0)).compareTo(a.updatedAt ?? DateTime(0)));
  return merged;
}

/// Builds the [SessionSummary] list for [MentionPickerController.localSessions],
/// excluding the current conversation so `@` in a new or active chat lists past chats.
Future<List<SessionSummary>> readAgentLocalMentionSessions(
  WidgetRef ref,
  String backendId, {
  String? excludeSessionId,
}) async {
  final catalog = await readAgentMentionCatalog(ref, backendId);
  final epoch = DateTime.fromMillisecondsSinceEpoch(0);
  return [
    for (final s in catalog)
      if (s.id.isNotEmpty && s.id != excludeSessionId)
        SessionSummary(
          sessionId: s.id,
          updatedAt: s.updatedAt ?? epoch,
          running: false,
          blank: false,
          agentAvailable: true,
          cwd: s.cwd.isEmpty ? null : s.cwd,
          projections: SessionProjections(0, {'title': agentSessionTitle(s)}),
        ),
  ];
}
