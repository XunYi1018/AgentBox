// AgentBox Layer-1 跨 Agent 持久化用量统计卡片与独立弹层（上游扩展缝）。
// 数据来源：`GET /dsh-go/v1/ecosystem/usage-stats?days=30`（全部来自无侵入被动遥测账本）。
import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../feel/feel.dart';
import '../../l10n/l10n.dart';
import '../../state/agent_backend_state.dart';
import '../chat/agent/agent_mark.dart';
import '../chat/agent/agent_usage_sheet.dart' show agentMoney;
import '../chat/run_info.dart' show speedFigure;
import '../chat/usage_sheet.dart' show UsageBar, UsageFigure, formatPercent, formatTokens;
import '../common/app_dialog.dart';
import '../common/app_sheet.dart';
import '../common/segmented_pill.dart';
import '../common/sheet_title_bar.dart';
import '../theme/app_icons.dart';
import '../theme/theme.dart';

/// 拉取当前活动 Host 上的跨 Agent 持久化用量统计账本（近 30 天 + 全量累计）。
final agentUsageStatsProvider = FutureProvider.autoDispose<AgentUsageStatsSnapshot?>((ref) async {
  final connection = ref.watch(agentBackendsConnectionProvider);
  if (connection == null) return null;
  try {
    return await connection.client.getAgentUsageStats(days: 30);
  } on DshRemoteException catch (e) {
    if (e.code == 'not-found' || e.code == 'agentbox-ops/unsupported') return null;
    rethrow;
  }
});

enum _UsagePeriod { today, last7d, allTime }

String _friendlyBackendLabel(String backendId, List<AgentBackendInfo>? backends) {
  final found = backends?.where((b) => b.id == backendId).firstOrNull?.label;
  if (found != null && found.isNotEmpty) return found;
  return switch (backendId) {
    'acp:agy' => 'Antigravity',
    'acp:mcode' => 'MiniMax Code',
    'acp:dsh' => 'DeepSeek Harness',
    'acp:pi' => 'Pi Agent',
    'claude' => 'Claude Code',
    'codex' => 'Codex',
    _ => backendId.replaceFirst('acp:', ''),
  };
}

String _formatCostMap(Map<String, double> cost) {
  if (cost.isEmpty) return '';
  return [
    for (final e in cost.entries)
      if (e.value > 0) agentMoney((amount: e.value, currency: e.key)),
  ].join(' + ');
}

/// 独立打开「全 Agent 用量统计」底部弹层（供 AgentsPage 等入口调用）。
Future<void> showAgentUsageLedgerSheet(BuildContext context) => showAppSheet<void>(
  context,
  isScrollControlled: true,
  builder: (sheet) => SafeArea(
    top: false,
    child: SingleChildScrollView(
      padding: const EdgeInsets.only(bottom: 24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          const SheetTitleBar('全 Agent 用量统计'),
          AgentUsageLedgerCard(inset: SheetTitleBar.inset, showSectionHeader: false),
        ],
      ),
    ),
  ),
);

/// 展示跨 Agent 累计用量统计卡片（可嵌入 `AgentUsageBody` 或独立弹层）。
class AgentUsageLedgerCard extends ConsumerStatefulWidget {
  const AgentUsageLedgerCard({
    super.key,
    required this.inset,
    this.showSectionHeader = true,
  });

  final double inset;
  final bool showSectionHeader;

  @override
  ConsumerState<AgentUsageLedgerCard> createState() => _AgentUsageLedgerCardState();
}

class _AgentUsageLedgerCardState extends ConsumerState<AgentUsageLedgerCard> {
  var _period = _UsagePeriod.today;
  var _resetting = false;

  Future<void> _refresh() async {
    Feel.tick();
    ref.invalidate(agentUsageStatsProvider);
  }

