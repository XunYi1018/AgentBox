/// AgentBox 统一生态管理客户端 API：
/// - 多 Agent 插件/扩展管理（兼容 Antigravity / MiniMax Code / DeepSeek Harness / Pi Agent）
/// - 统一 Skills 管理（含用户、内置与插件附带 Skills 的开启/关闭、惰性加载、新建/编辑/删除）
/// - 统一 MCP 服务器管理（含自定义、内置与插件附带 MCP 的启停、惰性加载、增删改与跨 Agent 同步）
library;

import 'carrier.dart';
import 'connection.dart';
import 'errors.dart';
import 'json.dart';
import 'session_api.dart';

const ecosystemApiPrefix = '/dsh-go/v1/ecosystem';

class EcosystemAgentTab {
  const EcosystemAgentTab({required this.id, required this.label, required this.kind});

  final String id;
  final String label;
  final String kind;

  factory EcosystemAgentTab.fromJson(Object? raw) {
    final map = asMapOrEmpty(raw);
    return EcosystemAgentTab(
      id: asString(map['id']) ?? 'acp:agy',
      label: asString(map['label']) ?? 'Antigravity',
      kind: asString(map['kind']) ?? 'agy-plugin',
    );
  }
}

class AgentPluginItem {
  const AgentPluginItem({
    required this.id,
    required this.name,
    required this.enabled,
    this.installed = true,
    this.packageName = '',
    this.version = '',
    this.description = '',
    this.author = '',
    this.source = '',
    this.kind = '',
    this.toggleable = true,
    this.removable = true,
    this.skillCount = 0,
    this.mcpCount = 0,
    this.appCount = 0,
  });

  final String id;
  final String name;
  final bool enabled;
  final bool installed;
  final String packageName;
  final String version;
  final String description;
  final String author;
  final String source;
  final String kind;
  final bool toggleable;
  final bool removable;
  final int skillCount;
  final int mcpCount;
  final int appCount;

  factory AgentPluginItem.fromJson(Object? raw) {
    final map = asMapOrEmpty(raw);
    return AgentPluginItem(
      id: asString(map['id']) ?? '',
      name: asString(map['name']) ?? asString(map['id']) ?? '',
      enabled: map['enabled'] == true,
      installed: map['installed'] != false,
      packageName: asString(map['packageName']) ?? '',
      version: asString(map['version']) ?? '',
      description: asString(map['description']) ?? '',
      author: asString(map['author']) ?? '',
      source: asString(map['source']) ?? '',
      kind: asString(map['kind']) ?? '',
      toggleable: map['toggleable'] != false,
      removable: map['removable'] != false,
      skillCount: (map['skillCount'] is num) ? (map['skillCount']! as num).toInt() : 0,
      mcpCount: (map['mcpCount'] is num) ? (map['mcpCount']! as num).toInt() : 0,
      appCount: (map['appCount'] is num) ? (map['appCount']! as num).toInt() : 0,
    );
  }
}

class AgentPluginsSnapshot {
  const AgentPluginsSnapshot({
    required this.agent,
    required this.agentLabel,
    required this.installed,
    required this.plugins,
    this.installHint = '',
    this.supportedAgents = const [],
    this.output = '',
  });

  final String agent;
  final String agentLabel;
  final bool installed;
  final List<AgentPluginItem> plugins;
  final String installHint;
  final List<EcosystemAgentTab> supportedAgents;
  final String output;

  factory AgentPluginsSnapshot.fromJson(Object? raw) {
    final map = asMapOrEmpty(raw);
    return AgentPluginsSnapshot(
      agent: asString(map['agent']) ?? 'acp:agy',
      agentLabel: asString(map['agentLabel']) ?? 'Antigravity',
      installed: map['installed'] == true,
      installHint: asString(map['installHint']) ?? '',
      output: asString(map['output']) ?? '',
      plugins: [for (final item in asListOrEmpty(map['plugins'])) AgentPluginItem.fromJson(item)],
      supportedAgents: [for (final item in asListOrEmpty(map['supportedAgents'])) EcosystemAgentTab.fromJson(item)],
    );
  }
}

class EcosystemSkillScope {
  const EcosystemSkillScope({required this.id, required this.label, required this.dir});

  final String id;
  final String label;
  final String dir;

  factory EcosystemSkillScope.fromJson(Object? raw) {
    final map = asMapOrEmpty(raw);
    return EcosystemSkillScope(
      id: asString(map['id']) ?? 'shared',
      label: asString(map['label']) ?? '全局共享',
      dir: asString(map['dir']) ?? '',
    );
  }
}

