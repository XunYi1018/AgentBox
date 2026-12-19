import 'dart:async';

import 'package:dsh_client/dsh_client.dart' show hostTerminalOwner;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../feel/feel.dart';
import '../../runtime/runtime_bridge.dart';
import '../../runtime/runtime_state.dart';
import '../../state/android_features.dart';
import '../../state/engine_control.dart';
import '../common/app_dialog.dart';
import '../ecosystem/agentbox_ops_sheets.dart';
import '../remote/agents_page.dart';
import '../settings/privileged_grant_card.dart';
import '../settings/settings_widgets.dart';
import '../terminal/terminal_page.dart';
import '../theme/app_icons.dart';
import '../theme/theme.dart';
import '../workspace/text_prompt.dart';

/// 返回当前执行模式的可读中文标签。
String executionModeLabel(String? mode) => switch (mode) {
  'root-chroot' => 'Root 原生 chroot',
  'tawcroot' => '免 Root · tawcroot',
  'direct' => '免 Root · Direct',
  'proot' => '免 Root · PRoot',
  null || '' => '未启动',
  final other => other,
};

/// AgentBox 容器与 Root 增强控制区：
/// - 容器终端与 Agent 管理器一键入口；
/// - Root 原生 chroot 模式开关与实时能力检测；
/// - 宿主机命令直通桥接（Unix Socket）开关与执行 UID 选择（Root 0 / Shell 2000）；
/// - 容器 `.tar.gz` 备份导出与自定义 Linux arm64 Rootfs 导入。
class RootContainerSection extends ConsumerStatefulWidget {
  const RootContainerSection({super.key});

  @override
  ConsumerState<RootContainerSection> createState() => _RootContainerSectionState();
}

class _RootContainerSectionState extends ConsumerState<RootContainerSection> {
  bool _probing = false;
  bool _busy = false;
  String? _probeDetail;
  bool? _probeAvailable;

