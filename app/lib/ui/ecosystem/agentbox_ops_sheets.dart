import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../feel/feel.dart';
import '../../runtime/runtime_bridge.dart';
import '../../runtime/runtime_state.dart';
import '../../state/agent_backend_state.dart';
import '../common/app_dialog.dart';
import '../common/app_sheet.dart';
import '../common/sheet_title_bar.dart';
import '../theme/app_icons.dart';
import '../theme/theme.dart';

void _showSnack(BuildContext context, String text) {
  final messenger = ScaffoldMessenger.maybeOf(context);
  messenger
    ?..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(text)));
}

String _formatEpoch(int ms) {
  if (ms <= 0) return '-';
  final dt = DateTime.fromMillisecondsSinceEpoch(ms);
  String two(int n) => n.toString().padLeft(2, '0');
  return '${two(dt.month)}-${two(dt.day)} ${two(dt.hour)}:${two(dt.minute)}:${two(dt.second)}';
}

String _formatAge(int seconds) {
  if (seconds < 60) return '${seconds}s';
  if (seconds < 3600) return '${seconds ~/ 60}m';
  return '${seconds ~/ 3600}h${(seconds % 3600) ~/ 60}m';
}

// ============================================================================
// 1. 便携配置快照（跨设备漫游：脱敏导出 / AES-256-GCM 加密导出与一键导入）
// ============================================================================

Future<void> showPortableProfileSheet(BuildContext context, WidgetRef ref) => showAppSheet<void>(
  context,
  isScrollControlled: true,
  builder: (_) => const _PortableProfileSheet(),
);

class _PortableProfileSheet extends ConsumerStatefulWidget {
  const _PortableProfileSheet();

  @override
  ConsumerState<_PortableProfileSheet> createState() => _PortableProfileSheetState();
}

class _PortableProfileSheetState extends ConsumerState<_PortableProfileSheet> {
  bool _encrypt = false;
  bool _sanitize = true;
  bool _busy = false;
  final _exportPassCtrl = TextEditingController();
  final _importPathCtrl = TextEditingController(text: '/sdcard/Download/AgentBox/');
  final _importPassCtrl = TextEditingController();
  String? _statusMessage;

  @override
  void dispose() {
    _exportPassCtrl.dispose();
    _importPathCtrl.dispose();
    _importPassCtrl.dispose();
    super.dispose();
  }

