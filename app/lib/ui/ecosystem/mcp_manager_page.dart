import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../feel/feel.dart';
import '../../state/agent_backend_state.dart';
import '../common/app_dialog.dart';
import '../common/empty_view.dart';
import '../shell/page_frame.dart';
import '../theme/app_icons.dart';
import '../theme/theme.dart';

/// 统一 MCP 服务器管理页：
/// 汇聚全部 Agent（Antigravity / MiniMax Code / DSH / Pi / Claude / Codex）的
/// 自定义 MCP + AgentBox 内置 MCP（phone / peers）+ 官方插件附带 MCP：
/// - 自由新增/编辑/删除自定义 MCP，自动同步到各 Agent 原生配置
/// - 独立开关启停、独立控制「惰性加载 (Lazy) / 即时加载 (Eager)」
class McpManagerPage extends ConsumerStatefulWidget {
  const McpManagerPage({super.key});

  static Route<void> route() => MaterialPageRoute<void>(builder: (_) => const McpManagerPage());

  @override
  ConsumerState<McpManagerPage> createState() => _McpManagerPageState();
}

class _McpManagerPageState extends ConsumerState<McpManagerPage> {
  String _agentFilter = 'all'; // all | acp:agy | acp:mcode | acp:dsh | acp:pi | claude | codex
  String _originFilter = 'all'; // all | user | builtin | plugin
  final _searchCtrl = TextEditingController();
  String _query = '';
  EcosystemMcpSnapshot? _snapshot;
  Map<String, McpHealthEntry> _health = const {};
  bool _loading = true;
  bool _busy = false;
  bool _checkingHealth = false;
  String? _error;

  static const _agentOptions = [
    ('all', '全部 Agent'),
    ('acp:agy', 'Antigravity'),
    ('acp:mcode', 'MiniMax Code'),
    ('acp:dsh', 'DSH'),
    ('acp:pi', 'Pi Agent'),
    ('claude', 'Claude'),
    ('codex', 'Codex'),
  ];

