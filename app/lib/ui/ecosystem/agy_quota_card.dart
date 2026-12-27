// AgentBox Layer-1 多 Agent 官方余量额度与刷新倒计时卡片（上游扩展缝）。
// 数据来源：
// - Antigravity (`acp:agy`)：`GET /dsh-go/v1/ecosystem/agy-quota`（宿主严格执行官方 `agy usage --json`）
// - MiniMax Code (`acp:mcode`)：`GET /dsh-go/v1/ecosystem/agent-quota?agent=acp:mcode`（官方 OpenPlatform `coding_plan/remains`）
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

/// 是否支持主动查询官方余量额度（Claude / Codex 另走会话实时 `rateLimits` 推送）。
bool supportsAgentQuota(String backendId) => backendId == 'acp:agy' || backendId == 'acp:mcode';

/// 指定 Agent 的余量额度标题。
String agentQuotaTitle(String backendId) => switch (backendId) {
  'acp:agy' => 'Antigravity 余量额度',
  'acp:mcode' => 'MiniMax 余量额度',
  _ => '余量额度',
};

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

/// 按需拉取指定 Agent（`acp:agy` / `acp:mcode`）的官方余量额度。
final agentQuotaProvider = FutureProvider.autoDispose.family<AgyQuotaSnapshot?, String>((ref, backendId) async {
  if (backendId == 'acp:agy') {
    return ref.watch(agyQuotaProvider.future);
  }
  final connection = ref.watch(agentBackendsConnectionProvider);
  if (connection == null || !supportsAgentQuota(backendId)) return null;
  try {
    return await connection.client.getAgentQuota(backendId);
  } on DshRemoteException catch (e) {
    if (e.code == 'not-found' || e.code == 'agentbox-ops/unsupported') return null;
    rethrow;
  }
});

/// 格式化剩余刷新倒计时：`6天9小时后刷新` / `4小时18分后刷新` / `28分钟后刷新` / `即将刷新`。
String formatRefreshCountdown(DateTime resetTime, {DateTime? now}) {
  final diff = resetTime.difference(now ?? DateTime.now());
  if (diff.isNegative || diff.inSeconds <= 0) return '已到刷新时间';
  if (diff.inSeconds < 60) return '即将刷新';
  final totalMinutes = (diff.inSeconds + 59) ~/ 60;
  final days = totalMinutes ~/ (24 * 60);
  final hours = (totalMinutes % (24 * 60)) ~/ 60;
  final minutes = totalMinutes % 60;
  if (days > 0) {
    return hours > 0 ? '$days天$hours小时后刷新' : '$days天后刷新';
  }
  if (hours > 0) {
    return minutes > 0 ? '$hours小时$minutes分后刷新' : '$hours小时后刷新';
  }
  return '$minutes分钟后刷新';
}

/// 组合剩余刷新倒计时与具体重置时刻（如 `4小时18分后刷新 · 今天 04:47`）。
String formatQuotaResetLine(DateTime resetTime, {DateTime? now}) {
  final countdown = formatRefreshCountdown(resetTime, now: now);
  final when = formatWhen(resetTime);
  if (countdown == '已到刷新时间') return '$countdown（原定 $when）';
  return '$countdown · $when';
}

String _friendlyGroupName(String name) {
  final lower = name.toLowerCase();
  if (lower.contains('gemini')) return 'Gemini 模型';
  if (lower.contains('claude') || lower.contains('gpt')) return 'Claude 与 GPT 模型';
  if (lower.contains('minimax')) return name;
  return name;
}

String _friendlyWindowLabel(AgyQuotaBucket b) => switch (b.window.toLowerCase()) {
  '5h' => '5 小时余量',
  'weekly' => '每周余量',
  'daily' => '每日余量',
  _ => b.name.isNotEmpty ? b.name : b.window,
};

String _bucketRemainingLabel(AgyQuotaBucket b) {
  if (b.unlimited) return '不限量';
  if (b.remainingAmount case final rem?) {
    final remText = rem == rem.roundToDouble() ? rem.round().toString() : rem.toStringAsFixed(1);
    if (b.limitAmount case final lim? when lim > 0) {
      final limText = lim == lim.roundToDouble() ? lim.round().toString() : lim.toStringAsFixed(1);
      if (b.remainingFraction != null) {
        return '剩余 ${formatPercent(b.remainingFraction!.clamp(0.0, 1.0))} ($remText/$limText)';
      }
      return '剩余 $remText / $limText';
    }
    return '剩余 $remText';
  }
  if (b.remainingFraction case final frac?) {
    return '剩余 ${formatPercent(frac.clamp(0.0, 1.0))}';
  }
  return '—';
}

