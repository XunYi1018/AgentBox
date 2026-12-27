# AgentBox v2.3.1 正式签名打包与 GitHub 发版交接文档

> 本交接文档面向负责在本地电脑（Windows + WSL2 / Linux）或 GitHub Actions 上执行最终**正式签名打包、校验与 Release 发布**的 AI Agent 或开发者。所有代码融合、安全与稳定性加固、版本号同步与静态检查均已在 `main` 分支完成，请勿重复改码。

---

## 1. 当前基线

- **仓库**：`https://github.com/XunYi1018/AgentBox.git`
- **分支**：`main`
- **代码完成提交 SHA**：`9acaa6eb275d9689809898847ae3cce2722140bb`（本交接文档所在提交紧随其后；开工前先执行 `git pull --ff-only origin main` 即可）
- **目标版本 / Tag**：`v2.3.1`（`app/pubspec.yaml`、`app/lib/state/app_info.dart`、`docs/guide/README.md`、`docs/guide/harmony/README.md` 及自动生成的教学技能均已同步至 `2.3.1`）
- **尚未创建**：`v2.3.1` Git Tag 与 GitHub Release（有意留待正式签名密钥就绪后发布）

### 已完成且已验证的内容（无需重复改动）

1. **融合上游 `ccch1mneyyy/dsh-Go`（`v2.3.1`–`v2.3.3` 及最新 `main`，严格遵守 AgentBox 三层扩展缝隔离）**：
   - `2743e6e3` / `3ceb5a92` / `da15c4d8`：Skydive Shell UID 2000 外部 `Settings` Provider 恢复、动态 `User-Agent` 与 403 提示改进、默认开启实时语音、持久化 5 项操控权限、后台屏应用搜索与悬浮预览窗。
   - `0f53cf56`：`openai-siwc` 提示缓存前缀稳定与跨协议网关 JSON/SSE 缓存统计修复（`runtime/agent-host/lib/agents/gateway.js` / `gateway-translate.js` 与 `runtime/bridge/dsh-go-bridge/lib/agents/gateway.js` / `gateway-translate.js` 保持逐字节一致）。
   - `e5208202`：暂停未发布官方信箱空轮询并分离收发 429 限流，新增工坊预览校验缓存与公开计数复用（保留 AgentBox 禁用遥测策略）。
   - `af72dd41`：`tooling/check_apk_jni.py` 强制校验 `GeneratedPluginRegistrant` 与 ONNX JNI 类，并已接入 `.github/workflows/agentbox-release.yml`。
   - 明确跳过：`515d12c8`（上游 2.3.1 版本号）、`9a2c6fe1`（上游渠道 APK 清理脚本）、`1476978d`（WebDSH / DSH Desktop Hive，`dsh-history.js` 与 `catalog-filter.js` 本地已具备）、`5bde5690`（上游 `RootPlugin`）。
