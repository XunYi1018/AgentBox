// The app's one [Tavern]: the engine (packages/dsh_tavern) opened on
// `<app support>/tavern`. It opens asynchronously, so the screens get a
// [DeferredTavern] that queues calls until it is ready. It follows 酒馆设置's
// channel, supports any OpenAI-compatible provider AND live AgentBox container
// Agents (`/dsh-go/v1/compat/v1`), without locking the user to DeepSeek.

import 'package:dsh_tavern/dsh_tavern.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

import '../state/agent_backend_state.dart';
import '../state/agentbox_compat.dart';
import '../state/settings_state.dart';
import '../usage/usage_stats.dart';
import 'deferred_tavern.dart';
import 'tavern_channels.dart';
import 'tavern_script_host.dart';
import 'tavern_settings.dart';

/// Invalidated after a global regex library edit. Cached floors follow it
/// without reading the editor's list of scripts and large replacement texts.
final tavernDisplayRulesProvider = Provider<Object>((ref) => Object());

/// 解析「容器 Agent 桥接」时默认选用的已安装 Agent ID。
String? _fallbackCompatBackend(Ref ref) {
  final active = ref.read(activeAgentBackendProvider);
  final installed = ref.read(agentBoxInstalledBackendsProvider);
  if (active != null && installed.any((b) => b.id == active)) return active;
  return installed.firstOrNull?.id ?? active;
}

final tavernProvider = Provider<Tavern>((ref) {
  final tavern = DeferredTavern(() async {
    final support = await getApplicationSupportDirectory();
    return TavernEngine.open(
      support,
      modelClient: TavernModelClient(
        onUsageSettled: (report, {required partial}) {
          if (!ref.mounted) return;
          final fields = report?.fields;
          Object? read(String key) => switch (fields?[key]) {
            {'state': 'invalid'} => -1,
            {'state': 'reported', 'value': final int value} => value,
            _ => null,
          };
          ref.read(usageStatsProvider.notifier).tokenUsage(UsageTokenSource.tavern, {
            // Chat Completions prompt_tokens already includes cache hits.
            'inputTokens': read('prompt_tokens'),
            'outputTokens': read('completion_tokens'),
          }, partial: partial);
        },
      ),
    );
  }());
  ref.onDispose(tavern.close);
  final keys = ref.read(tavernChannelKeysProvider);
  void configure() {
    if (!ref.mounted) return;
    final settings = ref.read(tavernSettingsProvider);
    final compat = ref.read(agentBoxCompatEndpointProvider).value;
    final fallbackBackend = _fallbackCompatBackend(ref);
    tavern.configure(
      tavernModelConfig(
        settings,
        appKey: () => ref.read(settingsProvider).apiKey,
        keys: keys,
        compat: compat,
        fallbackCompatBackend: fallbackBackend,
      ),
    );
  }

  configure();
  ref.listen(tavernSettingsProvider, (_, _) => configure());
  ref.listen(agentBoxCompatEndpointProvider, (_, _) => configure());
  ref.listen(activeAgentBackendProvider, (_, _) => configure());
  ref.listen(agentBoxInstalledBackendsProvider, (_, _) => configure());
  ref.listen(settingsProvider.select((s) => s.apiKey), (_, _) => configure());
  return tavern;
});