  Future<void> _confirmReset() async {
    final l10n = context.l10n;
    final ok = await showAppDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: const Text('清空累计用量统计'),
        content: const Text('将清零本机持久化记录的今日、近 7 天及历史多 Agent 用量统计，不影响对话记录与任何 Agent 配置。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog, false), child: Text(l10n.commonCancel)),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: DshColors.of(dialog).danger,
              foregroundColor: DshColors.of(dialog).onDanger,
            ),
            onPressed: () => Navigator.pop(dialog, true),
            child: const Text('清空'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    final connection = ref.read(agentBackendsConnectionProvider);
    if (connection == null) return;
    Feel.tick();
    setState(() => _resetting = true);
    try {
      await connection.client.resetAgentUsageStats();
      if (!mounted) return;
      ref.invalidate(agentUsageStatsProvider);
    } catch (err) {
      if (mounted) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text('清空失败：$err')));
      }
    } finally {
      if (mounted) setState(() => _resetting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final dsh = DshColors.of(context);
    final asyncStats = ref.watch(agentUsageStatsProvider);
    final backends = ref.watch(agentBackendsProvider.select((s) => s.value?.backends));
    final margin = EdgeInsets.symmetric(horizontal: widget.inset);

    return Column(
      key: const ValueKey('agent-usage-ledger-card'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (widget.showSectionHeader)
          Padding(
            padding: EdgeInsets.fromLTRB(widget.inset + 4, 0, widget.inset, 6),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    '全 Agent 累计统计',
                    style: theme.textTheme.labelMedium?.copyWith(color: dsh.textTertiary),
                  ),
                ),
                _TinyIconAction(
                  tooltip: '刷新统计',
                  icon: AppIcons.refresh,
                  onTap: _refresh,
                ),
                _TinyIconAction(
                  tooltip: '清空统计',
                  icon: AppIcons.delete,
                  onTap: _resetting ? null : () => unawaited(_confirmReset()),
                ),
              ],
            ),
          ),
        SheetGroup(
          margin: margin,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
              child: asyncStats.when(
                loading: () => Padding(
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      SizedBox.square(
                        dimension: 16,
                        child: CircularProgressIndicator(strokeWidth: 2, color: scheme.primary),
                      ),
                      const SizedBox(width: 10),
                      Text('正在加载用量账本…', style: theme.textTheme.bodySmall?.copyWith(color: dsh.textTertiary)),
                    ],
                  ),
                ),
                error: (err, _) => Row(
                  children: [
                    Expanded(
                      child: Text(
                        '读取用量统计失败：$err',
                        style: theme.textTheme.bodySmall?.copyWith(color: dsh.danger),
                      ),
                    ),
                    TextButton(onPressed: _refresh, child: const Text('重试')),
                  ],
                ),
                data: (stats) {
                  if (stats == null) {
                    return Text(
                      '当前宿主暂未启用持久用量账本（重启引擎或更新宿主后自动记录）。',
                      style: theme.textTheme.bodySmall?.copyWith(color: dsh.textTertiary),
                    );
                  }
                  final (bucket, agentRows) = switch (_period) {
                    _UsagePeriod.today => (stats.today, stats.byBackendToday),
                    _UsagePeriod.last7d => (stats.last7d, stats.byBackend7d),
                    _UsagePeriod.allTime => (stats.allTime, stats.byBackendAll),
                  };
                  final speed = speedFigure(bucket.tokensPerSec);
                  final costText = _formatCostMap(bucket.cost);
                  final notes = [
                    '${bucket.turns} 轮',
                    '${bucket.steps} 步',
                    if (bucket.changedFiles > 0) '改动 ${bucket.changedFiles} 文件',
                    if (bucket.cacheHitRate case final rate?) '缓存命中 ${formatPercent(rate)}',
                    if (bucket.reasoning > 0) '思考 ${formatTokens(bucket.reasoning)}',
                    if (costText.isNotEmpty) '花费 $costText',
                    if (bucket.estimatedTurns > 0 && bucket.exactTurns == 0)
                      '本地校准估算'
                    else if (bucket.estimatedTurns > 0)
                      '含 ${bucket.estimatedTurns} 轮估算',
                  ];
                  final maxAgentTokens = agentRows.fold<int>(
                    0,
                    (best, e) => e.bucket.total > best ? e.bucket.total : best,
                  );

                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: SegmentedPill<_UsagePeriod>(
                              key: const ValueKey('usage-ledger-period'),
                              height: 34,
                              segments: const [
                                PillSegment(_UsagePeriod.today, '今日'),
                                PillSegment(_UsagePeriod.last7d, '近 7 天'),
                                PillSegment(_UsagePeriod.allTime, '累计'),
                              ],
                              selected: _period,
                              onChanged: (next) {
                                Feel.tick();
                                setState(() => _period = next);
                              },
                            ),
                          ),
                          if (!widget.showSectionHeader) ...[
                            const SizedBox(width: 6),
                            _TinyIconAction(tooltip: '刷新统计', icon: AppIcons.refresh, onTap: _refresh),
                            _TinyIconAction(
                              tooltip: '清空统计',
                              icon: AppIcons.delete,
                              onTap: _resetting ? null : () => unawaited(_confirmReset()),
                            ),
                          ],
                        ],
                      ),
                      const SizedBox(height: 14),
                      if (bucket.isEmpty)
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 8),
                          child: Text(
                            _period == _UsagePeriod.today
                                ? '今日暂无对话用量记录，完成任意一轮 Agent 对话后自动累计。'
                                : '暂无用量记录，完成任意一轮 Agent 对话后自动统计。',
                            style: theme.textTheme.bodySmall?.copyWith(color: dsh.textTertiary),
                          ),
                        )
                      else ...[
                        Row(
                          children: [
                            Expanded(child: _LedgerStat(label: '总 Token', value: formatTokens(bucket.total))),
                            Expanded(child: _LedgerStat(label: '累计输入', value: formatTokens(bucket.billedInput))),
                            Expanded(child: _LedgerStat(label: '输出', value: formatTokens(bucket.output))),
                            Expanded(child: _LedgerStat(label: 'tokens/秒', value: speed ?? '—')),
                          ],
                        ),
                        const SizedBox(height: 10),
                        Text(
                          notes.join(' · '),
                          style: AppType.tabular(theme.textTheme.bodySmall!.copyWith(color: dsh.textTertiary)),
                        ),
                        if (agentRows.isNotEmpty) ...[
                          const SizedBox(height: 14),
                          Text(
                            '各 Agent 消耗',
                            style: theme.textTheme.labelMedium?.copyWith(color: dsh.textTertiary),
                          ),
                          const SizedBox(height: 8),
                          for (final (i, entry) in agentRows.indexed) ...[
                            if (i > 0) const SizedBox(height: 10),
                            _AgentBreakdownRow(
                              backendId: entry.key,
                              label: _friendlyBackendLabel(entry.key, backends),
                              bucket: entry.bucket,
                              fraction: maxAgentTokens > 0
                                  ? (entry.bucket.total / maxAgentTokens).clamp(0.0, 1.0)
                                  : 0.0,
                            ),
                          ],
                        ],
                        if (_period == _UsagePeriod.allTime && stats.byModel.isNotEmpty) ...[
                          const SizedBox(height: 14),
                          Text(
                            '常用模型',
                            style: theme.textTheme.labelMedium?.copyWith(color: dsh.textTertiary),
                          ),
                          const SizedBox(height: 6),
                          for (final entry in stats.byModel.take(5))
                            Padding(
                              padding: const EdgeInsets.symmetric(vertical: 3),
                              child: Row(
                                children: [
                                  Expanded(
                                    child: Text(
                                      entry.model ?? entry.key,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurface),
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  Text(
                                    [
                                      formatTokens(entry.bucket.total),
                                      if (speedFigure(entry.bucket.tokensPerSec) case final sp?) '$sp t/s',
                                    ].join(' · '),
                                    style: AppType.tabular(
                                      theme.textTheme.bodySmall!.copyWith(color: dsh.textTertiary),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                        ],
                      ],
                    ],
                  );
                },
              ),
            ),
          ],
        ),
      ],
    );
  }
}

