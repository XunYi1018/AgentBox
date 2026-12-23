import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../desktop/platform.dart';
import '../../desktop/ui/desktop_bits.dart';
import '../../desktop/ui/desktop_layout_state.dart' show desktopFirstRunDoneProvider;
import '../../desktop/window.dart';
import '../../l10n/l10n.dart';
import '../../runtime/runtime_state.dart';
import '../../state/agent_backend_state.dart';
import '../../state/agent_settings_state.dart';
import '../../state/android_features.dart';
import '../../state/connection_state.dart';
import '../../state/engine_settings_state.dart';
import '../../state/features_state.dart';
import '../../state/hosts_state.dart';
import '../../state/phone_state.dart';
import '../../state/plugins_state.dart';
import '../../state/sessions_state.dart';
import '../../state/settings_state.dart';
import '../../state/slim_mode_state.dart';
import '../../state/system_actions_state.dart';
import '../../state/ui_mode_state.dart';
import '../../state/update_state.dart';
import '../chat/agent/agent_mode_sheet.dart' show agentSafeDefaultMode;
import '../common/overview_card.dart';
import '../common/search_capsule.dart';
import '../common/status_chip.dart';
import '../ecosystem/agent_plugins_page.dart';
import '../ecosystem/mcp_manager_page.dart';
import '../ecosystem/skills_manager_page.dart';
import '../engine/engine_screen.dart';
import '../engine/engine_status.dart';
import '../engine/root_container_section.dart' show executionModeLabel;
import '../engine_settings/engine_settings_hub.dart';
import '../engine_settings/web_search_page.dart';
import 'media_settings_page.dart';
import '../features/feature_format.dart' show permissionName;
import '../features/permission_page.dart';
import '../pets/pet_settings_page.dart';
import '../phone/phone_control_screen.dart';
import '../phone/system_actions_page.dart';
import '../plugins/native/native_settings_items.dart';
import '../plugins/plugins_screen.dart';
import '../plugins/seats/plugin_settings_tiles.dart';
import '../plugins/seats/seat_probe.dart';
import '../providers/providers_page.dart';
import '../remote/agents_page.dart';
import '../remote/remote_screen.dart';
import '../shell/brand_mark.dart';
import '../shell/page_frame.dart';
import '../theme/app_icons.dart';
import '../theme/theme.dart';
import 'about_page.dart';
import 'appearance/appearance_page.dart';
import 'background_guide_page.dart';
import 'chat_text_size_tile.dart';
import 'diagnostics_page.dart';
import 'interface_page.dart';
import 'language_tile.dart';
import 'linux_environment_page.dart';
import 'notification_settings.dart';
import 'performance_page.dart';
import 'personalization_page.dart';
import 'privacy_page.dart';
import 'index/spot_anchor.dart' show SpotFocus;
import 'search/settings_search_page.dart';
import 'settings_widgets.dart';
import 'system_access_page.dart';
import 'voice_settings_page.dart';

/// One hue per group on the hub: rows of a group share it.
abstract final class SettingsHues {
  static const ai = 0;
  static const abilities = 4;
  static const appearance = 1;
  static const general = 5;
  static const hosts = 6;
  static const help = 7;
}

/// Settings hub: search, the overview card (account, balance, engine), then
/// six groups by what people come to do — AI, 能力, 外观, 通用, 主机, 帮助与
/// 关于. Every row that opens a page says
/// where it stands; nothing here loosens a safeguard or deletes anything:
/// those live on their own pages.
class SettingsScreen extends ConsumerWidget {
  const SettingsScreen({super.key, this.initialSection});

  /// Optional settings section id (`ai`, `abilities`, `appearance`, `general`,
  /// `hosts`, `help`, `plugins`) to scroll into view via [SpotFocus] on open.
  final String? initialSection;

  static String? _sectionSpotId(String? section) => switch (section) {
    'ai' => SettingsIndex.entry(SettingsPageId.models).id,
    'abilities' => SettingsIndex.entry(SettingsPageId.webSearch).id,
    'appearance' => SettingsIndex.entry(SettingsPageId.appearance).id,
    'general' => SettingsIndex.entry(SettingsPageId.interface).id,
    'hosts' => SettingsIndex.entry(SettingsPageId.remote).id,
    'help' => SettingsIndex.entry(SettingsPageId.diagnostics).id,
    'plugins' => SettingsIndex.entry(SettingsPageId.plugins).id,
    _ => null,
  };

