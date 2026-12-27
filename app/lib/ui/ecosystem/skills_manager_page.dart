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

/// 统一 Skills 管理页：
/// 全面支持 Antigravity、MiniMax Code、全局共享（~/.agents）、DSH、Pi、Claude、Codex 的
/// 用户自定义 Skills + 各 Agent 内置 Skills + 官方插件自带 Skills：
/// - 一键开启/关闭
/// - 独立控制惰性加载（Lazy）与常驻加载（Eager），同步写入 SKILL.md frontmatter
/// - 新建、在线编辑/查看 SKILL.md 正文、删除与按来源/关键词快速检索
class SkillsManagerPage extends ConsumerStatefulWidget {
  const SkillsManagerPage({super.key});

  static Route<void> route() => MaterialPageRoute<void>(builder: (_) => const SkillsManagerPage());

  @override
  ConsumerState<SkillsManagerPage> createState() => _SkillsManagerPageState();
}

class _SkillsManagerPageState extends ConsumerState<SkillsManagerPage> {
  String _scope = 'all';
  String _originFilter = 'all'; // all | user | builtin | plugin
  final _searchCtrl = TextEditingController();
  String _query = '';
  EcosystemSkillsSnapshot? _snapshot;
  bool _loading = true;
  bool _busy = false;
  String? _error;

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
      final snap = await conn.client.listEcosystemSkills();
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