2. **全面安全加固与稳定性修复**：
   - **Native C**（`runtime/native/hostbridge.c`、`runtime/native/rootlaunch.c`、`runtime/native/ptyhelper.c`）：审计日志栈溢出修复、`fork()` 失败误杀 `kill(-1)` 修复、16 KiB 命令护栏/stdin/文件篡改绕过封堵、PID 文件 `O_NOFOLLOW` + `--pid-file`、挂载符号链接逃逸与宿主 `/dev` 污染修复、FD 3 别名死锁与退出阻塞排空修复。
   - **Android Kotlin**（`TarExtractor.kt`、`ContainerArchiveManager.kt`、`HostExecBridge.kt`、`RootChrootLaunch.kt`、`DshProcess.kt`、`RuntimeInstaller.kt`、`RuntimeController.kt`、`RuntimePlugin.kt`、`PhoneCore.kt`、`SkydiveController.kt`）：硬链接/目录符号链接逃逸拦截、PAX 元数据越界修复、SAF 魔数探测压缩格式、脱敏导出清单补齐 8 类凭据/备份路径及 `>= 8 GiB` 防截断、移除清理脚本 `*su*` 误杀通配符、Schema 3 中断 `ResetKeep` 恢复与热更新回滚、Root 日志 `--env` 密钥脱敏、`u:r:su:s0` 域残留进程清理、停机守卫与工作线程异常兜底、包名过滤与 Socket FD 泄漏修复。
   - **Node.js Runtime**（`server.js`、`ecosystem.js`、`agentbox-ops.js`、`agentbox-workspaces.js`、`agentbox-migrations.js`、`agentbox-acp-pool.js`、`agentbox-mentions.js`、`agentbox-context.js`、`agentbox-telemetry.js`、`compat-llm.js`、`terminal.js`、`agents/hub.js`）：便携配置白名单/符号链接防逃逸/AES-GCM 短 tag 拦截、原型链污染修复、`compat-llm.js` 崩溃与协议错配修复、流/子进程 `error` 监听、`local-ext:.` 防误删、`acp:agy` `peers` MCP 隔离绕过修复、`workspace-files` 符号链接逃逸与大小写目录钻取修复、`@session` ReDoS 修复、ACP 池驱逐与 `hub.uninstall()` 修复、迁移备份路径与 `0600`/`0700` 权限加固、多帧 `.zstd` 遥测解压、Remote Control 宿主与 UI 均默认关闭 `dangerouslySkip`。
   - **Flutter / Dart**（`packages/dsh_client/lib/src/agentbox_ops_api.dart`、`app/lib/state/agent_backend_state.dart`、`app/lib/update/release.dart`、`app/lib/update/update_http.dart`、`app/lib/ui/ecosystem/`、`app/lib/ui/chat/`、`app/lib/ui/settings/privileged_grant_card.dart`）：`@file` 查询参数二次编码 404 修复、并发建会话竞态/后台重连死循环/`not-live` 误抑制修复、更新链 `tag`/HTTPS/重定向降级校验加固、未挂载 `ref` 与弹窗控制器过早释放修复、生态页安全默认与异常处理、4 个生态页改用 `agentBackendsConnectionProvider`。
3. **构建链修复**：
   - `runtime/build-slim-runtime.sh` 已将 Termux `proot` 锁版更新至 `5.1.107.106` 并同步官方索引 SHA-256（修复 `.105` 404）。
   - `.github/workflows/agentbox-release.yml` 已补齐 `libtawcroot.so` 构建、`tooling/check_apk_jni.py` 门禁及 `DSH_APP_VERSION=<ver>+<code>`。
   - `app/pubspec.yaml` 已锁定 `webview_flutter_platform_interface: ^2.15.1`；`runtime/bridge/dsh-go-bridge/package.json` 已对齐 `engines.node >=22.13.0`。
4. **已通过验证**：
   - 全部生成器与门禁通过（`guide_sync`、`l10n_merge`、`make_replay_viewer`、`sync-skill`、`check_docs_hygiene`、`test-channel-contract`、`test_check_apk_jni` 7/7、`test_build_number` 17/17，YAML 校验通过）。
   - Runtime Node 测试 123/123 通过（含新增 `runtime/tests/agentbox-security-stability.test.mjs` 13/13）；`test_patch_dsh.py` 40/40 通过（1 项预期跳过）。
   - 远端 Linux VM 已跑通一次完整 ARM64 Release APK 构建、`check_apk_jni.py`、`apksigner` 及 Kotlin 单元测试 **5,202 / 5,206 通过**（4 项失败为 AgentBox 既有分叉差异：`PetFramesTest` ×2、`LauncherManifestTest.thePhoneShowsTheAppAsDshGo`、`ProcessLaunchGuardTest.nativeLaunchesOnlyUseTheReviewedJavaOwner`）。
   - `packages/dsh_client`、`packages/dsh_remote`、`packages/dsh_tavern` 与 `app` 静态分析 0 errors（`agent_wake_test.dart` 13/13 通过）。

---

## 2. 执行前铁律