  Future<void> _export() async {
    final conn = ref.read(agentBackendsConnectionProvider);
    if (conn == null || _busy) return;
    final pass = _encrypt ? _exportPassCtrl.text.trim() : '';
    if (_encrypt && pass.length < 8) {
      setState(() => _statusMessage = '口令加密模式下，口令至少需要 8 位字符');
      return;
    }
    if (!_encrypt && !_sanitize) {
      final confirmed = await showAppDialog<bool>(
        context: context,
        builder: (dialog) => AlertDialog(
          title: const Text('确认明文导出完整凭据？'),
          content: const Text(
            '当前已关闭口令加密与自动脱敏，导出的 JSON 文件将明文包含 API Key、Token 与请求头等敏感凭据。'
            '确认继续导出到 Download/AgentBox/ 吗？',
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(dialog, false), child: const Text('取消')),
            FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: DshColors.of(dialog).danger,
                foregroundColor: DshColors.of(dialog).onDanger,
              ),
              onPressed: () => Navigator.pop(dialog, true),
              child: const Text('仍要明文导出'),
            ),
          ],
        ),
      );
      if (confirmed != true || !mounted) return;
    }
    setState(() {
      _busy = true;
      _statusMessage = null;
    });
    try {
      final res = await conn.client.exportPortableProfile(
        sanitize: _encrypt ? false : _sanitize,
        passphrase: pass,
      );
      if (!mounted) return;
      Feel.finished();
      final kb = (res.bytes / 1024).toStringAsFixed(1);
      final mode = res.encrypted ? 'AES-256-GCM 加密' : (res.sanitized ? '已脱敏' : '明文完整');
      setState(() => _statusMessage = '导出成功（$mode · ${res.fileCount} 个文件 · $kb KB）：\n${res.path}');
      await Clipboard.setData(ClipboardData(text: res.path));
      if (mounted) _showSnack(context, '快照已保存并复制路径');
    } on Object catch (err) {
      if (mounted) setState(() => _statusMessage = '导出失败：$err');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _import() async {
    final conn = ref.read(agentBackendsConnectionProvider);
    if (conn == null || _busy) return;
    final path = _importPathCtrl.text.trim();
    if (path.isEmpty) {
      setState(() => _statusMessage = '请填写要导入的 JSON 快照路径');
      return;
    }
    setState(() {
      _busy = true;
      _statusMessage = null;
    });
    try {
      final res = await conn.client.importPortableProfile(
        path: path,
        passphrase: _importPassCtrl.text.trim(),
      );
      if (!mounted) return;
      Feel.finished();
      final syncedStr = res.synced.isEmpty ? '' : '\n已同步 MCP 至：${res.synced.join(" / ")}';
      setState(
        () => _statusMessage =
            '导入成功：还原 ${res.restoredCount} 个配置文件（已自动备份原有 ${res.backedUpCount} 个文件防丢失）$syncedStr',
      );
      _showSnack(context, '配置快照已导入并同步');
    } on Object catch (err) {
      if (mounted) setState(() => _statusMessage = '导入失败：$err');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = DshColors.of(context);
    final maxH = MediaQuery.sizeOf(context).height * 0.82;
    return SafeArea(
      top: false,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: maxH),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const SheetTitleBar('便携配置快照（跨设备漫游）'),
            Flexible(
              child: SingleChildScrollView(
                padding: EdgeInsets.fromLTRB(16, 0, 16, 20 + MediaQuery.viewInsetsOf(context).bottom),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                      '打包 GEMINI.md、AGENTS.md、全 Agent Skills、MCP 配置、Pi 模型设置与 CLI 锁版策略（体积仅数十 KB），'
                      '可在手机与平板之间秒级同步；导入前自动备份现有配置，且不会用脱敏占位符覆盖本机已有密钥。',
                      style: theme.textTheme.bodySmall?.copyWith(color: colors.textTertiary, height: 1.4),
                    ),
                    const SizedBox(height: 14),
                    Text('导出配置快照', style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600)),
                    const SizedBox(height: 6),
                    SwitchListTile.adaptive(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('使用口令 AES-256-GCM 加密'),
                      subtitle: const Text('加密保留完整密钥，适合自己多台设备直接无缝漫游'),
                      value: _encrypt,
                      onChanged: _busy ? null : (v) => setState(() => _encrypt = v),
                    ),
                    if (_encrypt) ...[
                      TextField(
                        controller: _exportPassCtrl,
                        obscureText: true,
                        autocorrect: false,
                        enableSuggestions: false,
                        enableIMEPersonalizedLearning: false,
                        decoration: const InputDecoration(
                          isDense: true,
                          labelText: '设置加密口令（至少 8 位）',
                          border: OutlineInputBorder(),
                        ),
                      ),
                      const SizedBox(height: 10),
                    ] else
                      SwitchListTile.adaptive(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('自动脱敏敏感凭据'),
                        subtitle: const Text('剔除 Authorization / API Key / Token 等字段，导出文件可安全分享'),
                        value: _sanitize,
                        onChanged: _busy ? null : (v) => setState(() => _sanitize = v),
                      ),
                    FilledButton.icon(
                      onPressed: _busy ? null : () => unawaited(_export()),
                      icon: const Icon(AppIcons.shareConfig, size: 18),
                      label: Text(_busy ? '处理中…' : '导出到 Download/AgentBox/'),
                    ),
                    const Divider(height: 28),
                    Text('导入配置快照', style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600)),
                    const SizedBox(height: 8),
                    TextField(
                      controller: _importPathCtrl,
                      decoration: const InputDecoration(
                        isDense: true,
                        labelText: '快照 JSON 文件路径',
                        hintText: '/sdcard/Download/AgentBox/agentbox-profile-xxx.json',
                        border: OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 8),
                    TextField(
                      controller: _importPassCtrl,
                      obscureText: true,
                      autocorrect: false,
                      enableSuggestions: false,
                      enableIMEPersonalizedLearning: false,
                      decoration: const InputDecoration(
                        isDense: true,
                        labelText: '解密口令（未加密快照留空）',
                        border: OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 10),
                    OutlinedButton.icon(
                      onPressed: _busy ? null : () => unawaited(_import()),
                      icon: const Icon(AppIcons.download, size: 18),
                      label: const Text('验证并导入配置'),
                    ),
                    if (_statusMessage != null) ...[
                      const SizedBox(height: 12),
                      Container(
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: theme.colorScheme.surfaceContainerHighest,
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: SelectableText(
                          _statusMessage!,
                          style: AppType.monoLabel(color: theme.colorScheme.onSurface).copyWith(fontSize: 12),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ============================================================================
// 2. 容器进程级 RSS/CPU 实时看板 + 一键休眠空闲 Agent
// ============================================================================

Future<void> showContainerMonitorSheet(BuildContext context, WidgetRef ref) => showAppSheet<void>(
  context,
  isScrollControlled: true,
  builder: (_) => const _ContainerMonitorSheet(),
);

class _ContainerMonitorSheet extends ConsumerStatefulWidget {
  const _ContainerMonitorSheet();

  @override
  ConsumerState<_ContainerMonitorSheet> createState() => _ContainerMonitorSheetState();
}

class _ContainerMonitorSheetState extends ConsumerState<_ContainerMonitorSheet> {
  ContainerProcessSnapshot? _snap;
  bool _loading = true;
  bool _sleeping = false;
  String? _killingKey;
  String? _error;
  String? _sleepBanner;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    final conn = ref.read(agentBackendsConnectionProvider);
    if (conn == null) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = '当前未连接到容器';
        });
      }
      return;
    }
    setState(() {
      _loading = _snap == null;
      _error = null;
    });
    try {
      final snap = await conn.client.listContainerProcesses();
      if (mounted) {
        setState(() {
          _snap = snap;
          _loading = false;
        });
      }
    } on Object catch (err) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = '$err';
        });
      }
    }
  }

  Future<void> _sleepIdle() async {
    final conn = ref.read(agentBackendsConnectionProvider);
    if (conn == null || _sleeping || _killingKey != null) return;
    setState(() => _sleeping = true);
    try {
      final res = await conn.client.sleepIdleAgents();
      if (!mounted) return;
      Feel.finished();
      setState(() {
        _snap = res.snapshot;
        _sleepBanner = res.closedSessions > 0
            ? '已休眠 ${res.closedSessions} 个空闲会话，释放约 ${res.freedMb.toStringAsFixed(1)} MB（当前总占用 ${res.afterRssMb.toStringAsFixed(1)} MB）'
            : '当前没有空闲 Agent 会话需要回收（总占用 ${res.afterRssMb.toStringAsFixed(1)} MB）';
      });
    } on Object catch (err) {
      if (mounted) setState(() => _sleepBanner = '回收失败：$err');
    } finally {
      if (mounted) setState(() => _sleeping = false);
    }
  }

  Future<void> _killSession(ContainerLiveSession session) async {
    final conn = ref.read(agentBackendsConnectionProvider);
    if (conn == null || _sleeping || _killingKey != null) return;
    final busy = session.status != 'idle';
    final confirmed = await showAppDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: Text('关闭 ${session.backendId} 会话？'),
        content: Text(
          busy
              ? '该会话目前处于运行中状态，关闭将中断当前任务并释放其占用的子进程内存。'
              : '将优雅关闭该空闲会话并释放对应的 Agent 子进程内存，历史对话记录不受影响。',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog, false), child: const Text('取消')),
          FilledButton(
            style: busy
                ? FilledButton.styleFrom(backgroundColor: DshColors.of(dialog).danger, foregroundColor: DshColors.of(dialog).onDanger)
                : null,
            onPressed: () => Navigator.pop(dialog, true),
            child: const Text('确认关闭'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _killingKey = 'session:${session.key}');
    try {
      final res = await conn.client.killContainerTarget(sessionKey: session.key);
      if (!mounted) return;
      Feel.finished();
      setState(() {
        _snap = res.snapshot;
        _sleepBanner = '已关闭会话 ${session.backendId}，释放约 ${res.freedMb.toStringAsFixed(1)} MB（总占用 ${res.afterRssMb.toStringAsFixed(1)} MB）';
      });
    } on Object catch (err) {
      if (mounted) setState(() => _sleepBanner = '关闭会话失败：$err');
    } finally {
      if (mounted) setState(() => _killingKey = null);
    }
  }

  Future<void> _killProcess(ContainerProcessItem proc) async {
    final conn = ref.read(agentBackendsConnectionProvider);
    if (conn == null || _sleeping || _killingKey != null || !proc.killable) return;
    final confirmed = await showAppDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: Text('关闭进程 ${proc.label}？'),
        content: Text(
          'PID：${proc.pid}\n内存占用：${proc.rssMb.toStringAsFixed(1)} MB\n'
          '将先发送 SIGTERM 优雅退出，超时未响应自动强制回收。',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog, false), child: const Text('取消')),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: DshColors.of(dialog).danger,
              foregroundColor: DshColors.of(dialog).onDanger,
            ),
            onPressed: () => Navigator.pop(dialog, true),
            child: const Text('确认关闭'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _killingKey = 'pid:${proc.pid}');
    try {
      final res = await conn.client.killContainerTarget(pid: proc.pid);
      if (!mounted) return;
      Feel.finished();
      setState(() {
        _snap = res.snapshot;
        _sleepBanner = '已关闭 ${proc.label} (PID ${proc.pid})，释放约 ${res.freedMb.toStringAsFixed(1)} MB（总占用 ${res.afterRssMb.toStringAsFixed(1)} MB）';
      });
    } on Object catch (err) {
      if (mounted) setState(() => _sleepBanner = '关闭进程失败：$err');
    } finally {
      if (mounted) setState(() => _killingKey = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = DshColors.of(context);
    final maxH = MediaQuery.sizeOf(context).height * 0.82;
    final snap = _snap;
    final busy = _sleeping || _killingKey != null;

    return SafeArea(
      top: false,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: maxH),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SheetTitleBar(
              '容器进程与内存看板',
              actions: [
                SheetIconButton(
                  tooltip: '刷新',
                  icon: AppIcons.refresh,
                  onPressed: busy ? null : () => unawaited(_load()),
                ),
              ],
            ),
            if (busy)
              const Padding(
                padding: EdgeInsets.fromLTRB(16, 0, 16, 8),
                child: LinearProgressIndicator(minHeight: 2),
              ),
            if (_loading)
              const Padding(padding: EdgeInsets.all(32), child: Center(child: CircularProgressIndicator()))
            else if (_error != null)
              Padding(
                padding: const EdgeInsets.all(20),
                child: Text('读取进程信息失败：$_error', style: TextStyle(color: colors.danger)),
              )
            else if (snap != null)
              Flexible(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 20),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          _StatBadge(label: '容器总 RSS', value: '${snap.totalRssMb.toStringAsFixed(1)} MB', accent: true),
                          _StatBadge(label: '引擎常驻', value: '${snap.hostRssMb.toStringAsFixed(1)} MB'),
                          _StatBadge(label: 'Agent / MCP', value: '${snap.agentsRssMb.toStringAsFixed(1)} MB'),
                          _StatBadge(label: '活跃 / 空闲会话', value: '${snap.activeSessionCount} / ${snap.idleSessionCount}'),
                        ],
                      ),
                      const SizedBox(height: 12),
                      FilledButton.icon(
                        onPressed: busy ? null : () => unawaited(_sleepIdle()),
                        icon: const Icon(AppIcons.lowPower, size: 18),
                        label: Text(
                          _sleeping
                              ? '正在回收空闲进程…'
                              : '一键休眠全部空闲 Agent（可回收 ${snap.idleSessionCount} 个空闲会话）',
                        ),
                      ),
                      if (_sleepBanner != null) ...[
                        const SizedBox(height: 8),
                        Text(_sleepBanner!, style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.primary)),
                      ],
                      if (snap.liveSessions.isNotEmpty) ...[
                        const SizedBox(height: 14),
                        Text(
                          '运行中的 Agent 会话（共 ${snap.liveSessions.length} 个，可单独关闭）',
                          style: theme.textTheme.labelMedium?.copyWith(color: colors.textTertiary),
                        ),
                        const SizedBox(height: 8),
                        for (final s in snap.liveSessions)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 8),
                            child: Container(
                              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                              decoration: BoxDecoration(
                                color: theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.55),
                                borderRadius: BorderRadius.circular(12),
                              ),
                              child: Row(
                                children: [
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment: CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          s.backendId,
                                          style: theme.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
                                        ),
                                        Text(
                                          '${s.status == "idle" ? "空闲" : "运行中"} · 连接数 ${s.clients} · 活跃于 ${_formatEpoch(s.lastActive)}',
                                          style: theme.textTheme.bodySmall?.copyWith(color: colors.textTertiary),
                                        ),
                                      ],
                                    ),
                                  ),
                                  TextButton.icon(
                                    style: TextButton.styleFrom(
                                      visualDensity: VisualDensity.compact,
                                      foregroundColor: colors.danger,
                                    ),
                                    onPressed: busy ? null : () => unawaited(_killSession(s)),
                                    icon: const Icon(AppIcons.stop, size: 15),
                                    label: Text(_killingKey == 'session:${s.key}' ? '关闭中…' : '关闭'),
                                  ),
                                ],
                              ),
                            ),
                          ),
                      ],
                      const SizedBox(height: 14),
                      Text(
                        '容器进程明细（共 ${snap.processCount} 个，按内存降序，支持单独终止）',
                        style: theme.textTheme.labelMedium?.copyWith(color: colors.textTertiary),
                      ),
                      const SizedBox(height: 8),
                      for (final p in snap.processes)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 8),
                          child: Container(
                            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                            decoration: BoxDecoration(
                              color: theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.6),
                              borderRadius: BorderRadius.circular(12),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    Expanded(
                                      child: Text(
                                        '${p.label}  (PID ${p.pid})',
                                        style: theme.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
                                      ),
                                    ),
                                    Text(
                                      '${p.rssMb.toStringAsFixed(1)} MB',
                                      style: AppType.monoLabel(color: theme.colorScheme.primary)
                                          .copyWith(fontWeight: FontWeight.w600),
                                    ),
                                    const SizedBox(width: 6),
                                    if (p.killable)
                                      TextButton(
                                        style: TextButton.styleFrom(
                                          visualDensity: VisualDensity.compact,
                                          minimumSize: const Size(44, 28),
                                          padding: const EdgeInsets.symmetric(horizontal: 8),
                                          foregroundColor: colors.danger,
                                        ),
                                        onPressed: busy ? null : () => unawaited(_killProcess(p)),
                                        child: Text(_killingKey == 'pid:${p.pid}' ? '关闭中' : '关闭'),
                                      )
                                    else
                                      Container(
                                        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                                        decoration: BoxDecoration(
                                          color: theme.colorScheme.primaryContainer,
                                          borderRadius: BorderRadius.circular(999),
                                        ),
                                        child: Text(
                                          '引擎常驻',
                                          style: theme.textTheme.labelSmall?.copyWith(
                                            color: theme.colorScheme.onPrimaryContainer,
                                          ),
                                        ),
                                      ),
                                  ],
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  '线程 ${p.threads} · CPU ${p.cpuSec}s · 已运行 ${_formatAge(p.ageSec)}',
                                  style: theme.textTheme.bodySmall?.copyWith(color: colors.textTertiary),
                                ),
                                if (p.cmdline.isNotEmpty) ...[
                                  const SizedBox(height: 2),
                                  Text(
                                    p.cmdline,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: AppType.monoLabel(color: colors.textTertiary).copyWith(fontSize: 11),
                                  ),
                                ],
                              ],
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

