import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../feel/feel.dart';
import '../../state/agent_backend_state.dart';
import '../../state/connection_state.dart';
import '../common/app_dialog.dart';
import '../common/empty_view.dart';
import '../common/list_page_row.dart';
import '../remote/agents_page.dart';
import '../shell/page_frame.dart';
import '../theme/app_icons.dart';
import '../theme/theme.dart';

/// 多 Agent 统一插件 / 扩展管理页：
/// 兼容 Antigravity (`acp:agy`)、MiniMax Code (`acp:mcode`)、DeepSeek Harness (`acp:dsh`) 与 Pi Agent (`acp:pi`)。
/// 默认跟随当前正在使用的 Agent 自动切换，也可通过顶部标签随时管理任意 Agent 的插件/扩展。
class AgentPluginsPage extends ConsumerStatefulWidget {
  const AgentPluginsPage({super.key, this.initialAgent});

  final String? initialAgent;

  static Route<void> route({String? initialAgent}) =>
      MaterialPageRoute<void>(builder: (_) => AgentPluginsPage(initialAgent: initialAgent));

  @override
  ConsumerState<AgentPluginsPage> createState() => _AgentPluginsPageState();
}

class _AgentPluginsPageState extends ConsumerState<AgentPluginsPage> {
  static const _agents = ['acp:agy', 'acp:mcode', 'acp:dsh', 'acp:pi'];

  late String _agent;
  bool _manualPicked = false;
  AgentPluginsSnapshot? _snapshot;
  bool _loading = true;
  bool _busy = false;
  String? _installingId;
  String? _error;
  final _marketSearchCtrl = TextEditingController();
  String _marketQuery = '';

  String _normalizeAgent(String? raw) => switch (raw) {
    'acp:agy' => 'acp:agy',
    'acp:mcode' => 'acp:mcode',
    'acp:pi' => 'acp:pi',
    'acp:dsh' => 'acp:dsh',
    _ => 'acp:agy',
  };

  @override
  void initState() {
    super.initState();
    final active = widget.initialAgent ?? ref.read(activeAgentBackendProvider);
    _agent = _normalizeAgent(active);
    unawaited(_load());
  }

  @override
  void dispose() {
    _marketSearchCtrl.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final conn = ref.read(activeConnectionProvider).value;
    if (conn == null) {
      if (mounted) {
        setState(() {
          _loading = false;
          _snapshot = null;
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
      final snap = await conn.client.listAgentPlugins(_agent);
      if (mounted) {
        setState(() {
          _snapshot = snap;
          _loading = false;
          _error = null;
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

  void _selectAgent(String next, {bool manual = true}) {
    final normalized = _normalizeAgent(next);
    if (manual) _manualPicked = true;
    if (_agent == normalized) return;
    Feel.tick();
    _marketSearchCtrl.clear();
    setState(() {
      _agent = normalized;
      _snapshot = null;
      _loading = true;
      _error = null;
      _marketQuery = '';
    });
    unawaited(_load());
  }

  Future<void> _toggle(AgentPluginItem item, bool enabled) async {
    final conn = ref.read(activeConnectionProvider).value;
    if (conn == null || _busy) return;
    setState(() => _busy = true);
    try {
      final snap = await conn.client.toggleAgentPlugin(agent: _agent, id: item.id, enabled: enabled);
      if (mounted) setState(() => _snapshot = snap);
    } on Object catch (err) {
      if (mounted) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text('切换失败：$err')));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _installSpec(String spec, {String? displayName, String? itemId}) async {
    final conn = ref.read(activeConnectionProvider).value;
    if (conn == null || _busy) return;
    setState(() {
      _busy = true;
      _installingId = itemId;
    });
    try {
      final snap = await conn.client.installAgentPlugin(agent: _agent, spec: spec);
      if (mounted) {
        setState(() => _snapshot = snap);
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text('已安装 ${displayName ?? spec}')));
      }
    } on Object catch (err) {
      if (mounted) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text('安装失败：$err')));
      }
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _installingId = null;
        });
      }
    }
  }