class EcosystemSkill {
  const EcosystemSkill({
    required this.id,
    required this.slug,
    required this.name,
    required this.description,
    required this.scope,
    required this.scopeLabel,
    required this.path,
    required this.enabled,
    required this.lazy,
    this.origin = 'user',
    this.originLabel = '用户',
    this.pluginId = '',
    this.editable = true,
    this.removable = true,
    this.toggleable = true,
    this.body = '',
    this.raw = '',
  });

  final String id;
  final String slug;
  final String name;
  final String description;
  final String scope;
  final String scopeLabel;
  final String path;
  final bool enabled;
  final bool lazy;
  final String origin; // 'user' | 'builtin' | 'plugin'
  final String originLabel;
  final String pluginId;
  final bool editable;
  final bool removable;
  final bool toggleable;
  final String body;
  final String raw;

  factory EcosystemSkill.fromJson(Object? raw) {
    final map = asMapOrEmpty(raw);
    return EcosystemSkill(
      id: asString(map['id']) ?? '',
      slug: asString(map['slug']) ?? '',
      name: asString(map['name']) ?? '',
      description: asString(map['description']) ?? '',
      scope: asString(map['scope']) ?? 'shared',
      scopeLabel: asString(map['scopeLabel']) ?? '',
      path: asString(map['path']) ?? '',
      enabled: map['enabled'] != false,
      lazy: map['lazy'] == true,
      origin: asString(map['origin']) ?? 'user',
      originLabel: asString(map['originLabel']) ?? '用户',
      pluginId: asString(map['pluginId']) ?? '',
      editable: map['editable'] != false,
      removable: map['removable'] != false,
      toggleable: map['toggleable'] != false,
      body: asString(map['body']) ?? '',
      raw: asString(map['raw']) ?? '',
    );
  }
}

class EcosystemSkillsSnapshot {
  const EcosystemSkillsSnapshot({required this.scopes, required this.skills});

  final List<EcosystemSkillScope> scopes;
  final List<EcosystemSkill> skills;

  factory EcosystemSkillsSnapshot.fromJson(Object? raw) {
    final map = asMapOrEmpty(raw);
    return EcosystemSkillsSnapshot(
      scopes: [for (final item in asListOrEmpty(map['scopes'])) EcosystemSkillScope.fromJson(item)],
      skills: [for (final item in asListOrEmpty(map['skills'])) EcosystemSkill.fromJson(item)],
    );
  }
}

class EcosystemMcpServer {
  const EcosystemMcpServer({
    required this.name,
    required this.transport,
    this.description = '',
    this.command = '',
    this.args = const [],
    this.url = '',
    this.headers = const {},
    this.env = const {},
    this.enabled = true,
    this.lazy = false,
    this.agents = const ['all'],
    this.origin = 'user',
    this.originLabel = '自定义',
    this.pluginId = '',
    this.toolsCount = 0,
    this.editable = true,
    this.removable = true,
    this.toggleable = true,
  });

  final String name;
  final String transport; // 'stdio' | 'http' | 'sse'
  final String description;
  final String command;
  final List<String> args;
  final String url;
  final Map<String, String> headers;
  final Map<String, String> env;
  final bool enabled;
  final bool lazy;
  final List<String> agents;
  final String origin; // 'user' | 'builtin' | 'plugin'
  final String originLabel;
  final String pluginId;
  final int toolsCount;
  final bool editable;
  final bool removable;
  final bool toggleable;

  factory EcosystemMcpServer.fromJson(Object? raw) {
    final map = asMapOrEmpty(raw);
    return EcosystemMcpServer(
      name: asString(map['name']) ?? '',
      transport: asString(map['transport']) ?? 'stdio',
      description: asString(map['description']) ?? '',
      command: asString(map['command']) ?? '',
      args: [for (final a in asListOrEmpty(map['args'])) a.toString()],
      url: asString(map['url']) ?? '',
      headers: {for (final e in asMapOrEmpty(map['headers']).entries) e.key: e.value.toString()},
      env: {for (final e in asMapOrEmpty(map['env']).entries) e.key: e.value.toString()},
      enabled: map['enabled'] != false,
      lazy: map['lazy'] == true,
      agents: [for (final a in asListOrEmpty(map['agents'])) a.toString()],
      origin: asString(map['origin']) ?? 'user',
      originLabel: asString(map['originLabel']) ?? '自定义',
      pluginId: asString(map['pluginId']) ?? '',
      toolsCount: (map['toolsCount'] is num) ? (map['toolsCount']! as num).toInt() : 0,
      editable: map['editable'] != false,
      removable: map['removable'] != false,
      toggleable: map['toggleable'] != false,
    );
  }

