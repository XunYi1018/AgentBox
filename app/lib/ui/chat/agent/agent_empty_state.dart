// A new chat with an external agent, before the first message: DSH's own
// new-chat page (ChatEmptyState) with the agent in its head.
//
// ```
//                   ✳              ← the agent's mark, bare, where the whale tail stands
//              Claude Agent
//         由 Claude 驱动的编程 Agent    ← 「正在启动…」 while it starts
//    ⚙ Claude Agent ⌄  ⛨ 默认 ⌄  ▢ dsh-app ⌄   ← DSH's options row: the engine, the mode, the folder
//
//   ┌ ▣ 讲讲这个项目 ┐ ┌ ▣ 找个 bug 修掉 ┐
//   └ 结构、入口和运行 ┘ └ 复现、修好再验证 ┘
//   ┌ ▣ 补几个测试   ┐ ┌ ▣ 看看最近的改动 ┐
//   └ 挑最缺测试的地方 ┘ └ 提交和本地修改   ┘
//    💡 点顶部的标题，看进度、子代理和改动   2/7 ›
// ```
//
// While the agent starts, the cards wait dimmed as DSH's do while its engine
// boots. The tips are the ones true of this chat.

import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../desktop/platform.dart';
import '../../../l10n/l10n.dart';
import '../../../plugins/native/native_state.dart';
import '../../../state/agent_backend_state.dart';
import '../../../state/agent_settings_state.dart';
import '../../../state/session_search.dart' show folderLabel;
import '../../../state/settings_state.dart';
import '../../../state/workspaces_state.dart' show selectedWorkspaceProvider, workspaceTitle;
import '../../plugins/native/native_empty_starters.dart';
import '../../remote/agent_engine_bar.dart' show showAgentEngineSheet;
import '../../theme/app_icons.dart';
import '../../theme/theme.dart';
import '../../workspace/workspace_switcher.dart' show showWorkspaceSheet;
import '../../workspace/workspaces_page.dart';
import '../empty_actions.dart';
import '../empty_state.dart';
import 'agent_mark.dart';
import 'agent_mode_sheet.dart' show showAgentModeSheet;

/// What the agent is, in a few words; null says nothing (a custom agent).
String? agentIntro(L10n l10n, String backendId) => switch (backendId) {
  'claude' => l10n.agentIntroClaude,
  'codex' => l10n.agentIntroCodex,
  'acp:agy' => l10n.agentIntroAgy,
  'acp:pi' => l10n.agentIntroPi,
  _ => null,
};

class AgentEmptyState extends ConsumerWidget {
  const AgentEmptyState({
    super.key,
    required this.backendId,
    required this.label,
    required this.opening,
    required this.onSuggestion,
    this.waking = false,
    this.started = false,
    this.connected = true,
    this.onWake,
    this.sessionId,
  });

  final String backendId;

  /// The agent's name, the page's title.
  final String label;

  /// The agent is starting: the cards wait.
  final bool opening;

  /// Background or manual zero-token wake is in progress.
  final bool waking;

  /// Whether the active Agent session is already live and ready on the Host.
  final bool started;

  /// Whether the Host connection is currently available.
  final bool connected;

  /// Manual one-tap wake callback when not yet started.
  final VoidCallback? onWake;

  /// A card's prompt.
  final ValueChanged<String> onSuggestion;

  /// Canonical `ext:<backend>:<sessionId>` scope when known, else null.
  final String? sessionId;

  static List<ChatSuggestion> suggestions(L10n l10n) => [
    ChatSuggestion(
      AppIcons.folderOpen,
      l10n.agentSuggestExplain,
      l10n.agentSuggestExplainPrompt,
      detail: l10n.agentSuggestExplainHint,
      tint: SuggestionTint.teal,
    ),
    ChatSuggestion(
      AppIcons.bug,
      l10n.agentSuggestFix,
      l10n.agentSuggestFixPrompt,
      detail: l10n.agentSuggestFixHint,
      tint: SuggestionTint.amber,
    ),
    ChatSuggestion(
      AppIcons.todo,
      l10n.agentSuggestTests,
      l10n.agentSuggestTestsPrompt,
      detail: l10n.agentSuggestTestsHint,
      tint: SuggestionTint.violet,
    ),
    ChatSuggestion(
      AppIcons.diff,
      l10n.agentSuggestChanges,
      l10n.agentSuggestChangesPrompt,
      detail: l10n.agentSuggestChangesHint,
      tint: SuggestionTint.blue,
    ),
  ];

