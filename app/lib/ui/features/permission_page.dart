// 设置 › 权限: 自动兼容当前正在使用的 Agent（Antigravity / MiniMax Code / DSH /
// Pi / Claude / Codex 等）与原生 DSH 引擎权限，并统一管理手机文件访问与操控确认边界。

import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../desktop/platform.dart';
import '../../feel/feel.dart';
import '../../l10n/l10n.dart';
import '../../runtime/runtime_bridge.dart';
import '../../runtime/runtime_state.dart';
import '../../state/agent_backend_state.dart';
import '../../state/agent_settings_state.dart';
import '../../state/android_features.dart';
import '../../state/connection_state.dart';
import '../../state/engine_control.dart';
import '../../state/engine_settings_state.dart' show describeSettingsError;
import '../../state/features_state.dart';
import '../../state/hosts_state.dart';
import '../../state/phone_state.dart';
import '../../state/settings_state.dart';
import '../../state/system_actions_state.dart';
import '../chat/agent/agent_mode_sheet.dart' show agentActiveModeOption, agentModeSubtitle, agentSafeDefaultMode;
import '../common/ask_ai.dart';
import '../common/list_page_row.dart';
import '../common/risk_notice.dart';
import '../engine/engine_screen.dart';
import '../engine/root_container_section.dart' show executionModeLabel;
import '../phone/phone_control_screen.dart' show PhoneConfirmModeText;
import '../remote/agents_page.dart';
import '../settings/index/settings_pages.dart' show openSpot;
import '../settings/index/spots.dart';
import '../shell/page_frame.dart';
import '../theme/app_icons.dart';
import '../theme/theme.dart';
import 'feature_format.dart';
import 'feature_widgets.dart';

/// Writes [value] as the preset new conversations start with (the risk
/// notice, if any, was shown already). On the phone outside safe mode full
/// access is the app's 「自动执行命令」 switch; any other default turns it
/// off. Null when it worked, else the toast to show.
Future<String?> writePermissionDefault(WidgetRef ref, DshClient client, String value, int revision) async {
  final localNormal =
      !isDesktop &&
      ref.read(activeConnectionProvider).value?.isLocal == true &&
      !ref.read(localRuntimeProvider).status.inSafeMode;
  final settings = ref.read(settingsProvider.notifier);
  try {
    if (localNormal && value == 'danger-full-access') {
      await settings.setAutoApproveCommands(true);
    } else {
      await client.setSetting('permission', ['defaultPreset'], value, expectedRevision: revision);
      if (localNormal) await settings.setAutoApproveCommands(false);
    }
    return null;
  } catch (e) {
    debugPrint('Permission default failed: $e');
    return describeSettingsError(e);
  }
}

/// Full access and auto review skip confirmations: they ask first, like the
/// official picker.
Future<bool> confirmPermission(BuildContext context, String value) => switch (value) {
  'danger-full-access' => confirmRisk(context, RiskNotices.fullAccess),
  'auto' => confirmRisk(context, RiskNotices.autoReview),
  _ => Future.value(true),
};

class PermissionPage extends ConsumerStatefulWidget {
  const PermissionPage({super.key, this.sessionId});

  /// The conversation whose preset the first group switches; null shows
  /// only the default for new conversations.
  final String? sessionId;

  @override
  ConsumerState<PermissionPage> createState() => _PermissionPageState();
}

class _PermissionPageState extends ConsumerState<PermissionPage> {
  bool _busy = false;
  String? _selectedAgent;

