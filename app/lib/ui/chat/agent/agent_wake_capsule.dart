// 聊天页底部输入框上方的「一键唤醒」玻璃胶囊。
//
// 当当前 Agent 尚未拉起会话（新建未预热、或历史对话处于休眠态）且已连上 Host 时展示；
// 唤醒走原生零消耗会话建立/恢复（不发送任何消息、不消耗 Token），就绪后平滑收起。

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../feel/feel.dart';
import '../../../l10n/l10n.dart';
import '../../../state/agent_backend_state.dart';
import '../../common/smooth_size.dart';
import '../../theme/app_icons.dart';
import '../../theme/theme.dart';
import 'agent_mode_sheet.dart' show AgentModeCapsule;

/// 放置在 `AgentModeCapsule` 旁的紧凑唤醒胶囊。
class AgentWakeCapsule extends ConsumerWidget {
  const AgentWakeCapsule({super.key, required this.view, required this.label});

  final AgentChatView view;
  final String label;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (view.started) return const SizedBox.shrink();
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final waking = view.opening;
    final text = waking
        ? l10n.agentWaking
        : view.asleep
        ? '唤醒对话'
        : '唤醒 $label';
    final tooltip = waking ? l10n.agentWaking : '立即唤醒当前 Agent（不发送消息、不消耗 Token）';

    void onTap() {
      if (waking) return;
      Feel.tick();
      unawaited(ref.read(agentChatProvider.notifier).wake());
    }

    final content = ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 184),
      child: SizedBox(
        height: AgentModeCapsule.height,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (waking)
                SizedBox.square(
                  dimension: 13,
                  child: CircularProgressIndicator(strokeWidth: 1.7, color: scheme.primary),
                )
              else
                Icon(AppIcons.running, size: 15, color: scheme.primary),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  text,
                  maxLines: 1,
                  softWrap: false,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.labelMedium?.copyWith(
                    color: waking ? scheme.onSurfaceVariant : scheme.primary,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );

    return SmoothSize(
      duration: AppMotion.of(context, AppMotion.standard),
      curve: AppMotion.std,
      alignment: Alignment.centerLeft,
      child: Tooltip(
        message: tooltip,
        child: Semantics(
          button: !waking,
          enabled: !waking,
          label: text,
          onTap: waking ? null : onTap,
          excludeSemantics: true,
          child: GlassSurface(
            key: const ValueKey('agent-wake-capsule'),
            tier: GlassTier.chrome,
            stadium: true,
            onTap: waking ? null : onTap,
            child: content,
          ),
        ),
      ),
    );
  }
}