1. **严禁凭据与产物入库**：绝不提交 `app/android/key.properties`、`*.jks`、`*.keystore`、APK、dist 目录或容器压缩包；绝不在终端输出、Commit 或聊天记录中打印密钥密码、Alias 密码或 Base64 内容。
2. **签名密钥连续性**：必须确认使用的是**手机当前已安装 AgentBox 的同一把签名密钥**，否则 Android 无法覆盖安装并保留容器数据。注意：远端检查显示 `XunYi1018/AgentBox` 当前 GitHub Actions Secrets 为空（`total_count: 0`），且之前的 `v2.3.0` Release 日志表明当时回退了临时 debug 签名——**发版前请先与用户确认手机上当前安装版本的签名来源**。
3. **勿提交无关锁文件抖动**：若本机 Flutter 高于 `3.47.7`（如 `3.50.0`），构建时追加 `--android-skip-build-dependency-validation`，并注意不要把 `flutter pub get` 造成的 `app/pubspec.lock` 或 `app/windows/flutter/` 镜像/排序变化提交进 Git。

---

## 3. 两种发版路径（二选一）

### 路径 A（推荐）：配置 GitHub Actions Secrets 后云端自动正式签名发版

1. 拉取最新 `main` 并确认包含 `9acaa6eb275d9689809898847ae3cce2722140bb`：
   ```bash
   git fetch origin main && git checkout main && git pull --ff-only origin main
   git log -n 3 --oneline
   ```
2. 使用本机正式 `.jks` 密钥库一次性写入 GitHub Actions Secrets（PowerShell 示例，避免明文进入历史）：
   ```powershell
   $ksB64 = [Convert]::ToBase64String([IO.File]::ReadAllBytes("<PATH_TO_KEYSTORE.jks>"))
   $ksB64 | gh secret set ANDROID_KEYSTORE_BASE64 -R XunYi1018/AgentBox
   Remove-Variable ksB64
   # 以下三项请在交互提示下输入（不要把明文写进命令参数）
   gh secret set ANDROID_KEYSTORE_PASSWORD -R XunYi1018/AgentBox
   gh secret set ANDROID_KEY_ALIAS -R XunYi1018/AgentBox
   gh secret set ANDROID_KEY_PASSWORD -R XunYi1018/AgentBox
   gh secret list -R XunYi1018/AgentBox
   ```
3. 打 `v2.3.1` Tag 并推送，触发 `.github/workflows/agentbox-release.yml` 自动完成原生组件、`libtawcroot.so`、Debian Slim 容器、正式签名 APK、`check_apk_jni.py`、`SHA256SUMS`、`update.json` 与 GitHub Release 发布：
   ```bash
   git tag v2.3.1
   git push origin v2.3.1
   gh run watch -R XunYi1018/AgentBox
   ```
4. 工作流成功后，确认日志中包含 `Using release signing keystore`（**不能**出现 `falling back to ephemeral debug signing key`），然后用第 4 节文案更新 Release 说明：
   ```bash
   gh release edit v2.3.1 -R XunYi1018/AgentBox --notes-file <release-notes.md>
   ```

---

### 路径 B：本机 Windows + WSL2 直接正式签名打包并发布

1. 拉取最新 `main`：
   ```bash
   git fetch origin main && git checkout main && git pull --ff-only origin main
   git log -n 3 --oneline
   ```
2. 确认 `app/android/key.properties` 存在并指向本机正式 `.jks`（已被 `.gitignore` 忽略，严禁提交）。
3. 编译 ARM64 原生助手与 `libtawcroot.so`（要求 NDK `29.0.14206865`，0 warnings）：
   - PowerShell：`.\runtime\native\build-native.ps1`（需设 `ANDROID_NDK_HOME` 或 `ANDROID_HOME`）
   - WSL2 / Linux：`ANDROID_NDK_HOME=<NDK_29> bash runtime/native/build-native.sh`
   - `libtawcroot.so`：`python3 -I runtime/tawcroot/build.py --ndk <NDK_29>`
4. 在 WSL2（root）构建 Debian Bookworm Slim ARM64 容器底座与 `agent-host` 引擎层：
   ```bash
   bash runtime/build-slim-runtime.sh
   # 若 base 底座未变更且已有缓存，可用 --host-only 极速重建 host 层与 manifest
   ```
   确认产出 `base-arm64-v8a.tar.xz`、`host-arm64-v8a.tar.xz`、`manifest.json`（`schema=3`）以及 `arm64-v8a` 下的全部 `jniLibs`（含 `libproot.so`、`libproot-loader.so`、`libtalloc.so`、`libandroid-shmem.so`、`librootlaunch.so`、`libhostbridge.so`、`libtawcroot.so`）。