  static const _agentFilterTabs = [
    ('all', '全部'),
    ('acp:agy', 'Antigravity'),
    ('acp:mcode', 'MiniMax Code'),
    ('acp:dsh', 'DSH'),
    ('acp:pi', 'Pi Agent'),
  ];

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final conn = ref.read(agentBackendsConnectionProvider);
    if (conn == null) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = '当前未连接到容器或远程主机';
        });
      }
      return;
    }
    if (mounted) {
      setState(() {
        _loading = _snapshot == null;
        _error = null;
      });
    }
    try {
      final snap = await conn.client.listEcosystemMcp();
      if (mounted) {
        setState(() {
          _snapshot = snap;
          _loading = false;
        });
      }
    } on Object catch (err) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = '$err';
        });
      }
    }
  }

  Future<void> _toggleEnabled(EcosystemMcpServer server, bool enabled) async {
    final conn = ref.read(agentBackendsConnectionProvider);
    if (conn == null || _busy) return;
    setState(() => _busy = true);
    try {
      final snap = await conn.client.toggleEcosystemMcp(
        name: server.name,
        enabled: enabled,
        origin: server.origin,
        pluginId: server.pluginId,
        agents: server.agents,
      );
      if (mounted) {
        setState(() => _snapshot = snap);
        if (server.origin == 'plugin' && server.pluginId.isNotEmpty) {
          ScaffoldMessenger.maybeOf(context)?.showSnackBar(
            SnackBar(content: Text('已同步${enabled ? '启用' : '停用'}所属插件 ${server.pluginId}')),
          );
        }
      }
    } on Object catch (err) {
      if (mounted) ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text('操作失败：$err')));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _toggleLazy(EcosystemMcpServer server, bool lazy) async {
    final conn = ref.read(agentBackendsConnectionProvider);
    if (conn == null || _busy || server.origin == 'plugin') return;
    setState(() => _busy = true);
    try {
      final snap = await conn.client.setEcosystemMcpLazy(
        name: server.name,
        lazy: lazy,
        origin: server.origin,
      );
      if (mounted) setState(() => _snapshot = snap);
    } on Object catch (err) {
      if (mounted) ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text('切换惰性加载失败：$err')));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _syncAll() async {
    final conn = ref.read(agentBackendsConnectionProvider);
    if (conn == null || _busy) return;
    setState(() => _busy = true);
    try {
      final snap = await conn.client.syncEcosystemMcp();
      if (mounted) {
        setState(() => _snapshot = snap);
        final targets = snap.synced.isEmpty ? '已保存至统一注册表' : '已同步至 ${snap.synced.join(" / ")}';
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(targets)));
      }
    } on Object catch (err) {
      if (mounted) ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text('同步失败：$err')));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _checkHealth({String name = ''}) async {
    final conn = ref.read(agentBackendsConnectionProvider);
    if (conn == null || _checkingHealth) return;
    setState(() => _checkingHealth = true);
    try {
      final report = await conn.client.checkMcpHealth(name: name);
      if (!mounted) return;
      Feel.finished();
      setState(() {
        _health = name.isEmpty ? report.results : {..._health, ...report.results};
      });
      final okCount = report.results.values.where((r) => r.ok).length;
      final failCount = report.results.length - okCount;
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(
          content: Text(
            name.isEmpty
                ? 'MCP 体检完成：$okCount 个正常${failCount > 0 ? "，$failCount 个异常" : ""}'
                : (report.results[name]?.ok == true
                    ? '$name 连通正常（${report.results[name]!.statusText}）'
                    : '$name 探测异常：${report.results[name]?.error ?? "不可达"}'),
          ),
        ),
      );
    } on Object catch (err) {
      if (mounted) ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text('健康体检失败：$err')));
    } finally {
      if (mounted) setState(() => _checkingHealth = false);
    }
  }

  Future<void> _delete(EcosystemMcpServer server) async {
    final conn = ref.read(agentBackendsConnectionProvider);
    if (conn == null || _busy || !server.removable) return;
    final ok = await showAppDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: const Text('删除 MCP 服务器'),
        content: Text('确认删除「${server.name}」并同步从各 Agent 配置中移除吗？'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog, false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(dialog, true), child: const Text('删除')),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() => _busy = true);
    try {
      final snap = await conn.client.deleteEcosystemMcp(server.name);
      if (mounted) {
        setState(() => _snapshot = snap);
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text('已删除 ${server.name}')));
      }
    } on Object catch (err) {
      if (mounted) ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text('删除失败：$err')));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  static Map<String, String> _parseKvLines(String text, {required String sep}) {
    final out = <String, String>{};
    for (final raw in text.split('\n')) {
      final line = raw.trim();
      if (line.isEmpty || line.startsWith('#')) continue;
      final idx = line.indexOf(sep);
      if (idx <= 0) continue;
      final k = line.substring(0, idx).trim();
      final v = line.substring(idx + sep.length).trim();
      if (k.isNotEmpty) out[k] = v;
    }
    return out;
  }

  static String _formatArgs(List<String> args) {
    if (args.isEmpty) return '';
    if (args.any((a) => a.contains('\n'))) return args.join('\n');
    return args.map((a) {
      if (a.isEmpty) return '""';
      if (!RegExp(r'''[\s"'\\]''').hasMatch(a)) return a;
      final escaped = a.replaceAll(r'\', r'\\').replaceAll('"', r'\"');
      return '"$escaped"';
    }).join(' ');
  }

  static List<String> _parseArgs(String raw) {
    if (raw.trim().isEmpty) return const [];
    if (raw.contains('\n')) {
      return [
        for (final line in raw.split('\n'))
          if (line.trim().isNotEmpty) line.trim(),
      ];
    }
    final out = <String>[];
    final buf = StringBuffer();
    String? quote;
    var escaping = false;
    var hasToken = false;
    for (var i = 0; i < raw.length; i++) {
      final ch = raw[i];
      if (escaping) {
        buf.write(ch);
        escaping = false;
        hasToken = true;
        continue;
      }
      if (ch == r'\' && quote != "'") {
        escaping = true;
        hasToken = true;
        continue;
      }
      if (quote != null) {
        if (ch == quote) {
          quote = null;
        } else {
          buf.write(ch);
        }
        continue;
      }
      if (ch == '"' || ch == "'") {
        quote = ch;
        hasToken = true;
        continue;
      }
      if (ch == ' ' || ch == '\t') {
        if (hasToken) {
          out.add(buf.toString());
          buf.clear();
          hasToken = false;
        }
        continue;
      }
      buf.write(ch);
      hasToken = true;
    }
    if (hasToken) out.add(buf.toString());
    return out;
  }

  Future<void> _openEditor({EcosystemMcpServer? existing}) async {
    final conn = ref.read(agentBackendsConnectionProvider);
    if (conn == null || _busy) return;
    if (existing != null && !existing.editable) return;
    final entry = await showAppDialog<EcosystemMcpServer>(
      context: context,
      builder: (_) => _McpEditorDialog(
        existing: existing,
        initialAgentFilter: _agentFilter,
      ),
    );
    if (entry == null || !mounted) return;
    setState(() => _busy = true);
    try {
      final snap = await conn.client.saveEcosystemMcp(entry, previousName: existing?.name);
      if (mounted) {
        setState(() => _snapshot = snap);
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text('已保存 ${entry.name} 并同步配置')));
      }
    } on Object catch (err) {
      if (mounted) ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text('保存失败：$err')));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  String _agentsLabel(List<String> agents) {
    if (agents.isEmpty || agents.contains('all')) return '全部 Agent';
    return agents
        .map((id) => _agentOptions.where((e) => e.$1 == id).firstOrNull?.$2 ?? id)
        .join(' / ');
  }

  bool _matchesAgent(EcosystemMcpServer s, String agentId) {
    if (agentId == 'all') return true;
    return s.agents.isEmpty || s.agents.contains('all') || s.agents.contains(agentId);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = DshColors.of(context);
    final allServers = _snapshot?.servers ?? const <EcosystemMcpServer>[];
    final agentServers = [for (final s in allServers) if (_matchesAgent(s, _agentFilter)) s];
    final q = _query.trim().toLowerCase();
    final servers = [
      for (final s in agentServers)
        if ((_originFilter == 'all' || s.origin == _originFilter) &&
            (q.isEmpty ||
                s.name.toLowerCase().contains(q) ||
                s.description.toLowerCase().contains(q) ||
                s.originLabel.toLowerCase().contains(q) ||
                s.url.toLowerCase().contains(q) ||
                s.command.toLowerCase().contains(q)))
          s,
    ];

    int countAgent(String id) => allServers.where((s) => _matchesAgent(s, id)).length;
    int countOrigin(String origin) =>
        origin == 'all' ? agentServers.length : agentServers.where((s) => s.origin == origin).length;

    final agentTabs = [
      ..._agentFilterTabs,
      if (allServers.any((s) => s.agents.contains('claude'))) ('claude', 'Claude'),
      if (allServers.any((s) => s.agents.contains('codex'))) ('codex', 'Codex'),
    ];
    final currentAgentLabel = agentTabs.where((e) => e.$1 == _agentFilter).firstOrNull?.$2 ?? '全部';

    return AppPage(
      title: 'MCP 服务器',
      subtitle: Text(
        _snapshot == null
            ? '统一管理 Antigravity / MiniMax Code / DSH / Pi 的全部 MCP 服务'
            : _agentFilter == 'all'
                ? '共 ${allServers.length} 个 · 已启用 ${allServers.where((s) => s.enabled).length} 个 · 内置/插件 ${allServers.where((s) => s.origin != 'user').length} 个'
                : '$currentAgentLabel 共 ${agentServers.length} 个 · 已启用 ${agentServers.where((s) => s.enabled).length} 个 · 惰性 ${agentServers.where((s) => s.lazy).length} 个',
      ),
      actions: [
        GlassIconButton(
          key: const ValueKey('mcp-health'),
          icon: AppIcons.diagnostics,
          tooltip: '一键健康体检（延迟与工具数）',
          onPressed: _busy || _checkingHealth ? null : () => unawaited(_checkHealth()),
        ),
        GlassIconButton(
          key: const ValueKey('mcp-sync'),
          icon: AppIcons.swap,
          tooltip: '同步到所有已安装 Agent',
          onPressed: _busy ? null : () => unawaited(_syncAll()),
        ),
        GlassIconButton(
          key: const ValueKey('mcp-add'),
          icon: AppIcons.add,
          tooltip: '添加 MCP 服务器',
          onPressed: _busy ? null : () => unawaited(_openEditor()),
        ),
        GlassIconButton(
          key: const ValueKey('mcp-refresh'),
          icon: AppIcons.refresh,
          tooltip: '刷新',
          onPressed: _loading || _busy ? null : () => unawaited(_load()),
        ),
      ],
      slivers: [
        if (_snapshot != null) ...[
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: TextField(
                controller: _searchCtrl,
                onChanged: (v) => setState(() => _query = v),
                decoration: InputDecoration(
                  isDense: true,
                  prefixIcon: const Icon(AppIcons.search, size: 18),
                  suffixIcon: _query.isEmpty
                      ? null
                      : IconButton(
                          icon: const Icon(AppIcons.close, size: 16),
                          onPressed: () {
                            _searchCtrl.clear();
                            setState(() => _query = '');
                          },
                        ),
                  hintText: '搜索 MCP 名称、描述、地址或插件来源…',
                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(14)),
                ),
              ),
            ),
          ),
          SliverToBoxAdapter(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
              child: Row(
                children: [
                  for (final (id, label) in agentTabs)
                    Padding(
                      padding: const EdgeInsets.only(right: 8),
                      child: ChoiceChip(
                        key: ValueKey('mcp-agent-$id'),
                        label: Text('$label (${countAgent(id)})'),
                        selected: _agentFilter == id,
                        onSelected: (_) {
                          Feel.tick();
                          setState(() => _agentFilter = id);
                        },
                      ),
                    ),
                ],
              ),
            ),
          ),
          SliverToBoxAdapter(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
              child: Row(
                children: [
                  for (final (id, label) in const [
                    ('all', '全部来源'),
                    ('user', '自定义'),
                    ('builtin', '内置'),
                    ('plugin', '插件附带'),
                  ])
                    Padding(
                      padding: const EdgeInsets.only(right: 8),
                      child: FilterChip(
                        key: ValueKey('mcp-origin-$id'),
                        visualDensity: VisualDensity.compact,
                        label: Text('$label (${countOrigin(id)})'),
                        selected: _originFilter == id,
                        onSelected: (_) {
                          Feel.tick();
                          setState(() => _originFilter = id);
                        },
                      ),
                    ),
                ],
              ),
            ),
          ),
        ],
        if (_busy || _checkingHealth)
          const SliverToBoxAdapter(
            child: Padding(
              padding: EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: LinearProgressIndicator(minHeight: 2),
            ),
          ),
        if (_loading)
          const SliverFillRemaining(hasScrollBody: false, child: Center(child: CircularProgressIndicator()))
        else if (_error != null)
          SliverFillRemaining(
            hasScrollBody: false,
            child: EmptyView(
              icon: AppIcons.error,
              title: '读取 MCP 列表失败',
              message: _error!,
              actionLabel: '重试',
              onAction: () => unawaited(_load()),
            ),
          )
        else if (servers.isEmpty)
          SliverFillRemaining(
            hasScrollBody: false,
            child: EmptyView(
              icon: AppIcons.plugin,
              title: '当前分类暂无 MCP 服务器',
              message: '支持 HTTP / SSE 远程端点与 Stdio 本地命令，保存后自动同步到 Antigravity、MiniMax Code、DSH、Pi 与 Claude。',
              actionLabel: '添加 MCP 服务器',
              onAction: () => unawaited(_openEditor()),
            ),
          )
        else
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 28),
            sliver: SliverList.separated(
              itemCount: servers.length,
              separatorBuilder: (_, _) => const SizedBox(height: 10),
              itemBuilder: (context, index) {
                final server = servers[index];
                final endpoint = server.transport == 'stdio'
                    ? '${server.command} ${server.args.join(" ")}'.trim()
                    : server.url;
                return Card(
                  key: ValueKey('mcp-card-${server.name}'),
                  elevation: 0,
                  margin: EdgeInsets.zero,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(16),
                    side: BorderSide(color: theme.colorScheme.outlineVariant),
                  ),
                  child: InkWell(
                    borderRadius: BorderRadius.circular(16),
                    onTap: _busy || !server.editable ? null : () => unawaited(_openEditor(existing: server)),
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(16, 12, 12, 12),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Expanded(
                                child: Text(
                                  server.name,
                                  style: theme.textTheme.titleSmall?.copyWith(
                                    fontWeight: FontWeight.w600,
                                    color: server.enabled ? null : colors.textTertiary,
                                  ),
                                ),
                              ),
                              Switch.adaptive(
                                value: server.enabled,
                                onChanged: _busy || !server.toggleable
                                    ? null
                                    : (v) => unawaited(_toggleEnabled(server, v)),
                              ),
                            ],
                          ),
                          if (server.description.isNotEmpty) ...[
                            const SizedBox(height: 2),
                            Text(
                              server.description,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                            ),
                          ],
                          if (endpoint.isNotEmpty) ...[
                            const SizedBox(height: 4),
                            Text(
                              endpoint,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: AppType.monoLabel(color: colors.textTertiary).copyWith(fontSize: 11.5),
                            ),
                          ],
                          const SizedBox(height: 10),
                          Wrap(
                            spacing: 8,
                            runSpacing: 6,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              _McpChip(label: server.originLabel, accent: server.origin != 'user'),
                              _McpChip(label: server.transport.toUpperCase()),
                              _McpChip(label: _agentsLabel(server.agents)),
                              if (server.toolsCount > 0) _McpChip(label: '${server.toolsCount} 工具'),
                              if (_health[server.name] case final h?)
                                _McpChip(
                                  label: h.ok ? h.statusText : '${h.statusText}${h.error.isNotEmpty ? " · ${h.error}" : ""}',
                                  accent: h.ok,
                                  danger: !h.ok,
                                ),
                              if (server.origin != 'plugin')
                                TextButton.icon(
                                  style: TextButton.styleFrom(
                                    visualDensity: VisualDensity.compact,
                                    padding: const EdgeInsets.symmetric(horizontal: 8),
                                  ),
                                  onPressed: _checkingHealth ? null : () => unawaited(_checkHealth(name: server.name)),
                                  icon: const Icon(AppIcons.diagnostics, size: 15),
                                  label: const Text('测活'),
                                ),
                              if (server.origin != 'plugin')
                                FilterChip(
                                  visualDensity: VisualDensity.compact,
                                  label: Text(server.lazy ? '惰性加载 (Lazy)' : '即时加载 (Eager)'),
                                  selected: server.lazy,
                                  onSelected: _busy ? null : (v) => unawaited(_toggleLazy(server, v)),
                                ),
                              if (server.editable)
                                TextButton.icon(
                                  style: TextButton.styleFrom(
                                    visualDensity: VisualDensity.compact,
                                    padding: const EdgeInsets.symmetric(horizontal: 8),
                                  ),
                                  onPressed: _busy ? null : () => unawaited(_openEditor(existing: server)),
                                  icon: const Icon(AppIcons.edit, size: 15),
                                  label: const Text('编辑'),
                                ),
                              if (server.removable)
                                TextButton.icon(
                                  style: TextButton.styleFrom(
                                    visualDensity: VisualDensity.compact,
                                    padding: const EdgeInsets.symmetric(horizontal: 8),
                                    foregroundColor: colors.danger,
                                  ),
                                  onPressed: _busy ? null : () => unawaited(_delete(server)),
                                  icon: const Icon(AppIcons.delete, size: 15),
                                  label: const Text('删除'),
                                ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
      ],
    );
  }
}

