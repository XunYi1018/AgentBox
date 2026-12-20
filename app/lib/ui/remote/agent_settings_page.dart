// Agent 设置: one external agent on the active Host, laid out as a 模型渠道
// detail page. How it signs in and the API keys it can run on, what new chats
// with it start with, what its open conversation has loaded, and its version.
//
// ```
//   [✳]  Claude Agent                              [用它聊天]
//        ● 可用 · 2.0.30
//     账号与登录
//   ╭ ◯ 登录            API Key …wxyz · DeepSeek ● › ╮
//   ╰ ⚿ API 配置                     已保存 2 个 Key › ╯
//     新对话默认值
//   ╭ ▣ 模型                                   默认 › ╮
//   │ ◌ 思考深度                                 高 › │
//   ╰ ⛨ 权限模式                             计划模式 › ╯
//     扩展与指令                    (agent_inventory_pages.dart)
//   ╭ ⧉ MCP 服务器                             3 个 › ╮
//   │ ✦ 技能与子代理                             5 个 › │
//   ╰ ▤ 指令文件                                1 个 › ╯
//   ╭ ⓘ 版本                                 2.0.30 ╮
//   ╰ ↻ 检查更新                                      ╯
// ```

import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../feel/feel.dart';
import '../../l10n/l10n.dart';
import '../../state/agent_backend_state.dart';
import '../../state/agent_install_state.dart';
import '../../state/agent_settings_state.dart';
import '../../state/model_channels_state.dart';
import '../bots/bots_page.dart' show BotTag;
import '../chat/agent/agent_mark.dart';
import '../chat/agent/agent_mode_sheet.dart' show agentModeSubtitle;
import '../chat/agent/agent_model_sheet.dart' show agentShortModel;
import '../chat/model_sheet.dart' show effortLabel;
import '../common/app_dialog.dart';
import '../common/list_page_row.dart';
import '../common/page_hero.dart';
import '../common/risk_notice.dart';
import '../common/status_chip.dart';
import '../common/think_glyph.dart';
import '../ecosystem/agy_quota_card.dart';
import '../features/feature_widgets.dart';
import '../features/schedule_editor/schedule_pickers.dart';
import '../providers/provider_widgets.dart' show ProviderDot;
import '../shell/page_frame.dart';
import '../theme/app_icons.dart';
import '../theme/theme.dart';
import '../workspace/text_prompt.dart';
import 'agent_api_keys_page.dart';
import 'agent_context_tuning_sheet.dart';
import 'agent_custom_page.dart';
import 'agent_inventory_pages.dart';
import 'agent_providers_page.dart' show agentSignsInPerService;
import 'agent_scan_widgets.dart';
import 'agent_sign_in_page.dart';
import 'channels/channel_bits.dart' show agentRouteLabel;
import 'model_channels_page.dart';

/// The host sheet's dot and word for [backend].
(StatusTone, String) agentBackendStatus(L10n l10n, AgentBackendInfo backend, {bool installing = false}) {
  if (installing) return (StatusTone.busy, l10n.agentBackendInstalling);
  if (backend.isChecking) return (StatusTone.busy, l10n.agentBackendChecking);
  if (backend.stale) return (StatusTone.warn, l10n.agentBackendStale);
  if (backend.isBroken) return (StatusTone.error, l10n.agentBackendBroken);
  if (backend.isNeedsComponent) return (StatusTone.warn, l10n.agentBackendNeedsComponent);
  if (!backend.installed) return (StatusTone.idle, l10n.agentBackendNotInstalled);
  if (backend.signInMissing) return (StatusTone.warn, l10n.agentBackendNeedsLogin);
  return (StatusTone.ok, l10n.agentBackendReady);
}

/// AgentBox 内置支持自由安装/升级/切换版本/卸载的全部主流 Agent。
const _installable = {
  'acp:dsh',
  'acp:mcode',
  'claude',
  'codex',
  'acp:pi',
  'acp:opencode',
  'acp:gemini',
  'acp:qwen',
  'acp:agy',
};

/// Whether the Host can install, update, switch version or uninstall [backend].
bool agentBackendCanInstall(AgentBackendInfo backend) =>
    backend.installManageable || _installable.contains(backend.id) || backend.installVersion != null;