// ============================================================================
// 3. Antigravity 云端 Remote Control 按需托管隧道
// ============================================================================

Future<void> showRemoteControlSheet(BuildContext context, WidgetRef ref) => showAppSheet<void>(
  context,
  isScrollControlled: true,
  builder: (_) => const _RemoteControlSheet(),
);

class _RemoteControlSheet extends ConsumerStatefulWidget {
  const _RemoteControlSheet();

  @override
  ConsumerState<_RemoteControlSheet> createState() => _RemoteControlSheetState();
}

class _RemoteControlSheetState extends ConsumerState<_RemoteControlSheet> {
  RemoteControlStatus? _status;
  Timer? _pollTimer;
  bool _loading = true;
  bool _busy = false;
  bool _dangerouslySkip = false;
  bool _protectOom = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    super.dispose();
  }

  void _schedulePoll(RemoteControlStatus? st) {
    _pollTimer?.cancel();
    _pollTimer = null;
    if (!mounted || st == null || !st.running) return;
    // 握手中每 2s 自动刷新，已连接后每 6s 低频刷新 RSS 与心跳状态
    final interval = st.connectionState == 'connected'
        ? const Duration(seconds: 6)
        : const Duration(seconds: 2);
    _pollTimer = Timer(interval, () {
      if (mounted && !_busy) unawaited(_load(silent: true));
    });
  }

  Future<void> _load({bool silent = false}) async {
    final conn = ref.read(agentBackendsConnectionProvider);
    if (conn == null) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = '当前未连接到容器';
        });
      }
      return;
    }
    if (!silent) {
      setState(() {
        _loading = _status == null;
        _error = null;
      });
    }
    var nextStatus = _status;
    try {
      final st = await conn.client.remoteControlStatus();
      nextStatus = st;
      if (mounted) {
        setState(() {
          _status = st;
          if (st.running) _dangerouslySkip = st.dangerouslySkipPermissions;
          _loading = false;
        });
      }
    } on Object catch (err) {
      if (mounted && !silent) {
        setState(() {
          _loading = false;
          _error = '$err';
        });
      }
    } finally {
      if (mounted) _schedulePoll(nextStatus);
    }
  }

  Future<void> _toggle(bool start) async {
    final conn = ref.read(agentBackendsConnectionProvider);
    if (conn == null || _busy) return;
    _pollTimer?.cancel();
    setState(() {
      _busy = true;
      _error = null;
    });
    var nextStatus = _status;
    try {
      final st = start
          ? await conn.client.startRemoteControl(
              dangerouslySkipPermissions: _dangerouslySkip,
              protectOom: _protectOom,
            )
          : await conn.client.stopRemoteControl();
      nextStatus = st;
      if (mounted) {
        Feel.tick();
        setState(() => _status = st);
      }
    } on Object catch (err) {
      if (mounted) setState(() => _error = '$err');
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        _schedulePoll(nextStatus);
      }
    }
  }

  String _stateLabel(String state) => switch (state) {
    'connected' => '已连接云端',
    'connecting' => '正在握手连接…',
    'reconnecting' => '重连中…',
    'auth-required' => '需先完成 Antigravity 登录',
    _ => '已停止',
  };

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = DshColors.of(context);
    final st = _status;
    final maxH = MediaQuery.sizeOf(context).height * 0.82;

    return SafeArea(
      top: false,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: maxH),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SheetTitleBar(
              'Antigravity Remote Control',
              actions: [
                SheetIconButton(
                  tooltip: '刷新状态',
                  icon: AppIcons.refresh,
                  onPressed: _busy ? null : () => unawaited(_load()),
                ),
              ],
            ),
            if (_busy || (st != null && st.running && st.connectionState == 'connecting'))
              const Padding(
                padding: EdgeInsets.fromLTRB(16, 0, 16, 8),
                child: LinearProgressIndicator(minHeight: 2),
              ),
            if (_loading)
              const Padding(padding: EdgeInsets.all(32), child: Center(child: CircularProgressIndicator()))
            else
              Flexible(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 20),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Text(
                        '在容器内按需拉起 agy --remote-control server run 隧道，可直接从电脑或网页控制台 (antigravity.google.com) 远程操作本机容器与全部工具；完整替代旧版 Magisk/KSU 独立守护模块。',
                        style: theme.textTheme.bodySmall?.copyWith(color: colors.textTertiary, height: 1.4),
                      ),
                      const SizedBox(height: 12),
                      if (st != null) ...[
                        Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            _StatBadge(
                              label: '隧道状态',
                              value: _stateLabel(st.connectionState),
                              accent: st.running && st.connectionState == 'connected',
                            ),
                            if (st.running) _StatBadge(label: 'PID / RSS', value: '${st.pid} · ${st.rssMb.toStringAsFixed(1)} MB'),
                            if (st.running && st.oomProtected) const _StatBadge(label: '保活', value: 'OOM -1000 已加固', accent: true),
                            if (st.running && st.authEmail.isNotEmpty) _StatBadge(label: '登录账号', value: st.authEmail),
                            if (st.running && st.instanceId.isNotEmpty)
                              _StatBadge(
                                label: '隧道实例',
                                value: st.instanceId.length > 12 ? '${st.instanceId.substring(0, 12)}…' : st.instanceId,
                              ),
                          ],
                        ),
                        if (st.running && st.lastEvent.isNotEmpty) ...[
                          const SizedBox(height: 8),
                          Text(
                            st.lastEvent,
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: st.connectionState == 'connected' ? theme.colorScheme.primary : colors.textTertiary,
                            ),
                          ),
                        ],
                        const SizedBox(height: 10),
                        SwitchListTile.adaptive(
                          contentPadding: EdgeInsets.zero,
                          title: const Text('免确认执行 (--dangerously-skip-permissions)'),
                          subtitle: const Text('远程下发指令时无需在手机端逐条人工审批'),
                          value: _dangerouslySkip,
                          onChanged: (_busy || st.running) ? null : (v) => setState(() => _dangerouslySkip = v),
                        ),
                        if (st.rootMode)
                          SwitchListTile.adaptive(
                            contentPadding: EdgeInsets.zero,
                            title: const Text('Root 防杀加固 (oom_score_adj = -1000)'),
                            subtitle: const Text('通过宿主直通提升隧道进程优先级，防止后台被系统 LMK 回收'),
                            value: _protectOom,
                            onChanged: (_busy || st.running) ? null : (v) => setState(() => _protectOom = v),
                          ),
                        const SizedBox(height: 8),
                        Row(
                          children: [
                            Expanded(
                              child: FilledButton.icon(
                                onPressed: _busy || !st.installed ? null : () => unawaited(_toggle(!st.running)),
                                style: st.running
                                    ? FilledButton.styleFrom(backgroundColor: colors.danger, foregroundColor: colors.onDanger)
                                    : null,
                                icon: Icon(st.running ? AppIcons.stop : AppIcons.play, size: 18),
                                label: Text(_busy ? '处理中…' : (st.running ? '停止 Remote Control' : '启动 Remote Control')),
                              ),
                            ),
                            const SizedBox(width: 8),
                            OutlinedButton.icon(
                              onPressed: () => unawaited(ref.read(runtimeBridgeProvider).openExternalBrowser(st.webUrl)),
                              icon: const Icon(AppIcons.openExternal, size: 16),
                              label: const Text('打开控制台'),
                            ),
                          ],
                        ),
                        if (!st.installed)
                          Padding(
                            padding: const EdgeInsets.only(top: 8),
                            child: Text('未检测到 agy CLI，请先在 CLI 更新中心安装 Antigravity。', style: TextStyle(color: colors.danger)),
                          ),
                        if (st.tail.isNotEmpty) ...[
                          const SizedBox(height: 14),
                          Text('关键连接日志', style: theme.textTheme.labelMedium?.copyWith(color: colors.textTertiary)),
                          const SizedBox(height: 6),
                          Container(
                            padding: const EdgeInsets.all(10),
                            decoration: BoxDecoration(
                              color: theme.colorScheme.surfaceContainerHighest,
                              borderRadius: BorderRadius.circular(12),
                            ),
                            child: SelectableText(
                              st.tail.join('\n'),
                              style: AppType.monoLabel(color: theme.colorScheme.onSurface).copyWith(fontSize: 11),
                            ),
                          ),
                        ],
                      ],
                      if (_error != null) ...[
                        const SizedBox(height: 10),
                        Text(_error!, style: TextStyle(color: colors.danger)),
                      ],
                    ],
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

