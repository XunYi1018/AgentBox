import 'dart:async';

import 'package:dsh_client/dsh_client.dart' show AgentBackendInfo, hostTerminalOwner;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../feel/feel.dart';
import '../../l10n/l10n.dart';
import '../../runtime/runtime_bridge.dart';
import '../../runtime/runtime_state.dart';
import '../../state/agent_backend_state.dart';
import '../../state/connection_state.dart';
import '../../state/engine_control.dart';
import '../../state/hosts_state.dart';
import '../chat/agent/agent_mark.dart';
import '../common/list_page_row.dart';
import '../ecosystem/agent_plugins_page.dart';
import '../ecosystem/mcp_manager_page.dart';
import '../ecosystem/skills_manager_page.dart';
import '../engine/engine_screen.dart';
import '../engine/engine_status.dart';
import '../engine/root_container_section.dart' show executionModeLabel;
import '../remote/agent_settings_page.dart' show agentBackendStatus;
import '../remote/agents_page.dart';
import '../remote/remote_screen.dart';
import '../shell/brand_mark.dart';
import '../shell/page_frame.dart';
import '../terminal/terminal_page.dart';
import '../theme/app_icons.dart';
import '../theme/theme.dart';

/// AgentBox 极简容器主控制台视图：
/// 当当前主机不含内建 `dsh web` 且尚未选中（或尚未安装）任何 Agent 时展示，
/// 提供一键进入 Agent 管理（安装/更新 DSH、MiniMax Code、Claude、Codex 等）、
/// 打开独立容器 PTY 终端、配置 Root chroot 引擎与连接远程主机。
class AgentBoxHomeView extends ConsumerWidget {
  const AgentBoxHomeView({super.key, required this.onOpenDrawer});

  final VoidCallback onOpenDrawer;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final colors = DshColors.of(context);
    final host = ref.watch(activeHostProvider);
    final runtimeState = ref.watch(localRuntimeProvider);
    final status = runtimeState.status;
    final connection = ref.watch(activeConnectionProvider).value;
    final snapshot = ref.watch(agentBackendsProvider).value;
    final installedAgents = [
      for (final b in snapshot?.backends ?? const <AgentBackendInfo>[])
        if (b.installed) b,
    ];
    final running = host.isLocal ? status.phase == RuntimePhase.running : connection != null;
    final container = ProviderScope.containerOf(context, listen: false);
    final pad = MediaQuery.paddingOf(context);

