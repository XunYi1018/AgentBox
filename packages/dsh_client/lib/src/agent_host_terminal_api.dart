/// 独立轻量 PTY 终端 HTTP + WebSocket 客户端（直连 `agent-host` 的 `/dsh-go/v1/terminal/*` 路由，不依赖 `dsh web`）。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'carrier.dart';
import 'connection.dart';
import 'errors.dart';
import 'json.dart';
import 'session_api.dart';
import 'terminal_api.dart';

const agentHostTerminalPrefix = '/dsh-go/v1/terminal';
const agentHostTerminalWsPath = '$agentHostTerminalPrefix/ws';

extension AgentHostTerminalApi on DshClient {
  Future<DshConnection> _terminalConnection() async {
    if (await agentHost?.call() case final host?) return host;
    final carrier = this.carrier;
    if (carrier is DshHttpCarrier) return carrier.connection;
    throw const DshRemoteException('terminal/unsupported', '当前连接不支持独立容器终端');
  }

  /// 检测当前 `agent-host` 是否提供独立 PTY 终端端点。
  Future<bool> agentHostTerminalsAvailable() async {
    try {
      final conn = await _terminalConnection();
      final res = await conn.get('$agentHostTerminalPrefix/env', timeout: const Duration(seconds: 5));
      return res.statusCode == 200;
    } catch (_) {
      return false;
    }
  }

  /// 读取容器终端环境参数与可用 Shell 列表。
  Future<({TerminalEnvironment environment, List<TerminalShell> shells})> agentHostTerminalEnv() async {
    final conn = await _terminalConnection();
    final res = await conn.get('$agentHostTerminalPrefix/env', timeout: const Duration(seconds: 15));
    final map = _terminalJson('$agentHostTerminalPrefix/env', res);
    final shells = [
      for (final raw in asListOrEmpty(map['shells'])) ?TerminalShell.fromJson(raw),
    ];
    return (environment: TerminalEnvironment.fromJson(map), shells: shells);
  }

  /// 列出容器内当前存活与已退出的终端会话。
  Future<List<TerminalInfo>> agentHostTerminalList() async {
    final conn = await _terminalConnection();
    final res = await conn.get('$agentHostTerminalPrefix/list', timeout: const Duration(seconds: 15));
    final map = _terminalJson('$agentHostTerminalPrefix/list', res);
    return [
      for (final raw in asListOrEmpty(map['terminals'])) ?TerminalInfo.fromJson(raw),
    ];
  }

  /// 在容器内创建新的 PTY 终端。
  Future<TerminalInfo> agentHostTerminalCreate({
    required String id,
    required int cols,
    required int rows,
    String? shellPath,
    String? cwd,
    String? title,
  }) async {
    final conn = await _terminalConnection();
    final res = await conn.postJson(
      '$agentHostTerminalPrefix/create',
      {
        'id': id,
        'cols': cols,
        'rows': rows,
        'shellPath': ?shellPath,
        'cwd': ?cwd,
        'title': ?title,
      },
      timeout: const Duration(seconds: 20),
    );
    final map = _terminalJson('$agentHostTerminalPrefix/create', res);
    return TerminalInfo.fromJson(map['terminal']) ??
        TerminalInfo(
          id: id,
          title: title ?? 'bash',
          shell: TerminalShell(path: shellPath ?? '/bin/bash', name: 'bash'),
          cols: cols,
          rows: rows,
        );
  }

  /// 重命名指定终端。
  Future<void> agentHostTerminalRename(String id, String title) async {
    final conn = await _terminalConnection();
    final res = await conn.postJson(
      '$agentHostTerminalPrefix/rename',
      {'id': id, 'title': title},
      timeout: const Duration(seconds: 15),
    );
    _terminalJson('$agentHostTerminalPrefix/rename', res);
  }

  /// 关闭并结束指定终端进程。
  Future<void> agentHostTerminalClose(String id) async {
    final conn = await _terminalConnection();
    final res = await conn.postJson(
      '$agentHostTerminalPrefix/close',
      {'id': id},
      timeout: const Duration(seconds: 15),
    );
    _terminalJson('$agentHostTerminalPrefix/close', res);
  }