/// Installs or updates [backend] on the active Host (optional [version], defaults to `latest`).
Future<void> installAgentWithNotice(
  BuildContext context,
  WidgetRef ref,
  AgentBackendInfo backend, {
  String? version,
}) async {
  final messenger = ScaffoldMessenger.maybeOf(context);
  final l10n = context.l10n;
  final failure = await ref.read(agentInstallsProvider.notifier).install(backend, version: version);
  if (!context.mounted) return;
  if (failure == null) Feel.finished();
  messenger?.showSnackBar(
    SnackBar(
      content: Text(
        failure == null
            ? (version != null && version.isNotEmpty
                ? '${backend.label} ($version) 安装完成'
                : l10n.agentBackendInstalled(backend.label))
            : l10n.agentBackendInstallFailed(failure),
      ),
    ),
  );
}

/// 弹窗指定版本号安装/回退 Agent（例如 `latest`、`0.3.0-rc.4`、`next`）。
Future<void> showAgentVersionInstallDialog(
  BuildContext context,
  WidgetRef ref,
  AgentBackendInfo backend,
) async {
  final version = await showTextPrompt(
    context,
    title: '安装指定版本 · ${backend.label}',
    initial: backend.version ?? 'latest',
    hint: '输入版本号或 dist-tag（如 latest、0.3.0-rc.4）',
    maxLength: 64,
  );
  if (version == null || version.trim().isEmpty || !context.mounted) return;
  await installAgentWithNotice(context, ref, backend, version: version.trim());
}

/// 二次确认后卸载指定 Agent。
Future<void> uninstallAgentWithNotice(
  BuildContext context,
  WidgetRef ref,
  AgentBackendInfo backend,
) async {
  final confirmed = await showAppDialog<bool>(
    context: context,
    builder: (dialog) => AlertDialog(
      title: Text('卸载 ${backend.label}？'),
      content: Text('将从容器移除 ${backend.installPackage ?? backend.label}。历史对话与配置目录保留，可随时重新安装。'),
      actions: [
        TextButton(onPressed: () => Navigator.pop(dialog, false), child: const Text('取消')),
        FilledButton(
          style: FilledButton.styleFrom(
            backgroundColor: DshColors.of(dialog).danger,
            foregroundColor: DshColors.of(dialog).onDanger,
          ),
          onPressed: () => Navigator.pop(dialog, true),
          child: const Text('确认卸载'),
        ),
      ],
    ),
  );
  if (confirmed != true || !context.mounted) return;
  final messenger = ScaffoldMessenger.maybeOf(context);
  final failure = await ref.read(agentInstallsProvider.notifier).uninstall(backend);
  if (!context.mounted) return;
  if (failure == null) Feel.finished();
  messenger?.showSnackBar(
    SnackBar(content: Text(failure == null ? '已卸载 ${backend.label}' : '卸载失败：$failure')),
  );
}

class AgentSettingsPage extends ConsumerStatefulWidget {
  const AgentSettingsPage({super.key, required this.backendId});

  static Route<void> route(String backendId) =>
      MaterialPageRoute<void>(builder: (_) => AgentSettingsPage(backendId: backendId));

  final String backendId;

  @override
  ConsumerState<AgentSettingsPage> createState() => _AgentSettingsPageState();
}

class _AgentSettingsPageState extends ConsumerState<AgentSettingsPage> {
  String get _id => widget.backendId;

  @override
  void initState() {
    super.initState();
    Future.microtask(() {
      if (mounted) unawaited(ref.read(agentBackendsScanProvider.notifier).maybeRefresh());
    });
  }

