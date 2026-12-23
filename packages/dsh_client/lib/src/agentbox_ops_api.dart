/// AgentBox 扩展运维与增强能力客户端 API（对应 agentbox-ops.js）：
/// - 便携配置快照导出/导入（脱敏 / AES-256-GCM 加密）
/// - 容器进程 RSS/CPU 看板 + 一键休眠空闲 Agent
/// - Antigravity Remote Control 按需托管隧道
/// - MCP 一键健康探活与延迟/工具数体检
/// - 内置 CLI 统一版本与更新中心（含 agy 锁版与 .old 回滚）
library;

import 'carrier.dart';
import 'connection.dart';
import 'ecosystem_api.dart' show ecosystemApiPrefix;
import 'errors.dart';
import 'json.dart';
import 'references_api.dart' show FileReferenceCandidate;
import 'session_api.dart';

class PortableProfileExportResult {
  const PortableProfileExportResult({
    required this.path,
    required this.bytes,
    required this.fileCount,
    required this.encrypted,
    required this.sanitized,
  });

  final String path;
  final int bytes;
  final int fileCount;
  final bool encrypted;
  final bool sanitized;

  factory PortableProfileExportResult.fromJson(Object? raw) {
    final m = asMapOrEmpty(raw);
    return PortableProfileExportResult(
      path: asString(m['path']) ?? '',
      bytes: (m['bytes'] is num) ? (m['bytes']! as num).toInt() : 0,
      fileCount: (m['fileCount'] is num) ? (m['fileCount']! as num).toInt() : 0,
      encrypted: m['encrypted'] == true,
      sanitized: m['sanitized'] == true,
    );
  }
}

class PortableProfileImportResult {
  const PortableProfileImportResult({
    required this.restoredCount,
    required this.backedUpCount,
    this.backupDir = '',
    this.synced = const [],
  });

  final int restoredCount;
  final int backedUpCount;
  final String backupDir;
  final List<String> synced;

  factory PortableProfileImportResult.fromJson(Object? raw) {
    final m = asMapOrEmpty(raw);
    return PortableProfileImportResult(
      restoredCount: (m['restoredCount'] is num) ? (m['restoredCount']! as num).toInt() : 0,
      backedUpCount: (m['backedUpCount'] is num) ? (m['backedUpCount']! as num).toInt() : 0,
      backupDir: asString(m['backupDir']) ?? '',
      synced: [for (final s in asListOrEmpty(m['synced'])) s.toString()],
    );
  }
}

class ContainerProcessItem {
  const ContainerProcessItem({
    required this.pid,
    required this.name,
    required this.label,
    required this.category,
    required this.rssMb,
    required this.threads,
    required this.cpuSec,
    required this.ageSec,
    this.killable = true,
    this.cmdline = '',
  });

  final int pid;
  final String name;
  final String label;
  final String category;
  final double rssMb;
  final int threads;
  final double cpuSec;
  final int ageSec;
  final bool killable;
  final String cmdline;

  factory ContainerProcessItem.fromJson(Object? raw) {
    final m = asMapOrEmpty(raw);
    final category = asString(m['category']) ?? 'other';
    return ContainerProcessItem(
      pid: (m['pid'] is num) ? (m['pid']! as num).toInt() : 0,
      name: asString(m['name']) ?? '',
      label: asString(m['label']) ?? '',
      category: category,
      rssMb: (m['rssMb'] is num) ? (m['rssMb']! as num).toDouble() : 0.0,
      threads: (m['threads'] is num) ? (m['threads']! as num).toInt() : 1,
      cpuSec: (m['cpuSec'] is num) ? (m['cpuSec']! as num).toDouble() : 0.0,
      ageSec: (m['ageSec'] is num) ? (m['ageSec']! as num).toInt() : 0,
      killable: m['killable'] != false && category != 'host',
      cmdline: asString(m['cmdline']) ?? '',
    );
  }
}

class ContainerLiveSession {
  const ContainerLiveSession({
    required this.key,
    required this.backendId,
    required this.status,
    this.clients = 0,
    this.lastActive = 0,
  });

  final String key;
  final String backendId;
  final String status;
  final int clients;
  final int lastActive;

  factory ContainerLiveSession.fromJson(Object? raw) {
    final m = asMapOrEmpty(raw);
    return ContainerLiveSession(
      key: asString(m['key']) ?? '',
      backendId: asString(m['backendId']) ?? '',
      status: asString(m['status']) ?? 'idle',
      clients: (m['clients'] is num) ? (m['clients']! as num).toInt() : 0,
      lastActive: (m['lastActive'] is num) ? (m['lastActive']! as num).toInt() : 0,
    );
  }
}

class ContainerProcessSnapshot {
  const ContainerProcessSnapshot({
    required this.totalRssMb,
    required this.hostRssMb,
    required this.agentsRssMb,
    required this.processCount,
    required this.idleSessionCount,
    required this.activeSessionCount,
    this.liveSessions = const [],
    required this.processes,
  });

  final double totalRssMb;
  final double hostRssMb;
  final double agentsRssMb;
  final int processCount;
  final int idleSessionCount;
  final int activeSessionCount;
  final List<ContainerLiveSession> liveSessions;
  final List<ContainerProcessItem> processes;