  void _toast(String text) => ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(text)));

  /// Full access (and auto review) skip confirmations: ask first, like the
  /// official picker.
  Future<bool> _confirm(String value) => confirmPermission(context, value);

  Future<void> _setCurrent(String value) async {
    final sessionId = widget.sessionId;
    final client = ref.read(activeConnectionProvider).value?.client;
    if (sessionId == null || client == null || _busy) return;
    if (!await _confirm(value) || !mounted) return;
    setState(() => _busy = true);
    try {
      final result = await client.setPermissionPreset(sessionId, value);
      if (!result.success && mounted) _toast(context.l10n.featuresSwitchFailed);
    } catch (e) {
      if (mounted) _toast(featureErrorText(context.l10n.featuresSwitchFailed, e));
    } finally {
      ref.invalidate(permissionStateProvider(sessionId));
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _setDefault(String value, int? revision) async {
    final owner = ref.read(activeHostProvider);
    final client = ref.read(activeConnectionProvider).value?.client;
    final state = ref.read(permissionStateProvider(widget.sessionId)).value;
    final allowed = state?.defaultOptions ?? state?.options.where((o) => o.value != 'auto');
    if (client == null || _busy || revision == null || allowed?.any((o) => o.value == value) != true) return;
    if (!await _confirm(value) || !mounted || ref.read(activeHostProvider) != owner) return;
    setState(() => _busy = true);
    try {
      final problem = await writePermissionDefault(ref, client, value, revision);
      if (problem != null && mounted) _toast(problem);
    } finally {
      ref.invalidate(permissionStateProvider(widget.sessionId));
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _setAgentCurrentMode(String mode) async {
    if (_busy) return;
    if (agentModeIsBypass(mode) && !await confirmRisk(context, RiskNotices.fullAccess)) return;
    if (!mounted) return;
    Feel.tick();
    setState(() => _busy = true);
    try {
      final err = await pickAgentMode(ref, mode);
      if (err != null && err.trim().isNotEmpty && mounted) {
        _toast(err.trim());
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _setAgentDefaultMode(String backendId, String mode) async {
    if (_busy) return;
    if (agentModeIsBypass(mode) && !await confirmRisk(context, RiskNotices.fullAccess)) return;
    if (!mounted) return;
    Feel.tick();
    setState(() => _busy = true);
    try {
      await ref.read(agentChatDefaultsProvider(backendId).notifier).pick(mode: mode);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 访问手机文件: what AI may touch first, then the system's own grant; the
  /// engine restarts so its mounts follow.
  Future<void> _onPhoneFiles(bool next) async {
    final l10n = context.l10n;
    final notifier = ref.read(settingsProvider.notifier);
    if (next) {
      final ok = await confirmRisk(context, RiskNotices.phoneFiles);
      if (!ok || !mounted) return;
      final bridge = ref.read(runtimeBridgeProvider);
      var access = await bridge.requestStorage();
      if (!access.granted && access.permission && !access.legacy) {
        // Device ignores legacy storage: fall back to the "All files access" page.
        await bridge.openAllFilesAccess();
        access = await bridge.storageStatus();
      }
      if (!access.granted) {
        if (mounted) _toast(l10n.hubSettingsStorageDenied);
        return;
      }
    }
    await notifier.setPhoneStorage(next);
    // Binds are fixed at launch: restart a running engine so the change applies.
    if (!isDesktop && ref.read(localRuntimeProvider).status.phase == RuntimePhase.running && mounted) {
      unawaited(EngineControl.restart(ProviderScope.containerOf(context, listen: false)));
    }
  }

  Future<void> _resetDefault(int revision) async {
    final client = ref.read(activeConnectionProvider).value?.client;
    if (client == null || _busy) return;
    setState(() => _busy = true);
    try {
      await client.mutateSettings('permission', const [
        SettingsOp.unset(['defaultPreset']),
      ], expectedRevision: revision);
    } catch (error) {
      if (mounted) _toast(describeSettingsError(error));
    } finally {
      if (mounted) {
        ref.invalidate(permissionStateProvider(widget.sessionId));
        setState(() => _busy = false);
      }
    }
  }

  List<Widget> _buildAgentModeSections(BuildContext context, {required String? activeAgentId}) {
    final l10n = context.l10n;
    final backends = ref.watch(agentBackendsProvider).value?.backends ?? const <AgentBackendInfo>[];
    final installedBackends = [for (final b in backends) if (b.installed) b];
    final candidateIds = <String>[
      if (activeAgentId != null && activeAgentId.isNotEmpty) activeAgentId,
      for (final b in installedBackends)
        if (b.id != activeAgentId) b.id,
    ];
    final targetId = (_selectedAgent != null && candidateIds.contains(_selectedAgent))
        ? _selectedAgent
        : (candidateIds.isNotEmpty ? candidateIds.first : activeAgentId);

    if (targetId == null || targetId.isEmpty) {
      return [
        FeatureMessage(
          icon: AppIcons.engine,
          title: '尚未安装或选择 Agent',
          body: '安装任意 Agent（如 Antigravity、MiniMax Code、DSH、Pi 等）后，可在此直接配置它的权限模式。',
          action: ('前往 Agent 管理', () => unawaited(Navigator.of(context).push(AgentsPage.route()))),
        ),
      ];
    }

    String labelOf(String id) =>
        backends.where((b) => b.id == id).firstOrNull?.label ??
        switch (id) {
          'acp:agy' => 'Antigravity',
          'acp:mcode' => 'MiniMax Code',
          'acp:dsh' => 'DSH',
          'acp:pi' => 'Pi Agent',
          'claude' => 'Claude Code',
          'codex' => 'Codex',
          _ => id,
        };

    final defaults = ref.watch(agentChatDefaultsProvider(targetId));
    final knownModes = agentKnownModes(targetId);
    final defaultModes = defaults.modes.isNotEmpty ? defaults.modes : knownModes;
    final defaultSelected = defaults.mode ?? agentSafeDefaultMode(targetId, defaultModes);

    final isTargetActive = targetId == activeAgentId;
    final controls = isTargetActive ? ref.watch(agentChatControlsProvider) : null;
    final liveView = controls?.view;
    final hasLiveOrSavedChat = liveView != null && (liveView.started || liveView.saved != null);
    final liveModes = (liveView != null && liveView.capabilities.modes.isNotEmpty)
        ? liveView.capabilities.modes
        : defaultModes;
    final liveSelected = liveView == null ? null : agentActiveModeOption(liveView)?.id;

    return [
      if (candidateIds.length > 1) ...[
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(
            children: [
              for (final id in candidateIds)
                Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: ChoiceChip(
                    key: ValueKey('perm-agent-$id'),
                    label: Text(id == activeAgentId ? '${labelOf(id)}（当前）' : labelOf(id)),
                    selected: id == targetId,
                    onSelected: (_) {
                      Feel.tick();
                      setState(() => _selectedAgent = id);
                    },
                  ),
                ),
            ],
          ),
        ),
        const SizedBox(height: 16),
      ],
      if (hasLiveOrSavedChat && liveModes.isNotEmpty) ...[
        ListPageCard(
          title: '${labelOf(targetId)} · ${l10n.featuresCurrentChat}',
          spot: Spots.permissionCurrent,
          children: [
            for (final option in liveModes)
              _PresetTile(
                title: option.label,
                subtitle: agentModeSubtitle(l10n, targetId, option),
                selected: option.id == liveSelected,
                risky: agentModeIsBypass(option.id),
                onTap: _busy ? null : () => unawaited(_setAgentCurrentMode(option.id)),
              ),
          ],
        ),
        const SizedBox(height: 24),
      ],
      ListPageCard(
        title: '${labelOf(targetId)} · ${l10n.featuresNewChatDefault}',
        spot: Spots.permissionDefault,
        children: [
          for (final option in defaultModes)
            _PresetTile(
              title: option.label,
              subtitle: agentModeSubtitle(l10n, targetId, option),
              selected: option.id == defaultSelected,
              risky: agentModeIsBypass(option.id),
              onTap: _busy ? null : () => unawaited(_setAgentDefaultMode(targetId, option.id)),
            ),
        ],
      ),
      FeatureNote(
        '当前权限页已自动适配 ${labelOf(targetId)}；切换不同 Agent 时将自动同步各自对应的权限模式。',
      ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final connection = ref.watch(activeConnectionProvider).value;
    final hasNativeDsh = ref.watch(activeHostHasNativeDshProvider);
    final activeAgentId = ref.watch(activeAgentBackendProvider);
    final useAgentMode = !hasNativeDsh || activeAgentId != null;

    final connectedNativeDsh = !useAgentMode && connection != null && connection.hasDsh;
    final state = connectedNativeDsh
        ? ref.watch(permissionStateProvider(widget.sessionId))
        : const AsyncLoading<PermissionState>();
    final value = connectedNativeDsh ? state.value : null;
    final autoApprove = ref.watch(settingsProvider.select((s) => s.autoApproveCommands));
    final isLocal = !isDesktop && (connection?.isLocal ?? ref.watch(activeHostProvider).isLocal);
    final runtimeStatus = !isDesktop ? ref.watch(localRuntimeProvider.select((s) => s.status)) : null;
    // 「自动执行命令」 opens every new conversation on the phone with full access.
    final forced = isLocal && autoApprove && !(runtimeStatus?.inSafeMode ?? false);

    List<Widget> options(List<PermissionOption> choices, String? selected, ValueChanged<String>? onPick) => [
      for (final o in choices)
        _PresetTile(
          title: permissionName(o.value, o.name),
          subtitle: permissionHint(o.value, o.description),
          selected: o.value == selected,
          risky: o.value == 'danger-full-access' || o.value == 'auto',
          onTap: _busy || onPick == null ? null : () => onPick(o.value),
        ),
    ];

    final phoneFiles = ref.watch(settingsProvider.select((s) => s.phoneStorage));
    final android = !isDesktop && ref.watch(androidSystemFeaturesProvider);
    final confirm = android ? ref.watch(phoneProvider.select((s) => s.policies?.confirmMode)) : null;
    final phone = ListPageCard(
      title: l10n.hubPermissionPhone,
      children: [
        // The phone's storage is this phone's engine's to mount.
        if (ref.watch(activeHostProvider).isLocal)
          MergeSemantics(
            child: ListPageRow(
              spot: Spots.phoneFiles,
              subtitle: l10n.hubSettingsPhoneFilesHint,
              onTap: () {
                Feel.toggle(!phoneFiles);
                unawaited(_onPhoneFiles(!phoneFiles));
              },
              trailing: Switch.adaptive(value: phoneFiles, onChanged: feelToggle((v) => unawaited(_onPhoneFiles(v)))),
            ),
          ),
        // The control itself stays on 手机操控: this opens it at that row.
        ListPageRow(
          spot: Spots.permissionPhoneConfirm,
          value: confirm?.label,
          onTap: () => unawaited(openSpot(context, Spots.phoneConfirm)),
        ),
        if (!isDesktop && ref.watch(activeHostProvider).isLocal && runtimeStatus != null)
          ListPageRow(
            icon: AppIcons.engine,
            title: '容器运行模式与宿主命令身份',
            subtitle: '调整 Root / 非 Root 容器模式及宿主命令默认执行身份',
            value: executionModeLabel(runtimeStatus.currentExecutionMode),
            onTap: () => unawaited(Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const EngineScreen()))),
          ),
      ],
    );

    return AppPage.list(
      title: l10n.featuresPermissions,
      subtitle: Text(
        useAgentMode ? '按当前使用的 Agent 自动适配权限模式与手机边界' : l10n.featuresPermissionsSubtitle,
      ),
      actions: const [AskAiButton(AskAiTopic.fullAccess)],
      children: [
        if (useAgentMode)
          ..._buildAgentModeSections(context, activeAgentId: activeAgentId)
        else if (!connectedNativeDsh)
          const FeatureOffline()
        else if (value == null && state.hasError)
          FeatureMessage.error(
            title: l10n.featuresPermissionsReadFailed,
            error: state.error!,
            onRetry: () => ref.invalidate(permissionStateProvider(widget.sessionId)),
          )
        else if (value == null)
          const FeatureLoading()
        else ...[
          if (widget.sessionId != null && !value.invalidDefault) ...[
            ListPageCard(
              title: l10n.featuresCurrentChat,
              spot: Spots.permissionCurrent,
              children: options(value.options, value.current, (v) => unawaited(_setCurrent(v))),
            ),
            if (value.current == 'custom') FeatureNote(l10n.featuresPermissionCustomHint),
            const SizedBox(height: 24),
          ],
          if (value.invalidDefault)
            FeatureMessage(
              icon: AppIcons.permissions,
              title: l10n.featuresPermissionResetHint,
              action: switch (value.defaultRevision) {
                final revision? => (l10n.featuresPermissionResetDefault, () => unawaited(_resetDefault(revision))),
                null => null,
              },
            )
          else
            ListPageCard(
              title: l10n.featuresNewChatDefault,
              spot: Spots.permissionDefault,
              children: options(
                value.defaultOptions ?? value.options.where((o) => o.value != 'auto').toList(),
                forced ? 'danger-full-access' : value.hostDefault,
                value.defaultRevision == null ? null : (v) => unawaited(_setDefault(v, value.defaultRevision)),
              ),
            ),
        ],
        if (android) ...[
          const SizedBox(height: 24),
          phone,
        ] else if (!isDesktop && ref.watch(systemActionsProvider.select((s) => s.enabled)))
          FeatureNote(l10n.systemActionsPermissionNote),
      ],
    );
  }
}

class _PresetTile extends StatelessWidget {
  const _PresetTile({
    required this.title,
    required this.selected,
    required this.onTap,
    this.subtitle,
    this.risky = false,
  });

  final String title;
  final String? subtitle;
  final bool selected;
  final bool risky;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final colors = DshColors.of(context);
    final activeColor = risky ? colors.warning : scheme.primary;
    return Semantics(
      selected: selected,
      inMutuallyExclusiveGroup: true,
      child: ListPageRow(
        title: title,
        subtitle: subtitle,
        subtitleMaxLines: 2,
        onTap: onTap,
        trailing: AnimatedSwitcher(
          duration: AppMotion.of(context, AppMotion.quick),
          child: selected
              ? Icon(AppIcons.selected, key: const ValueKey(true), size: 22, color: activeColor)
              : const SizedBox.square(dimension: 22, key: ValueKey(false)),
        ),
      ),
    );
  }
}