// ============================================================================
// 5. Root 宿主安全护栏 + 命令审计日志（独立于 chroot 外部，容器不可篡改）
// ============================================================================

Future<void> showHostSecuritySheet(BuildContext context, WidgetRef ref) => showAppSheet<void>(
  context,
  isScrollControlled: true,
  builder: (_) => const _HostSecuritySheet(),
);

class _HostSecuritySheet extends ConsumerStatefulWidget {
  const _HostSecuritySheet();

  @override
  ConsumerState<_HostSecuritySheet> createState() => _HostSecuritySheetState();
}

class _HostSecuritySheetState extends ConsumerState<_HostSecuritySheet> {
  HostSecurityState? _state;
  bool _loading = true;
  bool _busy = false;
  String? _error;
  final _ruleCtrl = TextEditingController();

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    _ruleCtrl.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      _loading = _state == null;
      _error = null;
    });
    try {
      final st = await ref.read(localRuntimeProvider.notifier).getHostSecurityState();
      if (mounted) {
        setState(() {
          _state = st;
          _loading = false;
        });
      }
    } on Object catch (err) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = '读取宿主安全状态失败：$err';
        });
      }
    }
  }

  Future<void> _saveGuard(bool enabled, List<String> rules, {bool clearRuleInput = false}) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final st = await ref.read(localRuntimeProvider.notifier).setHostGuard(
        enabled: enabled,
        customDenyRules: rules,
      );
      if (mounted) {
        Feel.tick();
        if (clearRuleInput) _ruleCtrl.clear();
        setState(() => _state = st);
      }
    } on Object catch (err) {
      if (mounted) {
        setState(() => _error = '保存护栏设置失败：$err');
        _showSnack(context, '保存护栏设置失败：$err');
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _clearAudit() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final st = await ref.read(localRuntimeProvider.notifier).clearHostAudit();
      if (mounted) setState(() => _state = st);
    } on Object catch (err) {
      if (mounted) {
        setState(() => _error = '清空审计日志失败：$err');
        _showSnack(context, '清空审计日志失败：$err');
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = DshColors.of(context);
    final st = _state;
    final maxH = MediaQuery.sizeOf(context).height * 0.84;

    return SafeArea(
      top: false,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: maxH),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SheetTitleBar(
              '宿主安全护栏与审计日志',
              actions: [
                SheetIconButton(
                  tooltip: '清空审计日志',
                  icon: AppIcons.clearAll,
                  onPressed: _busy ? null : () => unawaited(_clearAudit()),
                ),
                SheetIconButton(
                  tooltip: '刷新',
                  icon: AppIcons.refresh,
                  onPressed: _busy ? null : () => unawaited(_load()),
                ),
              ],
            ),
            if (_loading)
              const Padding(padding: EdgeInsets.all(32), child: Center(child: CircularProgressIndicator()))
            else if (st == null)
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 8, 20, 24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(_error ?? '未能读取宿主安全状态', style: TextStyle(color: colors.danger)),
                    const SizedBox(height: 12),
                    OutlinedButton.icon(
                      onPressed: () => unawaited(_load()),
                      icon: const Icon(AppIcons.refresh, size: 16),
                      label: const Text('重试'),
                    ),
                  ],
                ),
              )
            else
              Flexible(
                child: SingleChildScrollView(
                  padding: EdgeInsets.fromLTRB(16, 0, 16, 20 + MediaQuery.viewInsetsOf(context).bottom),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (_error != null) ...[
                        Text(_error!, style: theme.textTheme.bodySmall?.copyWith(color: colors.danger)),
                        const SizedBox(height: 8),
                      ],
                      SwitchListTile.adaptive(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('启用高危宿主命令护栏'),
                        subtitle: const Text('规则与审计日志均存放在 chroot 外部，容器内 Agent 无法绕过或篡改；即时生效'),
                        value: st.guardEnabled,
                        onChanged: _busy ? null : (v) => unawaited(_saveGuard(v, st.customDenyRules)),
                      ),
                      Container(
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.6),
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text('内置拦截规则（${st.builtInRules.length} 类）',
                                style: theme.textTheme.labelMedium?.copyWith(fontWeight: FontWeight.w600)),
                            const SizedBox(height: 4),
                            for (final rule in st.builtInRules)
                              Text('• $rule', style: theme.textTheme.bodySmall?.copyWith(color: colors.textTertiary)),
                          ],
                        ),
                      ),
                      const SizedBox(height: 12),
                      Row(
                        children: [
                          Expanded(
                            child: TextField(
                              controller: _ruleCtrl,
                              decoration: const InputDecoration(
                                isDense: true,
                                labelText: '新增自定义拦截词（如 pm disable / settings put）',
                                border: OutlineInputBorder(),
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          FilledButton(
                            onPressed: _busy
                                ? null
                                : () {
                                    final kw = _ruleCtrl.text.trim();
                                    if (kw.isEmpty) return;
                                    unawaited(
                                      _saveGuard(
                                        st.guardEnabled,
                                        [...st.customDenyRules, kw],
                                        clearRuleInput: true,
                                      ),
                                    );
                                  },
                            child: const Text('添加'),
                          ),
                        ],
                      ),
                      if (st.customDenyRules.isNotEmpty) ...[
                        const SizedBox(height: 8),
                        Wrap(
                          spacing: 6,
                          runSpacing: 4,
                          children: [
                            for (final r in st.customDenyRules)
                              InputChip(
                                label: Text(r),
                                onDeleted: _busy
                                    ? null
                                    : () => unawaited(
                                          _saveGuard(
                                            st.guardEnabled,
                                            [for (final x in st.customDenyRules) if (x != r) x],
                                          ),
                                        ),
                              ),
                          ],
                        ),
                      ],
                      const Divider(height: 24),
                      Text(
                        '近期宿主命令审计（最新 ${st.entries.length} 条）',
                        style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600),
                      ),
                      const SizedBox(height: 8),
                      if (st.entries.isEmpty)
                        Text('暂无宿主命令执行记录。在 Root 模式下调用 am/pm/su/host-sh 后将自动记录在此。',
                            style: theme.textTheme.bodySmall?.copyWith(color: colors.textTertiary))
                      else
                        for (final e in st.entries)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 8),
                            child: Container(
                              padding: const EdgeInsets.all(10),
                              decoration: BoxDecoration(
                                color: e.blocked
                                    ? colors.danger.withValues(alpha: 0.10)
                                    : theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.5),
                                borderRadius: BorderRadius.circular(10),
                                border: e.blocked ? Border.all(color: colors.danger.withValues(alpha: 0.45)) : null,
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Row(
                                    children: [
                                      Text(
                                        e.blocked ? '已拦截 (${e.rule})' : 'exit ${e.exitCode}',
                                        style: theme.textTheme.labelSmall?.copyWith(
                                          color: e.blocked
                                              ? colors.danger
                                              : (e.exitCode == 0 ? theme.colorScheme.primary : colors.textTertiary),
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                      const SizedBox(width: 8),
                                      Text(
                                        'UID ${e.execUid} · ${_formatEpoch(e.ts)}',
                                        style: theme.textTheme.labelSmall?.copyWith(color: colors.textTertiary),
                                      ),
                                    ],
                                  ),
                                  const SizedBox(height: 4),
                                  SelectableText(
                                    e.cmd,
                                    style: AppType.monoLabel(color: theme.colorScheme.onSurface).copyWith(fontSize: 11.5),
                                  ),
                                ],
                              ),
                            ),
                          ),
                    ],
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