  /// 通过 WebSocket 附着到指定终端，复用与上游完全一致的 [TerminalAttachment] 帧协议。
  TerminalAttachment agentHostTerminalAttach(
    String id, {
    TerminalEnvironment environment = TerminalEnvironment.defaults,
  }) {
    final link = _AgentHostTerminalLink(this, id);
    return TerminalAttachment.over(
      items: link.items,
      send: link.send,
      cancel: link.cancel,
      environment: environment,
    );
  }
}

class _AgentHostTerminalLink {
  _AgentHostTerminalLink(this._client, this._id) {
    _items = StreamController<Object?>(onListen: _open, onCancel: cancel);
  }

  final DshClient _client;
  final String _id;
  late final StreamController<Object?> _items;
  WebSocket? _socket;
  StreamSubscription<Object?>? _sub;
  final List<String> _earlyOutgoing = [];
  bool _closed = false;

  Stream<Object?> get items => _items.stream;

  Future<void> _open() async {
    try {
      final conn = await _client._terminalConnection();
      if (_closed) return;
      final socket = await conn.connectWebSocketWithQuery(agentHostTerminalWsPath, {'id': _id});
      if (_closed) {
        unawaited(socket.close().catchError((_) {}));
        return;
      }
      _socket = socket;
      for (final payload in _earlyOutgoing) {
        socket.add(payload);
      }
      _earlyOutgoing.clear();
      _sub = socket.listen(
        (raw) {
          if (_closed || raw is! String) return;
          final parsed = tryDecodeJson(raw);
          if (parsed != null && !_items.isClosed) _items.add(parsed);
        },
        onError: (Object error, StackTrace stack) {
          if (_closed) return;
          if (!_items.isClosed) _items.addError(error, stack);
          unawaited(cancel());
        },
        onDone: () {
          if (_closed) return;
          _closed = true;
          if (!_items.isClosed) unawaited(_items.close());
        },
        cancelOnError: true,
      );
    } on DshHttpException catch (error, stack) {
      if (_closed) return;
      final mapped = error.statusCode == 404
          ? const DshRemoteException('terminal/unavailable', '终端不存在或已关闭')
          : error;
      if (!_items.isClosed) _items.addError(mapped, stack);
      unawaited(cancel());
    } on Object catch (error, stack) {
      if (_closed) return;
      if (!_items.isClosed) _items.addError(error, stack);
      unawaited(cancel());
    }
  }

  void send(Object? value) {
    if (_closed) return;
    final payload = jsonEncode(value);
    final socket = _socket;
    if (socket == null) {
      _earlyOutgoing.add(payload);
    } else {
      socket.add(payload);
    }
  }

  Future<void> cancel() async {
    if (_closed) return;
    _closed = true;
    _earlyOutgoing.clear();
    final sub = _sub;
    _sub = null;
    final socket = _socket;
    _socket = null;
    await sub?.cancel();
    try {
      await socket?.close();
    } catch (_) {}
    if (!_items.isClosed) unawaited(_items.close());
  }
}

JsonMap _terminalJson(String path, DshHttpResponse response) {
  final parsed = tryDecodeJson(response.text);
  if (response.statusCode == 200 && parsed is Map<String, Object?>) return parsed;
  final err = asMapOrEmpty(asMapOrEmpty(parsed)['error']);
  final code = asString(err['code']);
  if (response.statusCode == 409 || code == 'terminal-limit') {
    throw DshRemoteException('terminal/limit-reached', asString(err['message']) ?? '终端数量已达上限');
  }
  if (response.statusCode == 404) {
    throw DshRemoteException('terminal/unavailable', asString(err['message']) ?? '终端不存在');
  }
  throw DshRemoteException(
    'terminal/${code ?? 'http-${response.statusCode}'}',
    asString(err['message']) ?? '$path 返回 ${response.statusCode}',
  );
}
