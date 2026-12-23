# AgentBox 扩展缝与上游新特性预留架构说明（Architecture Seams）

本文档记录 AgentBox 在架构层面为**接入原作者（`ccch1mneyyy/dsh-Go`）未来新特性**所预留的全部扩展缝、挂载点与数据兼容保障，确保未来按需接入新功能时无需推翻重构、绝不导致数据丢失。

---

## 1. 架构全景图

```mermaid
flowchart TB
  subgraph Android["Android 原生壳 (Kotlin + Native C)"]
    A1["RuntimeInstaller.kt (Schema 3 双层热更新 + 多 Agent ResetKeep)"]
    A2["RootChrootLaunch.kt + librootlaunch.so (隔离 mount ns)"]
    A3["HostExecBridge.kt + libhostbridge.so (SO_PEERCRED + 高危护栏 + 外部审计)"]
    A4["ContainerArchiveManager.kt (原子导出 + 脱敏选项)"]
    A5["PrivilegedGrantManager.kt (Root / Shizuku 一键授权)"]
  end

  subgraph Container["Debian Bookworm Slim + Node 24 容器"]
    subgraph Managed["受管引擎层 (/opt/agent-host & /opt/agentbox/bin — APK 升级原子热替换)"]
      M1["server.js (极薄路由总装点)"]
      M2["agentbox-migrations.js (Schema 版本迁移守卫 + CLI 锁版策略)"]
      M3["ecosystem.js (多 Agent 插件/Skills/MCP 统一管理)"]
      M4["agentbox-ops.js (快照漫游 / 进程看板 / Remote Control / MCP 体检 / CLI 中心)"]
      M5["agentbox-workspaces.js (独立工作区注册表 + 目录浏览 + 工作区文件检索)"]
      M6["agentbox-context.js (多 Agent 上下文窗口归一化与 DSH/Pi 模型容量调节)"]
      M7["agentbox-multimodal.js (ACP 音频 / PDF / 视频 / 原图多模态直通)"]
      M8["agentbox-telemetry.js (无侵入被动遥测 / 官方插话适配 / 跨 Agent 用量账本)"]
      M9["agentbox-acp-pool.js / agentbox-dsh-title.js / agentbox-mentions.js (热进程池 / DSH 自动命名 / @历史会话)"]
      M10["agents/hub.js + vendor/* (上游 ACP/Native 会话引擎 — 保持上游结构)"]
    end
    subgraph UserSpace["用户永久数据层 (/root & /usr/local — 升级永不覆盖)"]
      U1["/usr/local/bin/{agy,mcode,dsh,pi,...} + agy.old"]
      U2["~/.gemini, ~/.minimax, ~/.pi, ~/.dsh, ~/.dsh-go, ~/.agents"]
      U3["~/workspace, ~/bin"]
    end
  end

  subgraph Flutter["Flutter 跨端 UI"]
    F1["上游共享页面 (Chat / Hive / Companion / Tavern / Settings)"]
    F2["AgentBox 独占页面 (ui/ecosystem/*, ui/engine/root_container_section.dart, ui/chat/agent/agent_mention_source.dart)"]
    F3["packages/dsh_client (ecosystem_api.dart + agentbox_ops_api.dart)"]
  end

  Android --> Container
  Flutter --> F3 --> M1
  M1 --> M2
  M1 --> M3
  M1 --> M4
  M1 --> M5
  M1 --> M6
  M1 --> M7
  M1 --> M8
  M1 --> M9
  M1 --> M10
```

---

## 2. 精确挂载点清单（Upstream Seams Map）

以下为 AgentBox 在上游文件中保留的**最小挂载点**。未来合并上游时，只需确认这些挂载点仍存在即可无损恢复全部 AgentBox 能力：