/// What the engine talks to under [settings]:
/// 1) 用户选择的任意 OpenAI 兼容渠道（含 `agentbox://local/v1` 动态容器 Agent 桥接）
/// 2) 若未手动选渠道且未填 DeepSeek Key，但容器内已有可用 Agent，自动走容器 Agent 桥接
/// 3) 若用户已填写 DeepSeek API Key，则兼容原有 DeepSeek 官方渠道
TavernModelConfig tavernModelConfig(
  TavernSettings settings, {
  required String Function() appKey,
  required TavernChannelKeys keys,
  AgentBoxCompatEndpoint? compat,
  String? fallbackCompatBackend,
}) {
  TavernModelConfig compatConfig(String model, {TavernModelConfig? auxiliary}) => TavernModelConfig(
    apiKey: () async => compat?.token.isNotEmpty == true ? compat!.token : null,
    baseUrl: compat?.baseUrl ?? 'http://127.0.0.1:0/dsh-go/v1/compat/v1',
    model: model,
    deepseek: false,
    thinking: false,
    headers: compat?.headers ?? const {},
    auxiliary: auxiliary,
  );

  TavernModelConfig config(
    TavernChannel? channel,
    String model, {
    bool thinking = false,
    TavernModelConfig? auxiliary,
  }) {
    if (channel != null && isAgentBoxCompatUrl(channel.baseUrl)) {
      return compatConfig(channel.model, auxiliary: auxiliary);
    }
    if (channel == null && appKey().trim().isEmpty && compat != null && fallbackCompatBackend != null) {
      return compatConfig(agentBoxCompatModelId(fallbackCompatBackend), auxiliary: auxiliary);
    }
    return TavernModelConfig(
      apiKey: () async {
        final key = (channel == null ? appKey() : await keys.read(channel.id))?.trim();
        return key == null || key.isEmpty ? null : key;
      },
      baseUrl: channel?.baseUrl ?? tavernDeepSeekBaseUrl,
      model: model,
      deepseek: channel?.deepseek ?? true,
      thinking: thinking,
      headers: channel?.headers ?? const {},
      auxiliary: auxiliary,
    );
  }

  final helper = settings.auxiliaryChannel;
  return config(
    settings.activeChannel,
    settings.activeModel,
    thinking: settings.thinking,
    auxiliary: switch (settings.auxiliary) {
      tavernAuxiliaryDeepSeek when appKey().trim().isNotEmpty => config(null, tavernModels.first),
      _ when helper != null => config(helper, helper.model),
      _ => null,
    },
  );
}

/// The app's host for card scripts, one per tavern: what the engine delivers
/// to a canvas page's script context goes to that page.
final tavernScriptPagesProvider = Provider<TavernScriptPages>((ref) {
  ref.watch(tavernProvider);
  return TavernScriptPages(offline: () => ref.read(tavernSettingsProvider).islandOffline);
});

/// Every character, as the library lists them.
final tavernCharactersProvider = StreamProvider<List<TavernCharacter>>(
  (ref) => ref.watch(tavernProvider).watchCharacters(),
);

/// One character in full. The list carries only what a card in the grid
/// shows; greetings, the definition and the creator's notes come from here,
/// read again whenever the list changes (an edit, a re-import).
final tavernCharacterDetailProvider = FutureProvider.autoDispose.family<TavernCharacter?, String>((ref, id) {
  ref.watch(tavernCharactersProvider);
  return ref.watch(tavernProvider).character(id);
});

/// Chats, newest first; one character's when the argument is its id.
final tavernChatsProvider = StreamProvider.family<List<TavernChatSummary>, String?>(
  (ref, characterId) => ref.watch(tavernProvider).watchChats(characterId: characterId),
);

/// Saved personas (人设).
final tavernPersonasProvider = StreamProvider<List<TavernPersona>>((ref) => ref.watch(tavernProvider).watchPersonas());

/// Who you are in a chat (null: outside any chat, just the default). Read
/// again whenever the personas notify, which default and binding changes do.
final tavernPersonaSelectionProvider = FutureProvider.family<PersonaSelection, String?>((ref, chatId) {
  ref.watch(tavernPersonasProvider);
  return ref.watch(tavernProvider).personaSelection(chatId: chatId);
});

/// 仅当既没有自定义渠道、也没有可用容器 Agent 桥接、也没有 DeepSeek Key 时才提示配置模型。
final tavernNeedsKeyProvider = Provider<bool>((ref) {
  final activeChannel = ref.watch(tavernSettingsProvider.select((s) => s.activeChannel));
  final compat = ref.watch(agentBoxCompatEndpointProvider).value;
  final installed = ref.watch(agentBoxInstalledBackendsProvider);
  if (activeChannel != null) {
    if (isAgentBoxCompatUrl(activeChannel.baseUrl)) return compat == null;
    return false;
  }
  if (compat != null && installed.isNotEmpty) return false;
  return !ref.watch(settingsProvider.select((s) => s.hasApiKey));
});