class _McpChip extends StatelessWidget {
  const _McpChip({required this.label, this.accent = false, this.danger = false});

  final String label;
  final bool accent;
  final bool danger;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final colors = DshColors.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: danger
            ? colors.danger.withValues(alpha: 0.14)
            : (accent ? scheme.primaryContainer : scheme.surfaceContainerHighest),
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        label,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: Theme.of(context).textTheme.labelSmall?.copyWith(
          color: danger ? colors.danger : (accent ? scheme.onPrimaryContainer : null),
        ),
      ),
    );
  }
}

class _McpEditorDialog extends StatefulWidget {
  const _McpEditorDialog({
    required this.existing,
    required this.initialAgentFilter,
  });

  final EcosystemMcpServer? existing;
  final String initialAgentFilter;

  @override
  State<_McpEditorDialog> createState() => _McpEditorDialogState();
}

class _McpEditorDialogState extends State<_McpEditorDialog> {
  late String _transport;
  late bool _enabled;
  late bool _lazy;
  late final Set<String> _selectedAgents;
  bool _obscureHeaders = true;
  bool _obscureEnv = true;
  String? _validationError;

  late final TextEditingController _nameCtrl;
  late final TextEditingController _descCtrl;
  late final TextEditingController _urlCtrl;
  late final TextEditingController _cmdCtrl;
  late final TextEditingController _argsCtrl;
  late final TextEditingController _headersCtrl;
  late final TextEditingController _envCtrl;