  factory ContainerProcessSnapshot.fromJson(Object? raw) {
    final m = asMapOrEmpty(raw);
    return ContainerProcessSnapshot(
      totalRssMb: (m['totalRssMb'] is num) ? (m['totalRssMb']! as num).toDouble() : 0.0,
      hostRssMb: (m['hostRssMb'] is num) ? (m['hostRssMb']! as num).toDouble() : 0.0,
      agentsRssMb: (m['agentsRssMb'] is num) ? (m['agentsRssMb']! as num).toDouble() : 0.0,
      processCount: (m['processCount'] is num) ? (m['processCount']! as num).toInt() : 0,
      idleSessionCount: (m['idleSessionCount'] is num) ? (m['idleSessionCount']! as num).toInt() : 0,
      activeSessionCount: (m['activeSessionCount'] is num) ? (m['activeSessionCount']! as num).toInt() : 0,
      liveSessions: [for (final s in asListOrEmpty(m['liveSessions'])) ContainerLiveSession.fromJson(s)],
      processes: [for (final p in asListOrEmpty(m['processes'])) ContainerProcessItem.fromJson(p)],
    );
  }
}

class KillTargetResult {
  const KillTargetResult({
    required this.kind,
    required this.beforeRssMb,
    required this.afterRssMb,
    required this.freedMb,
    required this.snapshot,
    this.pid,
    this.label = '',
  });

  final String kind;
  final int? pid;
  final String label;
  final double beforeRssMb;
  final double afterRssMb;
  final double freedMb;
  final ContainerProcessSnapshot snapshot;

  factory KillTargetResult.fromJson(Object? raw) {
    final m = asMapOrEmpty(raw);
    return KillTargetResult(
      kind: asString(m['kind']) ?? 'process',
      pid: (m['pid'] is num) ? (m['pid']! as num).toInt() : null,
      label: asString(m['label']) ?? '',
      beforeRssMb: (m['beforeRssMb'] is num) ? (m['beforeRssMb']! as num).toDouble() : 0.0,
      afterRssMb: (m['afterRssMb'] is num) ? (m['afterRssMb']! as num).toDouble() : 0.0,
      freedMb: (m['freedMb'] is num) ? (m['freedMb']! as num).toDouble() : 0.0,
      snapshot: ContainerProcessSnapshot.fromJson(m['snapshot']),
    );
  }
}

class SleepIdleResult {
  const SleepIdleResult({
    required this.closedSessions,
    required this.beforeRssMb,
    required this.afterRssMb,
    required this.freedMb,
    required this.snapshot,
  });

  final int closedSessions;
  final double beforeRssMb;
  final double afterRssMb;
  final double freedMb;
  final ContainerProcessSnapshot snapshot;

  factory SleepIdleResult.fromJson(Object? raw) {
    final m = asMapOrEmpty(raw);
    return SleepIdleResult(
      closedSessions: (m['closedSessions'] is num) ? (m['closedSessions']! as num).toInt() : 0,
      beforeRssMb: (m['beforeRssMb'] is num) ? (m['beforeRssMb']! as num).toDouble() : 0.0,
      afterRssMb: (m['afterRssMb'] is num) ? (m['afterRssMb']! as num).toDouble() : 0.0,
      freedMb: (m['freedMb'] is num) ? (m['freedMb']! as num).toDouble() : 0.0,
      snapshot: ContainerProcessSnapshot.fromJson(m['snapshot']),
    );
  }
}

class RemoteControlStatus {
  const RemoteControlStatus({
    required this.installed,
    required this.running,
    required this.pid,
    required this.rssMb,
    required this.startedAt,
    required this.oomProtected,
    required this.dangerouslySkipPermissions,
    required this.connectionState,
    this.authEmail = '',
    this.instanceId = '',
    this.localAddress = '',
    this.lastEvent = '',
    this.lastLine = '',
    this.tail = const [],
    this.logFile = '',
    this.webUrl = 'https://antigravity.google.com',
    this.rootMode = false,
  });

  final bool installed;
  final bool running;
  final int pid;
  final double rssMb;
  final int startedAt;
  final bool oomProtected;
  final bool dangerouslySkipPermissions;
  final String connectionState; // stopped | connecting | connected | reconnecting | auth-required
  final String authEmail;
  final String instanceId;
  final String localAddress;
  final String lastEvent;
  final String lastLine;
  final List<String> tail;
  final String logFile;
  final String webUrl;
  final bool rootMode;

  factory RemoteControlStatus.fromJson(Object? raw) {
    final m = asMapOrEmpty(raw);
    return RemoteControlStatus(
      installed: m['installed'] == true,
      running: m['running'] == true,
      pid: (m['pid'] is num) ? (m['pid']! as num).toInt() : 0,
      rssMb: (m['rssMb'] is num) ? (m['rssMb']! as num).toDouble() : 0.0,
      startedAt: (m['startedAt'] is num) ? (m['startedAt']! as num).toInt() : 0,
      oomProtected: m['oomProtected'] == true,
      dangerouslySkipPermissions: m['dangerouslySkipPermissions'] != false,
      connectionState: asString(m['connectionState']) ?? 'stopped',
      authEmail: asString(m['authEmail']) ?? '',
      instanceId: asString(m['instanceId']) ?? '',
      localAddress: asString(m['localAddress']) ?? '',
      lastEvent: asString(m['lastEvent']) ?? '',
      lastLine: asString(m['lastLine']) ?? '',
      tail: [for (final l in asListOrEmpty(m['tail'])) l.toString()],
      logFile: asString(m['logFile']) ?? '',
      webUrl: asString(m['webUrl']) ?? 'https://antigravity.google.com',
      rootMode: m['rootMode'] == true,
    );
  }
}