class _LedgerStat extends StatelessWidget {
  const _LedgerStat({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        FittedBox(
          fit: BoxFit.scaleDown,
          alignment: Alignment.centerLeft,
          child: UsageFigure(
            value,
            style: theme.textTheme.titleLarge!.copyWith(fontSize: 19, height: 1.25, fontWeight: FontWeight.w500),
          ),
        ),
        const SizedBox(height: 2),
        Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: theme.textTheme.bodySmall?.copyWith(color: DshColors.of(context).textTertiary),
        ),
      ],
    );
  }
}

class _AgentBreakdownRow extends StatelessWidget {
  const _AgentBreakdownRow({
    required this.backendId,
    required this.label,
    required this.bucket,
    required this.fraction,
  });

  final String backendId;
  final String label;
  final AgentUsageBucket bucket;
  final double fraction;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final dsh = DshColors.of(context);
    final speed = speedFigure(bucket.tokensPerSec);
    final meta = [
      '${bucket.turns}轮',
      if (bucket.steps > 0) '${bucket.steps}步',
      if (bucket.changedFiles > 0) '${bucket.changedFiles}文件',
      if (bucket.cacheHitRate case final rate?)
        '缓存 ${formatPercent(rate)}'
      else if (bucket.cacheRead > 0)
        '缓存 ${formatTokens(bucket.cacheRead)}',
      if (speed != null) '$speed t/s',
    ].join(' · ');
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          children: [
            AgentMark(id: backendId, label: label, size: 22),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodyMedium?.copyWith(color: scheme.onSurface, fontWeight: FontWeight.w500),
              ),
            ),
            const SizedBox(width: 8),
            Text(
              formatTokens(bucket.total),
              style: AppType.tabular(theme.textTheme.bodyMedium!.copyWith(color: scheme.onSurface)),
            ),
          ],
        ),
        const SizedBox(height: 5),
        UsageBar(fraction: fraction, color: scheme.primary),
        if (meta.isNotEmpty) ...[
          const SizedBox(height: 4),
          Text(
            meta,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: AppType.tabular(theme.textTheme.labelSmall!.copyWith(color: dsh.textTertiary)),
          ),
        ],
      ],
    );
  }
}

class _TinyIconAction extends StatelessWidget {
  const _TinyIconAction({required this.tooltip, required this.icon, this.onTap});

  final String tooltip;
  final IconData icon;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final muted = DshColors.of(context).textTertiary;
    return Tooltip(
      message: tooltip,
      child: InkWell(
        onTap: onTap,
        customBorder: const CircleBorder(),
        child: Padding(
          padding: const EdgeInsets.all(6),
          child: Icon(icon, size: 16, color: onTap == null ? muted.withValues(alpha: 0.4) : muted),
        ),
      ),
    );
  }
}
