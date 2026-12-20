// AgentBox Layer-1：多 Agent 上下文长度与自动压缩策略统一调节弹层。
//
// 严格遵循「零伪开关」原则，每一项调节都对应底层真实运行期生效机制：
// - MiniMax Code (acp:mcode)：实时 ACP 会话档位切换（400K / 512K ↔ 1M，免重启即时生效）+ 主机级新对话默认档位。
// - Pi Agent (acp:pi)：按模型编辑 ~/.pi/agent/models.json 的 contextWindow（128K ~ 2M / 自定义）。
// - DeepSeek Harness (acp:dsh)：展示并管理全部内置 + 自定义 llm-pi-ai 模型上下文长度，支持一键从 Pi 导入自定义模型，
//   修复上游 deepseek-v4-flash 失效默认模型以恢复视觉输入，并调节 compaction-basic 自动压缩策略。
// - Antigravity (acp:agy)：OAuth 服务端固定上限（Gemini 512K / Claude 256K，不可调大），仅展示只读事实说明。
// - Claude Code (claude)：配置 CLAUDE_AUTOCOMPACT_PCT_OVERRIDE 自动压缩触发比例。
// - Codex (codex)：配置 ~/.codex/config.toml 的 model_context_window 与自动压缩阈值。
import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../feel/feel.dart';
import '../../state/agent_backend_state.dart';
import '../../state/agent_settings_state.dart';
import '../chat/usage_sheet.dart' show formatContextWindow;
import '../common/app_sheet.dart';
import '../common/segmented_pill.dart';
import '../common/sheet_title_bar.dart';
import '../theme/app_icons.dart';
import '../theme/theme.dart';
import '../workspace/text_prompt.dart';

Future<void> showAgentContextTuningSheet(
  BuildContext context, {
  required String backendId,
  String? currentModel,
}) => showAppSheet<void>(
  context,
  isScrollControlled: true,
  builder: (_) => _AgentContextTuningSheet(backendId: backendId, currentModel: currentModel),
);

class _AgentContextTuningSheet extends ConsumerStatefulWidget {
  const _AgentContextTuningSheet({required this.backendId, this.currentModel});

  final String backendId;
  final String? currentModel;

  @override
  ConsumerState<_AgentContextTuningSheet> createState() => _AgentContextTuningSheetState();
}

class _AgentContextTuningSheetState extends ConsumerState<_AgentContextTuningSheet> {
  AgentContextConfig? _config;
  String? _error;
  bool _loading = true;
  bool _saving = false;

  // DSH local draft
  bool _dshAuto = true;
  double _dshRatio = 0.8;

  // Claude local draft
  int? _claudePct;