  @override
  void initState() {
    super.initState();
    final existing = widget.existing;
    _transport = existing?.transport ?? 'http';
    _enabled = existing?.enabled ?? true;
    _lazy = existing?.lazy ?? true;
    _selectedAgents = <String>{
      ...(existing?.agents.isNotEmpty == true
          ? existing!.agents
          : (widget.initialAgentFilter != 'all' ? [widget.initialAgentFilter] : const ['all'])),
    };
    _nameCtrl = TextEditingController(text: existing?.name ?? '');
    _descCtrl = TextEditingController(text: existing?.description ?? '');
    _urlCtrl = TextEditingController(text: existing?.url ?? '');
    _cmdCtrl = TextEditingController(text: existing?.command ?? '');
    _argsCtrl = TextEditingController(text: _McpManagerPageState._formatArgs(existing?.args ?? const []));
    _headersCtrl = TextEditingController(
      text: (existing?.headers ?? const {}).entries.map((e) => '${e.key}: ${e.value}').join('\n'),
    );
    _envCtrl = TextEditingController(
      text: (existing?.env ?? const {}).entries.map((e) => '${e.key}=${e.value}').join('\n'),
    );
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    _descCtrl.dispose();
    _urlCtrl.dispose();
    _cmdCtrl.dispose();
    _argsCtrl.dispose();
    _headersCtrl.dispose();
    _envCtrl.dispose();
    super.dispose();
  }

