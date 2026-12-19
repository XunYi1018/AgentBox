# AgentBox

> 基于 [ccch1mneyyy/dsh-Go](https://github.com/ccch1mneyyy/dsh-Go)（AGPL-3.0）深度改造的 **Android 轻量多 Agent Linux 容器与统一生态管理台**。
> 与 DeepSeek 官方完全解耦，专注在手机上以极低负载自由运行和管理 **Antigravity、MiniMax Code、DeepSeek Harness (DSH)、Pi Agent、Claude Code、Codex** 等全部主流 Coding Agent。

[![License: AGPL-3.0](https://img.shields.io/badge/License-AGPL--3.0-4B67B4?style=flat-square)](LICENSE)
[![Platform: Android arm64](https://img.shields.io/badge/Android-arm64--v8a-3DDC84?style=flat-square&logo=android&logoColor=white)](https://github.com/XunYi1018/AgentBox/releases)

---

## 核心改造亮点（相对上游 dsh-Go）

1. **极简轻量容器底座（Debian Bookworm Slim + Node 24）**
   - 移除臃肿的 Ubuntu 底座、预装 `@deepseek-ai/dsh`、`dsh web` 与冗余组件；采用**双层分离架构**（`base-arm64-v8a.tar.xz` 轻量底座 + `host-arm64-v8a.tar.xz` ~588 KB 独立宿主引擎），App 升级时仅原子替换引擎层，零破坏保留用户自装的全部 Agent 与数据。
   - 所有 Agent 均可直接在容器内随时通过 CLI / npm 独立升级，不再等待 App 发版。

2. **Root 原生 chroot 引擎 + Android 宿主命令透明直通与安全护栏**
   - 自研 `librootlaunch.so`（[rootlaunch.c](runtime/native/rootlaunch.c)）：通过 `unshare(CLONE_NEWNS) + MS_PRIVATE` 在进程私有挂载命名空间中实现零 PRoot/ptrace 损耗原生 chroot，降权为 App UID 运行（与免 Root 模式文件属主无缝互通），进程退出内核自动回收挂载零残留。
   - 自研 `libhostbridge.so` + 静态 `host-exec`（[hostbridge.c](runtime/native/hostbridge.c)）：Unix Domain Socket + `SO_PEERCRED` 严格校验 App UID，支持原生执行 `am`、`pm`、`cmd`、`dumpsys`、`settings`、`input`、`logcat`、`su`、`sudo`、`host-sh` 与 Root(0)/Shell(2000) 身份切换；**新增 chroot 外部隔离的高危命令护栏（默认拦截 `rm -rf /data|/system|/sdcard`、`dd of=/dev/block`、`mkfs`/`wipefs`、`pm uninstall`、`reboot bootloader/recovery` 等，支持实时自定义拦截词）与环形审计日志（`host-audit.jsonl`, `0600`）**。
   - 自研静态 `pty-helper`（[ptyhelper.c](runtime/native/ptyhelper.c)）：零 `node-pty` 依赖的独立交互式终端。

3. **多 Agent 统一生态管理台（插件/市场 · Skills · MCP 体检 · CLI 中心）**
   - **插件与扩展页**：自动跟随当前激活 Agent，全量兼容 **Antigravity**（`swarm` + 本地/市场插件）、**MiniMax Code**（通过 Node 24 内置 `node:sqlite` + `PRAGMA busy_timeout` 毫秒级直读账号已装插件 + **180+ 官方插件市场搜索与一键点装**）、**DSH**（`--profile acp` 插件）与 **Pi Agent**（`settings.json` 包与本地 `extensions/`）。
   - **统一 Skills 管理**：汇聚自定义、Agent 内置与已装插件附带 Skills，支持按 Agent/来源双层筛选与搜索、启停开关、独立控制惰性加载（Lazy / AlwaysApply）与在线编辑 `SKILL.md`。
   - **统一 MCP 服务器管理与一键健康体检**：按 Agent 分组实时计数与来源组合筛选，支持 HTTP / SSE / Stdio 增删改、启停、惰性加载、跨 Agent 双向同步，以及**一键健康探活（实发 JSON-RPC `initialize` + `tools/list` 测延迟/工具数，附 `mi-browser` CDP 专项诊断）**。
   - **CLI 统一版本与锁版中心**：一屏管理 `agy` / `mcode` / `dsh` / `pi` 版本矩阵、批量升级、**Antigravity 自动更新锁版（`AGY_CLI_DISABLE_AUTO_UPDATE=1`）** 以及升级前 `.old` 自动备份与一键回滚。

4. **容器运维增强、跨设备漫游与按需 Remote Control**
   - **容器进程内存看板 + 一键休眠**：实时观测 `/proc` 进程级 RSS/CPU/线程占用，一键回收空闲 ACP 会话释放内存。
   - **Antigravity Remote Control 按需托管**：在容器内一键启停 `agy --remote-control server run`（Root 模式下支持 `oom_score_adj = -1000` 防杀加固），直接外跳 `antigravity.google.com` 远程控制本机容器。
   - **便携配置快照漫游 & 脱敏容器备份**：支持将全 Agent Skills、MCP、`GEMINI.md`、`AGENTS.md`、Pi 配置打包为数十 KB 的便携快照，可选**自动脱敏**或 **AES-256-GCM 口令加密**用于手机↔平板秒级同步；导入前自动备份现有配置且绝不用脱敏占位符覆盖已有密钥。全量 `.tar.gz` 容器备份同样支持「脱敏导出」勾选。
   - **全链路解耦与零丢失演进**：移除 DeepSeek 强制账号登录、上游社区与失效网页模式；OAuth 统一走系统默认外部浏览器；内置 **Root / Shizuku 一键特权授权**、Schema 3 无损热更新、多 Agent `ResetKeep` 全量保留与非破坏性配置迁移守卫（[agentbox-migrations.js](runtime/agent-host/lib/agentbox-migrations.js)）。

---

## 本地构建与云端自我迭代

### 云端自动构建（GitHub Actions）
已内置 [.github/workflows/agentbox-release.yml](.github/workflows/agentbox-release.yml)，推送 `v*` 标签或手动触发即可在 `ubuntu-latest` 上全自动编译原生 C 组件、构建轻量 Debian Slim 运行时、打包签名 APK 并生成 `SHA256SUMS` 与 `update.json` 发布到 GitHub Releases，直接支持应用内「检查更新」。

### 本地快速构建（Windows + WSL2）
```powershell
# 1. 编译原生 ARM64 C 组件（仅改动 runtime/native/*.c 时需要）
.\runtime\native\build-native.ps1

# 2. 构建轻量运行时（首次全量；日常改 agent-host 仅需 --host-only，2 秒完成）
wsl -u root -- bash runtime/build-slim-runtime.sh --host-only

# 3. 构建 Android ARM64 Release APK
cd app
flutter build apk --release --flavor arm64 --target-platform android-arm64 --build-name=2.2.0
```

### AI 长期自我迭代与同步上游新特性
完整架构扩展缝地图、零数据丢失守卫与上游同步手册见：
- [docs/AGENTBOX_AI_GUIDE.md](docs/AGENTBOX_AI_GUIDE.md)（面向 AI Agent 的维护与构建手册）
- [docs/ARCHITECTURE_SEAMS.md](docs/ARCHITECTURE_SEAMS.md)（上游挂载点与未来新特性预留接入位）
- [docs/UPSTREAM_SYNC.md](docs/UPSTREAM_SYNC.md)（按需同步 `ccch1mneyyy/dsh-Go` 操作指南）

```powershell
.\tooling\sync-upstream.ps1 -Action status
.\tooling\sync-upstream.ps1 -Action log -Limit 30
.\tooling\sync-upstream.ps1 -Action cherry-pick -Commit <SHA>
```

---

## 开源许可与致谢

本项目基于 [ccch1mneyyy/dsh-Go](https://github.com/ccch1mneyyy/dsh-Go) 进行二次开发，严格遵循原项目 **GNU Affero General Public License v3.0 (AGPL-3.0)** 开源协议（详见 [LICENSE](LICENSE)）。感谢原作者 [ccch1mneyyy](https://github.com/ccch1mneyyy) 及上游开源社区的出色工作。