  // Codex local draft
  int? _codexWindow;
  int? _codexCompact;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    final conn = ref.read(agentBackendsConnectionProvider);
    if (conn == null) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = '尚未连接到容器引擎，请先启动容器。';
        });
      }
      return;
    }
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final cfg = await conn.client.getAgentContextConfig(widget.backendId);
      if (!mounted) return;
      setState(() {
        _config = cfg;
        _dshAuto = cfg.dsh?.auto ?? true;
        _dshRatio = cfg.dsh?.thresholdRatio ?? 0.8;
        _claudePct = cfg.claudeAutoCompactPct;
        _codexWindow = cfg.codex?.modelContextWindow;
        _codexCompact = cfg.codex?.autoCompactTokenLimit;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '读取上下文配置失败：$e';
      });
    }
  }

  void _toast(String text) {
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _save(Map<String, Object?> patch, {bool restart = false, String? okText}) async {
    final conn = ref.read(agentBackendsConnectionProvider);
    if (conn == null || _saving) return;
    Feel.tick();
    setState(() => _saving = true);
    try {
      final result = await conn.client.updateAgentContextConfig(
        widget.backendId,
        patch,
        restartSessions: restart,
      );
      if (!mounted) return;
      setState(() {
        _config = result.config;
        _dshAuto = result.config.dsh?.auto ?? _dshAuto;
        _dshRatio = result.config.dsh?.thresholdRatio ?? _dshRatio;
        _claudePct = result.config.claudeAutoCompactPct;
        _codexWindow = result.config.codex?.modelContextWindow;
        _codexCompact = result.config.codex?.autoCompactTokenLimit;
        _saving = false;
      });
      final extra = restart
          ? (result.restarted > 0 ? '（已重置 ${result.restarted} 个活跃会话，下次发消息即按新配置启动）' : '（下次启动会话生效）')
          : '（重启或新开会话生效）';
      _toast('${okText ?? '已保存上下文配置'}$extra');
    } catch (e) {
      if (!mounted) return;
      setState(() => _saving = false);
      _toast('保存失败：$e');
    }
  }

  Future<void> _pickLiveMcodeWindow(String value) async {
    if (_saving) return;
    Feel.tick();
    setState(() => _saving = true);
    try {
      await pickAgentContextWindow(ref, value);
      if (!mounted) return;
      setState(() => _saving = false);
      _toast('当前会话上下文已切换为 ${formatContextWindow(int.tryParse(value) ?? 0)}');
    } catch (e) {
      if (!mounted) return;
      setState(() => _saving = false);
      _toast('切换失败：$e');
    }
  }

  Future<void> _pickMcodeDefault(String? value) async {
    Feel.tick();
    await ref.read(agentChatDefaultsProvider(widget.backendId).notifier).pick(contextWindow: value);
    await _save(
      {'defaultContextWindow': value},
      okText: value == null
          ? '新对话已恢复跟随模型默认窗口'
          : '新对话默认窗口已设为 ${formatContextWindow(int.tryParse(value) ?? 0)}',
    );
  }

  Future<void> _editModelCustom(PiContextModelItem item, {bool restart = false}) async {
    final text = await showTextPrompt(
      context,
      title: '自定义上下文长度 · ${item.name}',
      initial: '${item.contextWindow ?? 1000000}',
      hint: '输入 token 数量（如 256000、512000、1000000）或缩写（如 512K、1M）',
      maxLength: 32,
    );
    if (text == null || text.trim().isEmpty || !mounted) return;
    final parsed = _parseTokenInput(text.trim());
    if (parsed == null || parsed < 8192 || parsed > 10000000) {
      _toast('请输入 8K ~ 10M 之间的有效长度');
      return;
    }
    await _save(
      {'provider': item.provider, 'modelId': item.id, 'contextWindow': parsed},
      restart: restart,
      okText: '${item.name} 上下文已设为 ${formatContextWindow(parsed)}',
    );
  }

  Future<void> _editCodexCustom({required bool isCompact}) async {
    final text = await showTextPrompt(
      context,
      title: isCompact ? '自定义 Codex 自动压缩阈值' : '自定义 Codex 模型上下文窗口',
      initial: '${(isCompact ? _codexCompact : _codexWindow) ?? ''}',
      hint: '输入 token 数量（如 256000、400000、1000000）或缩写（如 256K、1M），留空恢复默认',
      maxLength: 32,
    );
    if (text == null || !mounted) return;
    final trimmed = text.trim();
    if (trimmed.isEmpty) {
      setState(() {
        if (isCompact) {
          _codexCompact = null;
        } else {
          _codexWindow = null;
        }
      });
      return;
    }
    final parsed = _parseTokenInput(trimmed);
    if (parsed == null || parsed < 16000 || parsed > 10000000) {
      _toast('请输入 16K ~ 10M 之间的有效长度');
      return;
    }
    setState(() {
      if (isCompact) {
        _codexCompact = parsed;
      } else {
        _codexWindow = parsed;
      }
    });
  }

  static int? _parseTokenInput(String raw) {
    final lower = raw.trim().toLowerCase();
    final m = RegExp(r'^(\d+(?:\.\d+)?)\s*([km]?)$').firstMatch(lower);
    if (m == null) return null;
    final n = double.tryParse(m.group(1)!);
    if (n == null || n <= 0) return null;
    return switch (m.group(2)) {
      'm' => (n * 1000000).round(),
      'k' => (n * 1000).round(),
      _ => n.round(),
    };
  }

  static String _modalityBadge(List<String> input) {
    final hasImage = input.contains('image');
    final hasAudio = input.contains('audio');
    final parts = <String>['文本', if (hasImage) '图片', if (hasAudio) '音频'];
    return parts.join(' · ');
  }

  static bool _matchesModel(PiContextModelItem item, String? activeModel) {
    if (activeModel == null || activeModel.isEmpty) return false;
    return activeModel == item.fullId ||
        activeModel == item.id ||
        activeModel == '["${item.provider}","${item.id}"]';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final dsh = DshColors.of(context);
    const inset = SheetTitleBar.inset;
    final chatView = ref.watch(agentChatProvider);
    final isCurrentChat = chatView.backendId == widget.backendId;
    final activeModel = widget.currentModel ?? (isCurrentChat ? chatView.model : null);

    return SafeArea(
      top: false,
      child: SingleChildScrollView(
        padding: const EdgeInsets.only(bottom: 24),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            const SheetTitleBar('上下文长度与压缩调节'),
            if (_loading)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 32),
                child: Center(child: CircularProgressIndicator()),
              )
            else if (_error != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(inset, 8, inset, 12),
                child: Column(
                  children: [
                    Text(_error!, style: theme.textTheme.bodyMedium?.copyWith(color: dsh.danger)),
                    const SizedBox(height: 12),
                    FilledButton.tonal(onPressed: _load, child: const Text('重试')),
                  ],
                ),
              )
            else if (_config case final cfg?)
              switch (cfg.mode) {
                'live-acp' => _buildMcode(context, cfg, isCurrentChat ? chatView : null),
                'pi-models' => _buildPi(context, cfg, activeModel),
                'dsh-models' || 'dsh-compaction' => _buildDsh(context, cfg, activeModel),
                'fixed-server' || 'agy-override' => _buildAgyReadOnly(context, cfg),
                'claude-autocompact' => _buildClaude(context, cfg),
                'codex-toml' => _buildCodex(context, cfg),
                _ => Padding(
                    padding: const EdgeInsets.fromLTRB(inset, 8, inset, 16),
                    child: Text(
                      '当前 Agent 暂未暴露可调上下文参数，其上下文窗口由模型服务端决定。',
                      style: theme.textTheme.bodyMedium?.copyWith(color: dsh.textTertiary),
                    ),
                  ),
              },
          ],
        ),
      ),
    );
  }

  Widget _buildMcode(BuildContext context, AgentContextConfig cfg, AgentChatView? chatView) {
    const inset = SheetTitleBar.inset;
    final theme = Theme.of(context);
    final dsh = DshColors.of(context);
    final defaults = ref.watch(agentChatDefaultsProvider(widget.backendId));
    final liveOptions = chatView != null && chatView.started ? chatView.capabilities.contextWindows : const <AgentOption>[];
    final liveCurrent = chatView?.contextWindow;
    final defaultPick = defaults.contextWindow ?? cfg.defaultContextWindow;

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: inset),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (liveOptions.isNotEmpty) ...[
            Text('当前会话上下文长度（即时生效）', style: theme.textTheme.labelMedium?.copyWith(color: dsh.textTertiary)),
            const SizedBox(height: 8),
            SegmentedPill<String>(
              height: 40,
              segments: [for (final o in liveOptions) PillSegment(o.id, o.label)],
              selected: liveOptions.any((o) => o.id == liveCurrent) ? liveCurrent! : liveOptions.first.id,
              onChanged: (next) => unawaited(_pickLiveMcodeWindow(next)),
            ),
            const SizedBox(height: 6),
            Text(
              'MiniMax Code 原生通过 ACP session/set_config_option 实时修改运行期上下文上限（M4 / DeepSeek-Flash 支持 400K ↔ 1M，M3.1-Flash / M3 支持 512K ↔ 1M）；1M 会消耗更多额度。',
              style: theme.textTheme.bodySmall?.copyWith(color: dsh.textTertiary),
            ),
            const SizedBox(height: 18),
          ] else ...[
            Text(
              '当前暂无运行中的 MiniMax Code 会话；打开对话后可在顶栏模型面板或用量面板实时切换 400K/512K ↔ 1M。',
              style: theme.textTheme.bodySmall?.copyWith(color: dsh.textTertiary),
            ),
            const SizedBox(height: 16),
          ],
          Text('新对话默认偏好（主机级自动应用）', style: theme.textTheme.labelMedium?.copyWith(color: dsh.textTertiary)),
          const SizedBox(height: 8),
          SegmentedPill<String?>(
            height: 40,
            segments: [
              const PillSegment(null, '默认'),
              for (final p in cfg.presets) PillSegment(p.id, p.label),
            ],
            selected: cfg.presets.any((p) => p.id == defaultPick) ? defaultPick : null,
            onChanged: (next) => unawaited(_pickMcodeDefault(next)),
          ),
          const SizedBox(height: 6),
          Text(
            '保存后新建 MiniMax Code 会话时将由宿主自动套用该档位（仅在所选模型支持该档位时生效）。',
            style: theme.textTheme.bodySmall?.copyWith(color: dsh.textTertiary),
          ),
        ],
      ),
    );
  }

  Widget _buildModelCard(
    BuildContext context,
    PiContextModelItem item, {
    required bool isActive,
    required List<int> presets,
    required bool restartOnPick,
    String? sourceTag,
  }) {
    final theme = Theme.of(context);
    final dsh = DshColors.of(context);
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.45),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: isActive
              ? theme.colorScheme.primary.withValues(alpha: 0.55)
              : theme.colorScheme.outlineVariant.withValues(alpha: 0.35),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  item.name,
                  style: theme.textTheme.titleSmall,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              const SizedBox(width: 8),
              Text(
                item.contextWindow != null ? formatContextWindow(item.contextWindow!) : '未设置',
                style: AppType.tabular(
                  theme.textTheme.labelMedium!.copyWith(
                    color: theme.colorScheme.primary,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 2),
          Text(
            [
              item.fullId,
              ?sourceTag,
              _modalityBadge(item.input),
            ].join(' · '),
            style: theme.textTheme.bodySmall?.copyWith(color: dsh.textTertiary),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final p in presets)
                ChoiceChip(
                  label: Text(formatContextWindow(p)),
                  selected: item.contextWindow == p,
                  visualDensity: VisualDensity.compact,
                  onSelected: _saving
                      ? null
                      : (_) => unawaited(
                          _save(
                            {'provider': item.provider, 'modelId': item.id, 'contextWindow': p},
                            restart: restartOnPick,
                            okText: '${item.name} 上下文已设为 ${formatContextWindow(p)}',
                          ),
                        ),
                ),
              ActionChip(
                avatar: const Icon(AppIcons.configure, size: 15),
                label: const Text('自定义'),
                visualDensity: VisualDensity.compact,
                onPressed: _saving ? null : () => unawaited(_editModelCustom(item, restart: restartOnPick)),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildPi(BuildContext context, AgentContextConfig cfg, String? activeModel) {
    const inset = SheetTitleBar.inset;
    final theme = Theme.of(context);
    final dsh = DshColors.of(context);
    final models = [...cfg.piModels];
    if (activeModel != null && activeModel.isNotEmpty) {
      models.sort((a, b) => (_matchesModel(a, activeModel) ? 0 : 1).compareTo(_matchesModel(b, activeModel) ? 0 : 1));
    }
    const presets = [128000, 200000, 256000, 400000, 512000, 1000000];

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: inset),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            '直接写入 ~/.pi/agent/models.json 中对应模型的 contextWindow（不改动 API Key）。修改后自动或手动重启 Pi 会话即按新上下文上限运行。',
            style: theme.textTheme.bodySmall?.copyWith(color: dsh.textTertiary),
          ),
          const SizedBox(height: 12),
          if (models.isEmpty)
            Text('~/.pi/agent/models.json 中暂无自定义模型条目。', style: theme.textTheme.bodyMedium?.copyWith(color: dsh.textTertiary))
          else
            for (final item in models)
              _buildModelCard(
                context,
                item,
                isActive: _matchesModel(item, activeModel),
                presets: presets,
                restartOnPick: true,
                sourceTag: item.source == 'override' ? '内置覆盖' : item.providerName,
              ),
        ],
      ),
    );
  }

  Widget _buildDsh(BuildContext context, AgentContextConfig cfg, String? activeModel) {
    const inset = SheetTitleBar.inset;
    final theme = Theme.of(context);
    final dsh = DshColors.of(context);
    final dshCfg = cfg.dsh;
    final models = [...cfg.piModels];
    if (activeModel != null && activeModel.isNotEmpty) {
      models.sort((a, b) => (_matchesModel(a, activeModel) ? 0 : 1).compareTo(_matchesModel(b, activeModel) ? 0 : 1));
    }
    const modelPresets = [128000, 256000, 512000, 1048576];
    const ratios = [0.5, 0.65, 0.8, 0.9, 0.95];

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: inset),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (dshCfg?.brokenDefault == true) ...[
            Container(
              margin: const EdgeInsets.only(bottom: 12),
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: dsh.warning.withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: dsh.warning.withValues(alpha: 0.35)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    '检测到 DSH 上游默认模型仍指向旧 ID（deepseek-v4-flash），会导致模型列表不全且视觉输入被关闭。',
                    style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurface),
                  ),
                  const SizedBox(height: 8),
                  FilledButton.tonal(
                    onPressed: _saving
                        ? null
                        : () => unawaited(
                            _save(
                              {'action': 'fix-default-model', 'provider': 'deepseek-official', 'model': 'deepseek-flash'},
                              restart: true,
                              okText: '已修复 DSH 默认模型为 DeepSeek-V4.1-Flash 并启用视觉输入',
                            ),
                          ),
                    child: const Text('一键修复默认模型并启用视觉输入'),
                  ),
                ],
              ),
            ),
          ],
          Text(
            'DSH 已配置模型（直接写入 ~/.dsh/profiles/acp/cordis.patch.yml 并在重启会话后真实生效）',
            style: theme.textTheme.labelMedium?.copyWith(color: dsh.textTertiary),
          ),
          const SizedBox(height: 8),
          for (final item in models)
            _buildModelCard(
              context,
              item,
              isActive: _matchesModel(item, activeModel),
              presets: modelPresets,
              restartOnPick: true,
              sourceTag: item.source == 'builtin' ? '官方内置' : '自定义渠道 · ${item.providerName}',
            ),
          if ((dshCfg?.piImportableCount ?? 0) > 0) ...[
            const SizedBox(height: 4),
            OutlinedButton.icon(
              onPressed: _saving
                  ? null
                  : () => unawaited(
                      _save(
                        {'action': 'import-from-pi'},
                        restart: true,
                        okText: '已将 Pi 自定义模型同步到 DSH（API Key 已独立 0600 隔离保存）',
                      ),
                    ),
              icon: const Icon(AppIcons.download, size: 18),
              label: Text('从 Pi Agent 同步 ${dshCfg!.piImportableCount} 个自定义模型到 DSH'),
            ),
          ],
          const SizedBox(height: 18),
          const Divider(height: 1),
          const SizedBox(height: 14),
          Text('自动压缩策略（compaction-basic）', style: theme.textTheme.labelMedium?.copyWith(color: dsh.textTertiary)),
          const SizedBox(height: 4),
          SwitchListTile.adaptive(
            contentPadding: EdgeInsets.zero,
            title: const Text('启用自动压缩上下文'),
            subtitle: const Text('关闭后在达到模型窗口上限前不会自动触发摘要压缩'),
            value: _dshAuto,
            onChanged: _saving ? null : (v) => setState(() => _dshAuto = v),
          ),
          const SizedBox(height: 6),
          Text(
            '自动压缩触发比例（当前 ${(_dshRatio * 100).round()}%）',
            style: theme.textTheme.labelMedium?.copyWith(color: dsh.textTertiary),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final r in ratios)
                ChoiceChip(
                  label: Text('${(r * 100).round()}%${r == 0.8 ? ' (默认)' : ''}'),
                  selected: (_dshRatio - r).abs() < 0.005,
                  onSelected: _saving || !_dshAuto ? null : (_) => setState(() => _dshRatio = r),
                ),
            ],
          ),
          const SizedBox(height: 16),
          Row(
            spacing: 10,
            children: [
              Expanded(
                child: OutlinedButton(
                  onPressed: _saving
                      ? null
                      : () => unawaited(_save({'reset': true}, restart: true, okText: '已恢复 DSH 默认压缩策略')),
                  child: const Text('恢复默认'),
                ),
              ),
              Expanded(
                flex: 2,
                child: FilledButton(
                  onPressed: _saving
                      ? null
                      : () => unawaited(
                          _save(
                            {'auto': _dshAuto, 'thresholdRatio': _dshRatio},
                            restart: true,
                            okText: _dshAuto ? 'DSH 压缩阈值已设为 ${(_dshRatio * 100).round()}%' : '已关闭 DSH 自动压缩',
                          ),
                        ),
                  child: const Text('保存压缩策略并重启 DSH'),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildAgyReadOnly(BuildContext context, AgentContextConfig cfg) {
    const inset = SheetTitleBar.inset;
    final theme = Theme.of(context);
    final dsh = DshColors.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: inset),
      child: Container(
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.45),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: theme.colorScheme.outlineVariant.withValues(alpha: 0.35)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              cfg.apiKeyMode ? '直连 GEMINI_API_KEY（BYOK）模式' : 'Antigravity OAuth 服务端固定上下文上限',
              style: theme.textTheme.titleSmall,
            ),
            const SizedBox(height: 6),
            Text(
              cfg.apiKeyMode
                  ? '当前为直连 API Key 模式，上下文窗口由所选模型原始容量（如 1M）决定，无需手动调节。'
                  : 'Antigravity 账号模式下，服务端硬性固定自动压缩上限为 Gemini ${formatContextWindow(cfg.defaultGeminiWindow)} / Claude ${formatContextWindow(cfg.defaultClaudeWindow)}，客户端无法将其拉大至 1M，因此不提供无效档位选择。',
              style: theme.textTheme.bodySmall?.copyWith(color: dsh.textTertiary),
            ),
            if (cfg.agyAutoCompactOverride != null) ...[
              const SizedBox(height: 8),
              Text(
                '检测到外部环境变量 AGY_CLI_AUTO_COMPACT_OVERRIDE=${cfg.agyAutoCompactOverride}（仅可向下提前压缩）。',
                style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.primary),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildClaude(BuildContext context, AgentContextConfig cfg) {
    const inset = SheetTitleBar.inset;
    final theme = Theme.of(context);
    final dsh = DshColors.of(context);
    const presets = <int?>[null, 50, 65, 80, 90, 95];

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: inset),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            'Claude Code 的 200K / 1M（[1m]）窗口可直接通过模型列表切换；此处调节真实生效的自动压缩触发比例（CLAUDE_AUTOCOMPACT_PCT_OVERRIDE）。',
            style: theme.textTheme.bodySmall?.copyWith(color: dsh.textTertiary),
          ),
          const SizedBox(height: 14),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final pct in presets)
                ChoiceChip(
                  label: Text(pct == null ? '默认' : '$pct%'),
                  selected: _claudePct == pct,
                  onSelected: _saving ? null : (_) => setState(() => _claudePct = pct),
                ),
            ],
          ),
          const SizedBox(height: 18),
          FilledButton(
            onPressed: _saving
                ? null
                : () => unawaited(
                    _save(
                      {'claudeAutoCompactPct': _claudePct},
                      restart: true,
                      okText: _claudePct == null ? 'Claude 已恢复默认自动压缩比例' : 'Claude 自动压缩比例已设为 $_claudePct%',
                    ),
                  ),
            child: const Text('保存并重启 Claude 会话'),
          ),
        ],
      ),
    );
  }

  Widget _buildCodex(BuildContext context, AgentContextConfig cfg) {
    const inset = SheetTitleBar.inset;
    final theme = Theme.of(context);
    final dsh = DshColors.of(context);
    const windowPresets = <int?>[null, 200000, 272000, 400000, 1000000];

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: inset),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            '直接写入 ~/.codex/config.toml 顶层的 model_context_window 与 model_auto_compact_token_limit，保留其它配置不变。',
            style: theme.textTheme.bodySmall?.copyWith(color: dsh.textTertiary),
          ),
          const SizedBox(height: 14),
          Text('模型上下文窗口 (model_context_window)', style: theme.textTheme.labelMedium?.copyWith(color: dsh.textTertiary)),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final w in windowPresets)
                ChoiceChip(
                  label: Text(w == null ? '默认' : formatContextWindow(w)),
                  selected: _codexWindow == w,
                  onSelected: _saving ? null : (_) => setState(() => _codexWindow = w),
                ),
              ActionChip(
                avatar: const Icon(AppIcons.configure, size: 15),
                label: Text(_codexWindow != null && !windowPresets.contains(_codexWindow) ? formatContextWindow(_codexWindow!) : '自定义'),
                onPressed: _saving ? null : () => unawaited(_editCodexCustom(isCompact: false)),
              ),
            ],
          ),
          const SizedBox(height: 14),
          Row(
            children: [
              Expanded(
                child: Text(
                  '自动压缩阈值：${_codexCompact == null ? '默认' : formatContextWindow(_codexCompact!)}',
                  style: theme.textTheme.labelMedium?.copyWith(color: dsh.textTertiary),
                ),
              ),
              TextButton(
                onPressed: _saving ? null : () => unawaited(_editCodexCustom(isCompact: true)),
                child: const Text('设置 / 清空'),
              ),
            ],
          ),
          const SizedBox(height: 14),
          FilledButton(
            onPressed: _saving
                ? null
                : () => unawaited(
                    _save(
                      {'modelContextWindow': _codexWindow, 'autoCompactTokenLimit': _codexCompact},
                      restart: true,
                      okText: '已更新 Codex 上下文配置',
                    ),
                  ),
            child: const Text('保存并重启 Codex 会话'),
          ),
        ],
      ),
    );
  }
}