// ============================================================================
// 6. 内置 CLI 统一版本与更新中心（含 Antigravity 锁版 & .old 一键回滚）
// ============================================================================

Future<void> showCliUpdateCenterSheet(BuildContext context, WidgetRef ref) => showAppSheet<void>(
  context,
  isScrollControlled: true,
  builder: (_) => const _CliUpdateCenterSheet(),
);

class _CliUpdateCenterSheet extends ConsumerStatefulWidget {
  const _CliUpdateCenterSheet();

  @override
  ConsumerState<_CliUpdateCenterSheet> createState() => _CliUpdateCenterSheetState();
}

class _CliUpdateCenterSheetState extends ConsumerState<_CliUpdateCenterSheet> {
  CliCenterSnapshot? _snap;
  bool _loading = true;
  bool _checking = false;
  String? _updatingId;
  String? _notice;

  @override
  void initState() {
    super.initState();
    unawaited(_load(checkLatest: false));
  }

  Future<void> _load({required bool checkLatest}) async {
    final conn = ref.read(agentBackendsConnectionProvider);
    if (conn == null) {
      if (mounted) {
        setState(() {
          _loading = false;
          _notice = '当前未连接到容器';
        });
      }
      return;
    }
    setState(() {
      if (_snap == null) _loading = true;
      if (checkLatest) _checking = true;
      _notice = null;
    });
    try {
      final snap = await conn.client.cliCenterStatus(checkLatest: checkLatest);
      if (mounted) {
        setState(() {
          _snap = snap;
          _loading = false;
          _checking = false;
        });
      }
    } on Object catch (err) {
      if (mounted) {
        setState(() {
          _loading = false;
          _checking = false;
          _notice = '获取版本失败：$err';
        });
      }
    }
  }

