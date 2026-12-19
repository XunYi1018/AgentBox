// Agent installs, updates & uninstalls running on the active Host. Kept here
// rather than in a page so an operation outlives the sheet or page that started
// it and every surface listing the agent shows the same progress.

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../l10n/l10n.dart';
import 'agent_backend_state.dart';
import 'agent_settings_state.dart';
import 'hosts_state.dart';

/// By backend id: the installer/uninstaller's latest line, '' before its first.
class AgentInstalls extends Notifier<Map<String, String>> {
  /// The Host these installs run on; one started on another Host no longer
  /// reports here.
  Object _host = Object();

  @override
  Map<String, String> build() {
    ref.watch(activeHostProvider);
    _host = Object();
    return const {};
  }

  /// Installs or updates [backend] (optional [version], default `latest`) and
  /// re-scans afterwards. Null when succeeded, else error text.
  Future<String?> install(AgentBackendInfo backend, {String? version}) async {
    final connection = ref.read(agentBackendsConnectionProvider);
    if (connection == null || state.containsKey(backend.id)) return null;
    final host = _host;
    void put(String? line) {
      if (!identical(host, _host)) return;
      state = line == null ? ({...state}..remove(backend.id)) : {...state, backend.id: line};
    }

    put(version != null && version.isNotEmpty ? '正在安装 $version…' : '正在安装最新版…');
    String? failure;
    try {
      failure = await installAgentBackend(connection.client, backend.id, version: version, onLine: put);
    } catch (error) {
      failure = switch (error) {
        DshRemoteException(code: 'agent-backends/unsupported') => appL10n.agentSettingsUpdateUnsupported(backend.label),
        DshException(:final message) => message,
        _ => '$error',
      };
    }
    put(null);
    if (identical(host, _host)) {
      ref.read(agentBackendsRefreshProvider.notifier).refresh();
      ref.read(agentUpdatesProvider.notifier).clearFor(backend.id);
    }
    return failure;
  }

  /// 卸载指定 Agent，成功返回 null，失败返回错误原因。
  Future<String?> uninstall(AgentBackendInfo backend) async {
    final connection = ref.read(agentBackendsConnectionProvider);
    if (connection == null || state.containsKey(backend.id)) return null;
    final host = _host;
    void put(String? line) {
      if (!identical(host, _host)) return;
      state = line == null ? ({...state}..remove(backend.id)) : {...state, backend.id: line};
    }

    put('正在卸载 ${backend.label}…');
    String? failure;
    try {
      failure = await uninstallAgentBackend(connection.client, backend.id, onLine: put);
    } catch (error) {
      failure = switch (error) {
        DshException(:final message) => message,
        _ => '$error',
      };
    }
    put(null);
    if (identical(host, _host)) {
      if (failure == null && ref.read(agentBackendChoiceProvider) == backend.id) {
        await ref.read(agentBackendChoiceProvider.notifier).select(null);
      }
      ref.read(agentBackendsRefreshProvider.notifier).refresh();
      ref.read(agentUpdatesProvider.notifier).clearFor(backend.id);
    }
    return failure;
  }
}

final agentInstallsProvider = NotifierProvider<AgentInstalls, Map<String, String>>(AgentInstalls.new);

/// 活跃主机上各 Agent 的更新检查快照。
@immutable
class AgentUpdatesState {
  const AgentUpdatesState({
    this.checking = false,
    this.items = const {},
    this.error,
    this.checkedAt,
  });

  final bool checking;
  final Map<String, AgentUpdateInfo> items;
  final String? error;
  final DateTime? checkedAt;

  int get updateCount => items.values.where((u) => u.updateAvailable).length;

  AgentUpdatesState copyWith({
    bool? checking,
    Map<String, AgentUpdateInfo>? items,
    String? error,
    bool clearError = false,
    DateTime? checkedAt,
  }) => AgentUpdatesState(
    checking: checking ?? this.checking,
    items: items ?? this.items,
    error: clearError ? null : (error ?? this.error),
    checkedAt: checkedAt ?? this.checkedAt,
  );
}

class AgentUpdatesController extends Notifier<AgentUpdatesState> {
  Object _host = Object();

  @override
  AgentUpdatesState build() {
    ref.watch(activeHostProvider);
    _host = Object();
    return const AgentUpdatesState();
  }

  /// 检查全部或单个 Agent 是否有新版本，返回成功与否。
  Future<String?> check({String? backend}) async {
    final connection = ref.read(agentBackendsConnectionProvider);
    if (connection == null) return '未连接到主机';
    if (state.checking) return null;
    final host = _host;
    state = state.copyWith(checking: true, clearError: true);
    try {
      final result = await checkAgentBackendUpdates(connection.client, backend: backend);
      if (!identical(host, _host)) return null;
      final merged = backend == null ? result : {...state.items, ...result};
      state = AgentUpdatesState(
        checking: false,
        items: Map.unmodifiable(merged),
        checkedAt: DateTime.now(),
      );
      return null;
    } catch (error) {
      if (!identical(host, _host)) return null;
      final message = error is DshException ? error.message : '$error';
      state = state.copyWith(checking: false, error: message);
      return message;
    }
  }

  void clearFor(String backendId) {
    if (!state.items.containsKey(backendId)) return;
    final next = {...state.items}..remove(backendId);
    state = state.copyWith(items: Map.unmodifiable(next));
  }
}

final agentUpdatesProvider = NotifierProvider<AgentUpdatesController, AgentUpdatesState>(AgentUpdatesController.new);
