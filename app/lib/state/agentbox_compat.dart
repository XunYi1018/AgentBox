/// AgentBox 多模型服务商预设与容器 Agent OpenAI 兼容桥接解析器：
/// 供「酒馆 (Tavern)」与「伙伴小屋 (Companion)」共同使用，彻底摆脱对 DeepSeek 的单一绑定。
library;

import 'package:dsh_client/dsh_client.dart' show AgentBackendInfo, DshConnection, ProviderApi;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'agent_backend_state.dart';
import 'connection_state.dart';

/// 指向当前活跃容器/主机 `agent-host` 本地 OpenAI 兼容桥接的逻辑占位地址。
/// 实际发起请求前动态解析为当前实时 `http://127.0.0.1:<port>/dsh-go/v1/compat/v1` 及会话 Token，
/// 避免容器重启换端口或轮换 Token 后失效。
const agentBoxCompatScheme = 'agentbox://local/v1';

/// 模型 ID 前缀，例如 `agent/acp:agy`、`agent/acp:mcode`。
const agentBoxCompatModelPrefix = 'agent/';

bool isAgentBoxCompatUrl(String url) => url.trim().startsWith('agentbox://');

String agentBoxCompatModelId(String backendId) => '$agentBoxCompatModelPrefix$backendId';

String agentBoxBackendIdFromModel(String model) =>
    model.startsWith(agentBoxCompatModelPrefix) ? model.substring(agentBoxCompatModelPrefix.length) : model;

/// 容器 Agent 桥接的实时连接信息。
class AgentBoxCompatEndpoint {
  const AgentBoxCompatEndpoint({
    required this.baseUrl,
    required this.token,
    required this.headers,
  });

  final String baseUrl;
  final String token;
  final Map<String, String> headers;
}

/// 监听当前活跃主机连接，自动解析实时 `agent-host` 的 OpenAI 兼容桥接地址与认证信息。
final agentBoxCompatEndpointProvider = FutureProvider<AgentBoxCompatEndpoint?>((ref) async {
  final conn = ref.watch(activeConnectionProvider).value;
  if (conn == null) return null;
  final DshConnection? host = await conn.client.agentHost?.call();
  if (host == null) return null;
  final baseUrl = host.resolve('/dsh-go/v1/compat/v1').toString();
  final token = host.cookie?.value ?? '';
  final headers = <String, String>{
    if (host.cookie != null) 'Cookie': host.cookie!.header,
  };
  return AgentBoxCompatEndpoint(baseUrl: baseUrl, token: token, headers: headers);
});

/// 返回当前主机已安装的容器 Agent 列表（优先把已登录且当前激活的排在前面）。
final agentBoxInstalledBackendsProvider = Provider<List<AgentBackendInfo>>((ref) {
  final snap = ref.watch(agentBackendsProvider).value;
  final activeId = ref.watch(activeAgentBackendProvider);
  final installed = [
    for (final b in snap?.backends ?? const <AgentBackendInfo>[])
      if (b.installed) b,
  ];
  installed.sort((a, b) {
    if (a.id == activeId && b.id != activeId) return -1;
    if (b.id == activeId && a.id != activeId) return 1;
    if (!a.signInMissing && b.signInMissing) return -1;
    if (a.signInMissing && !b.signInMissing) return 1;
    return a.label.compareTo(b.label);
  });
  return installed;
});

/// 常用多模型服务商一键填入预设（酒馆与伙伴小屋共用）。
class AgentBoxProviderPreset {
  const AgentBoxProviderPreset({
    required this.id,
    required this.name,
    required this.baseUrl,
    required this.model,
    this.api = ProviderApi.openaiCompletions,
    this.deepseek = false,
    this.readsImages = false,
  });

  final String id;
  final String name;
  final String baseUrl;
  final String model;
  final ProviderApi api;
  final bool deepseek;
  final bool readsImages;
}

const agentBoxProviderPresets = <AgentBoxProviderPreset>[
  AgentBoxProviderPreset(
    id: 'gemini',
    name: 'Gemini',
    baseUrl: 'https://generativelanguage.googleapis.com/v1beta/openai',
    model: 'gemini-2.5-flash',
    readsImages: true,
  ),
  AgentBoxProviderPreset(
    id: 'minimax',
    name: 'MiniMax',
    baseUrl: 'https://api.minimaxi.com/v1',
    model: 'MiniMax-M2.5',
  ),
  AgentBoxProviderPreset(
    id: 'openai',
    name: 'OpenAI',
    baseUrl: 'https://api.openai.com/v1',
    model: 'gpt-4.1-mini',
    readsImages: true,
  ),
  AgentBoxProviderPreset(
    id: 'openrouter',
    name: 'OpenRouter',
    baseUrl: 'https://openrouter.ai/api/v1',
    model: 'anthropic/claude-sonnet-4',
    readsImages: true,
  ),
  AgentBoxProviderPreset(
    id: 'anthropic',
    name: 'Claude (Anthropic)',
    baseUrl: 'https://api.anthropic.com',
    model: 'claude-sonnet-4-20250514',
    api: ProviderApi.anthropicMessages,
    readsImages: true,
  ),
  AgentBoxProviderPreset(
    id: 'siliconflow',
    name: '硅基流动',
    baseUrl: 'https://api.siliconflow.cn/v1',
    model: 'Qwen/Qwen2.5-72B-Instruct',
  ),
  AgentBoxProviderPreset(
    id: 'zhipu',
    name: '智谱 GLM',
    baseUrl: 'https://open.bigmodel.cn/api/paas/v4',
    model: 'glm-4.5-air',
  ),
  AgentBoxProviderPreset(
    id: 'deepseek',
    name: 'DeepSeek',
    baseUrl: 'https://api.deepseek.com',
    model: 'deepseek-chat',
    deepseek: true,
  ),
  AgentBoxProviderPreset(
    id: 'ollama',
    name: 'Ollama 本地',
    baseUrl: 'http://127.0.0.1:11434/v1',
    model: 'qwen2.5:7b',
  ),
];