class McpHealthEntry {
  const McpHealthEntry({
    required this.name,
    required this.ok,
    required this.latencyMs,
    required this.toolsCount,
    required this.statusText,
    this.detail = '',
    this.error = '',
  });

  final String name;
  final bool ok;
  final int latencyMs;
  final int toolsCount;
  final String statusText;
  final String detail;
  final String error;

  factory McpHealthEntry.fromJson(Object? raw) {
    final m = asMapOrEmpty(raw);
    return McpHealthEntry(
      name: asString(m['name']) ?? '',
      ok: m['ok'] == true,
      latencyMs: (m['latencyMs'] is num) ? (m['latencyMs']! as num).toInt() : 0,
      toolsCount: (m['toolsCount'] is num) ? (m['toolsCount']! as num).toInt() : 0,
      statusText: asString(m['statusText']) ?? '',
      detail: asString(m['detail']) ?? '',
      error: asString(m['error']) ?? '',
    );
  }
}

class McpHealthReport {
  const McpHealthReport({required this.checkedAt, required this.count, required this.results});

  final int checkedAt;
  final int count;
  final Map<String, McpHealthEntry> results;

  factory McpHealthReport.fromJson(Object? raw) {
    final m = asMapOrEmpty(raw);
    final rawResults = asMapOrEmpty(m['results']);
    return McpHealthReport(
      checkedAt: (m['checkedAt'] is num) ? (m['checkedAt']! as num).toInt() : 0,
      count: (m['count'] is num) ? (m['count']! as num).toInt() : rawResults.length,
      results: {for (final e in rawResults.entries) e.key: McpHealthEntry.fromJson(e.value)},
    );
  }
}

class ManagedCliItem {
  const ManagedCliItem({
    required this.id,
    required this.label,
    required this.bin,
    required this.installed,
    this.path,
    this.currentVersion,
    this.latestVersion,
    this.updateAvailable = false,
    this.rollbackAvailable = false,
    this.rollbackVersion,
  });

  final String id;
  final String label;
  final String bin;
  final bool installed;
  final String? path;
  final String? currentVersion;
  final String? latestVersion;
  final bool updateAvailable;
  final bool rollbackAvailable;
  final String? rollbackVersion;

  factory ManagedCliItem.fromJson(Object? raw) {
    final m = asMapOrEmpty(raw);
    return ManagedCliItem(
      id: asString(m['id']) ?? '',
      label: asString(m['label']) ?? '',
      bin: asString(m['bin']) ?? '',
      installed: m['installed'] == true,
      path: asString(m['path']),
      currentVersion: asString(m['currentVersion']),
      latestVersion: asString(m['latestVersion']),
      updateAvailable: m['updateAvailable'] == true,
      rollbackAvailable: m['rollbackAvailable'] == true,
      rollbackVersion: asString(m['rollbackVersion']),
    );
  }
}

class CliCenterSnapshot {
  const CliCenterSnapshot({
    required this.checkedLatest,
    required this.agyAutoUpdateDisabled,
    required this.agyRollbackAvailable,
    this.agyRollbackVersion,
    required this.items,
  });

  final bool checkedLatest;
  final bool agyAutoUpdateDisabled;
  final bool agyRollbackAvailable;
  final String? agyRollbackVersion;
  final List<ManagedCliItem> items;

  factory CliCenterSnapshot.fromJson(Object? raw) {
    final m = asMapOrEmpty(raw);
    return CliCenterSnapshot(
      checkedLatest: m['checkedLatest'] == true,
      agyAutoUpdateDisabled: m['agyAutoUpdateDisabled'] == true,
      agyRollbackAvailable: m['agyRollbackAvailable'] == true,
      agyRollbackVersion: asString(m['agyRollbackVersion']),
      items: [for (final item in asListOrEmpty(m['items'])) ManagedCliItem.fromJson(item)],
    );
  }
}

extension AgentBoxOpsApi on DshClient {
  Future<DshConnection> _opsConnection() async {
    if (await agentHost?.call() case final host?) return host;
    final carrier = this.carrier;
    if (carrier is DshHttpCarrier) return carrier.connection;
    throw const DshRemoteException('agentbox-ops/unsupported', '当前主机不支持 AgentBox 运维扩展接口');
  }

  Map<String, Object?> _decodeOps(String path, DshHttpResponse res) {
    final decoded = tryDecodeJson(res.text);
    final map = asMapOrEmpty(decoded);
    if (res.statusCode < 200 || res.statusCode >= 300) {
      final err = asMapOrEmpty(map['error']);
      throw DshRemoteException(
        asString(err['code']) ?? 'agentbox-ops/http-${res.statusCode}',
        asString(err['message']) ?? '请求失败 ($path: HTTP ${res.statusCode})',
      );
    }
    return map;
  }

