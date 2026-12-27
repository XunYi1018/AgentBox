import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../feel/feel.dart';
import '../../runtime/runtime_bridge.dart';
import '../../runtime/runtime_state.dart';
import '../../state/access_state.dart';
import '../../state/android_features.dart';
import '../theme/app_icons.dart';
import '../theme/theme.dart';
import 'settings_widgets.dart';

/// Root / Shizuku 一键完成全部系统权限授权卡片。
/// 同时嵌入「设置 › 系统权限」与「设置 › 容器与引擎」中，支持实时检测
/// Root 与 Shizuku 状态、触发 Shizuku 授权并一键批量完成系统授权与状态刷新。
class PrivilegedGrantCard extends ConsumerStatefulWidget {
  const PrivilegedGrantCard({super.key, this.onGranted});

  final VoidCallback? onGranted;

  @override
  ConsumerState<PrivilegedGrantCard> createState() => _PrivilegedGrantCardState();
}

class _PrivilegedGrantCardState extends ConsumerState<PrivilegedGrantCard> {
  PrivilegedGrantStatus? _status;
  PrivilegedGrantResult? _lastResult;
  bool _loadingStatus = true;
  bool _busy = false;
  bool _includeAccessibility = true;
  String? _statusError;

  @override
  void initState() {
    super.initState();
    unawaited(_refreshStatus());
  }

  Future<void> _refreshStatus() async {
    if (!mounted) return;
    setState(() {
      _loadingStatus = true;
      _statusError = null;
    });
    try {
      final s = await ref.read(runtimeBridgeProvider).privilegedGrantStatus();
      if (!mounted) return;
      setState(() => _status = s);
    } on Object catch (e) {
      if (mounted) setState(() => _statusError = '检测特权状态失败：$e');
    } finally {
      if (mounted) setState(() => _loadingStatus = false);
    }
  }

  void _snack(String text) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    messenger
      ?..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _requestShizukuAndRefresh() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final resp = await ref.read(runtimeBridgeProvider).requestShizukuPermission();
      await _refreshStatus();
      if (!mounted) return;
      if (resp.granted) {
        Feel.tick();
        _snack('已获得 Shizuku 授权，现在可以一键完成全部权限授权');
      } else {
        final tip = switch (resp.reason) {
          'shizukuMissing' => '未安装 Shizuku（或未启用 Sui 模块）',
          'shizukuStopped' => 'Shizuku 服务尚未启动，请先打开 Shizuku 启动服务',
          'denied' => '已取消或拒绝 Shizuku 授权',
          'timeout' => '等待 Shizuku 授权超时',
          _ => '未能获取 Shizuku 授权',
        };
        _snack(tip);
      }
    } on Object catch (e) {
      _snack('申请 Shizuku 授权失败：$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _runGrant(String channel) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final bridge = ref.read(runtimeBridgeProvider);
      final result = await bridge.grantAllPermissions(
        channel: channel,
        includeAccessibility: _includeAccessibility,
      );
      if (!mounted) return;
      setState(() => _lastResult = result);

      // 若成功执行小米后台弹出与自启动 appops，一并标记厂商开关已处理
      if (result.xiaomiOpsGranted) {
        final visited = ref.read(accessVisitedProvider.notifier);
        unawaited(visited.mark(AccessItem.vendorBackground));
        unawaited(visited.mark(AccessItem.autostart));
        unawaited(visited.mark(AccessItem.popup));
      }

      // 立即刷新权限读数与电池白名单状态，让界面实时反映为「已开启」
      ref.invalidate(batteryExemptProvider);
      unawaited(ref.read(accessReadingsProvider.notifier).refresh());
      widget.onGranted?.call();

      if (result.ok) {
        Feel.finished();
        final via = result.channel == 'root' ? 'Root' : 'Shizuku';
        _snack('已通过 $via 完成 ${result.grantedCount}/${result.totalCount} 项系统授权');
      } else {
        _snack(result.error ?? '一键授权未能完成，请检查 Root 或 Shizuku 状态');
      }
    } catch (e) {
      _snack('一键授权出错：$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  String _shizukuLabel(PrivilegedGrantStatus s) {
    if (s.shizukuGranted) {
      final uidTag = s.shizukuUid != null ? 'UID ${s.shizukuUid}' : '已授权';
      return 'Shizuku 已就绪（$uidTag）';
    }
    if (s.shizukuRunning) return 'Shizuku 运行中（待授权）';
    if (s.shizukuInstalled) return 'Shizuku 未启动';
    return 'Shizuku 未安装';
  }

  @override
  Widget build(BuildContext context) {
    if (!ref.watch(androidSystemFeaturesProvider)) return const SizedBox.shrink();
    final colors = DshColors.of(context);
    final theme = Theme.of(context);
    final status = _status;

    return SettingsSection(
      key: const ValueKey('privileged-grant-section'),
      title: '特权一键授权（Root / Shizuku）',
      footer: const Text(
        '通过已授权的 Root (su) 或 Shizuku 通道一次性授予所有文件访问、通知、电池白名单、后台运行、'
        '悬浮窗、解除受限制设置、麦克风/相机、使用情况、小米后台弹出与无障碍服务（安全追加，不会覆盖你原有的无障碍服务）。',
      ),
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // 通道实时状态胶囊行
              Row(
                children: [
                  Expanded(
                    child: Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        _ChannelBadge(
                          label: _loadingStatus
                              ? '检测 Root…'
                              : (status?.rootAvailable == true ? 'Root 已就绪' : 'Root 未就绪'),
                          active: status?.rootAvailable == true,
                        ),
                        _ChannelBadge(
                          label: _loadingStatus ? '检测 Shizuku…' : _shizukuLabel(status ?? const PrivilegedGrantStatus()),
                          active: status?.shizukuGranted == true,
                          warn: status != null && status.shizukuRunning && !status.shizukuGranted,
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    key: const ValueKey('privileged-grant-refresh'),
                    tooltip: '重新检测 Root 与 Shizuku',
                    onPressed: (_busy || _loadingStatus) ? null : () => unawaited(_refreshStatus()),
                    icon: const Icon(AppIcons.regenerate, size: 18),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              // 无障碍开关选项
              Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('同时启用无障碍服务（手机操控）', style: theme.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w500)),
                        const SizedBox(height: 2),
                        Text(
                          '安全追加至系统无障碍列表，保留已有服务',
                          style: theme.textTheme.bodySmall?.copyWith(color: colors.textTertiary),
                        ),
                      ],
                    ),
                  ),
                  Switch.adaptive(
                    key: const ValueKey('privileged-grant-a11y-toggle'),
                    value: _includeAccessibility,
                    onChanged: _busy ? null : (v) => setState(() => _includeAccessibility = v),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              // 一键授权按钮区
              if (_busy)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 8),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)),
                      SizedBox(width: 10),
                      Text('正在批量写入系统权限并验真…'),
                    ],
                  ),
                )
              else
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    if (status?.rootAvailable == true)
                      FilledButton.icon(
                        key: const ValueKey('privileged-grant-root-btn'),
                        onPressed: () => unawaited(_runGrant('root')),
                        icon: const Icon(AppIcons.permissions, size: 18),
                        label: const Text('Root 一键完成全部授权'),
                      ),
                    if (status?.shizukuGranted == true)
                      (status?.rootAvailable == true ? FilledButton.tonalIcon : FilledButton.icon)(
                        key: const ValueKey('privileged-grant-shizuku-btn'),
                        onPressed: () => unawaited(_runGrant('shizuku')),
                        icon: const Icon(AppIcons.verified, size: 18),
                        label: const Text('Shizuku 一键完成全部授权'),
                      )
                    else if (status?.shizukuRunning == true)
                      OutlinedButton.icon(
                        key: const ValueKey('privileged-grant-shizuku-req-btn'),
                        onPressed: () => unawaited(_requestShizukuAndRefresh()),
                        icon: const Icon(AppIcons.permissions, size: 18),
                        label: const Text('申请 Shizuku 授权'),
                      ),
                    if (!_loadingStatus && status != null && !status.anyReady && !status.shizukuRunning)
                      OutlinedButton.icon(
                        key: const ValueKey('privileged-grant-retry-btn'),
                        onPressed: () => unawaited(_refreshStatus()),
                        icon: const Icon(AppIcons.regenerate, size: 18),
                        label: const Text('重新检测 Root / Shizuku'),
                      ),
                  ],
                ),
              if (_statusError != null) ...[
                const SizedBox(height: 10),
                Text(
                  _statusError!,
                  style: theme.textTheme.bodySmall?.copyWith(color: colors.danger),
                ),
              ],
              // 最近一次授权明细回执
              if (_lastResult != null) ...[
                const SizedBox(height: 12),
                _GrantResultSummary(result: _lastResult!),
              ],
            ],
          ),
        ),
      ],
    );
  }
}