5. 打包正式签名 ARM64 Release APK（`VC` 按 UTC+8 分钟编码计算）：
   ```powershell
   $VER = "2.3.1"
   $VC = [int](python3 -c "import datetime; t=datetime.datetime.now(datetime.timezone(datetime.timedelta(hours=8))); print((t.year-2026)*100000000 + t.month*1000000 + t.day*10000 + t.hour*100 + t.minute)")
   cd app
   flutter pub get
   flutter build apk --release --flavor arm64 --target-platform android-arm64 `
     --build-name=$VER --build-number=$VC `
     --dart-define="DSH_APP_VERSION=$VER+$VC" `
     --dart-define="AGENTBOX_UPDATE_REPO=XunYi1018/AgentBox"
   cd ..
   ```
   （若本机 Flutter 为 `3.50.0` 提示 AGP `9.1.0` 版本校验，追加 `--android-skip-build-dependency-validation`。）
6. 校验产物与签名：
   ```bash
   mkdir -p dist
   cp app/build/app/outputs/flutter-apk/app-arm64-release.apk dist/agentbox-2.3.1-arm64.apk
   python3 -I tooling/check_apk_jni.py dist/agentbox-2.3.1-arm64.apk
   <BUILD_TOOLS_35>/apksigner verify --print-certs dist/agentbox-2.3.1-arm64.apk
   # 必须确认证书不是 CN=Android Debug！
   (cd dist && sha256sum agentbox-2.3.1-arm64.apk > SHA256SUMS)
   ```
7. 生成 `dist/update.json`（`schema: 1`，替换 `<VC>`、`<UTC_ISO8601_Z>`、`<BYTES>`、`<SHA256>`）：
   ```json
   {
     "schema": 1,
     "version": "2.3.1+<VC>",
     "tag": "v2.3.1",
     "title": "AgentBox v2.3.1",
     "publishedAt": "<UTC_ISO8601_Z>",
     "notes": "AgentBox v2.3.1 (Debian Bookworm Slim + Node 24 + Root Native Chroot + Multi-Agent Ecosystem)",
     "page": "https://github.com/XunYi1018/AgentBox/releases/tag/v2.3.1",
     "assets": {
       "arm64": {
         "name": "agentbox-2.3.1-arm64.apk",
         "url": "https://github.com/XunYi1018/AgentBox/releases/download/v2.3.1/agentbox-2.3.1-arm64.apk",
         "size": <BYTES>,
         "sha256": "<SHA256>"
       }
     }
   }
   ```
8. 发布 GitHub Release（注意：若直接 `git push origin v2.3.1` 会触发 CI 覆盖 Release，未配置 Secrets 时**不要**推 tag 触发 CI，直接用 `gh release create --target main` 上传即可）：
   ```bash
   gh release create v2.3.1 dist/agentbox-2.3.1-arm64.apk dist/SHA256SUMS dist/update.json \
     --repo XunYi1018/AgentBox --target main --title "AgentBox v2.3.1" --notes-file <release-notes.md>
   ```
9. 若本机 `flutter pub get` 改动了 `app/pubspec.lock` 或 `app/windows/flutter/`，请还原且不要提交。

---

## 4. `v2.3.1` Release Notes 正文（可直接用于 `--notes-file`）

```markdown
### 中文

- **融合上游 DSH Go 2.3.1–2.3.3 新特性**
  - **Skydive 实时控屏**：修复 Shizuku / 自连 ADB（UID 2000）读取系统设置校验失败；移除固定版本头并改进 403 提示；默认开启实时语音；首页统一管理并持久化 5 项操控权限；新增后台屏应用搜索与可拖动/缩放/最小化悬浮预览窗。
  - **OpenAI 登录与模型网关**：稳定 `openai-siwc` 提示缓存前缀，修复跨协议 JSON/SSE 缓存读取/写入统计与步骤详情展示。
  - **网络与缓存优化**：暂停未发布官方信箱空轮询并分离收发 429 限流；复用工坊预览校验缓存与公开计数。
  - **启动闪退门禁**：CI 构建强制校验 `GeneratedPluginRegistrant` 与 ONNX JNI 类，并补齐 `libtawcroot.so`。