  // 1. 便携配置快照
  Future<PortableProfileExportResult> exportPortableProfile({
    bool sanitize = true,
    String passphrase = '',
    String destPath = '',
  }) async {
    final conn = await _opsConnection();
    final res = await conn.postJson(
      '$ecosystemApiPrefix/profile/export',
      {'sanitize': sanitize, 'passphrase': passphrase, 'destPath': destPath},
      timeout: const Duration(seconds: 30),
    );
    return PortableProfileExportResult.fromJson(_decodeOps('/profile/export', res));
  }

  Future<PortableProfileImportResult> importPortableProfile({
    required String path,
    String passphrase = '',
  }) async {
    final conn = await _opsConnection();
    final res = await conn.postJson(
      '$ecosystemApiPrefix/profile/import',
      {'path': path, 'passphrase': passphrase},
      timeout: const Duration(seconds: 30),
    );
    return PortableProfileImportResult.fromJson(_decodeOps('/profile/import', res));
  }

  // 2. 容器进程与内存休眠
  Future<ContainerProcessSnapshot> listContainerProcesses() async {
    final conn = await _opsConnection();
    final res = await conn.get('$ecosystemApiPrefix/runtime/processes', timeout: const Duration(seconds: 15));
    return ContainerProcessSnapshot.fromJson(_decodeOps('/runtime/processes', res));
  }

  /// Lists workspace files/folders for external-agent `@file` mentions without requiring `dsh web`.
  Future<List<FileReferenceCandidate>> agentWorkspaceFiles(String cwd, String query) async {
    if (cwd.trim().isEmpty) return const [];
    try {
      final conn = await _opsConnection();
      final uri = Uri(
        path: '$ecosystemApiPrefix/workspace-files',
        queryParameters: {'cwd': cwd, 'q': query},
      );
      final res = await conn.get(uri.toString(), timeout: const Duration(seconds: 8));
      final body = _decodeOps('/workspace-files', res);
      return [for (final item in asListOrEmpty(body['files'])) ?FileReferenceCandidate.fromJson(item)];
    } catch (_) {
      return const [];
    }
  }

  Future<SleepIdleResult> sleepIdleAgents() async {
    final conn = await _opsConnection();
    final res = await conn.postJson('$ecosystemApiPrefix/runtime/sleep-idle', const {}, timeout: const Duration(seconds: 25));
    return SleepIdleResult.fromJson(_decodeOps('/runtime/sleep-idle', res));
  }

  Future<KillTargetResult> killContainerTarget({int? pid, String? sessionKey, bool force = false}) async {
    final conn = await _opsConnection();
    final res = await conn.postJson(
      '$ecosystemApiPrefix/runtime/kill',
      {
        'pid': ?pid,
        if (sessionKey != null && sessionKey.isNotEmpty) 'sessionKey': sessionKey,
        'force': force,
      },
      timeout: const Duration(seconds: 20),
    );
    return KillTargetResult.fromJson(_decodeOps('/runtime/kill', res));
  }

  // 3. Antigravity Remote Control 托管
  Future<RemoteControlStatus> remoteControlStatus() async {
    final conn = await _opsConnection();
    final res = await conn.get('$ecosystemApiPrefix/remote-control/status', timeout: const Duration(seconds: 15));
    return RemoteControlStatus.fromJson(_decodeOps('/remote-control/status', res));
  }

  Future<RemoteControlStatus> startRemoteControl({
    bool dangerouslySkipPermissions = true,
    bool protectOom = true,
  }) async {
    final conn = await _opsConnection();
    final res = await conn.postJson(
      '$ecosystemApiPrefix/remote-control/start',
      {'dangerouslySkipPermissions': dangerouslySkipPermissions, 'protectOom': protectOom},
      timeout: const Duration(seconds: 25),
    );
    return RemoteControlStatus.fromJson(_decodeOps('/remote-control/start', res));
  }

  Future<RemoteControlStatus> stopRemoteControl() async {
    final conn = await _opsConnection();
    final res = await conn.postJson('$ecosystemApiPrefix/remote-control/stop', const {}, timeout: const Duration(seconds: 15));
    return RemoteControlStatus.fromJson(_decodeOps('/remote-control/stop', res));
  }

  // 4. MCP 健康探活
  Future<McpHealthReport> checkMcpHealth({String name = ''}) async {
    final conn = await _opsConnection();
    final res = await conn.postJson(
      '$ecosystemApiPrefix/mcp/health',
      {'name': name},
      timeout: const Duration(seconds: 35),
    );
    return McpHealthReport.fromJson(_decodeOps('/mcp/health', res));
  }

  // 6. CLI 统一版本与更新中心
  Future<CliCenterSnapshot> cliCenterStatus({bool checkLatest = false}) async {
    final conn = await _opsConnection();
    final res = await conn.get(
      '$ecosystemApiPrefix/cli/status',
      query: checkLatest ? const {'checkLatest': '1'} : null,
      timeout: const Duration(seconds: 25),
    );
    return CliCenterSnapshot.fromJson(_decodeOps('/cli/status', res));
  }

