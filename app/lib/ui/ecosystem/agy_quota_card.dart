// AgentBox Layer-1 Antigravity 官方余量额度卡片（上游扩展缝）。
// 数据来源：`GET /dsh-go/v1/ecosystem/agy-quota`（宿主严格执行官方 `agy usage --json` 命令，纯 UI 桥梁）。
import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../feel/feel.dart';
import '../../state/agent_backend_state.dart';
import '../chat/usage_sheet.dart' show UsageBar, formatPercent;
import '../common/app_sheet.dart';
import '../common/list_page_row.dart';
import '../features/feature_format.dart' show formatWhen;
import '../theme/app_icons.dart';
import '../theme/theme.dart';

/// 按需拉取当前活动 Host 上官方 `agy usage --json` 的 Antigravity 余量额度。
final agyQuotaProvider = FutureProvider.autoDispose<AgyQuotaSnapshot?>((ref) async {
  final connection = ref.watch(agentBackendsConnectionProvider);
  if (connection == null) return null;
  try {
    return await connection.client.getAgyQuota();
  } on DshRemoteException catch (e) {
    if (e.code == 'not-found' || e.code == 'agentbox-ops/unsupported') return null;
    rethrow;
  }
});

String _friendlyGroupName(String name) {
  final lower = name.toLowerCase();
  if (lower.contains('gemini')) return 'Gemini 模型';
  if (lower.contains('claude') || lower.contains('gpt')) return 'Claude 与 GPT 模型';
  return name;
}

String _friendlyWindowLabel(AgyQuotaBucket b) => switch (b.window.toLowerCase()) {
  '5h' => '5 小时余量',
  'weekly' => '每周余量',
  'daily' => '每日余量',
  _ => b.name.isNotEmpty ? b.name : b.window,
};

String _bucketRemainingLabel(AgyQuotaBucket b) {
  if (b.remainingFraction case final frac?) {
    return '剩余 ${formatPercent(frac.clamp(0.0, 1.0))}';
  }
  if (b.remainingAmount case final rem?) {
    final remText = rem == rem.roundToDouble() ? rem.round().toString() : rem.toStringAsFixed(1);
    if (b.limitAmount case final lim? when lim > 0) {
      final limText = lim == lim.roundToDouble() ? lim.round().toString() : lim.toStringAsFixed(1);
      return '剩余 $remText / $limText';
    }
    return '剩余 $remText';
  }
  return '—';
}

double? _bucketFraction(AgyQuotaBucket b) {
  if (b.remainingFraction case final frac?) return frac.clamp(0.0, 1.0);
  if (b.remainingAmount case final rem?) {
    if (b.limitAmount case final lim? when lim > 0) return (rem / lim).clamp(0.0, 1.0);
  }
  return null;
}

Color _remainingColor(BuildContext context, double remaining) {
  final dsh = DshColors.of(context);
  if (remaining < 0.15) return dsh.danger;
  if (remaining < 0.35) return dsh.warning;
  return dsh.success;
}

/// 生成概览行紧凑余量摘要（如 `5h 剩余 56% · 周 剩余 69%`）。
String? agyQuotaCompactSummary(AgyQuotaSnapshot? snapshot) {
  if (snapshot == null || !snapshot.ok || !snapshot.hasBuckets) return null;
  final primary = snapshot.groups.firstWhere(
    (g) => g.name.toLowerCase().contains('gemini') && g.buckets.isNotEmpty,
    orElse: () => snapshot.groups.firstWhere((g) => g.buckets.isNotEmpty),
  );
  final parts = <String>[];
  for (final b in primary.buckets.take(2)) {
    final prefix = switch (b.window.toLowerCase()) {
      '5h' => '5h',
      'weekly' => '周',
      'daily' => '日',
      _ => '',
    };
    final rem = b.remainingFraction != null
        ? formatPercent(b.remainingFraction!.clamp(0.0, 1.0))
        : _bucketRemainingLabel(b).replaceFirst('剩余 ', '');
    parts.add(prefix.isEmpty ? '剩余 $rem' : '$prefix 剩余 $rem');
  }
  return parts.isEmpty ? null : parts.join(' · ');
}