  /// DSH's tips that hold here, and the agent chat's own. Claude and Codex
  /// take a message mid-turn; an ACP agent does not.
  static List<String> tips(L10n l10n, String backendId) => [
    l10n.agentTipDetails,
    l10n.agentTipHistory,
    l10n.viewTipSlash,
    l10n.viewTipContextRing,
    if (isDesktop) l10n.desktopTipShortcuts else l10n.viewTipQuickPanel,
    if (!backendId.startsWith('acp:')) ...[
      isDesktop ? l10n.desktopTipSteer : l10n.viewTipSteer,
      l10n.viewTipMidRun,
    ],
  ];

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final compact = DshThemeStyle.of(context).emptyState.layout == ThemeEmptyLayout.compact;
    // Where the session will start, by its folder's name.
    final workspace = ref.watch(selectedWorkspaceProvider);
    final folder = workspace != null
        ? workspaceTitle(workspace)
        : folderLabel(ref.watch(agentNewChatCwdProvider)) ?? l10n.viewEmptyHostDefaultDirectory;
    // What the chat will start on, where DSH's new chat has its preset and
    // permissions: light items in one line.
    final controls = ref.watch(agentChatControlsProvider).view;
    final modes = controls.capabilities.modes;
    final mode = modes.where((m) => m.id == controls.mode).firstOrNull?.label ?? l10n.commonDefault;
    void pickFolder() => showWorkspaceSheet(
      context,
      onManage: () => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const WorkspacesPage())),
    );
    final options = Wrap(
      alignment: DshThemeStyle.of(context).emptyState.layout == ThemeEmptyLayout.editorial
          ? WrapAlignment.start
          : WrapAlignment.center,
      spacing: isDesktop ? 6 : 2,
      runSpacing: isDesktop ? 4 : 0,
      children: [
        ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 190),
          child: SetupItem(
            icon: AppIcons.engine,
            label: label,
            semanticsLabel: '${l10n.agentBackendGroup}: $label',
            onTapHint: l10n.viewNewChatChange,
            onTap: () => showAgentEngineSheet(context),
          ),
        ),
        if (modes.isNotEmpty)
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 190),
            child: SetupItem(
              icon: AppIcons.permissions,
              label: mode,
              semanticsLabel: l10n.agentControlModeSemantics(mode),
              onTapHint: l10n.viewNewChatChange,
              onTap: () => showAgentModeSheet(context),
            ),
          ),
        ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 190),
          child: SetupItem(
            icon: AppIcons.folder,
            label: folder,
            semanticsLabel: l10n.viewEmptyWorkspace(folder),
            onTapHint: l10n.viewEmptySwitchWorkspace,
            onTap: pickFolder,
          ),
        ),
        if (started)
          _EmptyWakeChip(
            key: const ValueKey('agent-empty-ready'),
            icon: AppIcons.success,
            color: DshColors.of(context).success,
            label: '已就绪',
          )
        else if (waking)
          _EmptyWakeChip(
            key: const ValueKey('agent-empty-waking'),
            loading: true,
            color: Theme.of(context).colorScheme.primary,
            label: l10n.agentWaking,
          )
        else if (!opening && connected && onWake != null)
          _EmptyWakeChip(
            key: const ValueKey('agent-empty-wake'),
            icon: AppIcons.running,
            color: Theme.of(context).colorScheme.primary,
            label: '唤醒就绪',
            onTap: onWake,
          ),
      ],
    );
    return Align(
      alignment: const Alignment(0, -0.25),
      child: SingleChildScrollView(
        child: ChatEmptyState(
          connected: !opening,
          starting: opening,
          hero: _HeroMark(id: backendId, label: label, size: compact ? 34 : 44),
          title: label,
          subtitle: opening || waking ? l10n.agentWaking : agentIntro(l10n, backendId) ?? '',
          options: options,
          suggestions: ref.watch(settingsProvider.select((s) => s.chatSuggestions))
              ? (ref.watch(nativeBridgeProvider) == null
                    ? suggestions(l10n)
                    : mergedEmptyStateSuggestions(
                        context,
                        ref,
                        defaults: suggestions(l10n),
                        backend: backendId,
                        sessionId: sessionId,
                      ))
              : const [],
          tips: tips(l10n, backendId),
          onSuggestion: (suggestion) => onSuggestion(suggestion.prompt),
        ),
      ),
    );
  }
}

/// The agent's mark where DSH's whale tail stands: bare, lifted by a soft
/// shadow of its own shape. An agent without one keeps its lettered tile.
class _HeroMark extends StatelessWidget {
  const _HeroMark({required this.id, required this.label, required this.size});

  final String id;
  final String label;
  final double size;

  @override
  Widget build(BuildContext context) {
    final mark = agentMarkOf(id, label: label);
    if (mark == null) return AgentMark(id: id, label: label, size: size + 8, quiet: true);
    final theme = Theme.of(context);
    Widget image(Color? tint) => Image.asset(
      mark.asset,
      width: size,
      height: size,
      filterQuality: FilterQuality.medium,
      color: tint ?? (mark.mono ? theme.colorScheme.onSurface : null),
      colorBlendMode: tint != null || mark.mono ? BlendMode.srcIn : null,
      excludeFromSemantics: true,
    );
    return ExcludeSemantics(
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          Positioned.fill(
            child: Transform.translate(
              offset: Offset(0, size * 0.06),
              child: ImageFiltered(
                imageFilter: ImageFilter.blur(sigmaX: size * 0.09, sigmaY: size * 0.09),
                child: image(Colors.black.withValues(alpha: theme.brightness == Brightness.dark ? 0.45 : 0.16)),
              ),
            ),
          ),
          image(null),
        ],
      ),
    );
  }
}

/// 空态选项行中的轻量唤醒状态/操作项（与 `SetupItem` 等高对齐）。
class _EmptyWakeChip extends StatelessWidget {
  const _EmptyWakeChip({
    super.key,
    required this.label,
    required this.color,
    this.icon,
    this.loading = false,
    this.onTap,
  });

  final String label;
  final Color color;
  final IconData? icon;
  final bool loading;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final body = ConstrainedBox(
      constraints: const BoxConstraints(minHeight: SetupItem.height),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (loading)
              SizedBox.square(
                dimension: 12,
                child: CircularProgressIndicator(strokeWidth: 1.6, color: color),
              )
            else if (icon != null)
              Icon(icon, size: 14, color: color),
            const SizedBox(width: 5),
            Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodySmall?.copyWith(
                fontSize: 13,
                color: color,
                fontWeight: onTap != null ? FontWeight.w600 : FontWeight.w500,
              ),
            ),
          ],
        ),
      ),
    );
    if (onTap == null) return body;
    return Semantics(
      button: true,
      label: label,
      onTap: onTap,
      excludeSemantics: true,
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          onTap: onTap,
          customBorder: const SquircleBorder(borderRadius: AppShape.radiusSm),
          child: body,
        ),
      ),
    );
  }
}