  Future<CliCenterSnapshot> setAgyAutoUpdateLock(bool disabled) async {
    final conn = await _opsConnection();
    final res = await conn.postJson(
      '$ecosystemApiPrefix/cli/lock',
      {'agyAutoUpdateDisabled': disabled},
      timeout: const Duration(seconds: 15),
    );
    return CliCenterSnapshot.fromJson(_decodeOps('/cli/lock', res));
  }

  Future<({bool ok, CliCenterSnapshot status, List<String> tail})> updateManagedCli(String agent) async {
    final conn = await _opsConnection();
    final res = await conn.postJson(
      '$ecosystemApiPrefix/cli/update',
      {'agent': agent},
      timeout: const Duration(minutes: 6),
    );
    final map = _decodeOps('/cli/update', res);
    final tail = <String>[];
    for (final item in asListOrEmpty(map['results'])) {
      final rm = asMapOrEmpty(item);
      for (final line in asListOrEmpty(rm['tail'])) {
        tail.add(line.toString());
      }
    }
    return (
      ok: map['ok'] == true,
      status: CliCenterSnapshot.fromJson(map['status']),
      tail: tail,
    );
  }

  Future<CliCenterSnapshot> rollbackAgyCli() async {
    final conn = await _opsConnection();
    final res = await conn.postJson(
      '$ecosystemApiPrefix/cli/rollback',
      {'agent': 'acp:agy'},
      timeout: const Duration(seconds: 25),
    );
    final map = _decodeOps('/cli/rollback', res);
    return CliCenterSnapshot.fromJson(map['status']);
  }

  // 7. 多 Agent 上下文长度与自动压缩调节
  Future<AgentContextConfig> getAgentContextConfig(String backendId) async {
    final conn = await _opsConnection();
    final res = await conn.get(
      '$ecosystemApiPrefix/context-config',
      query: {'backend': backendId},
      timeout: const Duration(seconds: 15),
    );
    return AgentContextConfig.fromJson(_decodeOps('/context-config', res));
  }

  Future<({AgentContextConfig config, int restarted})> updateAgentContextConfig(
    String backendId,
    Map<String, Object?> patch, {
    bool restartSessions = false,
  }) async {
    final conn = await _opsConnection();
    final res = await conn.postJson(
      '$ecosystemApiPrefix/context-config',
      {'backend': backendId, ...patch, if (restartSessions) 'restartSessions': true},
      timeout: const Duration(seconds: 25),
    );
    final map = _decodeOps('/context-config', res);
    return (
      config: AgentContextConfig.fromJson(map['config']),
      restarted: (map['restarted'] is num) ? (map['restarted']! as num).toInt() : 0,
    );
  }

  // 8. 跨 Agent 持久化用量统计账本
  Future<AgentUsageStatsSnapshot> getAgentUsageStats({int days = 30}) async {
    final conn = await _opsConnection();
    final res = await conn.get(
      '$ecosystemApiPrefix/usage-stats',
      query: {'days': '$days'},
      timeout: const Duration(seconds: 15),
    );
    return AgentUsageStatsSnapshot.fromJson(_decodeOps('/usage-stats', res));
  }

  Future<bool> resetAgentUsageStats() async {
    final conn = await _opsConnection();
    final res = await conn.postJson(
      '$ecosystemApiPrefix/usage-stats/reset',
      const {},
      timeout: const Duration(seconds: 15),
    );
    return _decodeOps('/usage-stats/reset', res)['ok'] == true;
  }

  /// 查询官方 `agy usage --json` 返回的 Antigravity 余量额度（兼容旧调用）。
  Future<AgyQuotaSnapshot> getAgyQuota({bool refresh = false}) async {
    final conn = await _opsConnection();
    final res = await conn.get(
      '$ecosystemApiPrefix/agy-quota',
      query: refresh ? const {'refresh': '1'} : null,
      timeout: const Duration(seconds: 35),
    );
    return AgyQuotaSnapshot.fromJson(_decodeOps('/agy-quota', res));
  }

  /// 查询指定 Agent（`acp:agy` / `acp:mcode`）的官方余量额度与刷新时间。
  Future<AgyQuotaSnapshot> getAgentQuota(String backendId, {bool refresh = false}) async {
    final conn = await _opsConnection();
    final res = await conn.get(
      '$ecosystemApiPrefix/agent-quota',
      query: {
        'agent': backendId,
        if (refresh) 'refresh': '1',
      },
      timeout: backendId == 'acp:agy' ? const Duration(seconds: 35) : const Duration(seconds: 18),
    );
    return AgyQuotaSnapshot.fromJson(_decodeOps('/agent-quota', res));
  }
}

class PiContextModelItem {
  const PiContextModelItem({
    required this.provider,
    required this.providerName,
    required this.id,
    required this.fullId,
    required this.name,
    this.contextWindow,
    this.defaultContextWindow,
    this.maxTokens,
    this.input = const ['text'],
    this.source = 'custom',
  });

  final String provider;
  final String providerName;
  final String id;
  final String fullId;
  final String name;
  final int? contextWindow;
  final int? defaultContextWindow;
  final int? maxTokens;
  final List<String> input;
  final String source;