  /// Chats run on this agent from now on; back to the conversation. One that
  /// still has to sign in does that first.
  Future<void> _use(BuildContext context, AgentBackendInfo backend) async {
    final navigator = Navigator.of(context);
    if (backend.signInMissing) {
      unawaited(navigator.push(AgentSignInPage.route(_id, choose: true)));
      return;
    }
    Feel.tick();
    await ref.read(agentBackendChoiceProvider.notifier).select(_id);
    if (navigator.mounted) navigator.popUntil((route) => route.isFirst);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final colors = DshColors.of(context);
    void push(Route<void> route) => unawaited(Navigator.of(context).push(route));
    final connection = ref.watch(agentBackendsConnectionProvider);
    final snapshot = ref.watch(agentBackendsProvider);
    final backend = snapshot.value?.backends.where((b) => b.id == _id).firstOrNull;
    if (backend == null) {
      return AppPage.list(
        title: l10n.agentSettingsTitle,
        actions: [if (connection != null) const AgentRescanAction(buttonKey: ValueKey('agent-settings-rescan'))],
        children: [
          if (connection == null)
            const FeatureOffline()
          else if (snapshot.isLoading)
            const FeatureLoading()
          else if (snapshot.hasError) ...[
            FeatureMessage(
              icon: AppIcons.error,
              title: l10n.agentBackendDetectFailed,
              body: agentDetectErrorReason(l10n, snapshot.error!),
              action: (l10n.commonRetry, () => unawaited(ref.read(agentBackendsScanProvider.notifier).rescan())),
            ),
            ListPageCard(
              key: const ValueKey('agent-settings-manual-fallback-card'),
              children: [
                if (!_id.startsWith('acp:custom-'))
                  ListPageRow(
                    key: const ValueKey('agent-settings-error-manual-path'),
                    icon: AppIcons.enterPath,
                    title: l10n.agentScanCustomPath,
                    subtitle: l10n.agentScanManualConfigHint,
                    onTap: () => unawaited(showManualAgentPathSheet(context, ref, initialBackendId: _id)),
                  ),
                ListPageRow(
                  key: const ValueKey('agent-settings-error-custom-agent'),
                  icon: AppIcons.configure,
                  title: l10n.agentCustomTitle,
                  subtitle: l10n.agentCustomEntryHint,
                  onTap: () => push(AgentCustomAgentsPage.route()),
                ),
              ],
            ),
          ]
          else
            FeatureMessage(
              icon: AppIcons.unsupported,
              title: snapshot.value == null ? l10n.agentSettingsUnavailable : l10n.agentSettingsGone,
            ),
        ],
      );
    }

    final keys = agentTakesKeys(_id) ? ref.watch(agentApiKeysProvider(_id)).value : null;
    final signIn = agentSignInSummary(l10n, backend, keys: keys);
    final progress = ref.watch(agentInstallsProvider)[_id];
    final installing = progress != null;
    final updates = ref.watch(agentUpdatesProvider);
    final updateInfo = updates.items[_id];
    final (tone, state) = agentBackendStatus(l10n, backend, installing: installing);
    final keyHint = agentApiKeyHint(l10n, _id);
    final channels = ref.watch(modelChannelsProvider).value;
    final current = ref.watch(agentBackendChoiceProvider) == _id;
    final canInstall = agentBackendCanInstall(backend);
    final allowOverride = !_id.startsWith('acp:custom-');
    final source = agentSourceLabel(l10n, backend.source);
    final isStale = backend.stale;
    final showBrokenCard = backend.isBroken && !isStale;
    const gap = SizedBox(height: 24);

    return AppPage(
      title: backend.label,
      actions: const [AgentRescanAction(buttonKey: ValueKey('agent-settings-rescan'))],
      hero: PageHero(
        leading: AgentMark(id: _id, label: backend.label, size: 56),
        title: backend.label,
        subtitle: Row(
          children: [
            if (backend.isChecking) const AgentRowSpinner() else ProviderDot(tone),
            const SizedBox(width: 6),
            Flexible(
              child: Text(
                [
                  state,
                  ?backend.version,
                  if (source != null && source != 'PATH') source,
                  if (backend.offPath) l10n.agentScanOffPathTag,
                  if (backend.acp) l10n.agentBackendAcp,
                ].join(' · '),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
        ),
        trailing: !backend.installed || backend.isChecking || showBrokenCard
            ? null
            : current
            ? BotTag(l10n.agentsInUse)
            : FilledButton.tonal(
                style: FilledButton.styleFrom(visualDensity: VisualDensity.compact),
                onPressed: () => unawaited(_use(context, backend)),
                child: Text(l10n.agentsUse),
              ),
      ),
      slivers: [
        SliverList.list(
          children: [
            if (showBrokenCard) ...[
              ListPageCard(
                children: [
                  ListPageRow(
                    key: const ValueKey('agent-broken-diagnostic'),
                    icon: AppIcons.error,
                    iconColor: colors.danger,
                    title: l10n.agentBackendBroken,
                    subtitle: backend.diagnostic ?? backend.hint ?? l10n.agentScanBrokenFallback,
                    subtitleColor: colors.danger,
                    subtitleMaxLines: 4,
                    trailing: TextButton(
                      onPressed: () => unawaited(ref.read(agentBackendsScanProvider.notifier).rescan()),
                      child: Text(l10n.commonRetry),
                    ),
                    chevron: false,
                  ),
                ],
              ),
              gap,
            ],
            if (!backend.installed) ...[
              // Nothing else applies until it is on the Host.
              if (isStale && canInstall)
                ListPageCard(
                  children: [
                    ListPageRow(
                      key: const ValueKey('agent-update-stale'),
                      icon: AppIcons.refresh,
                      title: installing ? l10n.agentSettingsUpdating : l10n.agentSettingsUpdate,
                      subtitle: installing && progress.isNotEmpty
                          ? progress
                          : (backend.diagnostic ?? l10n.agentSettingsUpdateHint),
                      subtitleMaxLines: 3,
                      trailing: installing ? const AgentRowSpinner() : null,
                      chevron: false,
                      onTap: installing ? null : () => unawaited(installAgentWithNotice(context, ref, backend)),
                    ),
                  ],
                )
              else if (isStale) ...[
                FeatureNote(backend.diagnostic ?? l10n.agentSettingsUpdateHint),
                if (backend.hint case final hint? when hint.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
                    child: AgentCommandBox(command: hint),
                  ),
              ] else if (backend.isNeedsComponent && canInstall)
                ListPageCard(
                  children: [
                    ListPageRow(
                      key: const ValueKey('agent-install-component'),
                      icon: AppIcons.download,
                      title: installing ? state : l10n.agentScanInstallComponent,
                      subtitle: installing && progress.isNotEmpty
                          ? progress
                          : l10n.agentScanNeedsComponentHint(backend.label),
                      subtitleMaxLines: 2,
                      trailing: installing ? const AgentRowSpinner() : null,
                      chevron: false,
                      onTap: installing ? null : () => unawaited(installAgentWithNotice(context, ref, backend)),
                    ),
                  ],
                )
              else if (canInstall && !showBrokenCard && !backend.isChecking)
                ListPageCard(
                  children: [
                    ListPageRow(
                      icon: AppIcons.download,
                      title: installing ? state : '安装最新版 (${backend.label})',
                      subtitle: installing && progress.isNotEmpty
                          ? progress
                          : (backend.installPackage != null
                              ? '将自动安装 ${backend.installPackage}@latest'
                              : l10n.agentsInstallHint(backend.label)),
                      trailing: installing ? const AgentRowSpinner() : null,
                      chevron: false,
                      onTap: installing ? null : () => unawaited(installAgentWithNotice(context, ref, backend, version: 'latest')),
                    ),
                    ListPageRow(
                      icon: AppIcons.configure,
                      title: '安装指定版本',
                      subtitle: '可指定精确 semver 版本号或 rc / next 标签',
                      chevron: true,
                      onTap: installing ? null : () => unawaited(showAgentVersionInstallDialog(context, ref, backend)),
                    ),
                  ],
                )
              else if (!showBrokenCard && !backend.isChecking) ...[
                FeatureNote(l10n.agentBackendHowToInstall(backend.label)),
                if (backend.hint case final hint? when hint.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
                    child: AgentCommandBox(command: hint),
                  ),
              ],
              if (!showBrokenCard && !backend.isChecking && !isStale) FeatureNote(l10n.agentsAfterInstall),
              gap,
              AgentCliDetailsSection(backend: backend, allowOverride: allowOverride),
            ] else ...[
              ListPageCard(
                title: l10n.agentSettingsSignInGroup,
                children: [
                  ListPageRow(
                    icon: AppIcons.account,
                    title: l10n.agentSettingsSignIn,
                    subtitle: signIn.text,
                    trailing: ProviderDot(signIn.tone),
                    chevron: true,
                    onTap: () => push(AgentSignInPage.route(_id)),
                  ),
                  // The Host's shared channels, where it has them; else the agent's own keys.
                  if (channels?.targets.where((target) => target.backend == _id).firstOrNull case final target?)
                    ListPageRow(
                      key: const ValueKey('agent-settings-channels'),
                      icon: AppIcons.apiKey,
                      title: l10n.agentSettingsChannels,
                      // What new chats run on now: the official sign-in or a channel.
                      subtitle: !target.many
                          ? agentRouteLabel(l10n, backend.activeChannel)
                          : switch ([
                              for (final channel in channels!.channels)
                                if (channel.uses.contains(_id)) channel.name,
                            ]) {
                              [] => keyHint,
                              final used => used.join('、'),
                            },
                      onTap: () => push(ModelChannelsPage.route(_id)),
                    )
                  else if (agentTakesKeys(_id))
                    ListPageRow(
                      icon: AppIcons.apiKey,
                      title: l10n.agentSettingsApi,
                      subtitle: keys == null || keys.keys.isEmpty
                          ? keyHint
                          : l10n.agentSettingsKeysSaved(keys.keys.length),
                      onTap: () => push(AgentApiKeysPage.route(_id)),
                    )
                  else if (agentSignsInPerService(_id))
                    ListPageRow(
                      icon: AppIcons.link,
                      title: l10n.agentProvidersCustom,
                      subtitle: l10n.agentProvidersCustomHint,
                      subtitleMaxLines: 2,
                      onTap: () => push(AgentApiKeysPage.route(_id)),
                    ),
                ],
              ),
              gap,
              if (supportsAgentQuota(_id)) ...[
                AgentQuotaCard(backendId: _id, inset: 16, asListCard: true),
                gap,
              ],
              _NewChatDefaults(backendId: _id, label: backend.label),
              AgentInventoryCard(backendId: _id),
              ListPageCard(
                title: '版本与生命周期管理',
                children: [
                  ListPageRow(
                    icon: AppIcons.info,
                    title: l10n.commonVersion,
                    subtitle: [
                      if (backend.installPackage != null) backend.installPackage!,
                      if (updateInfo?.latestVersion != null)
                        updateInfo!.updateAvailable
                            ? '可更新至 v${updateInfo.latestVersion}'
                            : '已是最新版本 (v${updateInfo.latestVersion})',
                    ].where((s) => s.isNotEmpty).join(' · '),
                    value: backend.version ?? '—',
                  ),
                  if (canInstall) ...[
                    ListPageRow(
                      key: ValueKey('agent-check-update-$_id'),
                      icon: AppIcons.refresh,
                      title: updates.checking ? '正在检查远端版本…' : '检查更新',
                      subtitle: updateInfo?.error != null
                          ? '检查失败：${updateInfo!.error}'
                          : '从 npm 源拉取最新版本信息（不依赖 App 发版）',
                      trailing: updates.checking ? const AgentRowSpinner() : null,
                      chevron: false,
                      onTap: updates.checking
                          ? null
                          : () async {
                              final messenger = ScaffoldMessenger.maybeOf(context);
                              final err = await ref.read(agentUpdatesProvider.notifier).check(backend: _id);
                              if (!context.mounted) return;
                              final info = ref.read(agentUpdatesProvider).items[_id];
                              messenger?.showSnackBar(
                                SnackBar(
                                  content: Text(
                                    err != null
                                        ? '检查更新失败：$err'
                                        : info?.updateAvailable == true
                                            ? '发现新版本：v${info!.latestVersion}'
                                            : (info?.latestVersion != null
                                                ? '当前已是最新版本（v${info!.latestVersion}）'
                                                : '检查完成'),
                                  ),
                                ),
                              );
                            },
                    ),
                    ListPageRow(
                      key: ValueKey('agent-update-latest-$_id'),
                      icon: AppIcons.download,
                      title: installing
                          ? l10n.agentSettingsUpdating
                          : (updateInfo?.updateAvailable == true
                              ? '更新到 v${updateInfo!.latestVersion}'
                              : '更新 / 重装最新版 (latest)'),
                      subtitle: installing && progress.isNotEmpty
                          ? progress
                          : '立即在容器内更新至上游最新 release 版本',
                      trailing: installing ? const AgentRowSpinner() : null,
                      chevron: false,
                      onTap: installing
                          ? null
                          : () => unawaited(installAgentWithNotice(context, ref, backend, version: 'latest')),
                    ),
                    ListPageRow(
                      key: ValueKey('agent-install-version-$_id'),
                      icon: AppIcons.configure,
                      title: '安装指定版本 / 回退版本',
                      subtitle: '手动输入版本号或 dist-tag（如 0.3.0-rc.4、latest）',
                      chevron: true,
                      onTap: installing ? null : () => unawaited(showAgentVersionInstallDialog(context, ref, backend)),
                    ),
                    ListPageRow(
                      key: ValueKey('agent-uninstall-$_id'),
                      icon: AppIcons.close,
                      title: '卸载 ${backend.label}',
                      subtitle: '移除该 CLI/SDK 包并释放容器磁盘空间',
                      danger: true,
                      chevron: false,
                      onTap: installing ? null : () => unawaited(uninstallAgentWithNotice(context, ref, backend)),
                    ),
                  ],
                ],
              ),
              gap,
              AgentCliDetailsSection(backend: backend, allowOverride: allowOverride),
            ],
            if (_id.startsWith('acp:custom-')) ...[
              gap,
              ListPageCard(
                children: [
                  ListPageRow(
                    icon: AppIcons.configure,
                    title: l10n.agentCustomTitle,
                    subtitle: l10n.agentCustomEntryHint,
                    onTap: () => push(AgentCustomAgentsPage.route()),
                  ),
                ],
              ),
            ],
          ],
        ),
      ],
    );
  }
}

/// 新对话默认值: the model, thinking depth and permission mode a new chat
/// with this agent starts on, picked from what its last session offered.
/// Left out once a session has shown the agent offers none of them.
class _NewChatDefaults extends ConsumerWidget {
  const _NewChatDefaults({required this.backendId, required this.label});

  final String backendId;
  final String label;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final defaults = ref.watch(agentChatDefaultsProvider(backendId));
    final controller = ref.read(agentChatDefaultsProvider(backendId).notifier);
    final supportsContextTuning = const {'acp:mcode', 'acp:pi', 'acp:dsh', 'acp:agy', 'claude', 'codex'}.contains(backendId);
    if (defaults.learned &&
        defaults.models.isEmpty &&
        defaults.modes.isEmpty &&
        defaults.efforts.isEmpty &&
        defaults.contextWindows.isEmpty &&
        !supportsContextTuning) {
      return const SizedBox.shrink();
    }

    // The choice sheet: 「默认」 first ('' stands for it; null is a dismissed sheet).
    Future<void> pick({
      required String title,
      required List<AgentOption> options,
      required String? current,
      required String Function(AgentOption option) labelOf,
      String? Function(AgentOption option)? subtitleOf,
      required FutureOr<void> Function(String? picked) onPicked,
    }) async {
      final picked = await showChoiceSheet<String>(
        context,
        title: title,
        selected: current ?? '',
        choices: [
          Choice('', l10n.commonDefault, subtitle: l10n.agentSettingsDefaultChoice(label)),
          for (final option in options)
            Choice(
              option.id,
              labelOf(option),
              subtitle: subtitleOf != null
                  ? subtitleOf(option)
                  : switch (option.description) {
                      final description? when description.isNotEmpty => description,
                      _ => null,
                    },
            ),
        ],
      );
      if (picked == null || picked == (current ?? '') || !context.mounted) return;
      Feel.tick();
      await onPicked(picked.isEmpty ? null : picked);
    }

    String valueOf(String? id, List<AgentOption> options, String Function(String id, String? label) name) =>
        id == null ? l10n.commonDefault : name(id, options.where((o) => o.id == id).firstOrNull?.label);

    final iconColor = Theme.of(context).colorScheme.onSurfaceVariant;
    return Padding(
      padding: const EdgeInsets.only(bottom: 24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ListPageCard(
            title: l10n.agentSettingsDefaults,
            children: [
              if (!defaults.learned)
                ListPageRow(
                  icon: AppIcons.model,
                  iconColor: DshColors.of(context).textTertiary,
                  title: defaults.modes.isEmpty
                      ? l10n.agentSettingsDefaultsUnknown
                      : l10n.agentSettingsDefaultsUnknownModels,
                  subtitle: l10n.agentSettingsDefaultsLater,
                ),
              if (defaults.models.isNotEmpty)
                ListPageRow(
                  icon: AppIcons.model,
                  title: l10n.agentControlModel,
                  value: valueOf(defaults.model, defaults.models, (id, name) => name ?? agentShortModel(id) ?? id),
                  onTap: () => pick(
                    title: l10n.agentControlModel,
                    options: defaults.models,
                    current: defaults.model,
                    labelOf: (o) => o.label,
                    onPicked: (model) => unawaited(controller.pick(model: model)),
                  ),
                ),
              if (defaults.efforts.isNotEmpty)
                ListPageRow(
                  leading: ThinkGlyph(size: 20, color: iconColor),
                  title: l10n.engineFieldReasoningEffort,
                  value: valueOf(defaults.effort, defaults.efforts, effortLabel),
                  onTap: () => pick(
                    title: l10n.engineFieldReasoningEffort,
                    options: defaults.efforts,
                    current: defaults.effort,
                    labelOf: (o) => effortLabel(o.id, o.label),
                    onPicked: (effort) => unawaited(controller.pick(effort: effort)),
                  ),
                ),
              if (defaults.contextWindows.isNotEmpty)
                ListPageRow(
                  icon: AppIcons.configure,
                  title: '新对话默认上下文长度',
                  value: valueOf(defaults.contextWindow, defaults.contextWindows, (id, name) => name ?? id),
                  onTap: () => pick(
                    title: '选择默认上下文长度',
                    options: defaults.contextWindows,
                    current: defaults.contextWindow,
                    labelOf: (o) => o.label,
                    onPicked: (cw) => unawaited(controller.pick(contextWindow: cw)),
                  ),
                ),
              if (backendId == 'acp:agy')
                const ListPageRow(
                  icon: AppIcons.compact,
                  title: '上下文上限',
                  subtitle: 'Antigravity OAuth 服务端固定上限（直连 API Key 自动按模型原始容量）',
                  value: '512K / 256K',
                  chevron: false,
                )
              else if (supportsContextTuning)
                ListPageRow(
                  icon: AppIcons.compact,
                  title: '上下文长度与压缩策略',
                  subtitle: switch (backendId) {
                    'acp:mcode' => '支持会话内实时切换 400K / 512K ↔ 1M 及默认档位',
                    'acp:pi' => '按模型编辑 ~/.pi/agent/models.json 的上下文长度',
                    'acp:dsh' => '管理 DSH 内置/自定义模型窗口与自动压缩策略',
                    'claude' => '配置自动压缩触发比例（200K / 1M 由模型项切换）',
                    'codex' => '配置 ~/.codex/config.toml 的模型上下文与压缩阈值',
                    _ => '调节上下文长度与压缩参数',
                  },
                  onTap: () => unawaited(showAgentContextTuningSheet(context, backendId: backendId)),
                ),
              if (defaults.modes.isNotEmpty)
                ListPageRow(
                  icon: AppIcons.permissions,
                  title: l10n.agentControlMode,
                  value: valueOf(defaults.mode, defaults.modes, (id, name) => name ?? id),
                  onTap: () => unawaited(
                    pick(
                      title: l10n.agentControlMode,
                      options: defaults.modes,
                      current: defaults.mode,
                      labelOf: (o) => o.label,
                      subtitleOf: (o) => agentModeSubtitle(l10n, backendId, o),
                      onPicked: (mode) async {
                        if (agentModeIsBypass(mode) && !await confirmRisk(context, RiskNotices.fullAccess)) return;
                        await controller.pick(mode: mode);
                      },
                    ),
                  ),
                ),
            ],
          ),
          FeatureNote(l10n.agentSettingsDefaultsHint(label)),
        ],
      ),
    );
  }
}
