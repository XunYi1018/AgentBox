# AGENTS.md — AgentBox 长期 AI 自主维护与上游协同开发手册

本文件面向负责长期维护、迭代升级与合并上游新特性的 AI Agent（Antigravity / MiniMax Code / DeepSeek Harness / Pi Agent 等）与开发者。动手修改任何代码前，请先遵循本文档的架构边界、数据零丢失铁律与验真流水线。

---

## 1. 核心架构原则：扩展缝隔离（Extension Seams）

AgentBox 基于 `ccch1mneyyy/dsh-Go`（AGPL-3.0）构建，目标是**长期独立演进**，同时在原作者发布有价值的新特性时**以最小冲突无痛合入，绝不推翻大改、绝不丢失用户容器数据**。

### 1.1 物理隔离三层边界
| 层级 | 目录/文件 | 归属 | 修改与上游同步策略 |
|---|---|---|---|
| **Layer 1 · AgentBox 独占模块** | `runtime/native/*`、`runtime/build-slim-runtime.sh`、`runtime/agent-host/lib/{ecosystem.js,agentbox-ops.js,agentbox-migrations.js,compat-llm.js,terminal.js}`、`packages/dsh_client/lib/src/{ecosystem_api.dart,agentbox_ops_api.dart}`、`app/lib/ui/ecosystem/*`、`app/lib/ui/engine/root_container_section.dart`、`app/lib/ui/settings/privileged_grant_card.dart`、`app/android/.../runtime/{RootChrootLaunch,HostExecBridge,ContainerArchiveManager,PrivilegedGrantManager}.kt`、`tooling/sync-upstream.ps1`、`.github/workflows/agentbox-release.yml` | **AgentBox 独占** | 自由演进，**新功能优先落在此层**；合并上游时零冲突。 |
| **Layer 2 · 最小上游挂载点（Seams）** | `runtime/agent-host/lib/server.js`、`runtime/agent-host/lib/agents/agent-install.js`、`packages/dsh_client/lib/dsh_client.dart`、`app/lib/runtime/{runtime_bridge,runtime_state}.dart`、`app/lib/ui/remote/agents_page.dart`、`app/android/.../runtime/{RuntimeInstaller,RuntimeController,RuntimePlugin}.kt`、`app/lib/update/{update_config,release}.dart`、`app/lib/state/app_info.dart`、`app/pubspec.yaml`、`app/android/app/build.gradle.kts` | **双向挂载缝** | **严禁在挂载点内堆砌大段业务逻辑**！只放 1–10 行调用/导出/路由转发；具体实现全部收口到 Layer 1。冲突时保留 AgentBox 挂载行并采纳上游其余变更。 |
| **Layer 3 · 上游共享核心层** | `app/lib/ui/chat/**`、`app/lib/hive/**`、`app/lib/ui/companion/**`、`app/lib/ui/tavern/**`、`runtime/agent-host/lib/agents/hub.js`、`runtime/agent-host/lib/vendor/**`、`packages/dsh_remote/**` | **上游主干** | 尽量不改动或仅做最小非破坏性修补；合入上游新特性（新聊天交互、语音/Live2D、Hive、新 ACP 后端、新设置页等）时直接 `cherry-pick` 或优先采纳 `theirs`。 |

> **关键设计约定**：详细挂载清单与每个未来上游新特性的预留接入点见 [docs/ARCHITECTURE_SEAMS.md](docs/ARCHITECTURE_SEAMS.md)。

---

## 2. 用户数据零丢失铁律（Data-Safety Invariants）

在任何迭代、重构或上游合并中，以下 5 条红线**绝对不可破坏**：