  Map<String, Object?> toJson({String? previousName}) => {
    'name': name,
    if (previousName != null && previousName != name) 'previousName': previousName,
    'transport': transport,
    'description': description,
    'command': command,
    'args': args,
    'url': url,
    'headers': headers,
    'env': env,
    'enabled': enabled,
    'lazy': lazy,
    'agents': agents.isEmpty ? const ['all'] : agents,
  };
}

class EcosystemMcpSnapshot {
  const EcosystemMcpSnapshot({required this.servers, this.synced = const []});

  final List<EcosystemMcpServer> servers;
  final List<String> synced;

  factory EcosystemMcpSnapshot.fromJson(Object? raw) {
    final map = asMapOrEmpty(raw);
    return EcosystemMcpSnapshot(
      servers: [for (final item in asListOrEmpty(map['servers'])) EcosystemMcpServer.fromJson(item)],
      synced: [for (final s in asListOrEmpty(map['synced'])) s.toString()],
    );
  }
}

extension EcosystemApi on DshClient {
  Future<DshConnection> _ecosystemConnection() async {
    if (await agentHost?.call() case final host?) return host;
    final carrier = this.carrier;
    if (carrier is DshHttpCarrier) return carrier.connection;
    throw const DshRemoteException('ecosystem/unsupported', '当前主机不支持统一生态管理接口');
  }

  Map<String, Object?> _decodeEcosystem(String path, DshHttpResponse res) {
    final decoded = tryDecodeJson(res.text);
    final map = asMapOrEmpty(decoded);
    if (res.statusCode < 200 || res.statusCode >= 300) {
      final err = asMapOrEmpty(map['error']);
      throw DshRemoteException(
        asString(err['code']) ?? 'ecosystem/http-${res.statusCode}',
        asString(err['message']) ?? '请求失败 ($path: HTTP ${res.statusCode})',
      );
    }
    return map;
  }

  // ── 多 Agent 插件/扩展 ──

  Future<AgentPluginsSnapshot> listAgentPlugins(String agent) async {
    final conn = await _ecosystemConnection();
    final res = await conn.postJson(
      '$ecosystemApiPrefix/plugins/list',
      {'agent': agent},
      timeout: const Duration(seconds: 65),
    );
    return AgentPluginsSnapshot.fromJson(_decodeEcosystem('/plugins/list', res));
  }

  Future<AgentPluginsSnapshot> toggleAgentPlugin({required String agent, required String id, required bool enabled}) async {
    final conn = await _ecosystemConnection();
    final res = await conn.postJson(
      '$ecosystemApiPrefix/plugins/toggle',
      {'agent': agent, 'id': id, 'enabled': enabled},
      timeout: const Duration(seconds: 70),
    );
    return AgentPluginsSnapshot.fromJson(_decodeEcosystem('/plugins/toggle', res));
  }

  Future<AgentPluginsSnapshot> installAgentPlugin({required String agent, required String spec}) async {
    final conn = await _ecosystemConnection();
    final res = await conn.postJson(
      '$ecosystemApiPrefix/plugins/install',
      {'agent': agent, 'spec': spec},
      timeout: const Duration(minutes: 4),
    );
    return AgentPluginsSnapshot.fromJson(_decodeEcosystem('/plugins/install', res));
  }

  Future<AgentPluginsSnapshot> removeAgentPlugin({required String agent, required String id}) async {
    final conn = await _ecosystemConnection();
    final res = await conn.postJson(
      '$ecosystemApiPrefix/plugins/remove',
      {'agent': agent, 'id': id},
      timeout: const Duration(seconds: 60),
    );
    return AgentPluginsSnapshot.fromJson(_decodeEcosystem('/plugins/remove', res));
  }

  // ── Skills 管理 ──

  Future<EcosystemSkillsSnapshot> listEcosystemSkills({String scope = 'all'}) async {
    final conn = await _ecosystemConnection();
    final res = await conn.postJson(
      '$ecosystemApiPrefix/skills/list',
      {'scope': scope},
      timeout: const Duration(seconds: 45),
    );
    return EcosystemSkillsSnapshot.fromJson(_decodeEcosystem('/skills/list', res));
  }

  Future<EcosystemSkillsSnapshot> toggleEcosystemSkill({
    required String scope,
    required String slug,
    required bool enabled,
    String origin = 'user',
    String pluginId = '',
  }) async {
    final conn = await _ecosystemConnection();
    final res = await conn.postJson(
      '$ecosystemApiPrefix/skills/toggle',
      {'scope': scope, 'slug': slug, 'enabled': enabled, 'origin': origin, 'pluginId': pluginId},
      timeout: const Duration(seconds: 30),
    );
    return EcosystemSkillsSnapshot.fromJson(_decodeEcosystem('/skills/toggle', res));
  }