  Future<void> _toggleEnabled(EcosystemSkill skill, bool enabled) async {
    final conn = ref.read(agentBackendsConnectionProvider);
    if (conn == null || _busy) return;
    setState(() => _busy = true);
    try {
      final snap = await conn.client.toggleEcosystemSkill(
        scope: skill.scope,
        slug: skill.slug,
        enabled: enabled,
        origin: skill.origin,
        pluginId: skill.pluginId,
      );
      if (mounted) {
        setState(() => _snapshot = snap);
        if (skill.origin == 'plugin' && skill.pluginId.isNotEmpty) {
          ScaffoldMessenger.maybeOf(context)?.showSnackBar(
            SnackBar(content: Text('已同步${enabled ? '启用' : '停用'}所属插件 ${skill.pluginId}')),
          );
        }
      }
    } on Object catch (err) {
      if (mounted) ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text('操作失败：$err')));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _toggleLazy(EcosystemSkill skill, bool lazy) async {
    final conn = ref.read(agentBackendsConnectionProvider);
    if (conn == null || _busy) return;
    setState(() => _busy = true);
    try {
      final snap = await conn.client.setEcosystemSkillLazy(
        scope: skill.scope,
        slug: skill.slug,
        lazy: lazy,
        origin: skill.origin,
      );
      if (mounted) setState(() => _snapshot = snap);
    } on Object catch (err) {
      if (mounted) ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text('切换加载模式失败：$err')));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _delete(EcosystemSkill skill) async {
    final conn = ref.read(agentBackendsConnectionProvider);
    if (conn == null || _busy || !skill.removable) return;
    final ok = await showAppDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: const Text('删除 Skill'),
        content: Text('确认永久删除「${skill.name}」（${skill.scopeLabel}）吗？此操作不可撤销。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog, false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(dialog, true), child: const Text('删除')),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() => _busy = true);
    try {
      final snap = await conn.client.deleteEcosystemSkill(
        scope: skill.scope,
        slug: skill.slug,
        origin: skill.origin,
      );
      if (mounted) {
        setState(() => _snapshot = snap);
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text('已删除 ${skill.name}')));
      }
    } on Object catch (err) {
      if (mounted) ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text('删除失败：$err')));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _openEditor({EcosystemSkill? existing}) async {
    final conn = ref.read(agentBackendsConnectionProvider);
    if (conn == null || _busy) return;
    final scopes = _snapshot?.scopes ??
        const [
          EcosystemSkillScope(id: 'acp:agy', label: 'Antigravity', dir: ''),
          EcosystemSkillScope(id: 'acp:mcode', label: 'MiniMax Code', dir: ''),
          EcosystemSkillScope(id: 'shared', label: '全局共享 (~/.agents)', dir: ''),
          EcosystemSkillScope(id: 'acp:dsh', label: 'DeepSeek Harness', dir: ''),
          EcosystemSkillScope(id: 'acp:pi', label: 'Pi Agent', dir: ''),
        ];
    final activeBackend = ref.read(activeAgentBackendProvider);
    final initialScope = existing?.scope ??
        (_scope != 'all'
            ? _scope
            : (activeBackend != null && scopes.any((s) => s.id == activeBackend) ? activeBackend : 'shared'));

    final result = await showAppDialog<_SkillDraft>(
      context: context,
      builder: (_) => _SkillEditorDialog(
        existing: existing,
        scopes: scopes,
        initialScope: initialScope,
      ),
    );
    if (result == null || !mounted) return;
    setState(() => _busy = true);
    try {
      final snap = await conn.client.saveEcosystemSkill(
        scope: result.scope,
        slug: result.slug,
        name: result.name,
        description: result.description,
        content: result.content,
        enabled: result.enabled,
        lazy: result.lazy,
        origin: existing?.origin ?? 'user',
      );
      if (mounted) {
        setState(() => _snapshot = snap);
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(const SnackBar(content: Text('Skill 已保存')));
      }
    } on Object catch (err) {
      if (mounted) ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text('保存失败：$err')));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = DshColors.of(context);
    final snap = _snapshot;
    final allSkills = snap?.skills ?? const <EcosystemSkill>[];
    final q = _query.trim().toLowerCase();
    final filtered = [
      for (final s in allSkills)
        if ((_scope == 'all' || s.scope == _scope) &&
            (_originFilter == 'all' || s.origin == _originFilter) &&
            (q.isEmpty ||
                s.name.toLowerCase().contains(q) ||
                s.slug.toLowerCase().contains(q) ||
                s.description.toLowerCase().contains(q) ||
                s.originLabel.toLowerCase().contains(q)))
          s,
    ];

    int countScope(String id) => allSkills.where((s) => s.scope == id).length;

    return AppPage(
      title: 'Skills 管理',
      subtitle: Text(
        snap == null
            ? '自由控制各 Agent（含 Antigravity / MiniMax Code 内置）Skills 的启停与惰性加载'
            : '共 ${allSkills.length} 个 · 已启用 ${allSkills.where((s) => s.enabled).length} 个 · 内置/插件 ${allSkills.where((s) => s.origin != 'user').length} 个',
      ),
      actions: [
        GlassIconButton(
          key: const ValueKey('skills-add'),
          icon: AppIcons.add,
          tooltip: '新建 Skill',
          onPressed: _busy ? null : () => unawaited(_openEditor()),
        ),
        GlassIconButton(
          key: const ValueKey('skills-refresh'),
          icon: AppIcons.refresh,
          tooltip: '刷新',
          onPressed: _loading || _busy ? null : () => unawaited(_load()),
        ),
      ],
      slivers: [
        if (snap != null) ...[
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
                  hintText: '搜索 Skill 名称、描述或插件来源…',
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
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: ChoiceChip(
                      label: Text('全部 (${allSkills.length})'),
                      selected: _scope == 'all',
                      onSelected: (_) {
                        Feel.tick();
                        setState(() => _scope = 'all');
                      },
                    ),
                  ),
                  for (final sc in snap.scopes)
                    Padding(
                      padding: const EdgeInsets.only(right: 8),
                      child: ChoiceChip(
                        key: ValueKey('skills-scope-${sc.id}'),
                        label: Text('${sc.label.split(' ').first} (${countScope(sc.id)})'),
                        selected: _scope == sc.id,
                        onSelected: (_) {
                          Feel.tick();
                          setState(() => _scope = sc.id);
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
                    ('builtin', 'Agent 内置'),
                    ('plugin', '插件附带'),
                  ])
                    Padding(
                      padding: const EdgeInsets.only(right: 8),
                      child: FilterChip(
                        visualDensity: VisualDensity.compact,
                        label: Text(label),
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
        if (_busy)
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
              title: '读取 Skills 失败',
              message: _error!,
              actionLabel: '重试',
              onAction: () => unawaited(_load()),
            ),
          )
        else if (filtered.isEmpty)
          SliverFillRemaining(
            hasScrollBody: false,
            child: EmptyView(
              icon: AppIcons.files,
              title: '当前筛选条件下暂无 Skill',
              message: '支持 Antigravity、MiniMax Code、全局共享、DSH、Pi 等目录的自定义及内置 Skill，可点击右上角「+」新建。',
              actionLabel: '新建 Skill',
              onAction: () => unawaited(_openEditor()),
            ),
          )
        else
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 28),
            sliver: SliverList.separated(
              itemCount: filtered.length,
              separatorBuilder: (_, _) => const SizedBox(height: 10),
              itemBuilder: (context, index) {
                final skill = filtered[index];
                return Card(
                  key: ValueKey('skill-card-${skill.id}'),
                  elevation: 0,
                  margin: EdgeInsets.zero,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(16),
                    side: BorderSide(color: theme.colorScheme.outlineVariant),
                  ),
                  child: InkWell(
                    borderRadius: BorderRadius.circular(16),
                    onTap: _busy ? null : () => unawaited(_openEditor(existing: skill)),
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(16, 12, 12, 12),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Expanded(
                                child: Text(
                                  skill.name,
                                  style: theme.textTheme.titleSmall?.copyWith(
                                    fontWeight: FontWeight.w600,
                                    color: skill.enabled ? null : colors.textTertiary,
                                  ),
                                ),
                              ),
                              Switch.adaptive(
                                value: skill.enabled,
                                onChanged: _busy || !skill.toggleable
                                    ? null
                                    : (v) => unawaited(_toggleEnabled(skill, v)),
                              ),
                            ],
                          ),
                          if (skill.description.isNotEmpty) ...[
                            const SizedBox(height: 2),
                            Text(
                              skill.description,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                            ),
                          ],
                          const SizedBox(height: 10),
                          Wrap(
                            spacing: 8,
                            runSpacing: 6,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              _TagPill(label: skill.scopeLabel.split(' ').first),
                              _TagPill(
                                label: skill.originLabel,
                                accent: skill.origin != 'user',
                              ),
                              FilterChip(
                                visualDensity: VisualDensity.compact,
                                label: Text(skill.lazy ? '惰性加载 (按需)' : '常驻加载'),
                                selected: skill.lazy,
                                onSelected: _busy ? null : (v) => unawaited(_toggleLazy(skill, v)),
                              ),
                              TextButton.icon(
                                style: TextButton.styleFrom(
                                  visualDensity: VisualDensity.compact,
                                  padding: const EdgeInsets.symmetric(horizontal: 8),
                                ),
                                onPressed: _busy ? null : () => unawaited(_openEditor(existing: skill)),
                                icon: Icon(skill.editable ? AppIcons.edit : AppIcons.article, size: 15),
                                label: Text(skill.editable ? '编辑' : '查看'),
                              ),
                              if (skill.removable)
                                TextButton.icon(
                                  style: TextButton.styleFrom(
                                    visualDensity: VisualDensity.compact,
                                    padding: const EdgeInsets.symmetric(horizontal: 8),
                                    foregroundColor: colors.danger,
                                  ),
                                  onPressed: _busy ? null : () => unawaited(_delete(skill)),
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

class _TagPill extends StatelessWidget {
  const _TagPill({required this.label, this.accent = false});

  final String label;
  final bool accent;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: accent ? scheme.primaryContainer : scheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        label,
        style: Theme.of(context).textTheme.labelSmall?.copyWith(
          color: accent ? scheme.onPrimaryContainer : null,
        ),
      ),
    );
  }
}

typedef _SkillDraft = ({
  String scope,
  String slug,
  String name,
  String description,
  String content,
  bool enabled,
  bool lazy,
});

class _SkillEditorDialog extends StatefulWidget {
  const _SkillEditorDialog({
    required this.existing,
    required this.scopes,
    required this.initialScope,
  });

  final EcosystemSkill? existing;
  final List<EcosystemSkillScope> scopes;
  final String initialScope;

  @override
  State<_SkillEditorDialog> createState() => _SkillEditorDialogState();
}

class _SkillEditorDialogState extends State<_SkillEditorDialog> {
  late String _scope;
  late bool _enabled;
  late bool _lazy;
  late final TextEditingController _slugCtrl;
  late final TextEditingController _nameCtrl;
  late final TextEditingController _descCtrl;
  late final TextEditingController _bodyCtrl;

  @override
  void initState() {
    super.initState();
    final existing = widget.existing;
    _scope = widget.initialScope;
    _enabled = existing?.enabled ?? true;
    _lazy = existing?.lazy ?? true;
    _slugCtrl = TextEditingController(text: existing?.slug ?? '');
    _nameCtrl = TextEditingController(text: existing?.name ?? '');
    _descCtrl = TextEditingController(text: existing?.description ?? '');
    _bodyCtrl = TextEditingController(text: existing?.body ?? '');
  }

  @override
  void dispose() {
    _slugCtrl.dispose();
    _nameCtrl.dispose();
    _descCtrl.dispose();
    _bodyCtrl.dispose();
    super.dispose();
  }

  void _submit() {
    final name = _nameCtrl.text.trim();
    final slug = _slugCtrl.text.trim();
    if (name.isEmpty && slug.isEmpty) return;
    Navigator.pop<_SkillDraft>(context, (
      scope: _scope,
      slug: slug.isNotEmpty ? slug : name,
      name: name.isNotEmpty ? name : slug,
      description: _descCtrl.text.trim(),
      content: _bodyCtrl.text,
      enabled: _enabled,
      lazy: _lazy,
    ));
  }

  @override
  Widget build(BuildContext context) {
    final existing = widget.existing;
    final readOnly = existing != null && !existing.editable;
    final scopes = widget.scopes;
    return AlertDialog(
      title: Text(
        existing == null ? '新建 Skill' : (readOnly ? '查看 Skill（${existing.originLabel}）' : '编辑 Skill'),
      ),
      scrollable: true,
      content: SizedBox(
        width: 480,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            DropdownButtonFormField<String>(
              initialValue: scopes.any((s) => s.id == _scope) ? _scope : scopes.first.id,
              decoration: const InputDecoration(labelText: '所属目录 / Agent', border: OutlineInputBorder()),
              items: [
                for (final s in scopes) DropdownMenuItem(value: s.id, child: Text(s.label)),
              ],
              onChanged: existing == null ? (v) => setState(() => _scope = v ?? _scope) : null,
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _nameCtrl,
              readOnly: readOnly,
              decoration: const InputDecoration(
                labelText: '名称',
                hintText: '例如 code-review-helper',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _slugCtrl,
              enabled: existing == null,
              decoration: const InputDecoration(
                labelText: '目录标识（留空自动生成）',
                hintText: '仅字母数字与连字符',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _descCtrl,
              readOnly: readOnly,
              maxLines: 2,
              decoration: const InputDecoration(
                labelText: '触发描述 (description)',
                hintText: '说明何时触发此 Skill',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 12),
            if (!readOnly) ...[
              SwitchListTile.adaptive(
                contentPadding: EdgeInsets.zero,
                title: const Text('启用 Skill'),
                value: _enabled,
                onChanged: (v) => setState(() => _enabled = v),
              ),
              SwitchListTile.adaptive(
                contentPadding: EdgeInsets.zero,
                title: const Text('惰性加载 (Lazy)'),
                subtitle: const Text('开启后仅在匹配需求时按需读取正文，减少常驻上下文占用'),
                value: _lazy,
                onChanged: (v) => setState(() => _lazy = v),
              ),
              const SizedBox(height: 8),
            ],
            TextField(
              controller: _bodyCtrl,
              readOnly: readOnly,
              minLines: 6,
              maxLines: 14,
              style: const TextStyle(fontFamily: 'JetBrainsMono', fontSize: 12.5),
              decoration: const InputDecoration(
                labelText: 'SKILL.md 指令正文',
                alignLabelWithHint: true,
                border: OutlineInputBorder(),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: Text(readOnly ? '关闭' : '取消')),
        if (!readOnly) FilledButton(onPressed: _submit, child: const Text('保存')),
      ],
    );
  }
}