  factory PiContextModelItem.fromJson(Object? raw) {
    final m = asMapOrEmpty(raw);
    final rawInput = [for (final v in asListOrEmpty(m['input'])) v.toString()];
    return PiContextModelItem(
      provider: asString(m['provider']) ?? '',
      providerName: asString(m['providerName']) ?? asString(m['provider']) ?? '',
      id: asString(m['id']) ?? '',
      fullId: asString(m['fullId']) ?? '',
      name: asString(m['name']) ?? asString(m['id']) ?? '',
      contextWindow: asInt(m['contextWindow']),
      defaultContextWindow: asInt(m['defaultContextWindow']),
      maxTokens: asInt(m['maxTokens']),
      input: rawInput.isEmpty ? const ['text'] : rawInput,
      source: asString(m['source']) ?? 'custom',
    );
  }
}

class DshCompactionConfig {
  const DshCompactionConfig({
    this.auto = true,
    this.thresholdRatio = 0.8,
    this.custom = false,
    this.path = '',
    this.defaultProvider = 'deepseek-official',
    this.defaultModel = 'deepseek-flash',
    this.brokenDefault = false,
    this.piImportableCount = 0,
  });

  final bool auto;
  final double thresholdRatio;
  final bool custom;
  final String path;
  final String defaultProvider;
  final String defaultModel;
  final bool brokenDefault;
  final int piImportableCount;

  factory DshCompactionConfig.fromJson(Object? raw) {
    final m = asMapOrEmpty(raw);
    return DshCompactionConfig(
      auto: m['auto'] != false,
      thresholdRatio: (m['thresholdRatio'] is num) ? (m['thresholdRatio']! as num).toDouble() : 0.8,
      custom: m['custom'] == true,
      path: asString(m['path']) ?? '',
      defaultProvider: asString(m['defaultProvider']) ?? 'deepseek-official',
      defaultModel: asString(m['defaultModel']) ?? 'deepseek-flash',
      brokenDefault: m['brokenDefault'] == true,
      piImportableCount: asInt(m['piImportableCount']) ?? 0,
    );
  }
}

class CodexContextConfig {
  const CodexContextConfig({
    this.modelContextWindow,
    this.autoCompactTokenLimit,
    this.path = '',
  });

  final int? modelContextWindow;
  final int? autoCompactTokenLimit;
  final String path;

  factory CodexContextConfig.fromJson(Object? raw) {
    final m = asMapOrEmpty(raw);
    return CodexContextConfig(
      modelContextWindow: asInt(m['modelContextWindow']),
      autoCompactTokenLimit: asInt(m['autoCompactTokenLimit']),
      path: asString(m['path']) ?? '',
    );
  }
}

class AgentContextConfig {
  const AgentContextConfig({
    required this.backendId,
    required this.mode,
    this.supportsLiveSwitch = false,
    this.defaultContextWindow,
    this.presets = const [],
    this.piModels = const [],
    this.dsh,
    this.apiKeyMode = false,
    this.agyAutoCompactOverride,
    this.defaultGeminiWindow = 512000,
    this.defaultClaudeWindow = 256000,
    this.claudeAutoCompactPct,
    this.codex,
  });

  final String backendId;
  final String mode;
  final bool supportsLiveSwitch;
  final String? defaultContextWindow;
  final List<({String id, String label})> presets;
  final List<PiContextModelItem> piModels;
  final DshCompactionConfig? dsh;
  final bool apiKeyMode;
  final String? agyAutoCompactOverride;
  final int defaultGeminiWindow;
  final int defaultClaudeWindow;
  final int? claudeAutoCompactPct;
  final CodexContextConfig? codex;

  factory AgentContextConfig.fromJson(Object? raw) {
    final m = asMapOrEmpty(raw);
    return AgentContextConfig(
      backendId: asString(m['backendId']) ?? '',
      mode: asString(m['mode']) ?? 'unsupported',
      supportsLiveSwitch: m['supportsLiveSwitch'] == true,
      defaultContextWindow: asString(m['defaultContextWindow']),
      presets: [
        for (final p in asListOrEmpty(m['presets']))
          (id: asString(asMapOrEmpty(p)['id']) ?? '', label: asString(asMapOrEmpty(p)['label']) ?? ''),
      ],
      piModels: asListOrEmpty(m['models']).map(PiContextModelItem.fromJson).toList(growable: false),
      dsh: m['dsh'] is Map ? DshCompactionConfig.fromJson(m['dsh']) : null,
      apiKeyMode: m['apiKeyMode'] == true,
      agyAutoCompactOverride: asString(m['agyAutoCompactOverride']),
      defaultGeminiWindow: asInt(m['defaultGeminiWindow']) ?? 512000,
      defaultClaudeWindow: asInt(m['defaultClaudeWindow']) ?? 256000,
      claudeAutoCompactPct: asInt(m['claudeAutoCompactPct']),
      codex: m['codex'] is Map ? CodexContextConfig.fromJson(m['codex']) : null,
    );
  }
}