  void _submit() {
    final name = _nameCtrl.text.trim();
    if (name.isEmpty) {
      setState(() => _validationError = '请输入 MCP 名称');
      return;
    }
    if (_transport == 'stdio') {
      if (_cmdCtrl.text.trim().isEmpty) {
        setState(() => _validationError = '请输入启动命令 (command)');
        return;
      }
    } else {
      final rawUrl = _urlCtrl.text.trim();
      final parsed = Uri.tryParse(rawUrl);
      if (parsed == null || (parsed.scheme != 'http' && parsed.scheme != 'https') || parsed.host.isEmpty) {
        setState(() => _validationError = '请输入有效的 http:// 或 https:// 服务端 URL');
        return;
      }
    }
    final entry = EcosystemMcpServer(
      name: name,
      description: _descCtrl.text.trim(),
      transport: _transport,
      command: _cmdCtrl.text.trim(),
      args: _McpManagerPageState._parseArgs(_argsCtrl.text),
      url: _urlCtrl.text.trim(),
      headers: _McpManagerPageState._parseKvLines(_headersCtrl.text, sep: ':'),
      env: _McpManagerPageState._parseKvLines(_envCtrl.text, sep: '='),
      enabled: _enabled,
      lazy: _lazy,
      agents: _selectedAgents.toList(),
    );
    Navigator.pop<EcosystemMcpServer>(context, entry);
  }