  Future<void> _installDialog() async {
    final conn = ref.read(activeConnectionProvider).value;
    if (conn == null || _busy) return;
    final ctrl = TextEditingController();
    final hint = _snapshot?.installHint.isNotEmpty == true
        ? _snapshot!.installHint
        : switch (_agent) {
            'acp:agy' => '例如 github@official 或本地目录 / ZIP',
            'acp:mcode' => '例如 pdf@official、github@official',
            'acp:pi' => '例如 npm:pi-subagents、npm:pi-web-access',
            _ => '例如 @deepseek-ai/dsh-plugin-xxx',
          };
    final spec = await showAppDialog<String>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: Text('安装 ${_labelOf(_agent)} 插件/扩展'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              controller: ctrl,
              autofocus: true,
              decoration: InputDecoration(
                labelText: '插件名称或包地址',
                hintText: hint,
                border: const OutlineInputBorder(),
              ),
              onSubmitted: (v) => Navigator.pop(dialog, v.trim()),
            ),
            const SizedBox(height: 8),
            Text(
              hint,
              style: Theme.of(dialog).textTheme.bodySmall?.copyWith(color: DshColors.of(dialog).textTertiary),
            ),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(dialog, ctrl.text.trim()), child: const Text('安装')),
        ],
      ),
    );
    ctrl.dispose();
    if (spec == null || spec.isEmpty || !mounted) return;
    await _installSpec(spec);
  }

  Future<void> _remove(AgentPluginItem item) async {
    final conn = ref.read(activeConnectionProvider).value;
    if (conn == null || _busy) return;
    final ok = await showAppDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: const Text('移除插件/扩展'),
        content: Text('确认从 ${_labelOf(_agent)} 中移除「${item.name}」吗？'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog, false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(dialog, true), child: const Text('移除')),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() => _busy = true);
    try {
      final snap = await conn.client.removeAgentPlugin(agent: _agent, id: item.id);
      if (mounted) {
        setState(() => _snapshot = snap);
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text('已移除 ${item.name}')));
      }
    } on Object catch (err) {
      if (mounted) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text('移除失败：$err')));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  static String _labelOf(String id) => switch (id) {
    'acp:agy' => 'Antigravity',
    'acp:mcode' => 'MiniMax Code',
    'acp:pi' => 'Pi Agent',
    _ => 'DSH',
  };

  static String _pluginSubtitle(AgentPluginItem item) {
    final caps = <String>[
      if (item.skillCount > 0) '${item.skillCount} Skill',
      if (item.mcpCount > 0) '${item.mcpCount} MCP',
      if (item.appCount > 0) '${item.appCount} App',
    ];
    return [
      if (item.version.isNotEmpty) 'v${item.version}',
      if (item.source == 'builtin') '内置' else if (item.source.isNotEmpty) item.source,
      if (caps.isNotEmpty) caps.join(' · '),
      if (item.description.isNotEmpty) item.description,
    ].join(' · ');
  }

  @override
  Widget build(BuildContext context) {
    // 跟随用户在聊天中切换的 Agent 自动更新（未手动切标签时）
    ref.listen<String?>(activeAgentBackendProvider, (_, next) {
      if (!_manualPicked && next != null && _agents.contains(next)) {
        _selectAgent(next, manual: false);
      }
    });

    final activeAgent = ref.watch(activeAgentBackendProvider);
    final colors = DshColors.of(context);
    final snap = _snapshot;
    final allPlugins = snap?.plugins ?? const <AgentPluginItem>[];
    final installedPlugins = [for (final p in allPlugins) if (p.installed) p];
    final availablePlugins = [for (final p in allPlugins) if (!p.installed) p];
    final q = _marketQuery.trim().toLowerCase();
    final filteredAvailable = q.isEmpty
        ? availablePlugins
        : [
            for (final p in availablePlugins)
              if (p.name.toLowerCase().contains(q) ||
                  p.id.toLowerCase().contains(q) ||
                  p.description.toLowerCase().contains(q) ||
                  p.author.toLowerCase().contains(q))
                p,
          ];

    final subtitle = activeAgent != null && _agents.contains(activeAgent)
        ? '当前激活：${_labelOf(activeAgent)} · 支持 Antigravity / MiniMax Code / DSH / Pi'
        : '兼容 Antigravity、MiniMax Code、DSH 与 Pi Agent';

    return AppPage(
      title: '插件与扩展',
      subtitle: Text(subtitle),
      actions: [
        GlassIconButton(
          key: const ValueKey('agent-plugins-add'),
          icon: AppIcons.add,
          tooltip: '手动输入安装插件或扩展',
          onPressed: _busy ? null : () => unawaited(_installDialog()),
        ),
        GlassIconButton(
          key: const ValueKey('agent-plugins-refresh'),
          icon: AppIcons.refresh,
          tooltip: '刷新列表',
          onPressed: _loading || _busy ? null : () => unawaited(_load()),
        ),
      ],
      slivers: [
        SliverToBoxAdapter(
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
            child: Row(
              children: [
                for (final id in _agents)
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: ChoiceChip(
                      key: ValueKey('agent-plugin-tab-$id'),
                      label: Text(id == activeAgent ? '${_labelOf(id)}（当前）' : _labelOf(id)),
                      selected: _agent == id,
                      onSelected: (_) => _selectAgent(id, manual: true),
                    ),
                  ),
              ],
            ),
          ),
        ),
        if (_busy)
          const SliverToBoxAdapter(
            child: Padding(
              padding: EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: LinearProgressIndicator(minHeight: 2),
            ),
          ),
        if (_loading)
          const SliverFillRemaining(
            hasScrollBody: false,
            child: Center(child: CircularProgressIndicator()),
          )
        else if (_error != null)
          SliverFillRemaining(
            hasScrollBody: false,
            child: EmptyView(
              icon: AppIcons.error,
              title: '无法读取插件列表',
              message: _error!,
              actionLabel: '重试',
              onAction: () => unawaited(_load()),
            ),
          )
        else if (snap == null || (!snap.installed && allPlugins.isEmpty))
          SliverFillRemaining(
            hasScrollBody: false,
            child: EmptyView(
              icon: AppIcons.plugin,
              title: '尚未安装 ${_labelOf(_agent)}',
              message: '请先在「Agent 管理」中安装 ${_labelOf(_agent)}，安装后即可在此直接启停与管理它的全部插件/扩展。',
              actionLabel: '前往 Agent 管理',
              onAction: () => Navigator.of(context).push(AgentsPage.route()),
            ),
          )
        else if (installedPlugins.isEmpty && availablePlugins.isEmpty)
          SliverFillRemaining(
            hasScrollBody: false,
            child: EmptyView(
              icon: AppIcons.plugin,
              title: '${_labelOf(_agent)} 暂无已安装插件',
              message: snap.installHint.isNotEmpty ? '点击右上角「+」即可安装（${snap.installHint}）' : '点击右上角「+」安装插件或扩展',
              actionLabel: '安装插件/扩展',
              onAction: () => unawaited(_installDialog()),
            ),
          )
        else
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 28),
            sliver: SliverList(
              delegate: SliverChildListDelegate([
                if (installedPlugins.isNotEmpty) ...[
                  ListPageCard(
                    title: '已安装 · ${snap.agentLabel}（${installedPlugins.where((p) => p.enabled).length}/${installedPlugins.length} 已启用）',
                    children: [
                      for (final item in installedPlugins)
                        ListPageRow(
                          key: ValueKey('agent-plugin-${item.id}'),
                          title: item.name,
                          subtitle: _pluginSubtitle(item),
                          subtitleMaxLines: 2,
                          trailing: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              if (item.removable)
                                IconButton(
                                  tooltip: '移除',
                                  visualDensity: VisualDensity.compact,
                                  icon: Icon(AppIcons.delete, size: 18, color: colors.textTertiary),
                                  onPressed: _busy ? null : () => unawaited(_remove(item)),
                                ),
                              Switch.adaptive(
                                value: item.enabled,
                                onChanged: _busy || !item.toggleable ? null : (v) => unawaited(_toggle(item, v)),
                              ),
                            ],
                          ),
                        ),
                    ],
                  ),
                  if (availablePlugins.isNotEmpty) const SizedBox(height: 16),
                ] else if (availablePlugins.isNotEmpty) ...[
                  Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: Text(
                      '尚未安装任何 ${snap.agentLabel} 插件，可直接从下方官方市场一键安装：',
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(color: colors.textTertiary),
                    ),
                  ),
                ],
                if (availablePlugins.isNotEmpty) ...[
                  if (availablePlugins.length > 6)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 10),
                      child: TextField(
                        controller: _marketSearchCtrl,
                        onChanged: (v) => setState(() => _marketQuery = v),
                        decoration: InputDecoration(
                          isDense: true,
                          prefixIcon: const Icon(AppIcons.search, size: 18),
                          suffixIcon: _marketQuery.isEmpty
                              ? null
                              : IconButton(
                                  icon: const Icon(AppIcons.close, size: 16),
                                  onPressed: () {
                                    _marketSearchCtrl.clear();
                                    setState(() => _marketQuery = '');
                                  },
                                ),
                          hintText: '搜索官方市场插件（共 ${availablePlugins.length} 个）…',
                          border: OutlineInputBorder(borderRadius: BorderRadius.circular(14)),
                        ),
                      ),
                    ),
                  ListPageCard(
                    title: '官方插件市场（${filteredAvailable.length} 个可安装 · 一键点装）',
                    children: [
                      if (filteredAvailable.isEmpty)
                        const ListPageRow(
                          title: '无匹配插件',
                          subtitle: '请换一个关键词搜索，或点击右上角「+」手动输入包名安装',
                        )
                      else
                        for (final item in filteredAvailable)
                          ListPageRow(
                            key: ValueKey('agent-market-${item.id}'),
                            title: item.name,
                            subtitle: _pluginSubtitle(item),
                            subtitleMaxLines: 2,
                            trailing: _installingId == item.id
                                ? const SizedBox(
                                    width: 24,
                                    height: 24,
                                    child: CircularProgressIndicator(strokeWidth: 2),
                                  )
                                : FilledButton.tonal(
                                    style: FilledButton.styleFrom(
                                      visualDensity: VisualDensity.compact,
                                      padding: const EdgeInsets.symmetric(horizontal: 12),
                                    ),
                                    onPressed: _busy
                                        ? null
                                        : () => unawaited(_installSpec(item.id, displayName: item.name, itemId: item.id)),
                                    child: const Text('安装'),
                                  ),
                          ),
                    ],
                  ),
                ],
              ]),
            ),
          ),
      ],
    );
  }
}