/// Antigravity 官方 CLI 余量额度卡片（支持嵌入 `AgentUsageBody` 弹层或 `AgentSettingsPage`）。
class AgyQuotaCard extends ConsumerStatefulWidget {
  const AgyQuotaCard({
    super.key,
    required this.inset,
    this.asListCard = false,
  });

  final double inset;

  /// 为 true 时使用 `ListPageCard` 容器（用于 `AgentSettingsPage`），否则使用 `SheetGroup`。
  final bool asListCard;

  @override
  ConsumerState<AgyQuotaCard> createState() => _AgyQuotaCardState();
}

class _AgyQuotaCardState extends ConsumerState<AgyQuotaCard> {
  AgyQuotaSnapshot? _forced;
  var _refreshing = false;
  String? _refreshError;

  Future<void> _refreshNow() async {
    final connection = ref.read(agentBackendsConnectionProvider);
    if (connection == null || _refreshing) return;
    Feel.tick();
    setState(() {
      _refreshing = true;
      _refreshError = null;
    });
    try {
      final fresh = await connection.client.getAgyQuota(refresh: true);
      if (mounted) setState(() => _forced = fresh);
      ref.invalidate(agyQuotaProvider);
    } catch (err) {
      if (mounted) setState(() => _refreshError = '$err');
    } finally {
      if (mounted) setState(() => _refreshing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final dsh = DshColors.of(context);
    final asyncQuota = ref.watch(agyQuotaProvider);
    final effectiveAsync = _forced != null ? AsyncValue.data(_forced) : asyncQuota;

    final body = Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
      child: effectiveAsync.when(
        loading: () => Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox.square(
                dimension: 15,
                child: CircularProgressIndicator(strokeWidth: 2, color: scheme.primary),
              ),
              const SizedBox(width: 10),
              Text(
                '正在通过官方 agy usage 查询余量额度…',
                style: theme.textTheme.bodySmall?.copyWith(color: dsh.textTertiary),
              ),
            ],
          ),
        ),
        error: (err, _) => Row(
          children: [
            Expanded(
              child: Text(
                '查询 Antigravity 余量失败：$err',
                style: theme.textTheme.bodySmall?.copyWith(color: dsh.danger),
              ),
            ),
            TextButton(onPressed: _refreshNow, child: const Text('重试')),
          ],
        ),
        data: (quota) {
          if (quota == null) {
            return Text(
              '当前宿主暂未支持 Antigravity 余量额度接口，重启或升级宿主后生效。',
              style: theme.textTheme.bodySmall?.copyWith(color: dsh.textTertiary),
            );
          }
          if (!quota.ok) {
            final tone = quota.status == 'api-key-mode' ? dsh.textTertiary : dsh.warning;
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  quota.error ?? '暂时无法获取 Antigravity 余量额度',
                  style: theme.textTheme.bodySmall?.copyWith(color: tone),
                ),
                if (quota.status == 'api-key-mode') ...[
                  const SizedBox(height: 4),
                  Text(
                    '当前使用 Gemini API Key 模式，请在 Google AI Studio 查看配额。',
                    style: theme.textTheme.labelSmall?.copyWith(color: dsh.textTertiary),
                  ),
                ],
              ],
            );
          }
          if (!quota.hasBuckets) {
            return Text(
              quota.summaryText.isNotEmpty
                  ? quota.summaryText
                  : (quota.description.isNotEmpty ? quota.description : '官方 CLI 未返回分组配额数据。'),
              style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
            );
          }

          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              if (_refreshError != null) ...[
                Text(
                  '刷新失败：$_refreshError',
                  style: theme.textTheme.labelSmall?.copyWith(color: dsh.danger),
                ),
                const SizedBox(height: 8),
              ],
              for (final (gi, group) in quota.groups.indexed) ...[
                if (gi > 0) ...[
                  const SizedBox(height: 12),
                  Divider(height: 1, color: scheme.outlineVariant.withValues(alpha: 0.45)),
                  const SizedBox(height: 12),
                ],
                _QuotaGroupSection(group: group),
              ],
              const SizedBox(height: 10),
              Text(
                [
                  '数据来自官方 agy usage --json',
                  if (quota.fetchedAt > 0) '更新于 ${formatWhen(DateTime.fromMillisecondsSinceEpoch(quota.fetchedAt))}',
                ].join(' · '),
                style: theme.textTheme.labelSmall?.copyWith(color: dsh.textTertiary),
              ),
            ],
          );
        },
      ),
    );

    if (widget.asListCard) {
      return Column(
        key: const ValueKey('agy-quota-card'),
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 12, 6),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    'Antigravity 余量额度',
                    style: theme.textTheme.labelMedium?.copyWith(color: dsh.textTertiary),
                  ),
                ),
                _QuotaRefreshButton(refreshing: _refreshing, onTap: _refreshNow),
              ],
            ),
          ),
          ListPageCard(children: [body]),
        ],
      );
    }

    return Column(
      key: const ValueKey('agy-quota-card'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: EdgeInsets.fromLTRB(widget.inset + 4, 0, widget.inset, 6),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  'Antigravity 余量额度',
                  style: theme.textTheme.labelMedium?.copyWith(color: dsh.textTertiary),
                ),
              ),
              _QuotaRefreshButton(refreshing: _refreshing, onTap: _refreshNow),
            ],
          ),
        ),
        SheetGroup(
          margin: EdgeInsets.symmetric(horizontal: widget.inset),
          children: [body],
        ),
      ],
    );
  }
}