| 上游文件 | AgentBox 挂载点 | 作用 |
|---|---|---|
| `runtime/agent-host/lib/server.js` | `runAgentBoxMigrations(dataRoot, ...)`、`idleMs: 120m / maxLive: 4` 默认参数、`workspaceRoutes.handle(...)`、`opsRoutes.handle(...)`、`ecosystemRoutes.handle(...)`、`opsRoutes.dispose()` | Schema v3 启动迁移守卫、温和默认回收策略、独立工作区/文件检索与运维生态路由 |
| `runtime/agent-host/lib/agents/hub.js` | `normalizeContextBatch` / `normalizeContextUsageSummary` / `contextEnvOverridesFor` / `ensureDshAcpDefaults` / `setContextWindow` / `modalities` / `AgentBoxUsageLedger` / `AcpConnectionPool` / `AgentBoxTitleStore` / `AgentBoxDigestStore` + `resolvePromptMentions` / `dequeue` / 优先插话队列 | 上下文归一化、DSH 默认视觉修复与实时自动命名、热 ACP 进程池复用、@历史会话跨 Agent 注入、永不自动关闭(`-1`)与关闭原因区分 |
| `runtime/agent-host/lib/vendor/agent-backends/agent-backends.mjs` | `buildUploadedMultimodalBlocks` / `summarizeModalities` / `agentbox-telemetry.js` 被动钩子 / `host.acpPool` 热连接复用与 `input.contextBlocks` 透传 | 多模态原生块直通、被动遥测、MiniMax Code/Pi 官方插话、ACP 多会话进程复用与零污染 `@` 引用块透传（严格保持 Antigravity 零侵入隔离） |
| `runtime/agent-host/lib/agents/agent-install.js` | `installAgy()` 覆盖前复制 `/usr/local/bin/agy` → `agy.old` | 升级失败一键回滚保护 |
| `app/lib/state/agent_backend_state.dart` | `newChat()`/`resume()` 延续已唤醒状态与空白会话幂等、`parkGraceDelay` 后台宽限期、按关闭原因区分 `_suppressAutoWake` | 解决新开会话重复唤醒与短时切后台掉线关闭问题 |
| `app/lib/ui/chat/agent_chat_screen.dart` | `MentionTextController` + `MentionPickerController` + `AgentMentionSource` + NA v1.5 `pluginSources` + `MentionPicker` | 为 Antigravity 与全部外部 Agent 提供统一的 `@历史会话` / `@文件` / `@NA 插件` 交互面板 |
| `app/lib/ui/remote/remote_screen.dart` | `_showOfficialRelay = true` + `RemotePairingPage` + `_RelayHostsSection` + `_ComputersSection` | 启用自建 Relay/P2P 扫码配对与内置 DSH Remote 远控，同时保留 AgentBox SSH 默认模式 |
| `packages/dsh_client/lib/dsh_client.dart` | `export 'src/ecosystem_api.dart';`、`export 'src/agentbox_ops_api.dart';` | 导出 AgentBox 客户端 API |
| `app/lib/runtime/runtime_bridge.dart` & `runtime_state.dart` | Root 模式 / 宿主桥 / 宿主安全审计 / 容器脱敏导出 MethodChannel 封装 | Flutter ↔ Kotlin 原生能力桥 |
| `app/lib/ui/remote/agents_page.dart` | 顶部卡片内 2 行 `ListPageRow` 调用 `showCliUpdateCenterSheet` 与 `showAgentUsageLedgerSheet` | CLI 版本锁版更新中心与全 Agent 用量统计入口 |
| `app/android/.../DshFlutterEngine.kt` & `app/android/app/build.gradle.kts` | 注册 `SkydivePlugin()`、引入 WebRTC Android SDK（不接入上游 `RootPlugin`） | 接入 Skydive 实验室实时控屏，同时保持 AgentBox 包名、轻量容器与自有 Root 引擎隔离 |
| `app/android/.../runtime/RuntimeInstaller.kt` | `schema == 3` 热更新分支 + 多 Agent `ResetKeep` 路径表 | 保证升级与重置均不丢失用户容器及 4 个 Agent 数据 |
| `app/android/.../runtime/RuntimeController.kt` & `RuntimePlugin.kt` | `RootChrootLaunch`、`HostExecBridge`、宿主安全护栏/审计、容器导入导出与特权一键授权 MethodChannel | 原生 Root 引擎与安全能力入口 |
| `app/lib/update/update_config.dart` & `release.dart` & `app_info.dart` | 指向 `XunYi1018/AgentBox` GitHub Releases | 应用内自更新源隔离（不误拉上游 dsh-Go 包） |

---

## 3. 未来接入原作者新特性的预留对接位

当 `ccch1mneyyy/dsh-Go` 发布以下类型的新特性时，可直接按预设路径无痛对接，无需重构现有数据或容器：

1. **上游新增聊天交互 / 多模态 / 语音 / Live2D / 伙伴小屋 / 酒馆 / Hive 增强**：
   - AgentBox 未破坏 `app/lib/ui/chat/`、`app/lib/ui/companion/`、`app/lib/ui/tavern/`、`app/lib/hive/` 的目录结构与核心接口；可直接 `cherry-pick` 上游提交。
   - 伙伴小屋与酒馆均已兼容任意多 Agent 后端（经 `compat-llm.js`），上游新增玩法天然支持 Antigravity / MiniMax Code / Pi / DSH。
2. **上游新增 ACP Agent 后端或更新 `vendor/agent-backends`**：
   - `runtime/agent-host/lib/agents/hub.js` 与 `vendor/` 保留上游原架构，直接同步即可。
   - 若上游新增某个主力 Agent（例如新的 CLI），只需在 `ecosystem.js` 的 `PLUGIN_AGENTS` / `SKILL_SCOPES` 与 `agentbox-ops.js` 的 `MANAGED_CLIS` 追加一条声明对象，即自动纳入插件、Skills、MCP 统计与 CLI 更新中心。
3. **上游新增 `agent-host` HTTP/WS 路由或网关能力**：
   - AgentBox 所有扩展路由统一使用 `/dsh-go/v1/ecosystem/*` 与 `/v1/chat/completions` 命名空间，与上游 `/dsh-go/v1/agent-host`、`/dsh-go/v1/gateway`、`/dsh-go/v1/agents` 完全隔离，永不路由冲突。
4. **上游新增 Android 原生特性（如新权限、新后台保活、新 SAF 能力）**：
   - 原生增强均以独立 Kotlin 类（`RootChrootLaunch`、`HostExecBridge`、`ContainerArchiveManager`、`PrivilegedGrantManager`）存在，仅通过 `RuntimePlugin.kt` 的 `when (call.method)` 分支注册，上游新增 MethodChannel 方法零冲突。
5. **上游修改底层容器或配置数据结构**：
   - 用户工作区、`/root/.gemini`、`~/.minimax`、`~/.pi`、`~/.dsh-go` 与 `/usr/local` 均处于 Schema 3 受保护区；
   - 若需兼容新旧配置格式，只需在 `agentbox-migrations.js` 中递增 `AGENTBOX_SCHEMA_VERSION` 并编写幂等转换函数，启动前自动备份历史配置后再原地迁移，确保零数据丢失。