  void _snack(String text, {SnackBarAction? action}) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    messenger
      ?..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text), action: action));
  }

  Future<void> _probeRoot() async {
    if (_probing) return;
    setState(() => _probing = true);
    try {
      final result = await ref.read(localRuntimeProvider.notifier).probeRoot();
      if (!mounted) return;
      setState(() {
        _probeAvailable = result.available;
        _probeDetail = result.detail;
      });
      _snack(
        result.available
            ? 'Root 探测通过（支持隔离挂载命名空间）：${result.detail}'
            : '未检测到可用 Root 权限：${result.detail}',
      );
    } catch (e) {
      _snack('Root 探测失败：$e');
    } finally {
      if (mounted) setState(() => _probing = false);
    }
  }

  Future<void> _toggleRootMode(bool enabled) async {
    if (_busy) return;
    final status = ref.read(localRuntimeProvider).status;
    final container = ProviderScope.containerOf(context, listen: false);
    setState(() => _busy = true);
    try {
      await ref.read(localRuntimeProvider.notifier).setRootMode(enabled);
      if (!mounted) return;
      Feel.tick();
      if (status.phase == RuntimePhase.running) {
        _snack(
          enabled ? '已开启 Root 原生 chroot 模式，重启容器后生效' : '已切换回免 Root 兼容模式，重启容器后生效',
          action: SnackBarAction(
            label: '立即重启',
            onPressed: () => unawaited(EngineControl.restart(container)),
          ),
        );
      } else {
        _snack(enabled ? '已开启 Root 原生 chroot 模式' : '已切换回免 Root 兼容模式');
      }
    } catch (e) {
      _snack('切换失败：$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _toggleHostBridge(bool enabled) async {
    if (_busy) return;
    final status = ref.read(localRuntimeProvider).status;
    final container = ProviderScope.containerOf(context, listen: false);
    setState(() => _busy = true);
    try {
      await ref.read(localRuntimeProvider.notifier).setHostBridge(enabled);
      if (!mounted) return;
      Feel.tick();
      if (status.phase == RuntimePhase.running) {
        _snack(
          enabled ? '已开启宿主命令直通桥接，重启容器后生效' : '已关闭宿主命令直通桥接，重启容器后生效',
          action: SnackBarAction(
            label: '立即重启',
            onPressed: () => unawaited(EngineControl.restart(container)),
          ),
        );
      } else {
        _snack(enabled ? '已开启宿主命令直通桥接' : '已关闭宿主命令直通桥接');
      }
    } catch (e) {
      _snack('切换失败：$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _pickHostExecUid(int currentUid) async {
    if (_busy) return;
    final picked = await showAppDialog<int>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: const Text('宿主命令默认执行身份'),
        content: RadioGroup<int>(
          groupValue: currentUid,
          onChanged: (v) {
            if (v != null) Navigator.pop(dialog, v);
          },
          child: const Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              RadioListTile<int>(
                value: 0,
                title: Text('Root（UID 0）'),
                subtitle: Text('拥有完整系统控制权限，可直接调用 pm/am/dumpsys/settings/su/sudo'),
              ),
              RadioListTile<int>(
                value: 2000,
                title: Text('ADB Shell（UID 2000）'),
                subtitle: Text('等同 ADB Shell 权限，安全边界更严格（拦截 su/sudo）'),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog), child: const Text('取消')),
        ],
      ),
    );
    if (picked == null || picked == currentUid || !mounted) return;
    final status = ref.read(localRuntimeProvider).status;
    final container = ProviderScope.containerOf(context, listen: false);
    setState(() => _busy = true);
    try {
      await ref.read(localRuntimeProvider.notifier).setHostExecUid(picked);
      if (!mounted) return;
      Feel.tick();
      if (status.phase == RuntimePhase.running) {
        _snack(
          '宿主执行身份已切换为 ${picked == 0 ? "Root (UID 0)" : "Shell (UID 2000)"}，重启容器生效',
          action: SnackBarAction(
            label: '立即重启',
            onPressed: () => unawaited(EngineControl.restart(container)),
          ),
        );
      } else {
        _snack('宿主执行身份已切换为 ${picked == 0 ? "Root (UID 0)" : "Shell (UID 2000)"}');
      }
    } catch (e) {
      _snack('设置失败：$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _exportContainer() async {
    if (_busy) return;
    var sanitize = true;
    final ok = await showAppDialog<bool>(
      context: context,
      builder: (dialog) => StatefulBuilder(
        builder: (dialog, setDialogState) => AlertDialog(
          title: const Text('导出容器备份'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                '将把当前 Linux 容器（含已安装的 Agent、工作区和 apt 软件）打包为 .tar.gz 备份文件。\n'
                '需先停止容器再执行导出。',
              ),
              const SizedBox(height: 10),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                value: sanitize,
                title: const Text('脱敏导出（推荐）'),
                subtitle: const Text('排除 OAuth 登录凭据、.env、MCP 密钥与 apt/npm 缓存'),
                onChanged: (v) => setDialogState(() => sanitize = v ?? true),
              ),
            ],
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(dialog, false), child: const Text('取消')),
            FilledButton(onPressed: () => Navigator.pop(dialog, true), child: const Text('开始导出')),
          ],
        ),
      ),
    );
    if (ok != true || !mounted) return;
    setState(() => _busy = true);
    _snack('正在打包容器备份，请稍候…');
    try {
      final result = await ref.read(localRuntimeProvider.notifier).exportContainer(sanitize: sanitize);
      if (!mounted) return;
      Feel.finished();
      final mb = (result.bytes / (1024 * 1024)).toStringAsFixed(1);
      final modeLabel = result.sanitized ? '已脱敏（不含登录凭据与缓存）' : '完整快照（含本地登录凭据，请妥善保管）';
      await showAppDialog<void>(
        context: context,
        builder: (dialog) => AlertDialog(
          title: const Text('容器备份已完成'),
          content: SelectableText('导出模式：$modeLabel\n文件大小：$mb MB\n保存路径：\n${result.path}'),
          actions: [
            TextButton(
              onPressed: () {
                unawaited(Clipboard.setData(ClipboardData(text: result.path)));
                Navigator.pop(dialog);
                _snack('已复制备份路径');
              },
              child: const Text('复制路径'),
            ),
            FilledButton(onPressed: () => Navigator.pop(dialog), child: const Text('知道了')),
          ],
        ),
      );
    } catch (e) {
      _snack('导出失败：$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _importRootfs() async {
    if (_busy) return;
    final status = ref.read(localRuntimeProvider).status;
    if (status.phase == RuntimePhase.running || status.phase.isBusy) {
      _snack('请先停止容器后再导入自定义 Rootfs');
      return;
    }
    final srcPath = await showTextPrompt(
      context,
      title: '导入自定义 Linux Rootfs',
      initial: '/sdcard/Download/',
      hint: '输入本机 .tar.xz / .tar.gz 压缩包路径',
      maxLength: 512,
    );
    if (srcPath == null || srcPath.trim().isEmpty || !mounted) return;
    final clean = srcPath.trim();
    final confirm = await showAppDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: const Text('确认覆盖当前容器？'),
        content: Text(
          '将使用以下压缩包替换当前容器底座，并自动注入 AgentBox 引擎层（/opt/agent-host 与宿主命令垫片）：\n$clean\n\n'
          '请确认压缩包为 arm64 Linux Rootfs 且包含 glibc。',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog, false), child: const Text('取消')),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: DshColors.of(dialog).danger,
              foregroundColor: DshColors.of(dialog).onDanger,
            ),
            onPressed: () => Navigator.pop(dialog, true),
            child: const Text('确认导入'),
          ),
        ],
      ),
    );
    if (confirm != true || !mounted) return;
    setState(() => _busy = true);
    _snack('正在校验并解压自定义 Rootfs…');
    try {
      final result = await ref.read(localRuntimeProvider.notifier).importRootfs(clean);
      if (!mounted) return;
      Feel.finished();
      _snack(
        result.ok
            ? '导入成功（${result.distro ?? "custom-linux"}），现在可以启动容器'
            : '导入未完成，请检查日志',
      );
    } catch (e) {
      _snack('导入失败：$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final runtime = ref.watch(localRuntimeProvider);
    final status = runtime.status;
    final isAndroid = ref.watch(androidSystemFeaturesProvider);
    final running = status.phase == RuntimePhase.running;
    final installed = status.installedVersion != null || status.phase != RuntimePhase.notInstalled;
    final rootAvailable = _probeAvailable ?? status.rootAvailable;
    final modeText = executionModeLabel(status.currentExecutionMode);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (running)
          SettingsSection(
            title: '容器快捷入口',
            children: [
              SettingsTile(
                key: const ValueKey('engine-open-terminal'),
                icon: AppIcons.terminal,
                title: '打开容器终端',
                subtitle: status.rootModeActive
                    ? 'Root 原生 chroot · 已直通 am / pm / dumpsys / su / sudo'
                    : '独立 PTY 终端 · 支持 apt / npm / pnpm 与自定义命令',
                onTap: () => Navigator.of(context).push(TerminalPage.route(hostTerminalOwner)),
              ),
              SettingsTile(
                key: const ValueKey('engine-open-agents'),
                icon: AppIcons.configure,
                title: '管理容器内 Agent',
                subtitle: '自由安装、检查更新、切换版本或卸载 Antigravity / MiniMax Code / DSH / Pi 等',
                onTap: () => Navigator.of(context).push(AgentsPage.route()),
              ),
              SettingsTile(
                key: const ValueKey('engine-process-monitor'),
                icon: AppIcons.engine,
                title: '进程内存看板与一键休眠',
                subtitle: '实时查看各 Agent 内存/CPU 占用，一键回收空闲会话释放内存',
                onTap: () => unawaited(showContainerMonitorSheet(context, ref)),
              ),
              SettingsTile(
                key: const ValueKey('engine-remote-control'),
                icon: AppIcons.cloud,
                title: 'Antigravity Remote Control 隧道',
                subtitle: '按需启停云端远程控制守护（支持 Root OOM 加固与网页直连）',
                onTap: () => unawaited(showRemoteControlSheet(context, ref)),
              ),
              SettingsTile(
                key: const ValueKey('engine-cli-center'),
                icon: AppIcons.checkUpdate,
                title: 'CLI 版本与锁版更新中心',
                subtitle: '一键批量更新全部 Agent CLI、锁定 Antigravity 自动更新或回滚旧版',
                onTap: () => unawaited(showCliUpdateCenterSheet(context, ref)),
              ),
            ],
          ),
        if (isAndroid)
          SettingsSection(
            title: 'Root 增强与宿主机直通',
            footer: Text(
              '当前运行模式：$modeText。Root 模式采用 unshare 隔离挂载命名空间 + 原生 chroot，'
              '容器内进程以 App 自身 UID 运行以兼容全部 CLI 并避免免 Root 切换权限冲突；'
              '关闭容器后内核自动清理全部挂载点。',
            ),
            children: [
              SettingsSwitchTile(
                key: const ValueKey('engine-root-mode'),
                icon: AppIcons.permissions,
                title: 'Root 原生 chroot 模式',
                subtitle: status.rootModeEnabled
                    ? (status.rootModeActive ? '已激活：原生 chroot 零 ptrace 损耗运行中' : '已开启：下次启动将使用原生 chroot')
                    : '需要 KernelSU / Magisk / APatch 授权，大幅降低 CPU 与内存负载',
                value: status.rootModeEnabled,
                onChanged: _busy ? null : (v) => unawaited(_toggleRootMode(v)),
              ),
              SettingsTile(
                key: const ValueKey('engine-probe-root'),
                icon: AppIcons.verified,
                title: '检测 Root 与隔离挂载能力',
                subtitle: _probeDetail != null && _probeDetail!.isNotEmpty
                    ? _probeDetail
                    : (rootAvailable ? '已检测到可用 Root 环境（点击重新探测）' : '点击向 su 请求探测并验证 unshare 能力'),
                value: Text(_probing ? '检测中…' : (rootAvailable ? '可用' : '未就绪')),
                onTap: _probing ? null : () => unawaited(_probeRoot()),
              ),
              SettingsSwitchTile(
                key: const ValueKey('engine-host-bridge'),
                icon: AppIcons.terminal,
                title: '宿主机命令直通（Termux 风格）',
                subtitle: '通过本机 Unix Socket 透明执行 am / pm / dumpsys / settings / input / getprop / su / sudo',
                value: status.hostBridgeEnabled,
                onChanged: (_busy || !status.rootModeEnabled) ? null : (v) => unawaited(_toggleHostBridge(v)),
              ),
              SettingsTile(
                key: const ValueKey('engine-host-exec-uid'),
                icon: AppIcons.account,
                title: '宿主命令默认身份',
                subtitle: status.hostExecUid == 0
                    ? '直接以 Root (UID 0) 执行，无重复弹窗确认'
                    : '以 ADB Shell (UID 2000) 执行，更严格权限隔离',
                value: Text(status.hostExecUid == 0 ? 'Root (0)' : 'Shell (2000)'),
                onTap: (_busy || !status.rootModeEnabled || !status.hostBridgeEnabled)
                    ? null
                    : () => unawaited(_pickHostExecUid(status.hostExecUid)),
              ),
              SettingsTile(
                key: const ValueKey('engine-host-security'),
                icon: AppIcons.verified,
                title: '宿主安全护栏与审计日志',
                subtitle: '拦截 rm -rf /data / dd / pm uninstall 等高危命令并审计全部调用（chroot 外部隔离）',
                onTap: () => unawaited(showHostSecuritySheet(context, ref)),
              ),
            ],
          ),
        if (isAndroid) const PrivilegedGrantCard(),
        if (isAndroid && installed)
          SettingsSection(
            title: '容器镜像管理',
            footer: const Text('升级 AgentBox App 仅原子替换 /opt/agent-host 引擎层，你在 /usr/local、/root 及 apt 中安装的软件均永久保留。'),
            children: [
              if (running)
                SettingsTile(
                  key: const ValueKey('engine-portable-profile'),
                  icon: AppIcons.shareConfig,
                  title: '便携配置快照（跨设备漫游）',
                  subtitle: '导出/导入全 Agent Skills、MCP 与规则配置，支持脱敏或 AES-256-GCM 加密',
                  onTap: () => unawaited(showPortableProfileSheet(context, ref)),
                ),
              SettingsTile(
                key: const ValueKey('engine-export-container'),
                icon: AppIcons.save,
                title: '导出容器备份 (.tar.gz)',
                subtitle: '完整打包当前容器文件系统与所有已装 Agent（支持勾选脱敏排除凭据）',
                value: _busy ? const Text('处理中…') : null,
                onTap: _busy ? null : () => unawaited(_exportContainer()),
              ),
              SettingsTile(
                key: const ValueKey('engine-import-rootfs'),
                icon: AppIcons.download,
                title: '导入自定义 Linux Rootfs',
                subtitle: '支持任意 arm64 Debian / Ubuntu / Arch 等 glibc 镜像（需先停止容器）',
                onTap: _busy ? null : () => unawaited(_importRootfs()),
              ),
            ],
          ),
      ],
    );
  }
}