/// 跨 Agent 持久化用量统计的单桶汇总（今日 / 近 7 天 / 累计 / 单 Agent / 单模型 / 单日）。
class AgentUsageBucket {
  const AgentUsageBucket({
    this.turns = 0,
    this.steps = 0,
    this.toolCalls = 0,
    this.changedFiles = 0,
    this.input = 0,
    this.output = 0,
    this.cacheRead = 0,
    this.cacheWrite = 0,
    this.reasoning = 0,
    this.total = 0,
    this.exactTurns = 0,
    this.estimatedTurns = 0,
    this.decodingMs = 0,
    this.outputForSpeed = 0,
    this.durationMs = 0,
    this.cacheHitRate,
    this.tokensPerSec,
    this.cost = const {},
  });

  final int turns;
  final int steps;
  final int toolCalls;
  final int changedFiles;
  final int input;
  final int output;
  final int cacheRead;
  final int cacheWrite;
  final int reasoning;
  final int total;
  final int exactTurns;
  final int estimatedTurns;
  final int decodingMs;
  final int outputForSpeed;
  final int durationMs;
  final double? cacheHitRate;
  final double? tokensPerSec;
  final Map<String, double> cost;

  int get billedInput => input + cacheRead + cacheWrite;
  bool get isEmpty => turns == 0 && total == 0;

  factory AgentUsageBucket.fromJson(Object? raw) {
    final m = asMapOrEmpty(raw);
    final rawCost = asMapOrEmpty(m['cost']);
    final cost = <String, double>{};
    for (final entry in rawCost.entries) {
      final n = asNum(entry.value)?.toDouble();
      if (n != null && n > 0) cost[entry.key] = n;
    }
    return AgentUsageBucket(
      turns: asInt(m['turns']) ?? 0,
      steps: asInt(m['steps']) ?? 0,
      toolCalls: asInt(m['toolCalls']) ?? 0,
      changedFiles: asInt(m['changedFiles']) ?? 0,
      input: asInt(m['input']) ?? 0,
      output: asInt(m['output']) ?? 0,
      cacheRead: asInt(m['cacheRead']) ?? 0,
      cacheWrite: asInt(m['cacheWrite']) ?? 0,
      reasoning: asInt(m['reasoning']) ?? 0,
      total: asInt(m['total']) ?? 0,
      exactTurns: asInt(m['exactTurns']) ?? 0,
      estimatedTurns: asInt(m['estimatedTurns']) ?? 0,
      decodingMs: asInt(m['decodingMs']) ?? 0,
      outputForSpeed: asInt(m['outputForSpeed']) ?? 0,
      durationMs: asInt(m['durationMs']) ?? 0,
      cacheHitRate: asNum(m['cacheHitRate'])?.toDouble(),
      tokensPerSec: asNum(m['tokensPerSec'])?.toDouble(),
      cost: cost,
    );
  }
}

class AgentUsageGroupEntry {
  const AgentUsageGroupEntry({
    required this.key,
    required this.bucket,
    this.backendId,
    this.model,
  });

  final String key;
  final String? backendId;
  final String? model;
  final AgentUsageBucket bucket;

  factory AgentUsageGroupEntry.fromJson(Object? raw) {
    final m = asMapOrEmpty(raw);
    return AgentUsageGroupEntry(
      key: asString(m['key']) ?? '',
      backendId: asString(m['backendId']),
      model: asString(m['model']),
      bucket: AgentUsageBucket.fromJson(m),
    );
  }
}

class AgentUsageDayEntry {
  const AgentUsageDayEntry({required this.day, required this.bucket});

  final String day;
  final AgentUsageBucket bucket;

  factory AgentUsageDayEntry.fromJson(Object? raw) {
    final m = asMapOrEmpty(raw);
    return AgentUsageDayEntry(
      day: asString(m['day']) ?? '',
      bucket: AgentUsageBucket.fromJson(m),
    );
  }
}

class AgentUsageStatsSnapshot {
  const AgentUsageStatsSnapshot({
    this.updatedAt = 0,
    this.todayKey = '',
    this.today = const AgentUsageBucket(),
    this.last7d = const AgentUsageBucket(),
    this.allTime = const AgentUsageBucket(),
    this.byBackendToday = const [],
    this.byBackend7d = const [],
    this.byBackendAll = const [],
    this.byModel = const [],
    this.daily = const [],
  });

  final int updatedAt;
  final String todayKey;
  final AgentUsageBucket today;
  final AgentUsageBucket last7d;
  final AgentUsageBucket allTime;
  final List<AgentUsageGroupEntry> byBackendToday;
  final List<AgentUsageGroupEntry> byBackend7d;
  final List<AgentUsageGroupEntry> byBackendAll;
  final List<AgentUsageGroupEntry> byModel;
  final List<AgentUsageDayEntry> daily;

  factory AgentUsageStatsSnapshot.fromJson(Object? raw) {
    final m = asMapOrEmpty(raw);
    final byBackend = asMapOrEmpty(m['byBackend']);
    return AgentUsageStatsSnapshot(
      updatedAt: asInt(m['updatedAt']) ?? 0,
      todayKey: asString(m['todayKey']) ?? '',
      today: AgentUsageBucket.fromJson(m['today']),
      last7d: AgentUsageBucket.fromJson(m['last7d']),
      allTime: AgentUsageBucket.fromJson(m['allTime']),
      byBackendToday: asListOrEmpty(byBackend['today']).map(AgentUsageGroupEntry.fromJson).toList(growable: false),
      byBackend7d: asListOrEmpty(byBackend['last7d']).map(AgentUsageGroupEntry.fromJson).toList(growable: false),
      byBackendAll: asListOrEmpty(byBackend['allTime']).map(AgentUsageGroupEntry.fromJson).toList(growable: false),
      byModel: asListOrEmpty(m['byModel']).map(AgentUsageGroupEntry.fromJson).toList(growable: false),
      daily: asListOrEmpty(m['daily']).map(AgentUsageDayEntry.fromJson).toList(growable: false),
    );
  }
}

