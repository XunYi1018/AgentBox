# AgentBox 长期自我迭代与上游特性同步指南

## 1. 仓库双远端拓扑

```text
origin   -> https://github.com/XunYi1018/AgentBox.git   （个人长期维护主仓库，默认分支 main）
upstream -> https://github.com/ccch1mneyyy/dsh-Go.git   （原作者上游仓库，只读跟踪 upstream/main）
```

由于本仓库完整保留了基于 `ccch1mneyyy/dsh-Go`（`f5fd6e5`）的 Git 提交历史（未做破坏性 squash），Git 能精准计算共同祖先（merge-base），支持两种长期同步模式。

## 2. 按需接入原作者新特性

### 方式 A（推荐）：精准 Cherry-Pick 单个新特性
当原作者新增了你想要的功能（例如新的 ACP Agent 协议支持、语音/Live2D 改进、Hive 协作增强等），但不想引入上游的 DSH 强绑定或 Ubuntu 容器变更时：

```powershell
# 1. 查看上游新增提交
.\tooling\sync-upstream.ps1 -Action log -Limit 30

# 2. 在独立安全分支精准摘取指定提交
.\tooling\sync-upstream.ps1 -Action cherry-pick -Commit <COMMIT_SHA>

# 3. 本地 flutter analyze 验证通过后合并回 main
git checkout main
git merge --ff-only sync/pick-<SHORT_SHA>
```

### 方式 B：全量安全试合并
需要一次性同步大量底层 UI/协议修复时：

```powershell
.\tooling\sync-upstream.ps1 -Action merge
```

冲突解决黄金法则（**保留 AgentBox 身份与轻量架构，采纳上游通用增强**）：

| 文件/目录 | 冲突处理策略 | 原因 |
|---|---|---|
| `app/android/app/build.gradle.kts`、`app/pubspec.yaml`、`app/lib/state/app_info.dart`、`app/lib/update/update_config.dart`、`app/lib/update/release.dart` | **保留 ours（AgentBox）** | 锁定包名 `io.github.mindtrace.agentbox`、轻量 `out-slim` 底座、自家 GitHub 自更新源 |
| `runtime/build-slim-runtime.sh`、`runtime/native/*`、`runtime/agent-host/lib/{ecosystem,terminal,compat-llm}.js`、`app/lib/ui/ecosystem/*`、`app/android/.../runtime/{RootChrootLaunch,HostExecBridge,ContainerArchiveManager,PrivilegedGrantManager}.kt` | **AgentBox 独占文件，无冲突** | 独立模块化设计，与上游代码物理隔离 |
| `app/lib/ui/chat/**`、`app/lib/hive/**`、`runtime/agent-host/lib/vendor/**`、`packages/dsh_client/**` | **优先采纳 theirs 并复查接口** | 上游新特性与协议修复主要集中于此 |

## 3. 长期自我迭代与自动发版（GitHub Actions + 应用内自更新）

1. **一次性配置持久化签名密钥（强烈推荐）**：
   - Android 要求应用内覆盖更新的新旧 APK 必须使用**同一把签名密钥**。
   - 在仓库 `Settings -> Secrets and variables -> Actions` 中配置 4 个 Secret：
     - `ANDROID_KEYSTORE_BASE64`（你的 `.jks` 密钥库 Base64 编码）
     - `ANDROID_KEYSTORE_PASSWORD`
     - `ANDROID_KEY_ALIAS`
     - `ANDROID_KEY_PASSWORD`
   - 本地也同步在 `app/android/key.properties`（已被 `.gitignore` 忽略，永不入库）使用同一把密钥，即可保证「本地打包」与「GitHub Actions 云端发版」互相无缝覆盖安装且保留全部容器数据。
2. **一键发版**：
   ```powershell
   # 升级 app/pubspec.yaml 与 app/lib/state/app_info.dart 版本号后：
   git tag v2.2.0
   git push origin main --tags
   ```
   GitHub Actions（`.github/workflows/agentbox-release.yml`）会自动在 `ubuntu-latest` 上编译原生 C 组件、构建轻量 Debian Slim 容器、打出 `agentbox-2.2.0-arm64.apk`、`SHA256SUMS` 与 `update.json` 并发布到 GitHub Releases，手机端 AgentBox 打开「检查更新」即可直连更新（自动校验 SHA-256 并支持国内加速镜像）。