  Future<EcosystemSkillsSnapshot> setEcosystemSkillLazy({
    required String scope,
    required String slug,
    required bool lazy,
    String origin = 'user',
  }) async {
    final conn = await _ecosystemConnection();
    final res = await conn.postJson(
      '$ecosystemApiPrefix/skills/lazy',
      {'scope': scope, 'slug': slug, 'lazy': lazy, 'origin': origin},
      timeout: const Duration(seconds: 20),
    );
    return EcosystemSkillsSnapshot.fromJson(_decodeEcosystem('/skills/lazy', res));
  }

  Future<EcosystemSkillsSnapshot> saveEcosystemSkill({
    required String scope,
    required String slug,
    required String name,
    required String description,
    required String content,
    bool enabled = true,
    bool lazy = true,
    String origin = 'user',
  }) async {
    final conn = await _ecosystemConnection();
    final res = await conn.postJson(
      '$ecosystemApiPrefix/skills/save',
      {
        'scope': scope,
        'slug': slug,
        'name': name,
        'description': description,
        'content': content,
        'enabled': enabled,
        'lazy': lazy,
        'origin': origin,
      },
      timeout: const Duration(seconds: 25),
    );
    return EcosystemSkillsSnapshot.fromJson(_decodeEcosystem('/skills/save', res));
  }

  Future<EcosystemSkillsSnapshot> deleteEcosystemSkill({
    required String scope,
    required String slug,
    String origin = 'user',
  }) async {
    final conn = await _ecosystemConnection();
    final res = await conn.postJson(
      '$ecosystemApiPrefix/skills/delete',
      {'scope': scope, 'slug': slug, 'origin': origin},
      timeout: const Duration(seconds: 20),
    );
    return EcosystemSkillsSnapshot.fromJson(_decodeEcosystem('/skills/delete', res));
  }

  // ── MCP 管理 ──

  Future<EcosystemMcpSnapshot> listEcosystemMcp() async {
    final conn = await _ecosystemConnection();
    final res = await conn.get('$ecosystemApiPrefix/mcp', timeout: const Duration(seconds: 45));
    return EcosystemMcpSnapshot.fromJson(_decodeEcosystem('/mcp', res));
  }

  Future<EcosystemMcpSnapshot> saveEcosystemMcp(EcosystemMcpServer server, {String? previousName}) async {
    final conn = await _ecosystemConnection();
    final res = await conn.postJson(
      '$ecosystemApiPrefix/mcp/save',
      server.toJson(previousName: previousName),
      timeout: const Duration(seconds: 25),
    );
    return EcosystemMcpSnapshot.fromJson(_decodeEcosystem('/mcp/save', res));
  }

  Future<EcosystemMcpSnapshot> toggleEcosystemMcp({
    required String name,
    required bool enabled,
    String origin = 'user',
    String pluginId = '',
    List<String> agents = const ['all'],
  }) async {
    final conn = await _ecosystemConnection();
    final res = await conn.postJson(
      '$ecosystemApiPrefix/mcp/toggle',
      {'name': name, 'enabled': enabled, 'origin': origin, 'pluginId': pluginId, 'agents': agents},
      timeout: const Duration(seconds: 30),
    );
    return EcosystemMcpSnapshot.fromJson(_decodeEcosystem('/mcp/toggle', res));
  }

  Future<EcosystemMcpSnapshot> setEcosystemMcpLazy({
    required String name,
    required bool lazy,
    String origin = 'user',
  }) async {
    final conn = await _ecosystemConnection();
    final res = await conn.postJson(
      '$ecosystemApiPrefix/mcp/lazy',
      {'name': name, 'lazy': lazy, 'origin': origin},
      timeout: const Duration(seconds: 20),
    );
    return EcosystemMcpSnapshot.fromJson(_decodeEcosystem('/mcp/lazy', res));
  }

  Future<EcosystemMcpSnapshot> deleteEcosystemMcp(String name) async {
    final conn = await _ecosystemConnection();
    final res = await conn.postJson(
      '$ecosystemApiPrefix/mcp/delete',
      {'name': name},
      timeout: const Duration(seconds: 20),
    );
    return EcosystemMcpSnapshot.fromJson(_decodeEcosystem('/mcp/delete', res));
  }

  Future<EcosystemMcpSnapshot> syncEcosystemMcp() async {
    final conn = await _ecosystemConnection();
    final res = await conn.postJson('$ecosystemApiPrefix/mcp/sync', const {}, timeout: const Duration(seconds: 20));
    return EcosystemMcpSnapshot.fromJson(_decodeEcosystem('/mcp/sync', res));
  }
}