  Future<void> _toggleAgyLock(bool disabled) async {
    final conn = ref.read(agentBackendsConnectionProvider);
    if (conn == null || _updatingId != null) return;
    setState(() => _updatingId = 'lock');
    try {
      final snap = await conn.client.setAgyAutoUpdateLock(disabled);
      if (mounted) {
        Feel.tick();
        setState(() {
          _snap = snap;
          _notice = disabled
              ? '已开启 Antigravity 锁版（AGY_CLI_DISABLE_AUTO_UPDATE=1），防止静默自动更新导致不兼容'
              : '已允许 Antigravity 按需自动更新';
        });
      }
    } on Object catch (err) {
      if (mounted) setState(() => _notice = '设置锁版失败：$err');
    } finally {
      if (mounted) setState(() => _updatingId = null);
    }
  }

  Future<void> _update(String agent) async {
    final conn = ref.read(agentBackendsConnectionProvider);
    if (conn == null || _updatingId != null) return;
    setState(() {
      _updatingId = agent;
      _notice = agent == 'all' ? '正在批量更新全部 4 个核心 CLI，请稍候…' : '正在更新 $agent，请稍候…';
    });
    try {
      final res = await conn.client.updateManagedCli(agent);
      if (!mounted) return;
      Feel.finished();
      setState(() {
        _snap = res.status;
        _notice = res.ok
            ? '更新完成（Antigravity 更新前已自动保留 .old 备份）'
            : '部分更新失败：${res.tail.isEmpty ? "请检查网络" : res.tail.last}';
      });
      unawaited(ref.read(agentBackendsScanProvider.notifier).rescan());
    } on Object catch (err) {
      if (mounted) setState(() => _notice = '更新失败：$err');
    } finally {
      if (mounted) setState(() => _updatingId = null);
    }
  }