- **全面安全加固与稳定性修复**
  - **Native C / Android 运行时**：修复 `hostbridge.c` 审计栈溢出、`fork()` 失败误杀、护栏截断/stdin/文件篡改绕过与 PID 符号链接 TOCTOU；修复 `rootlaunch.c`、`TarExtractor`、`ContainerArchiveManager` 符号链接逃逸与宿主 `/dev` 污染；修复 `ptyhelper.c` FD 3 别名死锁与退出阻塞排空；移除清理脚本 `*su*` 误杀通配符；补齐 Schema 3 中断恢复、热更新回滚、Root 日志密钥脱敏与 `u:r:su:s0` 残留清理。
  - **Node.js Runtime**：修复便携配置任意文件覆写/逃逸与 AES-GCM 短 tag、原型链污染、`compat-llm.js` 未捕获拒绝崩溃与协议错配、`terminal.js`/探针异常、Pi `local-ext:.` 误删、`acp:agy` `peers` MCP 隔离绕过、工作区 `@file` 符号链接逃逸与大小写目录失效、`@session` ReDoS、ACP 池驱逐与 `hub.uninstall` 崩溃、迁移备份路径与 `0600`/`0700` 权限、多帧 `.zstd` 遥测解压；Remote Control 宿主与 UI 均默认关闭 `dangerouslySkip`。
  - **Flutter / Dart**：修复 `@file` 查询参数二次编码 404、并发建会话竞态、后台重连死循环、`not-live` 误抑制自动唤醒、更新链 `tag`/HTTPS/重定向降级校验、未挂载 `ref` 与弹窗控制器过早释放、生态页异常处理与密钥输入遮掩。
  - **运行时依赖**：更新 Termux `proot` 锁版至 `5.1.107.106`（修复源站 404）。

### English

- **Merged upstream DSH Go 2.3.1–2.3.3 features**: Skydive Shell UID 2000 Settings recovery, dynamic User-Agent and default live voice, 5 persisted control permissions, background-screen app picker and floating preview; `openai-siwc` prompt-cache stability and cross-protocol gateway cache accounting; mailbox/workshop/count caching optimizations; `GeneratedPluginRegistrant` JNI gate and `libtawcroot.so` in release CI.
- **Security & stability hardening**: Fixed `hostbridge.c` audit overflow, `fork()` failure `kill(-1)`, guard/audit bypasses, and PID symlink TOCTOU; fixed `rootlaunch.c`, `TarExtractor`, and `ContainerArchiveManager` symlink escapes and host `/dev` mutation; fixed `ptyhelper.c` FD-3 aliasing and drain hang; removed unsafe `*su*` kill glob; added Schema 3 recovery/rollback and Root env log redaction; fixed portable-profile overwrite/short GCM tag, prototype pollution, `compat-llm.js` crash/schema mismatches, `acp:agy` peer-MCP isolation, workspace symlink/case bugs, mention ReDoS, ACP pool eviction, `hub.uninstall`, migration backup paths, `0600`/`0700` perms, multi-frame zstd telemetry, safe Remote Control default (`dangerouslySkip=false`), `@file` double-encoding, agent wake races/reconnect loop, update HTTPS/tag/redirect hardening, and ecosystem UI lifecycle/secret handling.
- **Runtime pin**: Bumped Termux `proot` to `5.1.107.106` to fix upstream 404.
```

---

## 5. 发布后真机验收清单

1. 覆盖安装确认 `/root` 与各 Agent 登录态/数据完好保留（版本号显示 `2.3.1 (<VC>)`）。
2. Skydive 后台屏：应用搜索、悬浮预览窗拖动/缩放/最小化、5 项操控权限持久化生效。
3. Root / Shell 模式切换（运行中应拒绝切换）、宿主护栏拦截与审计日志读写正常。
4. `@file` 补全（含混合大小写目录）与 `@历史会话` 引用正常。
5. MCP 密钥默认遮掩、Remote Control 默认关闭 `dangerouslySkip`、便携配置未加密导出二次确认弹窗正常。