class _QuotaGroupSection extends StatelessWidget {
  const _QuotaGroupSection({required this.group});

  final AgyQuotaGroup group;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final dsh = DshColors.of(context);
    final modelHint = group.description.replaceFirst(RegExp(r'^Models within this group:\s*', caseSensitive: false), '').trim();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          _friendlyGroupName(group.name),
          style: theme.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w600, color: scheme.onSurface),
        ),
        if (modelHint.isNotEmpty) ...[
          const SizedBox(height: 2),
          Text(
            modelHint,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.labelSmall?.copyWith(color: dsh.textTertiary),
          ),
        ],
        const SizedBox(height: 10),
        for (final (bi, bucket) in group.buckets.indexed) ...[
          if (bi > 0) const SizedBox(height: 10),
          _QuotaBucketRow(bucket: bucket),
        ],
      ],
    );
  }
}

class _QuotaBucketRow extends StatelessWidget {
  const _QuotaBucketRow({required this.bucket});

  final AgyQuotaBucket bucket;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final frac = _bucketFraction(bucket);
    final barColor = frac != null ? _remainingColor(context, frac) : theme.colorScheme.primary;
    final detail = [
      _bucketRemainingLabel(bucket),
      if (bucket.resetTime case final at?) '${formatWhen(at)} 重置',
    ].join(' · ');
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.baseline,
          textBaseline: TextBaseline.alphabetic,
          children: [
            Text(
              _friendlyWindowLabel(bucket),
              style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                detail,
                textAlign: TextAlign.end,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: AppType.tabular(
                  theme.textTheme.bodySmall!.copyWith(
                    color: (frac != null && frac < 0.35) ? barColor : theme.colorScheme.onSurface,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
            ),
          ],
        ),
        if (frac != null) ...[
          const SizedBox(height: 6),
          UsageBar(fraction: frac, color: barColor),
        ],
      ],
    );
  }
}

class _QuotaRefreshButton extends StatelessWidget {
  const _QuotaRefreshButton({required this.refreshing, required this.onTap});

  final bool refreshing;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final muted = DshColors.of(context).textTertiary;
    return Tooltip(
      message: '刷新官方余量额度',
      child: InkWell(
        onTap: refreshing ? null : onTap,
        customBorder: const CircleBorder(),
        child: Padding(
          padding: const EdgeInsets.all(6),
          child: refreshing
              ? SizedBox.square(
                  dimension: 14,
                  child: CircularProgressIndicator(strokeWidth: 1.8, color: muted),
                )
              : Icon(AppIcons.refresh, size: 16, color: muted),
        ),
      ),
    );
  }
}