/// 统一多 Agent 官方余量额度模型别名（兼容既有 `AgyQuota*` 类型名）。
typedef AgentQuotaBucket = AgyQuotaBucket;
typedef AgentQuotaGroup = AgyQuotaGroup;
typedef AgentQuotaSnapshot = AgyQuotaSnapshot;

/// 官方余量额度中的单个周期桶（如 5 小时余量 / 每周余量 / 视频额度）。
class AgyQuotaBucket {
  const AgyQuotaBucket({
    required this.id,
    required this.name,
    this.description = '',
    this.window = '',
    this.remainingFraction,
    this.remainingAmount,
    this.limitAmount,
    this.unlimited = false,
    this.resetTime,
    this.remainsMs,
  });

  final String id;
  final String name;
  final String description;

  /// `5h` / `weekly` / `daily` / 原始窗口名。
  final String window;

  /// 剩余比例 `0.0..1.0`（与官方 `remaining_fraction` 一致）。
  final double? remainingFraction;
  final double? remainingAmount;
  final double? limitAmount;

  /// 当前周期是否不限量（如 MiniMax Token Plan `weekly_status == 3`）。
  final bool unlimited;
  final DateTime? resetTime;

  /// 服务端上报的剩余刷新毫秒数（与 `resetTime` 互为补充）。
  final int? remainsMs;

  factory AgyQuotaBucket.fromJson(Object? raw) {
    final m = asMapOrEmpty(raw);
    final rawReset = asString(m['resetTime'] ?? m['reset_time']);
    return AgyQuotaBucket(
      id: asString(m['id']) ?? '',
      name: asString(m['name']) ?? '',
      description: asString(m['description']) ?? '',
      window: asString(m['window']) ?? '',
      remainingFraction: asNum(m['remainingFraction'] ?? m['remaining_fraction'])?.toDouble(),
      remainingAmount: asNum(m['remainingAmount'] ?? m['remaining_amount'])?.toDouble(),
      limitAmount: asNum(m['limitAmount'] ?? m['limit_amount'])?.toDouble(),
      unlimited: m['unlimited'] == true,
      resetTime: rawReset == null ? null : DateTime.tryParse(rawReset)?.toLocal(),
      remainsMs: asInt(m['remainsMs'] ?? m['remains_ms']),
    );
  }
}

/// 官方余量额度返回的模型分组（如 Gemini Models / Claude and GPT models / MiniMax Token Plan）。
class AgyQuotaGroup {
  const AgyQuotaGroup({
    required this.name,
    this.description = '',
    this.buckets = const [],
  });

  final String name;
  final String description;
  final List<AgyQuotaBucket> buckets;

  factory AgyQuotaGroup.fromJson(Object? raw) {
    final m = asMapOrEmpty(raw);
    return AgyQuotaGroup(
      name: asString(m['name']) ?? '',
      description: asString(m['description']) ?? '',
      buckets: asListOrEmpty(m['buckets']).map(AgyQuotaBucket.fromJson).toList(growable: false),
    );
  }
}

/// 多 Agent 官方余量额度快照（Antigravity / MiniMax Code）。
class AgyQuotaSnapshot {
  const AgyQuotaSnapshot({
    required this.ok,
    required this.status,
    this.agent = 'acp:agy',
    this.source = '',
    this.fetchedAt = 0,
    this.cached = false,
    this.description = '',
    this.summaryText = '',
    this.groups = const [],
    this.error,
  });

  final bool ok;

  /// `ok` / `text` / `not-installed` / `not-signed-in` / `not-subscribed` / `api-key-mode` / `version-unsupported` / `unsupported` / `error`.
  final String status;
  final String agent;
  final String source;
  final int fetchedAt;
  final bool cached;
  final String description;
  final String summaryText;
  final List<AgyQuotaGroup> groups;
  final String? error;

  bool get hasBuckets => groups.any((g) => g.buckets.isNotEmpty);

  factory AgyQuotaSnapshot.fromJson(Object? raw) {
    final m = asMapOrEmpty(raw);
    return AgyQuotaSnapshot(
      ok: m['ok'] == true,
      status: asString(m['status']) ?? (m['ok'] == true ? 'ok' : 'error'),
      agent: asString(m['agent']) ?? 'acp:agy',
      source: asString(m['source']) ?? '',
      fetchedAt: asInt(m['fetchedAt']) ?? 0,
      cached: m['cached'] == true,
      description: asString(m['description']) ?? '',
      summaryText: asString(m['summaryText']) ?? '',
      groups: asListOrEmpty(m['groups']).map(AgyQuotaGroup.fromJson).toList(growable: false),
      error: asString(m['error']),
    );
  }
}