  @override
  Widget build(BuildContext context) {
    final colors = DshColors.of(context);
    return AlertDialog(
      title: Text(widget.existing == null ? '添加 MCP 服务器' : '编辑 MCP 服务器'),
      scrollable: true,
      content: SizedBox(
        width: 480,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TextField(
              controller: _nameCtrl,
              decoration: const InputDecoration(
                labelText: '名称（英文标识）',
                hintText: '例如 cloud-memory',
                border: OutlineInputBorder(),
              ),
              onChanged: (_) {
                if (_validationError != null) setState(() => _validationError = null);
              },
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _descCtrl,
              decoration: const InputDecoration(
                labelText: '用途说明（可选）',
                hintText: '展示给 Agent 的服务简介',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 12),
            DropdownButtonFormField<String>(
              initialValue: _transport,
              decoration: const InputDecoration(labelText: '传输协议', border: OutlineInputBorder()),
              items: const [
                DropdownMenuItem(value: 'http', child: Text('Streamable HTTP')),
                DropdownMenuItem(value: 'sse', child: Text('SSE (Server-Sent Events)')),
                DropdownMenuItem(value: 'stdio', child: Text('Stdio 本地命令行')),
              ],
              onChanged: (v) => setState(() {
                _transport = v ?? 'http';
                _validationError = null;
              }),
            ),
            const SizedBox(height: 12),
            if (_transport == 'stdio') ...[
              TextField(
                controller: _cmdCtrl,
                decoration: const InputDecoration(
                  labelText: '启动命令 (command)',
                  hintText: '例如 node / npx / python3',
                  border: OutlineInputBorder(),
                ),
                onChanged: (_) {
                  if (_validationError != null) setState(() => _validationError = null);
                },
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _argsCtrl,
                minLines: 1,
                maxLines: 4,
                autocorrect: false,
                enableSuggestions: false,
                decoration: const InputDecoration(
                  labelText: '命令参数（支持引号或每行一个参数）',
                  hintText: '例如 -y @modelcontextprotocol/server-filesystem "/my dir"',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _envCtrl,
                obscureText: _obscureEnv,
                minLines: _obscureEnv ? 1 : 2,
                maxLines: _obscureEnv ? 1 : 5,
                autocorrect: false,
                enableSuggestions: false,
                enableIMEPersonalizedLearning: false,
                decoration: InputDecoration(
                  labelText: '环境变量（每行 KEY=VALUE）',
                  border: const OutlineInputBorder(),
                  suffixIcon: IconButton(
                    tooltip: _obscureEnv ? '显示环境变量' : '隐藏环境变量',
                    icon: Icon(_obscureEnv ? AppIcons.showSecret : AppIcons.hideSecret, size: 18),
                    onPressed: () => setState(() => _obscureEnv = !_obscureEnv),
                  ),
                ),
              ),
            ] else ...[
              TextField(
                controller: _urlCtrl,
                autocorrect: false,
                enableSuggestions: false,
                keyboardType: TextInputType.url,
                decoration: const InputDecoration(
                  labelText: '服务端 URL',
                  hintText: '例如 https://example.com/mcp',
                  border: OutlineInputBorder(),
                ),
                onChanged: (_) {
                  if (_validationError != null) setState(() => _validationError = null);
                },
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _headersCtrl,
                obscureText: _obscureHeaders,
                minLines: _obscureHeaders ? 1 : 2,
                maxLines: _obscureHeaders ? 1 : 5,
                autocorrect: false,
                enableSuggestions: false,
                enableIMEPersonalizedLearning: false,
                decoration: InputDecoration(
                  labelText: '请求头（每行 Key: Value）',
                  hintText: '例如 Authorization: Bearer xxx',
                  border: const OutlineInputBorder(),
                  suffixIcon: IconButton(
                    tooltip: _obscureHeaders ? '显示请求头' : '隐藏请求头',
                    icon: Icon(_obscureHeaders ? AppIcons.showSecret : AppIcons.hideSecret, size: 18),
                    onPressed: () => setState(() => _obscureHeaders = !_obscureHeaders),
                  ),
                ),
              ),
            ],
            if (_validationError != null) ...[
              const SizedBox(height: 8),
              Text(_validationError!, style: TextStyle(color: colors.danger, fontSize: 12)),
            ],
            const SizedBox(height: 12),
            const Text('适用 Agent', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w500)),
            const SizedBox(height: 6),
            Wrap(
              spacing: 6,
              runSpacing: 4,
              children: [
                for (final (id, label) in _McpManagerPageState._agentOptions)
                  FilterChip(
                    visualDensity: VisualDensity.compact,
                    label: Text(label),
                    selected: _selectedAgents.contains(id),
                    onSelected: (checked) => setState(() {
                      if (id == 'all') {
                        _selectedAgents
                          ..clear()
                          ..add('all');
                      } else {
                        _selectedAgents.remove('all');
                        if (checked) {
                          _selectedAgents.add(id);
                        } else {
                          _selectedAgents.remove(id);
                          if (_selectedAgents.isEmpty) _selectedAgents.add('all');
                        }
                      }
                    }),
                  ),
              ],
            ),
            const SizedBox(height: 8),
            SwitchListTile.adaptive(
              contentPadding: EdgeInsets.zero,
              title: const Text('启用该 MCP 服务'),
              value: _enabled,
              onChanged: (v) => setState(() => _enabled = v),
            ),
            SwitchListTile.adaptive(
              contentPadding: EdgeInsets.zero,
              title: const Text('惰性加载 (Lazy / Deferred)'),
              subtitle: const Text('仅在按需调用时激活，不在启动会话时预连或灌入全量工具定义'),
              value: _lazy,
              onChanged: (v) => setState(() => _lazy = v),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
        FilledButton(onPressed: _submit, child: const Text('保存并同步')),
      ],
    );
  }
}