  Future<void> _rollbackAgy() async {
    final conn = ref.read(agentBackendsConnectionProvider);
    if (conn == null || _updatingId != null) return;
    final ok = await showAppDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: const Text('回滚 Antigravity CLI？'),
        content: Text('将把 /usr/local/bin/agy 恢复为上一次更新前备份的版本（${_snap?.agyRollbackVersion ?? "旧版本"}）。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog, false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(dialog, true), child: const Text('立即回滚')),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() {
      _updatingId = 'rollback';
      _notice = '正在回滚 Antigravity…';
    });
    try {
      final snap = await conn.client.rollbackAgyCli();
      if (mounted) {
        Feel.finished();
        setState(() {
          _snap = snap;
          _notice = '已回滚 Antigravity 至上一版本';
        });
        unawaited(ref.read(agentBackendsScanProvider.notifier).rescan());
      }
    } on Object catch (err) {
      if (mounted) setState(() => _notice = '回滚失败：$err');
    } finally {
      if (mounted) setState(() => _updatingId = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = DshColors.of(context);
    final snap = _snap;
    final maxH = MediaQuery.sizeOf(context).height * 0.84;

    return SafeArea(
      top: false,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: maxH),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SheetTitleBar(
              'CLI 统一版本与更新中心',
              actions: [
                SheetIconButton(
                  tooltip: '检查远端最新版',
                  icon: AppIcons.checkUpdate,
                  onPressed: (_checking || _updatingId != null) ? null : () => unawaited(_load(checkLatest: true)),
                ),
              ],
            ),
            if (_checking || _updatingId != null)
              const Padding(
                padding: EdgeInsets.fromLTRB(16, 0, 16, 8),
                child: LinearProgressIndicator(minHeight: 2),
              ),
            if (_loading)
              const Padding(padding: EdgeInsets.all(32), child: Center(child: CircularProgressIndicator()))
            else if (snap == null)
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 8, 20, 24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(_notice ?? '未能获取 CLI 版本状态', style: TextStyle(color: colors.danger)),
                    const SizedBox(height: 12),
                    OutlinedButton.icon(
                      onPressed: () => unawaited(_load(checkLatest: false)),
                      icon: const Icon(AppIcons.refresh, size: 16),
                      label: const Text('重试'),
                    ),
                  ],
                ),
              )
            else
              Flexible(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 20),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      SwitchListTile.adaptive(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('锁定 Antigravity 自动更新'),
                        subtitle: const Text('持久化注入 AGY_CLI_DISABLE_AUTO_UPDATE=1，仅在手动点击更新时升级'),
                        value: snap.agyAutoUpdateDisabled,
                        onChanged: _updatingId != null ? null : (v) => unawaited(_toggleAgyLock(v)),
                      ),
                      Row(
                        children: [
                          Expanded(
                            child: OutlinedButton.icon(
                              onPressed: (_checking || _updatingId != null)
                                  ? null
                                  : () => unawaited(_load(checkLatest: true)),
                              icon: const Icon(AppIcons.checkUpdate, size: 16),
                              label: Text(_checking ? '检查中…' : '检查全部新版'),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: FilledButton.icon(
                              onPressed: _updatingId != null ? null : () => unawaited(_update('all')),
                              icon: const Icon(AppIcons.download, size: 16),
                              label: const Text('一键全部更新'),
                            ),
                          ),
                        ],
                      ),
                      if (snap.agyRollbackAvailable) ...[
                        const SizedBox(height: 8),
                        OutlinedButton.icon(
                          onPressed: _updatingId != null ? null : () => unawaited(_rollbackAgy()),
                          icon: const Icon(AppIcons.replay, size: 16),
                          label: Text('回滚 Antigravity 至上一备份版本 (${snap.agyRollbackVersion ?? ".old"})'),
                        ),
                      ],
                      if (_notice != null) ...[
                        const SizedBox(height: 10),
                        Text(_notice!, style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.primary)),
                      ],
                      const SizedBox(height: 12),
                      for (final item in snap.items)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 10),
                          child: Container(
                            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                            decoration: BoxDecoration(
                              color: theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.6),
                              borderRadius: BorderRadius.circular(14),
                            ),
                            child: Row(
                              children: [
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      Text(item.label, style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600)),
                                      const SizedBox(height: 2),
                                      Text(
                                        !item.installed
                                            ? '未安装'
                                            : [
                                                '当前 ${item.currentVersion ?? "已安装"}',
                                                if (item.latestVersion != null)
                                                  item.updateAvailable ? '可更新 → ${item.latestVersion}' : '已是最新',
                                              ].join(' · '),
                                        style: theme.textTheme.bodySmall?.copyWith(
                                          color: item.updateAvailable ? theme.colorScheme.primary : colors.textTertiary,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                FilledButton.tonal(
                                  onPressed: _updatingId != null ? null : () => unawaited(_update(item.id)),
                                  child: Text(
                                    _updatingId == item.id
                                        ? '更新中…'
                                        : (!item.installed ? '安装' : (item.updateAvailable ? '更新' : '重装/升级')),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _StatBadge extends StatelessWidget {
  const _StatBadge({required this.label, required this.value, this.accent = false});

  final String label;
  final String value;
  final bool accent;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: accent ? scheme.primaryContainer : scheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            label,
            style: Theme.of(context).textTheme.labelSmall?.copyWith(
              color: accent ? scheme.onPrimaryContainer : scheme.onSurfaceVariant,
            ),
          ),
          Text(
            value,
            style: Theme.of(context).textTheme.bodySmall?.copyWith(
              fontWeight: FontWeight.w600,
              color: accent ? scheme.onPrimaryContainer : scheme.onSurface,
            ),
          ),
        ],
      ),
    );
  }
}