double? _bucketFraction(AgyQuotaBucket b) {
  if (b.unlimited) return 1.0;
  if (b.remainingFraction case final frac?) return frac.clamp(0.0, 1.0);
  if (b.remainingAmount case final rem?) {
    if (b.limitAmount case final lim? when lim > 0) return (rem / lim).clamp(0.0, 1.0);
  }
  return null;
}

Color _remainingColor(BuildContext context, double remaining, {bool unlimited = false}) {
  final dsh = DshColors.of(context);
  if (unlimited) return dsh.success;
  if (remaining < 0.15) return dsh.danger;
  if (remaining < 0.35) return dsh.warning;
  return dsh.success;
}

String _sourceLabel(String backendId, AgyQuotaSnapshot quota) {
  if (backendId == 'acp:mcode' || quota.agent == 'acp:mcode') {
    return '数据来自 MiniMax 官方 Token Plan 接口';
  }
  return '数据来自官方 agy usage --json';
}

/// 生成概览行紧凑余量与刷新时间摘要（如 `5h 剩余 85% · 2小时53分后刷新` 或 `5h 剩余 56% · 周 剩余 69%`）。
String? agentQuotaCompactSummary(AgyQuotaSnapshot? snapshot, {DateTime? now}) {
  if (snapshot == null || !snapshot.ok || !snapshot.hasBuckets) return null;
  final primary = snapshot.groups.firstWhere(
    (g) => (g.name.toLowerCase().contains('gemini') || g.name.toLowerCase().contains('token plan')) && g.buckets.isNotEmpty,
    orElse: () => snapshot.groups.firstWhere((g) => g.buckets.isNotEmpty),
  );
  final first = primary.buckets.first;
  String shortLabel(AgyQuotaBucket b) {
    final prefix = switch (b.window.toLowerCase()) {
      '5h' => '5h',
      'weekly' => '周',
      'daily' => '日',
      _ => '',
    };
    if (b.unlimited) return prefix.isEmpty ? '不限量' : '$prefix 不限量';
    final rem = b.remainingFraction != null
        ? formatPercent(b.remainingFraction!.clamp(0.0, 1.0))
        : _bucketRemainingLabel(b).replaceFirst('剩余 ', '');
    return prefix.isEmpty ? '剩余 $rem' : '$prefix 剩余 $rem';
  }

  final parts = <String>[shortLabel(first)];
  if (first.resetTime case final at?) {
    parts.add(formatRefreshCountdown(at, now: now));
  } else if (primary.buckets.length > 1) {
    parts.add(shortLabel(primary.buckets[1]));
  }
  return parts.join(' · ');
}

/// 兼容旧名：Antigravity 概览行余量摘要。
String? agyQuotaCompactSummary(AgyQuotaSnapshot? snapshot, {DateTime? now}) =>
    agentQuotaCompactSummary(snapshot, now: now);

/// 兼容旧名：Antigravity 专用余量额度卡片。
class AgyQuotaCard extends StatelessWidget {
  const AgyQuotaCard({
    super.key,
    required this.inset,
    this.asListCard = false,
  });

  final double inset;
  final bool asListCard;

  @override
  Widget build(BuildContext context) => AgentQuotaCard(
    backendId: 'acp:agy',
    inset: inset,
    asListCard: asListCard,
  );
}

/// 通用多 Agent 官方余量额度与刷新倒计时卡片（支持嵌入 `AgentUsageBody` 弹层或 `AgentSettingsPage`）。
class AgentQuotaCard extends ConsumerStatefulWidget {
  const AgentQuotaCard({
    super.key,
    required this.backendId,
    required this.inset,
    this.asListCard = false,
  });

  final String backendId;
  final double inset;

  /// 为 true 时使用 `ListPageCard` 容器（用于 `AgentSettingsPage`），否则使用 `SheetGroup`。
  final bool asListCard;

  @override
  ConsumerState<AgentQuotaCard> createState() => _AgentQuotaCardState();
}

class _AgentQuotaCardState extends ConsumerState<AgentQuotaCard> {
  AgyQuotaSnapshot? _forced;
  var _refreshing = false;
  String? _refreshError;
  Timer? _countdownTicker;