    void push(Widget page) => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => page));

    return SafeArea(
      bottom: false,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // 顶部导航栏：菜单按钮 · 状态胶囊 · 容器终端按钮
          SizedBox(
            height: 56,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Row(
                children: [
                  GlassIconButton(
                    key: const ValueKey('agentbox-home-menu'),
                    icon: AppIcons.menu,
                    tooltip: '打开菜单',
                    onPressed: onOpenDrawer,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Center(
                      child: host.isLocal
                          ? EngineStatusChip(
                              state: runtimeState,
                              prefix: status.rootModeActive ? 'Root 容器' : '本机容器',
                              onTap: () => push(const EngineScreen()),
                            )
                          : Text(
                              connection?.label ?? '远程主机',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.titleMedium,
                            ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  GlassIconButton(
                    key: const ValueKey('agentbox-home-terminal'),
                    icon: AppIcons.terminal,
                    tooltip: '容器终端',
                    onPressed: running ? () => push(const TerminalPage(sessionId: hostTerminalOwner)) : null,
                  ),
                ],
              ),
            ),
          ),
          Expanded(
            child: SingleChildScrollView(
              padding: EdgeInsets.fromLTRB(16, 12, 16, 28 + pad.bottom),
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 560),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      // 顶部品牌与容器概览卡
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 16),
                        child: Column(
                          children: [
                            const BrandMark(size: 56, tile: true),
                            const SizedBox(height: 14),
                            Text('AgentBox', style: theme.textTheme.headlineSmall?.copyWith(fontWeight: FontWeight.w600)),
                            const SizedBox(height: 6),
                            Text(
                              host.isLocal
                                  ? '${status.distro ?? "Debian Bookworm Slim"} · Node ${status.nodeVersion ?? "24"} · ${executionModeLabel(status.currentExecutionMode)}'
                                  : '已连接至 ${connection?.label ?? "远程主机"}（纯 agent-host 协议）',
                              textAlign: TextAlign.center,
                              style: theme.textTheme.bodySmall?.copyWith(color: colors.textTertiary),
                            ),
                            if (host.isLocal && !running) ...[
                              const SizedBox(height: 16),
                              FilledButton.icon(
                                key: const ValueKey('agentbox-start-container'),
                                onPressed: status.phase.isBusy
                                    ? null
                                    : () => unawaited(EngineControl.ensureStarted(container)),
                                icon: status.phase.isBusy
                                    ? SizedBox.square(
                                        dimension: 16,
                                        child: CircularProgressIndicator(strokeWidth: 2, color: scheme.onPrimary),
                                      )
                                    : const Icon(AppIcons.play, size: 18),
                                label: Text(status.phase.isBusy ? '容器启动中…' : '启动轻量容器'),
                              ),
                            ],
                          ],
                        ),
                      ),
                      if (installedAgents.isNotEmpty) ...[
                        ListPageCard(
                          title: '已安装的 Agent（点击即用）',
                          children: [
                            for (final agent in installedAgents)
                              ListPageRow(
                                leading: AgentMark(id: agent.id, label: agent.label),
                                title: agent.label,
                                subtitle: [
                                  ?agent.version,
                                  agentBackendStatus(context.l10n, agent).$2,
                                ].join(' · '),
                                chevron: true,
                                onTap: () {
                                  Feel.tick();
                                  unawaited(ref.read(agentBackendChoiceProvider.notifier).select(agent.id));
                                },
                              ),
                          ],
                        ),
                        const SizedBox(height: 16),
                      ],
                      ListPageCard(
                        title: '工作台',
                        children: [
                          ListPageRow(
                            key: const ValueKey('agentbox-card-agents'),
                            leading: const AgentMark.icon(AppIcons.configure),
                            title: '安装与管理 Agent',
                            subtitle: installedAgents.isEmpty
                                ? '自由安装 DSH、MiniMax Code、Pi、Claude、Codex、OpenCode、Gemini 等'
                                : '已安装 ${installedAgents.length} 个 · 检查更新 / 切换版本 / 卸载',
                            subtitleMaxLines: 2,
                            chevron: true,
                            onTap: () => Navigator.of(context).push(AgentsPage.route()),
                          ),
                          ListPageRow(
                            key: const ValueKey('agentbox-card-plugins'),
                            leading: const AgentMark.icon(AppIcons.plugin),
                            title: '插件与扩展（Antigravity / MiniMax / DSH / Pi）',
                            subtitle: '自动跟随当前 Agent 切换，统一启停与增删插件/扩展',
                            subtitleMaxLines: 2,
                            chevron: true,
                            onTap: running ? () => Navigator.of(context).push(AgentPluginsPage.route()) : null,
                          ),
                          ListPageRow(
                            key: const ValueKey('agentbox-card-skills'),
                            leading: const AgentMark.icon(AppIcons.files),
                            title: 'Skills 管理',
                            subtitle: '全局与各 Agent Skills 开关、编辑与惰性加载控制',
                            subtitleMaxLines: 2,
                            chevron: true,
                            onTap: running ? () => Navigator.of(context).push(SkillsManagerPage.route()) : null,
                          ),
                          ListPageRow(
                            key: const ValueKey('agentbox-card-mcp'),
                            leading: const AgentMark.icon(AppIcons.swap),
                            title: 'MCP 服务器管理',
                            subtitle: '自由增删改、启停、惰性/即时加载并自动同步到各 Agent',
                            subtitleMaxLines: 2,
                            chevron: true,
                            onTap: running ? () => Navigator.of(context).push(McpManagerPage.route()) : null,
                          ),
                          ListPageRow(
                            key: const ValueKey('agentbox-card-terminal'),
                            leading: const AgentMark.icon(AppIcons.terminal),
                            title: '容器终端',
                            subtitle: status.rootModeActive
                                ? '独立 PTY · Root chroot 宿主直通已就绪（am / pm / su / sudo）'
                                : '独立 PTY Shell · 支持 apt / npm / pnpm 与自定义工具',
                            subtitleMaxLines: 2,
                            chevron: true,
                            onTap: running ? () => push(const TerminalPage(sessionId: hostTerminalOwner)) : null,
                          ),
                          ListPageRow(
                            key: const ValueKey('agentbox-card-engine'),
                            leading: const AgentMark.icon(AppIcons.engine),
                            title: '容器与 Root 引擎设置',
                            subtitle: status.rootModeEnabled
                                ? 'Root 原生 chroot 已开启 · 宿主命令直通与镜像备份'
                                : '开启 Root 原生 chroot、宿主命令直通、导出/导入 Rootfs',
                            subtitleMaxLines: 2,
                            chevron: true,
                            onTap: () => push(const EngineScreen()),
                          ),
                          ListPageRow(
                            key: const ValueKey('agentbox-card-remote'),
                            leading: const AgentMark.icon(AppIcons.remoteHosts),
                            title: '远程主机',
                            subtitle: '通过 SSH 或局域网配对连接其他设备上的 agent-host',
                            chevron: true,
                            onTap: () => push(const RemoteScreen()),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