  void _push(BuildContext context, Widget page) =>
      Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => page));

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final settings = ref.watch(settingsProvider);
    final desktop = isDesktop;
    final runtime = desktop ? null : ref.watch(localRuntimeProvider);
    final engine = runtime == null ? null : EngineStatusView.of(runtime);
    final colors = DshColors.of(context);
    final notifier = ref.read(settingsProvider.notifier);
    final android = !desktop && ref.watch(androidSystemFeaturesProvider);
    final ios = !desktop && ref.watch(operatingSystemProvider) == 'ios';
    final uiMode = ref.watch(uiModeProvider.select((s) => s.mode));
    final slim = ref.watch(slimModeProvider);
    final host = ref.watch(activeHostProvider);
    final hasNativeDsh = ref.watch(activeHostHasNativeDshProvider);
    final activeAgentId = ref.watch(activeAgentBackendProvider);
    final activeAgentLabel = activeAgentId == null
        ? (hasNativeDsh ? l10n.agentBackendDsh : '未选择')
        : ref.watch(agentBackendsProvider).value?.backends.where((b) => b.id == activeAgentId).firstOrNull?.label ??
              activeAgentId;
    Widget? text(String? value, {Color? color}) =>
        value == null ? null : Text(value, style: color == null ? null : TextStyle(color: color));

    // AI.
    final permission = _permissionValue(ref);
    final prefs = hasNativeDsh && canEditReplyPrefs(ref)
        ? (replyPrefsSummary(ref) == null ? l10n.commonNotSet : l10n.hubValueSet)
        : null;
    // 能力.
    final phone = android || ios ? ref.watch(phoneProvider) : null;
    final phoneValue = phone == null || !phone.loaded || !phone.status.ready
        ? null
        : !phone.status.enabled
        ? l10n.hubValueOff
        : (ios ? phone.status.bridgeListening : phone.status.a11y.ok)
        ? l10n.pluginsTurnedOn
        : l10n.hubValueOneStep;
    final plugins = hasNativeDsh ? ref.watch(installedPluginsProvider.select((s) => s.value?.length)) : null;
    // Read only once the host's settings are at hand: the hub asks for nothing.
    final search = hasNativeDsh && ref.exists(engineSettingsProvider) ? ref.watch(engineSettingsProvider).value : null;
    final newApi = search == null
        ? null
        : search.valueOf(const FieldRef(WebSearchSettingsPage.webNs, ['searchProvider'])) == 'deepseek-search-api';
    // 通用. HarmonyOS has no battery exemption to report.
    final exempt = android ? ref.watch(batteryExemptProvider).value : null;
    // 主机.
    final ssh = ref.watch(hostsProvider.select((s) => s.ssh.length));
    final hostName = host.isLocal
        ? (desktop ? l10n.desktopThisComputer : l10n.commonThisPhone)
        : ref.watch(hostNameProvider(host)) ?? l10n.commonRemoteHost;
    // 帮助与关于.
    final update = ref.watch(appUpdateProvider);

    final page = AppPage.list(
      title: l10n.commonSettings,
      children: [
        Padding(
          padding: EdgeInsets.fromLTRB(16, desktop ? 4 : 0, 16, desktop ? 20 : 16),
          child: desktop
              ? _DesktopSettingsSearch(
                  key: const ValueKey('settings-search'),
                  hint: l10n.searchSettingsHint,
                  onTap: () => Navigator.of(context).push(SettingsSearchPage.route()),
                )
              : SearchCapsuleButton(
                  key: const ValueKey('settings-search'),
                  hint: l10n.searchSettingsHint,
                  onTap: () => Navigator.of(context).push(SettingsSearchPage.route()),
                ),
        ),
        const SettingsOverview(),
        SettingsSection(
          title: l10n.hubGroupAi,
          children: [
            SettingsTile(
              icon: AppIcons.engine,
              tint: SettingsHues.ai,
              spot: Spots.agents,
              value: text(activeAgentLabel),
              onTap: () => _push(context, const AgentsPage()),
            ),
            if (hasNativeDsh)
              SettingsTile(
                icon: AppIcons.providers,
                tint: SettingsHues.ai,
                spot: SettingsIndex.entry(SettingsPageId.models),
                onTap: () => _push(context, const ProvidersPage()),
              ),
            SettingsTile(
              icon: AppIcons.permissions,
              tint: SettingsHues.ai,
              spot: SettingsIndex.entry(SettingsPageId.permission),
              value: text(permission?.$1, color: permission?.$2 == true ? colors.warning : null),
              onTap: () => _push(context, PermissionPage(sessionId: ref.read(currentSessionProvider))),
            ),
            if (hasNativeDsh)
              SettingsTile(
                icon: AppIcons.profile,
                tint: SettingsHues.ai,
                spot: SettingsIndex.entry(SettingsPageId.personalization),
                value: text(prefs),
                onTap: () => _push(context, const PersonalizationPage()),
              ),
            ...nativeSettingsItems(context, ref, groups: const ['ai'], tint: SettingsHues.ai),
          ],
        ),
        SettingsSection(
          title: l10n.hubGroupCapabilities,
          children: [
            if (!desktop)
              if (android || ios)
                SettingsTile(
                  icon: AppIcons.phoneControl,
                  tint: SettingsHues.abilities,
                  spot: SettingsIndex.entry(SettingsPageId.phone),
                  value: text(phoneValue, color: phoneValue == l10n.hubValueOneStep ? colors.warning : null),
                  onTap: () => _push(context, const PhoneControlScreen()),
                )
              else
                SettingsTile(
                  icon: AppIcons.phoneControl,
                  tint: SettingsHues.abilities,
                  spot: SettingsIndex.entry(SettingsPageId.systemActions),
                  value: text(
                    ref.watch(systemActionsProvider.select((s) => s.enabled)) ? l10n.pluginsTurnedOn : l10n.hubValueOff,
                  ),
                  onTap: () => _push(context, const SystemActionsPage()),
                ),
            if (!desktop) ...nativeSettingsItems(context, ref, groups: const ['phone'], tint: SettingsHues.abilities),
            SettingsTile(
              key: const ValueKey('settings-plugins'),
              icon: AppIcons.plugin,
              tint: SettingsHues.abilities,
              spot: SettingsIndex.entry(SettingsPageId.plugins),
              subtitle: hasNativeDsh ? null : 'Antigravity · MiniMax Code · DSH · Pi（随当前 Agent 联动）',
              value: hasNativeDsh
                  ? (plugins == null || plugins == 0
                        ? null
                        : Text(
                            l10n.hubValuePlugins(plugins),
                            style: AppType.tabular(Theme.of(context).textTheme.bodyMedium!),
                          ))
                  : text(activeAgentLabel),
              onTap: () => _push(context, hasNativeDsh ? const PluginsScreen() : const AgentPluginsPage()),
            ),
            SettingsTile(
              key: const ValueKey('settings-skills'),
              icon: AppIcons.files,
              tint: SettingsHues.abilities,
              title: 'Skills 管理',
              subtitle: '自由启停、增删与控制惰性加载',
              onTap: () => _push(context, const SkillsManagerPage()),
            ),
            SettingsTile(
              key: const ValueKey('settings-mcp'),
              icon: AppIcons.configure,
              tint: SettingsHues.abilities,
              title: 'MCP 服务器',
              subtitle: '启停、增删、惰性加载与跨 Agent 同步',
              onTap: () => _push(context, const McpManagerPage()),
            ),
            if (hasNativeDsh) ...[
              SettingsTile(
                icon: AppIcons.webSearch,
                tint: SettingsHues.abilities,
                spot: SettingsIndex.entry(SettingsPageId.webSearch),
                value: text(newApi == null ? null : (newApi ? l10n.engineSearchNewApiBadge : l10n.commonDefault)),
                onTap: () => _push(context, const WebSearchSettingsPage()),
              ),
              SettingsTile(
                icon: AppIcons.generateMedia,
                tint: SettingsHues.abilities,
                spot: SettingsIndex.entry(SettingsPageId.media),
                onTap: () => _push(context, const MediaSettingsPage()),
              ),
              ...pluginSettingsTiles(ref, tint: SettingsHues.abilities),
            ],
            if (ref.watch(operatingSystemProvider) == 'ohos') const LinuxEnvironmentTile(tint: SettingsHues.abilities),
            ...nativeSettingsItems(
              context,
              ref,
              groups: desktop ? const ['plugins', 'phone'] : const ['plugins'],
              tint: SettingsHues.abilities,
            ),
          ],
        ),
        SettingsSection(
          title: l10n.hubSettingsAppearance,
          children: [
            const AppearanceEntryTile(tint: SettingsHues.appearance),
            const ChatTextSizeTile(tint: SettingsHues.appearance),
            SettingsSwitchTile(
              icon: AppIcons.foldTurns,
              tint: SettingsHues.appearance,
              spot: Spots.foldTurns,
              value: settings.foldCompletedTurns,
              onChanged: (v) => unawaited(notifier.setFoldCompletedTurns(v)),
            ),
            if (slim.shows(SlimFeature.pets)) const PetEntryTile(tint: SettingsHues.appearance),
            ...nativeSettingsItems(context, ref, groups: const ['appearance'], tint: SettingsHues.appearance),
          ],
        ),
        SettingsSection(
          title: l10n.hubGroupGeneral,
          children: [
            SettingsTile(
              icon: AppIcons.swap,
              tint: SettingsHues.general,
              spot: SettingsIndex.entry(SettingsPageId.interface),
              value: Text(
                hasNativeDsh
                    ? (slim.on ? l10n.slimInterfaceValue(uiMode.label) : uiMode.label)
                    : (slim.on ? l10n.slimInterfaceValue(l10n.stateUiNative) : l10n.stateUiNative),
              ),
              onTap: () => _push(context, const InterfacePage()),
            ),
            const LanguageSettingsTile(tint: SettingsHues.general),
            if (!desktop) const NotificationSettingsTile(tint: SettingsHues.general),
            if (!desktop) const VoiceSettingsTile(tint: SettingsHues.general),
            const PerformanceSettingsTile(tint: SettingsHues.general),
            if (desktop) ...[
              ValueListenableBuilder<bool>(
                valueListenable: DesktopWindow.instance.autoStart,
                builder: (context, autoStart, _) => SettingsSwitchTile(
                  key: const ValueKey('settings-auto-start'),
                  icon: AppIcons.autostart,
                  tint: SettingsHues.general,
                  title: l10n.desktopAutoStart,
                  subtitle: l10n.desktopAutoStartHint,
                  value: autoStart,
                  onChanged: (v) => unawaited(DesktopWindow.instance.setAutoStart(v)),
                ),
              ),
              ValueListenableBuilder<bool>(
                valueListenable: DesktopWindow.instance.closeToTray,
                builder: (context, closeToTray, _) => SettingsSwitchTile(
                  key: const ValueKey('settings-close-to-tray'),
                  icon: AppIcons.computer,
                  tint: SettingsHues.general,
                  title: l10n.desktopCloseToTray,
                  subtitle: l10n.desktopCloseToTrayHint,
                  value: closeToTray,
                  onChanged: (v) => unawaited(DesktopWindow.instance.setCloseToTray(v)),
                ),
              ),
              SettingsTile(
                key: const ValueKey('settings-reopen-wizard'),
                icon: AppIcons.featured,
                tint: SettingsHues.general,
                title: l10n.desktopReopenWizard,
                subtitle: l10n.desktopReopenWizardHint,
                onTap: () {
                  unawaited(ref.read(desktopFirstRunDoneProvider.notifier).reopen());
                  Navigator.of(context).maybePop();
                },
              ),
            ],
            if (!desktop) ...[
              SettingsTile(
                icon: AppIcons.keepAlive,
                tint: SettingsHues.general,
                spot: SettingsIndex.entry(SettingsPageId.background),
                value: text(
                  exempt == null ? null : (exempt ? l10n.hubValueAllowed : l10n.hubValueNeedsSetup),
                  color: exempt == false ? colors.warning : null,
                ),
                onTap: () => _push(context, const BackgroundGuidePage()),
              ),
              SettingsTile(
                icon: AppIcons.systemAccess,
                tint: SettingsHues.general,
                spot: SettingsIndex.entry(SettingsPageId.systemAccess),
                onTap: () => _push(context, const SystemAccessPage()),
              ),
            ],
            SettingsTile(
              icon: AppIcons.privacy,
              tint: SettingsHues.general,
              spot: SettingsIndex.entry(SettingsPageId.privacy),
              onTap: () => _push(context, const PrivacyPage()),
            ),
            ...nativeSettingsItems(context, ref, groups: const ['general'], tint: SettingsHues.general),
          ],
        ),
        SettingsSection(
          title: l10n.hubGroupHosts,
          children: [
            if (!desktop && engine != null)
              SettingsTile(
                icon: AppIcons.engine,
                tint: SettingsHues.hosts,
                spot: SettingsIndex.entry(SettingsPageId.engine),
                value: StatusChip(tone: engine.tone, label: engine.label),
                onTap: () => _push(context, const EngineScreen()),
              ),
            SettingsTile(
              icon: AppIcons.remoteHosts,
              tint: SettingsHues.hosts,
              spot: SettingsIndex.entry(SettingsPageId.remote),
              value: ssh == 0 ? null : Text(l10n.hubValueHosts(ssh)),
              onTap: () => _push(context, const RemoteScreen()),
            ),
            if (hasNativeDsh)
              SettingsTile(
                icon: AppIcons.configure,
                tint: SettingsHues.hosts,
                spot: SettingsIndex.entry(SettingsPageId.engineParams),
                value: Text(hostName),
                onTap: () => _push(context, const EngineSettingsHubPage()),
              ),
            ...nativeSettingsItems(context, ref, groups: const ['host'], tint: SettingsHues.hosts),
          ],
        ),
        SettingsSection(
          title: l10n.hubGroupHelp,
          children: [
            SettingsTile(
              icon: AppIcons.diagnostics,
              tint: SettingsHues.help,
              spot: SettingsIndex.entry(SettingsPageId.diagnostics),
              onTap: () => _push(context, const DiagnosticsPage()),
            ),
            SettingsTile(
              icon: AppIcons.info,
              tint: SettingsHues.help,
              spot: SettingsIndex.entry(SettingsPageId.about),
              title: '关于 AgentBox',
              value: Text(update.current.name, style: AppType.tabular(Theme.of(context).textTheme.bodyMedium!)),
              onTap: () => _push(context, const AboutPage()),
            ),
          ],
        ),
        Padding(
          padding: EdgeInsets.only(top: desktop ? 12 : 8, bottom: desktop ? 8 : 0),
          child: Center(child: BrandMark(size: 18, color: colors.textDisabled)),
        ),
      ],
    );
    final themedPage = desktop
        ? Theme(
            data: Theme.of(context).copyWith(
              hoverColor: desktopHoverFill(context),
              highlightColor: desktopHoverFill(context, pressed: true),
            ),
            child: page,
          )
        : page;
    // Reads which plugins sit where when the engine hasn't said yet; outside
    // the list, so it is built at once and never part of its layout.
    final stack = Stack(
      fit: StackFit.expand,
      children: [
        themedPage,
        const Positioned(left: 0, top: 0, child: SeatProbe()),
      ],
    );
    final spot = _sectionSpotId(initialSection);
    return spot == null ? stack : SpotFocus(target: spot, child: stack);
  }

  /// 权限's value: 自动兼容当前激活的 Agent（Antigravity / MiniMax Code / DSH / Pi 等）
  /// 以及原生 DSH 引擎，并返回是否为跳过确认的高风险档位。
  (String, bool)? _permissionValue(WidgetRef ref) {
    final hasNativeDsh = ref.watch(activeHostHasNativeDshProvider);
    final activeAgentId = ref.watch(activeAgentBackendProvider);
    if (!hasNativeDsh || activeAgentId != null) {
      if (activeAgentId == null || activeAgentId.isEmpty) return null;
      final defaults = ref.watch(agentChatDefaultsProvider(activeAgentId));
      final controls = ref.watch(agentChatControlsProvider);
      final modes = controls.view.backendId == activeAgentId && controls.view.capabilities.modes.isNotEmpty
          ? controls.view.capabilities.modes
          : (defaults.modes.isNotEmpty ? defaults.modes : agentKnownModes(activeAgentId));
      final modeId = (controls.view.backendId == activeAgentId ? controls.view.mode : null) ??
          defaults.mode ??
          agentSafeDefaultMode(activeAgentId, modes);
      final label = modes.where((o) => o.id == modeId).firstOrNull?.label ?? modeId;
      return (label, agentModeIsBypass(modeId));
    }
    final local = ref.watch(activeHostProvider).isLocal;
    final auto = ref.watch(settingsProvider.select((s) => s.autoApproveCommands));
    final safe = ref.watch(localRuntimeProvider.select((s) => s.status.inSafeMode));
    // On the phone, 完全权限 for new conversations is the app's own switch.
    if (local && auto && !safe) return (permissionName('danger-full-access'), true);
    if (ref.watch(activeConnectionProvider).value == null) return null;
    final state = ref.watch(permissionStateProvider(null)).value;
    final value = state?.hostDefault;
    if (state == null || value == null || state.invalidDefault) return null;
    final name = state.options.where((o) => o.value == value).firstOrNull?.name;
    return (permissionName(value, name), value == 'danger-full-access' || value == 'auto');
  }
}