  @override
  void initState() {
    super.initState();
    _countdownTicker = Timer.periodic(const Duration(minutes: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void didUpdateWidget(covariant AgentQuotaCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.backendId != widget.backendId) {
      _forced = null;
      _refreshError = null;
      _refreshing = false;
    }
  }

  @override
  void dispose() {
    _countdownTicker?.cancel();
    super.dispose();
  }

  Future<void> _refreshNow() async {
    final connection = ref.read(agentBackendsConnectionProvider);
    if (connection == null || _refreshing) return;
    final requestedBackend = widget.backendId;
    Feel.tick();
    setState(() {
      _refreshing = true;
      _refreshError = null;
    });
    try {
      final fresh = requestedBackend == 'acp:agy'
          ? await connection.client.getAgyQuota(refresh: true)
          : await connection.client.getAgentQuota(requestedBackend, refresh: true);
      if (!mounted) return;
      if (widget.backendId == requestedBackend) {
        setState(() => _forced = fresh);
      }
      // agentQuotaProvider('acp:agy') watches agyQuotaProvider.future, so one invalidation refreshes both.
      if (requestedBackend == 'acp:agy') {
        ref.invalidate(agyQuotaProvider);
      } else {
        ref.invalidate(agentQuotaProvider(requestedBackend));
      }
    } catch (err) {
      if (mounted && widget.backendId == requestedBackend) {
        setState(() => _refreshError = '$err');
      }
    } finally {
      if (mounted && widget.backendId == requestedBackend) {
        setState(() => _refreshing = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final dsh = DshColors.of(context);
    final title = agentQuotaTitle(widget.backendId);
    final asyncQuota = ref.watch(agentQuotaProvider(widget.backendId));
    final effectiveAsync = _forced != null ? AsyncValue.data(_forced) : asyncQuota;
    final cardKey = widget.backendId == 'acp:agy'
        ? const ValueKey('agy-quota-card')
        : ValueKey('agent-quota-card-${widget.backendId}');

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
              Flexible(
                child: Text(
                  widget.backendId == 'acp:mcode'
                      ? '正在查询 MiniMax 套餐余量与刷新时间…'
                      : '正在通过官方 agy usage 查询余量额度…',
                  style: theme.textTheme.bodySmall?.copyWith(color: dsh.textTertiary),
                ),
              ),
            ],
          ),
        ),
        error: (err, _) => Row(
          children: [
            Expanded(
              child: Text(
                '查询$title失败：$err',
                style: theme.textTheme.bodySmall?.copyWith(color: dsh.danger),
              ),
            ),
            TextButton(onPressed: _refreshNow, child: const Text('重试')),
          ],
        ),
        data: (quota) {
          if (quota == null) {
            return Text(
              '当前宿主暂未支持$title接口，重启或升级宿主后生效。',
              style: theme.textTheme.bodySmall?.copyWith(color: dsh.textTertiary),
            );
          }
          if (!quota.ok) {
            final muted = quota.status == 'api-key-mode' || quota.status == 'not-subscribed';
            final tone = muted ? dsh.textTertiary : dsh.warning;
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  quota.error ?? '暂时无法获取$title',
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
                  : (quota.description.isNotEmpty ? quota.description : '官方接口暂未返回分组配额数据。'),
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
                  _sourceLabel(widget.backendId, quota),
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
        key: cardKey,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 12, 6),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    title,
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
      key: cardKey,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: EdgeInsets.fromLTRB(widget.inset + 4, 0, widget.inset, 6),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  title,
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
          if (bi > 0) const SizedBox(height: 12),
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
    final dsh = DshColors.of(context);
    final frac = _bucketFraction(bucket);
    final barColor = frac != null
        ? _remainingColor(context, frac, unlimited: bucket.unlimited)
        : theme.colorScheme.primary;
    final remainingText = _bucketRemainingLabel(bucket);
    final resetLine = bucket.resetTime == null ? null : formatQuotaResetLine(bucket.resetTime!);
    final highlightColor = bucket.unlimited
        ? dsh.success
        : ((frac != null && frac < 0.35) ? barColor : theme.colorScheme.onSurface);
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
                remainingText,
                textAlign: TextAlign.end,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: AppType.tabular(
                  theme.textTheme.bodySmall!.copyWith(
                    color: highlightColor,
                    fontWeight: FontWeight.w600,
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
        if (resetLine != null) ...[
          const SizedBox(height: 5),
          Text(
            resetLine,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: AppType.tabular(
              theme.textTheme.labelSmall!.copyWith(color: dsh.textTertiary),
            ),
          ),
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
    final dsh = DshColors.of(context);
    return SizedBox(
      width: 30,
      height: 28,
      child: IconButton(
        padding: EdgeInsets.zero,
        tooltip: '刷新余量额度',
        onPressed: refreshing ? null : onTap,
        icon: refreshing
            ? SizedBox.square(
                dimension: 14,
                child: CircularProgressIndicator(strokeWidth: 1.8, color: dsh.textTertiary),
              )
            : Icon(AppIcons.refresh, size: 16, color: dsh.textTertiary),
      ),
    );
  }
}
