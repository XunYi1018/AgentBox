// Every companion window shares the phone model/tool loop. Full mode resolves
// each model round through a native DSH Host; on AgentBox slim containers or
// Light mode it runs directly against ANY configured model — including live
// container Agents (Antigravity / MiniMax Code / DSH / Pi / Claude / Codex),
// reused Tavern channels, or any OpenAI / Anthropic compatible API.

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../companion/companion_agent.dart';
import '../companion/companion_memory_worker.dart';
import '../companion/companion_mind.dart';
import '../companion/companion_state.dart';
import '../usage/usage_stats.dart';
import 'agentbox_compat.dart';
import 'connection_state.dart';
import 'hosts_state.dart';
import 'provider_keys.dart';
import 'settings_state.dart';

/// 解析伙伴小屋当前实际应使用的 [CompanionMind]：
/// - 若用户显式选择了容器 Agent（`agentbox://`），动态填充当前实时容器端口与 Token；
/// - 若用户从未挑选模型且没有 DeepSeek API Key，但容器内已有已安装 Agent，自动绑定该容器 Agent（免 Key 即用）；
/// - 否则使用用户手动挑选的模型或已有 DeepSeek 配置。
CompanionMind resolveEffectiveCompanionMind({
  required AppSettings settings,
  required AgentBoxCompatEndpoint? compat,
  required List<AgentBackendInfo> installedAgents,
}) {
  final picked = settings.companionPicked;
  if (picked != null) {
    if (picked.isAgentBox) {
      if (compat == null) return picked;
      return picked.copyWith(
        baseUrl: compat.baseUrl,
        apiKey: compat.token,
        headers: compat.headers,
      );
    }
    return picked;
  }
  if (!settings.hasApiKey && compat != null && installedAgents.isNotEmpty) {
    final agent = installedAgents.first;
    return CompanionMind(
      provider: 'agentbox',
      service: '容器 Agent',
      label: '${agent.label}（容器 Agent）',
      api: ProviderApi.openaiCompletions,
      baseUrl: compat.baseUrl,
      model: agentBoxCompatModelId(agent.id),
      headers: compat.headers,
      apiKey: compat.token,
    );
  }
  return settings.companionMind;
}

/// 供界面与后台统一读取当前实际生效的伙伴模型。
final companionEffectiveMindProvider = Provider<CompanionMind>((ref) {
  final settings = ref.watch(settingsProvider);
  final compat = ref.watch(agentBoxCompatEndpointProvider).value;
  final installed = ref.watch(agentBoxInstalledBackendsProvider);
  return resolveEffectiveCompanionMind(settings: settings, compat: compat, installedAgents: installed);
});

/// A mode or connection change does not create a second chat runtime. Windows
/// attach to this owner; disposing a window does not dispose the provider.
final companionAgentProvider = Provider<CompanionAgent>((ref) {
  final agent = CompanionAgent(
    ref: ref,
    memoryTransport: () => ref.read(companionAgentMemoryTransportProvider),
    host: () => ref.read(companionAgentHostProvider),
    client: () {
      if (!ref.mounted) {
        throw const DshClosedException('Companion agent closed');
      }
      return ref.read(companionLightClientProvider)();
    },
    mind: () => ref.read(companionEffectiveMindProvider),
    onUsage: (usage) {
      if (!ref.mounted) return;
      final input = usage.reportedInputTokens;
      if (input != null || usage.outputTokens != null) {
        ref.read(usageStatsProvider.notifier).tokens(input ?? 0, usage.outputTokens ?? 0);
      }
    },
    onUsageSettled: (usage, {required partial}) {
      if (ref.mounted) {
        ref.read(usageStatsProvider.notifier).tokenUsage(UsageTokenSource.companion, usage, partial: partial);
      }
    },
  );
  ref.onDispose(agent.dispose);
  return agent;
});

/// Light / AgentBox direct mode keeps its phone transport (including dynamic container Agent bridge).
final companionAgentMemoryTransportProvider = Provider<CompanionMemoryTransport>((ref) {
  return CompanionLightMemoryTransport(
    mind: ref.watch(companionEffectiveMindProvider),
    client: () => ref.read(companionLightClientProvider)(),
  );
});

/// The models of this phone's own engine she can ask without it, by provider:
/// the address as the engine has it, the key as this phone keeps it. A key only
/// the engine holds stays there, and while the engine is off there is no list.
final companionProviderMindsProvider = FutureProvider.autoDispose<List<CompanionMind>>((ref) async {
  final local = await ref.watch(localConnectionProvider.future);
  if (local == null || !local.hasDsh) return const [];
  final (settings, keys) = await (
    local.client.providerSettings(),
    ref.watch(providerKeyVaultProvider).readAll(),
  ).wait;
  final minds = <CompanionMind>[];
  for (final profile in settings?.profiles ?? const <ProviderProfile>[]) {
    final keyRef = (profile.apiKeyEnv?.isEmpty ?? true) ? null : profile.route;
    final key = keyRef == null ? '' : keys[keyRef];
    if (key == null || !profile.handDeclared || !companionSpeaks(profile.protocol)) continue;
    minds.addAll([
      for (final model in profile.models)
        CompanionMind(
          provider: profile.route,
          service: profile.label,
          label: model.label,
          api: profile.protocol!,
          baseUrl: profile.baseUrl!,
          model: model.id,
          readsImages: model.acceptsImages(routeDefault: profile.defaultInput ?? const ['text']),
          headers: profile.headers,
          keyRef: keyRef,
          apiKey: key,
        ),
    ]);
  }
  return minds;
});

/// The porch's text-only model route (her card, her visits): her own, so whatever model she talks
/// with (a third-party one or container Agent included) works there too.
final companionSocialRouteProvider = Provider<Future<CompanionMemoryTransport> Function()>((ref) {
  return () async =>
      await ref.read(companionAgentProvider).auxiliaryRoute() ?? ref.read(companionAgentMemoryTransportProvider);
});

typedef CompanionAgentHost = ({HostRef host, DshClient? client});

/// 仅当已连接且主机具备原生 `dsh web`（`connection.hasDsh == true`）且未选轻量模式时才走 Full 宿主模式；
/// 在纯 AgentBox 多 Agent 容器上自动走多模型直连模式（支持容器 Agent 与任意 API），彻底避免调用不存在的 DSH 路由。
final companionAgentHostProvider = Provider<CompanionAgentHost?>((ref) {
  final mode = ref.watch(companionModeProvider);
  final connection = ref.watch(activeConnectionProvider).value;
  final host = ref.watch(activeHostProvider);
  if (mode == CompanionMode.light) return null;
  if (connection == null || !connection.hasDsh) return null;
  return (host: host, client: connection.client);
});