/// AgentBox 设置顶部概览卡：展示当前激活 Agent 与轻量 Linux 容器运行状态（不再绑定 DeepSeek 账号登录）。
class SettingsOverview extends ConsumerWidget {
  const SettingsOverview({super.key});

  void _push(BuildContext context, Widget page) =>
      Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => page));

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final runtime = ref.watch(localRuntimeProvider);
    final status = runtime.status;
    final engine = EngineStatusView.of(runtime);
    final activeId = ref.watch(activeAgentBackendProvider);
    final backends = ref.watch(agentBackendsProvider).value?.backends ?? const [];
    final activeBackend = activeId == null ? null : backends.where((b) => b.id == activeId).firstOrNull;
    final installedCount = backends.where((b) => b.installed).length;

    final title = activeBackend != null ? '当前 Agent · ${activeBackend.label}' : 'AgentBox 多 Agent 容器';
    final subtitle = activeBackend != null
        ? [?activeBackend.version, '已安装 $installedCount 个 Agent · 点击切换或升级'].join(' · ')
        : installedCount > 0
        ? '已安装 $installedCount 个 Agent · 点击选择或管理版本'
        : '轻量容器已解耦 · 点击自由安装 DSH / MiniMax Code / Pi 等';
    final modeText = executionModeLabel(status.currentExecutionMode);

    return OverviewCard(
      leading: const OverviewGlyph(AppIcons.engine),
      title: Text(title),
      subtitle: Text(subtitle),
      semanticLabel: '$title，$subtitle',
      onTap: () => _push(context, const AgentsPage()),
      footer: isDesktop
          ? null
          : OverviewFooter(
              tone: engine.tone,
              text: [
                status.distro ?? 'Debian Slim',
                engine.label,
                modeText,
              ].join(' · '),
            ),
      onFooterTap: isDesktop ? null : () => _push(context, const EngineScreen()),
    );
  }
}

/// Desktop settings search capsule: frosted [GlassTier.card] surface with 0.5px
/// hairline, pointer cursor, and subtle hover fill cohesive with [DevicesPage]
/// and [DesktopFirstRun].
class _DesktopSettingsSearch extends StatelessWidget {
  const _DesktopSettingsSearch({super.key, required this.hint, required this.onTap});

  final String hint;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final dsh = DshColors.of(context);
    final style = theme.textTheme.bodyMedium!;
    final height = SearchCapsule.heightOf(context);
    return GlassSurface(
      tier: GlassTier.card,
      stadium: true,
      child: DesktopHover(
        onTap: onTap,
        semanticLabel: hint,
        borderRadius: BorderRadius.circular(999),
        cursor: SystemMouseCursors.click,
        child: SizedBox(
          height: height,
          child: Row(
            children: [
              SizedBox(
                width: SearchCapsule.slot,
                height: height,
                child: Icon(AppIcons.search, size: 19, color: dsh.textTertiary),
              ),
              const SizedBox(width: SearchCapsule.textGap),
              Expanded(
                child: Text(
                  hint,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: style.copyWith(color: dsh.textTertiary),
                ),
              ),
              const SizedBox(width: 16),
            ],
          ),
        ),
      ),
    );
  }
}