1. **Schema 3 双层热更新不可降级**：`RuntimeInstaller.kt` 在 `rootfs` 已存在时，仅原子替换 `opt/agent-host` 与 `opt/agentbox/bin`，**绝对禁止**在 APK 升级时触发全量 `base` 覆盖清空 `/root` 或 `/usr/local`。
2. **`ResetKeep` 多 Agent 全覆盖**：即使触发「重置运行环境」，`RuntimeInstaller.kt` 的 `ResetKeep` 必须无嵌套覆盖 `root/.gemini`、`root/.minimax`、`root/.pi`、`root/.dsh-go`、`root/.claude`、`root/.codex`、`root/.agents/skills`、`root/bin` 及 `root/.dsh/*`（且 Dart 默认勾选全部保留）。
3. **非破坏性配置迁移守卫**：所有 `dataRoot`（`~/.dsh-go`）的数据结构演进必须写在 `runtime/agent-host/lib/agentbox-migrations.js`，递增 `AGENTBOX_SCHEMA_VERSION`，并由其自动先备份到 `dataRoot/migrations-backup/` 后再执行幂等迁移。
4. **签名密钥连续性**：Android 覆盖安装保留应用私有目录（含容器 `rootfs`）依赖 APK 签名一致。本地构建使用同一套签名（`~/.android/debug.keystore` 或 `app/android/key.properties`），CI 发版须配置一致的 `ANDROID_KEYSTORE_*` Secrets。
5. **严禁容器内产生 `root:root` 属主污染**：在真机调试容器时，所有针对 `$ROOTFS/root` 的命令必须通过 `chroot --userspec="<APP_UID>:<APP_GID>"` 执行，严禁直接以 UID 0 在 `/root` 下写文件导致普通模式或降权 chroot 无法读写。

---

## 3. 安全边界铁律

1. **chroot 外部隔离**：宿主高危命令护栏（`filesDir/runtime/host-guard.conf`）与审计日志（`filesDir/runtime/host-audit.jsonl`）**必须存放在 `rootfs` 之外**，禁止挂载进容器内部，确保容器内 Agent 无法绕过护栏或篡改审计记录。
2. **敏感文件权限**：MCP 配置、CLI 策略、迁移备份、便携快照、审计日志一律强制 `0600`。
3. **SQLite 并发安全**：使用 Node 24 内置 `node:sqlite` 读取 MiniMax 等数据库时必须启用 `PRAGMA busy_timeout = 3000;`，严禁在高频 GET 列表接口中同步拉起耗时 CLI 进程。
4. **严禁凭据入库**：绝不向 Git 提交任何 OAuth Token、API Key、`.jks`、`key.properties`、容器压缩包（`out-slim/*.tar.xz` 已被 `.gitignore` 忽略）。

---

## 4. 标准构建与发布流水线（Windows + WSL2）

```powershell
# 1. 若修改了 runtime/native/*.c，重编原生 C 组件（必须 0 warnings）
.\runtime\native\build-native.ps1

# 2. 极速刷新 host-arm64-v8a.tar.xz + 原生 jniLibs + manifest.json（不触碰 base）
wsl -u root -- bash -c "cd /mnt/c/Users/MindTrace/Downloads/Antigravity/dsh-Go-mod && bash runtime/build-slim-runtime.sh --host-only"

# 3. 后端语法检查 + Dart/Flutter 静态检查（必须 0 issues）
node --check runtime/agent-host/lib/server.js
node --check runtime/agent-host/lib/ecosystem.js
node --check runtime/agent-host/lib/agentbox-ops.js
node --check runtime/agent-host/lib/agentbox-migrations.js
dart analyze packages/dsh_client
flutter analyze app

# 4. 打包 ARM64 Release APK（注意同步更新 app/pubspec.yaml 与 app/lib/state/app_info.dart）
cd app
flutter build apk --release --flavor arm64 --target-platform android-arm64 --no-pub `
  --build-name=<VERSION> --build-number=<YYYYMMDDHHMM_INT> `
  --dart-define=DSH_APP_VERSION=<VERSION>+1
```

## 5. 合入上游新特性的标准操作流程

```powershell
# 1. 拉取上游最新提交并审计变更
.\tooling\sync-upstream.ps1 -Action status
.\tooling\sync-upstream.ps1 -Action log -Limit 30

# 2. 按需精准合入单个特性（最安全）
.\tooling\sync-upstream.ps1 -Action cherry-pick -Commit <SHA>

# 3. 检查是否触及 Layer 2 挂载点，若上游调整了配置结构则在 agentbox-migrations.js 补充兼容迁移
# 4. 完成第 4 节全部静态检查、真机端到端验收后合并回 main 并推送 origin
```