class _ChannelBadge extends StatelessWidget {
  const _ChannelBadge({required this.label, required this.active, this.warn = false});

  final String label;
  final bool active;
  final bool warn;

  @override
  Widget build(BuildContext context) {
    final colors = DshColors.of(context);
    final scheme = Theme.of(context).colorScheme;
    final bg = active
        ? colors.successContainer
        : warn
        ? colors.warningContainer
        : scheme.surfaceContainerHighest;
    final fg = active
        ? colors.onSuccessContainer
        : warn
        ? colors.onWarningContainer
        : scheme.onSurfaceVariant;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(active ? AppIcons.done : AppIcons.permissions, size: 14, color: fg),
          const SizedBox(width: 5),
          Text(
            label,
            style: Theme.of(context).textTheme.labelMedium?.copyWith(color: fg, fontWeight: FontWeight.w600),
          ),
        ],
      ),
    );
  }
}

class _GrantResultSummary extends StatelessWidget {
  const _GrantResultSummary({required this.result});

  final PrivilegedGrantResult result;

  @override
  Widget build(BuildContext context) {
    final colors = DshColors.of(context);
    final theme = Theme.of(context);
    if (!result.ok && result.items.isEmpty) {
      return Container(
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: colors.dangerContainer,
          borderRadius: BorderRadius.circular(10),
        ),
        child: Text(
          result.error ?? '授权失败',
          style: theme.textTheme.bodySmall?.copyWith(color: colors.onDangerContainer),
        ),
      );
    }
    final via = result.channel == 'root' ? 'Root' : 'Shizuku';
    final scheme = theme.colorScheme;
    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest.withValues(alpha: 0.55),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '最近一次通过 $via 授权：${result.grantedCount}/${result.totalCount} 项已生效',
            style: theme.textTheme.labelMedium?.copyWith(fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final item in result.items)
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                  decoration: BoxDecoration(
                    color: item.ok ? colors.successContainer : colors.dangerContainer,
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text(
                    '${item.ok ? "✓" : "×"} ${item.title}',
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: item.ok ? colors.onSuccessContainer : colors.onDangerContainer,
                    ),
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }
}
