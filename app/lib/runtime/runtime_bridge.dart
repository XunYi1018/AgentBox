import 'dart:async';

import 'package:flutter/services.dart';

import 'background_protection.dart';

/// Lifecycle of the on-device Linux runtime and the local DSH server.
enum RuntimePhase {
  notInstalled,
  installing,
  installed,
  starting,
  running,
  stopping,
  error;

  static RuntimePhase parse(Object? wire) =>
      RuntimePhase.values.firstWhere((p) => p.name == wire, orElse: () => RuntimePhase.error);

  bool get isBusy => this == installing || this == starting || this == stopping;
}

/// Which profile the local DSH boots: the user's `web`, or the rescue profile.
enum EngineMode {
  normal,
  safe;

  static EngineMode parse(Object? wire) => wire == 'safe' ? safe : normal;
}

/// Where the safe-mode state machine stands (Kotlin `SafeState`).
enum SafeModeState {
  /// Normal starts.
  off,

  /// Starts use the rescue profile until the user asks for normal mode.
  on,

  /// Back in normal mode on trial: a counted failure within two minutes returns to [on].
  probation;

  static SafeModeState parse(Object? wire) => switch (wire) {
    'on' => on,
    'probation' => probation,
    _ => off,
  };
}

/// How a run that nobody asked to stop ended (Kotlin `FailureKind`).
enum FailureKind {
  /// The shell could not execute DSH before its login line.
  launchFailed,

  /// DSH printed a fatal error before its login line.
  startupFailed,

  /// DSH printed a fatal error within two minutes of its login line.
  crashedEarly,

  /// DSH printed a fatal error after running longer than that.
  crashedLate,

  /// The process went away without a DSH fatal error (low memory, battery saver, ...).
  killed,

  /// The output mentions a full disk.
  noSpace;

  static FailureKind? parse(Object? wire) => FailureKind.values.where((k) => k.name == wire).firstOrNull;

  /// Counts toward the two consecutive failures that switch to safe mode.
  bool get counts => this == startupFailed || this == crashedEarly;

  /// A plugin or configuration problem (DSH itself reported it).
  bool get isFatal => this == startupFailed || this == crashedEarly || this == crashedLate;
}

/// The last unexpected exit of the local DSH, classified natively.
class RuntimeFailure {
  const RuntimeFailure({
    required this.kind,
    required this.at,
    this.exitCode = 0,
    this.safeMode = false,
    this.summary,
    this.requiredRows = const [],
    this.suspects = const [],
    this.recent = const [],
    this.diagnostics,
    this.upSeconds,
    this.causeUnknown = false,
  });

  static RuntimeFailure? fromMap(Object? raw) {
    if (raw is! Map) return null;
    final kind = FailureKind.parse(raw['kind']);
    if (kind == null) return null;
    List<String> strings(Object? v) => v is List
        ? [
            for (final e in v)
              if (e is String && e.isNotEmpty) e,
          ]
        : const [];
    return RuntimeFailure(
      kind: kind,
      at: DateTime.fromMillisecondsSinceEpoch((raw['at'] as num?)?.toInt() ?? 0),
      exitCode: (raw['exitCode'] as num?)?.toInt() ?? 0,
      safeMode: raw['safeMode'] == true,
      summary: raw['summary'] as String?,
      requiredRows: strings(raw['requiredRows']),
      suspects: strings(raw['suspects']),
      recent: strings(raw['recent']),
      diagnostics: raw['diagnostics'] as String?,
      upSeconds: (raw['upSeconds'] as num?)?.toInt(),
      causeUnknown: raw['causeUnknown'] == true,
    );
  }

  final FailureKind kind;
  final DateTime at;
  final int exitCode;

  /// The failed run was itself a safe-mode run.
  final bool safeMode;

  /// First fatal line (English, from DSH).
  final String? summary;

  /// Built-in rows the startup audit names; broken, not necessarily the culprit.
  final List<String> requiredRows;

  /// Packages named by the crash output.
  final List<String> suspects;

  /// Bundles enabled or upgraded since the last good run.
  final List<String> recent;

  /// Guest path of DSH's startup diagnostics file.
  final String? diagnostics;
  final int? upSeconds;

  /// The native side only knows the run didn't end cleanly (HarmonyOS, where
  /// the engine shares the app's process: the system or the person ending the
  /// app looks the same as a crash), so nothing may name a cause.
  final bool causeUnknown;

  /// Crash-output suspects first, then recent changes.
  List<String> get culprits => {...suspects, ...recent}.toList();
}

/// Snapshot of the native runtime (see docs/architecture.md, "RuntimeStatus").
/// HarmonyOS's background grant, as its native side reports it. Android has none.
class RuntimeBackgroundTask {
  const RuntimeBackgroundTask({required this.phase, required this.foreground});

  /// The phase of the long-running task: the turn goes on, with no deadline.
  static const longRunningPhase = 7;

  final int phase;

  /// The app is on screen, so a task ending now is the return, not the system's doing.
  final bool foreground;

  bool get longRunning => phase == longRunningPhase;

  static RuntimeBackgroundTask? fromMap(Object? raw) => switch (raw) {
    {'phase': final num phase, 'foreground': final bool foreground} => RuntimeBackgroundTask(
      phase: phase.toInt(),
      foreground: foreground,
    ),
    _ => null,
  };
}

class RuntimeStatus {
  const RuntimeStatus({
    required this.phase,
    this.abi,
    this.bundledVersion,
    this.installedVersion,
    this.dshVersion,
    this.nodeVersion,
    this.baseUrl,
    this.token,
    this.managedSkillGeneration,
    this.error,
    this.mode = EngineMode.normal,
    this.workspaceRecovery = false,
    this.safeState = SafeModeState.off,
    this.safeReason,
    this.strikes = 0,
    this.autoSafe = true,
    this.failure,
    this.mainFailure,
    this.healthyAt,
    this.networkBlocked = false,
    this.networkBlockedAt,
    this.directEngineEnabled = false,
    this.directEngineAvailable = false,
    this.directEngineActive = false,
    this.directEngineFallbackReason,
    this.tawcEngineEnabled = false,
    this.tawcEngineAvailable = false,
    this.tawcEngineActive = false,
    this.tawcRecoveryAvailable = false,
    this.currentExecutionMode,
    this.launchSelectedMode,
    this.launchSpawned = false,
    this.launchFailureReason,
    this.tidyingFiles = false,
    this.resetPending = false,
    this.backgroundTask,
    this.longTaskEligible = false,
    this.continuedRun = false,
    this.safShareAvailable = false,
    this.workspaceShareEnabled = false,
    this.rootMaintenanceEnabled = false,
    this.documentsAuthority,
    this.isSlimRuntime = false,
    this.distro,
    this.rootModeEnabled = false,
    this.rootAvailable = false,
    this.rootModeActive = false,
    this.hostBridgeEnabled = false,
    this.hostExecUid = 0,
  });

  const RuntimeStatus.unknown() : this(phase: RuntimePhase.notInstalled);

  final RuntimePhase phase;

  /// Null where there's no such grant.
  final RuntimeBackgroundTask? backgroundTask;

  /// This build may ask HarmonyOS for a long-running task for a turn (debug and
  /// device builds have the permission, store builds don't). The system can still
  /// say no, or take it back.
  final bool longTaskEligible;
  final String? abi;
  final String? bundledVersion;
  final String? installedVersion;
  final String? dshVersion;
  final String? nodeVersion;
  final String? baseUrl;
  final String? token;

  /// Native grant generation for bundled-skill writes only (runtime ready and
  /// Flutter attachment). Unknown means the
  /// native transaction must reject admission; this is not general RPC authority.
  final int? managedSkillGeneration;
  final String? error;

  /// Mode of the running process, or the mode the next start will use.
  final EngineMode mode;

  /// Uses the persistent independent workspace index on this local runtime.
  /// This is a launch setting, not evidence that workspace services are ready.
  final bool workspaceRecovery;
  final SafeModeState safeState;

  /// Why safe mode is on: `manual`, `auto` (two failures in a row) or `probation` (normal mode failed again).
  final String? safeReason;

  /// Consecutive counted failures of the main profile.
  final int strikes;

  /// Switch to safe mode by itself after two consecutive failures (default on).
  final bool autoSafe;

  /// The last unexpected exit; cleared once a later run gets going.
  final RuntimeFailure? failure;

  /// The main profile's last failure: what safe mode is there to fix.
  final RuntimeFailure? mainFailure;

  /// When the current normal run will count as healthy (two minutes after its login line).
  final DateTime? healthyAt;

  /// Android reports this app's network blocked right now (e.g. a vendor background policy).
  final bool networkBlocked;

  /// When the latest such block started; kept after it lifts.
  final DateTime? networkBlockedAt;

  /// App-local launch option. Unknown/older runtimes remain on the default path.
  final bool directEngineEnabled;
  final bool directEngineAvailable;
  final bool directEngineActive;
  final String? directEngineFallbackReason;

  /// The tawcroot launch, on by default (native `TawcrootLaunch`); one of it and Direct is on at most.
  final bool tawcEngineEnabled;
  final bool tawcEngineAvailable;
  final bool tawcEngineActive;

  /// Android can offer the opt-in launcher for the most recent PRoot failure.
  final bool tawcRecoveryAvailable;

  /// Native process observation, never inferred from the saved direct preference.
  final String? currentExecutionMode;

  /// Latest attempt, including attempts that failed before spawning a process.
  final String? launchSelectedMode;
  final bool launchSpawned;
  final String? launchFailureReason;

  /// The start in progress has been turning PRoot's fake hard links into real
  /// files for more than a moment (once per install, before Direct launch).
  final bool tidyingFiles;

  /// A reset was committed and hasn't finished (HarmonyOS): it finishes as the
  /// app opens, and nothing starts until it has.
  final bool resetPending;

  /// iOS: the system is letting the engine keep running while the app is away.
  final bool continuedRun;

  /// Android: SAF DocumentsProvider sharing switches are supported by this host.
  final bool safShareAvailable;

  /// Android: `/root/workspace` is currently exposed via SAF DocumentsProvider.
  final bool workspaceShareEnabled;

  /// Android: full `rootfs` maintenance mode is on and engine startup is locked.
  final bool rootMaintenanceEnabled;

  /// Android: dynamic DocumentsProvider authority (`<packageName>.documents`).
  final String? documentsAuthority;

  /// AgentBox 极简双层容器标识（schema=3，纯 agent-host，不绑死 dsh web）。
  final bool isSlimRuntime;

  /// 容器发行版标识（如 `debian-bookworm-slim`）。
  final String? distro;

  /// Root 增强模式配置与实时探测状态。
  final bool rootModeEnabled;
  final bool rootAvailable;
  final bool rootModeActive;

  /// 宿主命令直通桥接（Unix Socket）开关与执行 UID（0=Root, 2000=Shell）。
  final bool hostBridgeEnabled;
  final int hostExecUid;

  Map<String, Object?> get launchDiagnostics => {
    'isSlimRuntime': isSlimRuntime,
    'distro': distro,
    'rootModeEnabled': rootModeEnabled,
    'rootAvailable': rootAvailable,
    'rootModeActive': rootModeActive,
    'hostBridgeEnabled': hostBridgeEnabled,
    'hostExecUid': hostExecUid,
    'directEngineEnabled': directEngineEnabled,
    'directEngineAvailable': directEngineAvailable,
    'directEngineActive': directEngineActive,
    'directEngineFallbackReason': directEngineFallbackReason,
    'tawcEngineEnabled': tawcEngineEnabled,
    'tawcEngineAvailable': tawcEngineAvailable,
    'tawcEngineActive': tawcEngineActive,
    'currentExecutionMode': currentExecutionMode,
    'launchSelectedMode': launchSelectedMode,
    'launchSpawned': launchSpawned,
    'launchFailureReason': launchFailureReason,
  };

  bool get isRunning => phase == RuntimePhase.running && baseUrl != null && token != null;

  /// The install stopped because what a reset kept could not go back (Kotlin
  /// `KeepFailed`); `install(dropKept: true)` gives it up and carries on.
  bool get keepFailed => phase == RuntimePhase.error && (error?.startsWith('install failed: keep: ') ?? false);

  /// The engine is (or will next start) in safe mode.
  bool get inSafeMode => mode == EngineMode.safe;

  /// Normal mode on trial after leaving safe mode.
  bool get onProbation => safeState == SafeModeState.probation;

  factory RuntimeStatus.fromMap(Map<Object?, Object?> map) => RuntimeStatus(
    phase: RuntimePhase.parse(map['phase']),
    backgroundTask: RuntimeBackgroundTask.fromMap(map['transientTask']),
    longTaskEligible: map['longTaskEligible'] == true,
    abi: map['abi'] as String?,
    bundledVersion: map['bundledVersion'] as String?,
    installedVersion: map['installedVersion'] as String?,
    dshVersion: map['dshVersion'] as String?,
    nodeVersion: map['nodeVersion'] as String?,
    baseUrl: map['baseUrl'] as String?,
    token: map['token'] as String?,
    managedSkillGeneration: switch (map['managedSkillGeneration']) {
      final int value when value > 0 => value,
      _ => null,
    },
    error: map['error'] as String?,
    mode: EngineMode.parse(map['mode']),
    workspaceRecovery: map['workspaceRecovery'] == true,
    safeState: SafeModeState.parse(map['safeState']),
    safeReason: map['safeReason'] as String?,
    strikes: (map['strikes'] as num?)?.toInt() ?? 0,
    autoSafe: map['autoSafe'] != false,
    failure: RuntimeFailure.fromMap(map['failure']),
    mainFailure: RuntimeFailure.fromMap(map['mainFailure']),
    healthyAt: switch (map['healthyAt']) {
      final num ms => DateTime.fromMillisecondsSinceEpoch(ms.toInt()),
      _ => null,
    },
    networkBlocked: map['networkBlocked'] == true,
    networkBlockedAt: switch (map['networkBlockedAt']) {
      final num ms => DateTime.fromMillisecondsSinceEpoch(ms.toInt()),
      _ => null,
    },
    directEngineEnabled: map['directEngineEnabled'] == true,
    directEngineAvailable: map['directEngineAvailable'] == true,
    directEngineActive: map['directEngineActive'] == true,
    directEngineFallbackReason: map['directEngineFallbackReason'] as String?,
    tawcEngineEnabled: map['tawcEngineEnabled'] == true,
    tawcEngineAvailable: map['tawcEngineAvailable'] == true,
    tawcEngineActive: map['tawcEngineActive'] == true,
    tawcRecoveryAvailable: map['tawcRecoveryAvailable'] == true,
    currentExecutionMode: map['currentExecutionMode'] as String?,
    launchSelectedMode: map['launchSelectedMode'] as String?,
    launchSpawned: map['launchSpawned'] == true,
    launchFailureReason: map['launchFailureReason'] as String?,
    tidyingFiles: map['tidyingFiles'] == true,
    resetPending: map['resetPending'] == true,
    continuedRun: map['continuedRun'] == true,
    safShareAvailable: map['safShareAvailable'] == true,
    workspaceShareEnabled: map['workspaceShareEnabled'] == true,
    rootMaintenanceEnabled: map['rootMaintenanceEnabled'] == true,
    documentsAuthority: map['documentsAuthority'] as String?,
    isSlimRuntime: map['isSlimRuntime'] == true,
    distro: map['distro'] as String?,
    rootModeEnabled: map['rootModeEnabled'] == true,
    rootAvailable: map['rootAvailable'] == true,
    rootModeActive: map['rootModeActive'] == true,
    hostBridgeEnabled: map['hostBridgeEnabled'] == true,
    hostExecUid: (map['hostExecUid'] as num?)?.toInt() ?? 0,
  );
}

/// What "恢复上次正常的配置" would change in the main profile.
class LastKnownGood {
  const LastKnownGood({
    required this.available,
    this.at,
    this.disable = const [],
    this.enable = const [],
    this.changed = const [],
    this.patchChanged = false,
    this.empty = true,
  });

  const LastKnownGood.none() : this(available: false);

  factory LastKnownGood.fromMap(Map<Object?, Object?> map) {
    List<String> strings(Object? v) => v is List
        ? [
            for (final e in v)
              if (e is String) e,
          ]
        : const [];
    return LastKnownGood(
      available: map['available'] == true,
      at: switch (map['at']) {
        final num ms when ms > 0 => DateTime.fromMillisecondsSinceEpoch(ms.toInt()),
        _ => null,
      },
      disable: strings(map['disable']),
      enable: strings(map['enable']),
      changed: strings(map['changed']),
      patchChanged: map['patchChanged'] == true,
      empty: map['empty'] != false,
    );
  }

  /// A snapshot exists and the main profile exists.
  final bool available;
  final DateTime? at;

  /// Bundles that would be turned off (added or upgraded since).
  final List<String> disable;

  /// Bundles that would be turned back on.
  final List<String> enable;

  /// Of [disable]: upgraded in place since (can only be turned off, not downgraded).
  final List<String> changed;

  /// The settings layer (`cordis.patch.yml`) would go back to the snapshot's.
  final bool patchChanged;

  /// Restoring would change nothing.
  final bool empty;

  /// Restoring is possible and would change something.
  bool get useful => available && !empty;
}

/// A home-level file that applies to every profile, the safe one included.
class SafeHazard {
  const SafeHazard({required this.path, required this.kind, required this.detail});

  factory SafeHazard.fromMap(Map<Object?, Object?> map) => SafeHazard(
    path: map['path'] as String? ?? '',
    kind: map['kind'] as String? ?? '',
    detail: map['detail'] as String? ?? '',
  );

  /// Guest path, e.g. `/root/.dsh/.env`.
  final String path;

  /// `homePatch`, `homeEnv` or `cwdEnv`.
  final String kind;

  /// One Chinese sentence.
  final String detail;
}

/// Whether the Linux environment can see the phone's shared storage.
class StorageAccess {
  const StorageAccess({
    required this.granted,
    required this.permission,
    required this.legacy,
    this.guestPath = '/sdcard',
  });

  factory StorageAccess.fromMap(Map<Object?, Object?> map) => StorageAccess(
    granted: map['granted'] == true,
    permission: map['permission'] == true,
    legacy: map['legacy'] == true,
    guestPath: map['guestPath'] as String? ?? '/sdcard',
  );

  final bool granted;

  /// The runtime permission is granted (may still need "All files access" when not [legacy]).
  final bool permission;
  final bool legacy;
  final String guestPath;
}

/// Root 宿主命令单条审计记录。
class HostAuditEntry {
  const HostAuditEntry({
    required this.ts,
    required this.uid,
    required this.execUid,
    required this.exitCode,
    required this.blocked,
    this.rule = '',
    this.cwd = '/',
    this.cmd = '',
  });

  factory HostAuditEntry.fromMap(Map<Object?, Object?> map) => HostAuditEntry(
    ts: (map['ts'] as num?)?.toInt() ?? 0,
    uid: (map['uid'] as num?)?.toInt() ?? 0,
    execUid: (map['execUid'] as num?)?.toInt() ?? 0,
    exitCode: (map['exitCode'] as num?)?.toInt() ?? 0,
    blocked: map['blocked'] == true,
    rule: (map['rule'] as String?) ?? '',
    cwd: (map['cwd'] as String?) ?? '/',
    cmd: (map['cmd'] as String?) ?? '',
  );

  final int ts;
  final int uid;
  final int execUid;
  final int exitCode;
  final bool blocked;
  final String rule;
  final String cwd;
  final String cmd;
}

/// Root 宿主安全护栏与审计日志状态快照。
class HostSecurityState {
  const HostSecurityState({
    this.guardEnabled = true,
    this.customDenyRules = const [],
    this.builtInRules = const [],
    this.entries = const [],
  });

  factory HostSecurityState.fromMap(Map<Object?, Object?> map) {
    List<String> strList(Object? raw) => raw is List ? [for (final e in raw) e.toString()] : const [];
    final rawEntries = map['entries'];
    return HostSecurityState(
      guardEnabled: map['guardEnabled'] != false,
      customDenyRules: strList(map['customDenyRules']),
      builtInRules: strList(map['builtInRules']),
      entries: [
        if (rawEntries is List)
          for (final e in rawEntries)
            if (e is Map) HostAuditEntry.fromMap(e.cast<Object?, Object?>()),
      ],
    );
  }

  final bool guardEnabled;
  final List<String> customDenyRules;
  final List<String> builtInRules;
  final List<HostAuditEntry> entries;
}

/// Root 与 Shizuku 特权授权通道当前可用性快照。
class PrivilegedGrantStatus {
  const PrivilegedGrantStatus({
    this.rootAvailable = false,
    this.rootSuPath,
    this.shizukuInstalled = false,
    this.shizukuRunning = false,
    this.shizukuGranted = false,
    this.shizukuUid,
    this.vendor,
    this.sdkInt = 0,
  });

  factory PrivilegedGrantStatus.fromMap(Map<Object?, Object?> map) => PrivilegedGrantStatus(
    rootAvailable: map['rootAvailable'] == true,
    rootSuPath: map['rootSuPath'] as String?,
    shizukuInstalled: map['shizukuInstalled'] == true,
    shizukuRunning: map['shizukuRunning'] == true,
    shizukuGranted: map['shizukuGranted'] == true,
    shizukuUid: (map['shizukuUid'] as num?)?.toInt(),
    vendor: map['vendor'] as String?,
    sdkInt: (map['sdkInt'] as num?)?.toInt() ?? 0,
  );

  final bool rootAvailable;
  final String? rootSuPath;
  final bool shizukuInstalled;
  final bool shizukuRunning;
  final bool shizukuGranted;
  final int? shizukuUid;
  final String? vendor;
  final int sdkInt;

  bool get anyReady => rootAvailable || shizukuGranted;
}

/// 单项系统权限特权授权结果。
class PrivilegedGrantItem {
  const PrivilegedGrantItem({
    required this.id,
    required this.title,
    required this.ok,
    this.verified = false,
    this.exitCode = 0,
  });

  factory PrivilegedGrantItem.fromMap(Map<Object?, Object?> map) => PrivilegedGrantItem(
    id: (map['id'] as String?) ?? '',
    title: (map['title'] as String?) ?? '',
    ok: map['ok'] == true,
    verified: map['verified'] == true,
    exitCode: (map['exitCode'] as num?)?.toInt() ?? -1,
  );

  final String id;
  final String title;
  final bool ok;
  final bool verified;
  final int exitCode;
}

/// Root / Shizuku 一键批量授权汇总结果。
class PrivilegedGrantResult {
  const PrivilegedGrantResult({
    required this.ok,
    required this.channel,
    this.grantedCount = 0,
    this.totalCount = 0,
    this.xiaomiOpsGranted = false,
    this.items = const [],
    this.error,
  });

  factory PrivilegedGrantResult.fromMap(Map<Object?, Object?> map) {
    final rawItems = map['items'];
    return PrivilegedGrantResult(
      ok: map['ok'] == true,
      channel: (map['channel'] as String?) ?? 'none',
      grantedCount: (map['grantedCount'] as num?)?.toInt() ?? 0,
      totalCount: (map['totalCount'] as num?)?.toInt() ?? 0,
      xiaomiOpsGranted: map['xiaomiOpsGranted'] == true,
      items: [
        if (rawItems is List)
          for (final item in rawItems)
            if (item is Map) PrivilegedGrantItem.fromMap(item.cast<Object?, Object?>()),
      ],
      error: map['error'] as String?,
    );
  }

  final bool ok;
  final String channel;
  final int grantedCount;
  final int totalCount;
  final bool xiaomiOpsGranted;
  final List<PrivilegedGrantItem> items;
  final String? error;
}

sealed class RuntimeEvent {
  const RuntimeEvent();
}

class RuntimeStatusEvent extends RuntimeEvent {
  const RuntimeStatusEvent(this.status);
  final RuntimeStatus status;
}

class RuntimeProgressEvent extends RuntimeEvent {
  const RuntimeProgressEvent({required this.step, required this.done, required this.total});
  final String step;
  final int done;
  final int total;

  double get fraction => total <= 0 ? 0 : (done / total).clamp(0, 1).toDouble();
}

class RuntimeLogEntry {
  const RuntimeLogEntry(this.seq, this.line, this.stream);

  factory RuntimeLogEntry.fromMap(Map<Object?, Object?> raw) =>
      RuntimeLogEntry(raw['seq'] as int, raw['line'] as String, raw['stream'] as String);

  final int seq;
  final String line;
  final String stream;
}

class RuntimeLogsEvent extends RuntimeEvent {
  const RuntimeLogsEvent(this.entries);
  final List<RuntimeLogEntry> entries;
}

class RuntimeLogSnapshot {
  const RuntimeLogSnapshot(this.entries, this.throughSeq);
  final List<RuntimeLogEntry> entries;
  final int throughSeq;
}

List<RuntimeLogEntry> _logEntries(Object? raw) => [
  for (final entry in raw as List) RuntimeLogEntry.fromMap(entry as Map<Object?, Object?>),
];

/// One-off message from the native side, e.g. "已用安全模式启动".
class RuntimeNoticeEvent extends RuntimeEvent {
  const RuntimeNoticeEvent(this.text);
  final String text;
}

/// See [RuntimeBridge.backgroundSettings].
class BackgroundSettingsInfo {
  const BackgroundSettingsInfo({this.vendor, this.label});
  final String? vendor;
  final String? label;
}

/// What 「重置运行环境」 keeps of the old /root (Kotlin `ResetKeep`); the next
/// install puts it back.
class ResetKeep {
  const ResetKeep({this.uiAndSkills = false, this.pluginsAndSettings = false});

  /// `$DSH_HOME/dsh-go` (ui.json) and the user's skills.
  final bool uiAndSkills;

  /// Installed plugins with their settings, `cordis.patch.yml` and `.env`.
  final bool pluginsAndSettings;

  /// The reset dialog's starting choice (默认同时保留全部多 Agent 配置与 Skills，防止重置造成数据丢失).
  static const suggested = ResetKeep(uiAndSkills: true, pluginsAndSettings: true);

  List<String> get wire => [if (uiAndSkills) 'uiAndSkills', if (pluginsAndSettings) 'pluginsAndSettings'];

  ResetKeep copyWith({bool? uiAndSkills, bool? pluginsAndSettings}) => ResetKeep(
    uiAndSkills: uiAndSkills ?? this.uiAndSkills,
    pluginsAndSettings: pluginsAndSettings ?? this.pluginsAndSettings,
  );

  @override
  bool operator ==(Object other) =>
      other is ResetKeep && other.uiAndSkills == uiAndSkills && other.pluginsAndSettings == pluginsAndSettings;

  @override
  int get hashCode => Object.hash(uiAndSkills, pluginsAndSettings);

  @override
  String toString() => 'ResetKeep(${wire.join(', ')})';
}

/// Transaction outcome plus whether its native runtime scope is still current.
class ManagedSkillInstallResponse {
  const ManagedSkillInstallResponse({this.result, this.current = false, this.reason});
  final String? result;
  final bool current;
  final String? reason;
}

/// Dart side of the `dsh/runtime` platform channels implemented in Kotlin.
class RuntimeBridge {
  RuntimeBridge({MethodChannel? methods, EventChannel? events})
    : _methods = methods ?? const MethodChannel('dsh/runtime'),
      _events = events ?? const EventChannel('dsh/runtime/events');

  final MethodChannel _methods;
  final EventChannel _events;
  Stream<RuntimeEvent>? _stream;

  Stream<RuntimeEvent> get events => _stream ??= _events
      .receiveBroadcastStream()
      .map((raw) => _parse(raw as Map<Object?, Object?>))
      .where((e) => e != null)
      .cast<RuntimeEvent>();

  Future<RuntimeStatus> status() async {
    final map = await _methods.invokeMapMethod<Object?, Object?>('getStatus');
    return map == null ? const RuntimeStatus.unknown() : RuntimeStatus.fromMap(map);
  }

  /// Serializes local bundled-skill IO with native rootfs activation/reset. A
  /// retired request can have completed an earlier file commit: no rollback is
  /// implied by [ManagedSkillInstallResponse.current] being false. Tokens stay
  /// private to this channel and must never be logged.
  Future<ManagedSkillInstallResponse> installManagedSkill({
    required String requestId,
    required String expectedRoot,
    required String expectedToken,
    required int? expectedGeneration,
    required String name,
    required Map<String, String> files,
  }) async {
    final map = await _methods.invokeMapMethod<Object?, Object?>('installManagedSkill', {
      'requestId': requestId,
      'expectedRoot': expectedRoot,
      'expectedToken': expectedToken,
      'expectedGeneration': expectedGeneration,
      'name': name,
      'files': files,
    });
    return ManagedSkillInstallResponse(
      result: map?['result'] as String?,
      current: map?['current'] == true,
      reason: map?['reason'] as String?,
    );
  }

  /// Exact cancellation; the worker retains its slot until physical IO exits.
  Future<void> cancelManagedSkill(String requestId) =>
      _methods.invokeMethod<void>('cancelManagedSkill', {'requestId': requestId});

  /// [dropKept]: give up what a reset kept but cannot be put back.
  Future<void> install({bool dropKept = false}) =>
      _methods.invokeMethod<void>('install', dropKept ? const {'dropKept': true} : null);

  /// [phoneStorage] mounts the phone's shared storage at /sdcard (needs [requestStorage] first).
  /// [mode] null keeps the current mode; [EngineMode.normal] while in safe mode starts the
  /// two-minute trial back in normal mode. [visualReplies] writes the dsh-ui section
  /// into the managed AGENTS.md.
  Future<void> start({
    Map<String, String> env = const {},
    bool phoneStorage = false,
    EngineMode? mode,
    bool visualReplies = true,
  }) => _methods.invokeMethod<void>('start', {
    'env': env,
    'phoneStorage': phoneStorage,
    'mode': mode?.name,
    'visualReplies': visualReplies,
  });

  Future<LastKnownGood> lastKnownGood() async {
    final map = await _methods.invokeMapMethod<Object?, Object?>('lastKnownGood');
    return map == null ? const LastKnownGood.none() : LastKnownGood.fromMap(map);
  }

  /// Puts the main profile's plugin list and settings layer back to the last good run's;
  /// resolves with what changed. Needs the engine stopped (or in safe mode).
  Future<LastKnownGood> restoreLastKnownGood() async {
    final map = await _methods.invokeMapMethod<Object?, Object?>('restoreLastKnownGood');
    return map == null ? const LastKnownGood.none() : LastKnownGood.fromMap({...map, 'available': true});
  }

  /// Enabled third-party bundle names in `profiles/web/package.json`.
  Future<List<String>> thirdPartyPlugins() async {
    try {
      final list = await _methods.invokeListMethod<Object?>('thirdPartyPlugins') ?? const [];
      return [
        for (final e in list)
          if (e is String && e.isNotEmpty) e,
      ];
    } on MissingPluginException {
      return const [];
    }
  }

  /// Removes enabled third-party bundles from `profiles/web/package.json` without uninstalling
  /// packages. Needs the engine stopped (or in safe mode on Android).
  Future<List<String>> disableThirdPartyPlugins() async {
    final list = await _methods.invokeListMethod<Object?>('disableThirdPartyPlugins') ?? const [];
    return [
      for (final e in list)
        if (e is String && e.isNotEmpty) e,
    ];
  }

  /// HarmonyOS: whether this build may schedule system reminders: `granted`,
  /// `denied` or `unsupported`.
  Future<String?> reminderAccess() => _methods.invokeMethod<String>('reminderAccess');

  Future<List<SafeHazard>> safePreflight() async {
    final list = await _methods.invokeListMethod<Object?>('safePreflight') ?? const [];
    return [
      for (final e in list)
        if (e is Map) SafeHazard.fromMap(e.cast<Object?, Object?>()),
    ];
  }

  /// Renames the given preflight files to `<name>.off-<time>`; returns the new guest paths.
  Future<List<String>> moveAside(List<String> paths) async {
    final list = await _methods.invokeListMethod<Object?>('moveAside', {'paths': paths}) ?? const [];
    return [
      for (final e in list)
        if (e is Map && e['to'] is String) e['to'] as String,
    ];
  }

  Future<void> clearFailure() => _methods.invokeMethod<void>('clearFailure');

  Future<void> setAutoSafe(bool enabled) => _methods.invokeMethod<void>('setAutoSafe', {'enabled': enabled});

  /// Selects the local workspace index for subsequent starts. Native code
  /// verifies the engine is stopped; this call does not start or stop it.
  Future<void> setWorkspaceRecovery(bool enabled) =>
      _methods.invokeMethod<void>('setWorkspaceRecovery', {'enabled': enabled});

  /// Toggles SAF sharing of `/root/workspace` (allowed while the engine runs).
  Future<void> setWorkspaceShare(bool enabled) =>
      _methods.invokeMethod<void>('setWorkspaceShare', {'enabled': enabled});

  /// Toggles full `rootfs` maintenance mode. Enabling requires the engine stopped.
  Future<void> setRootMaintenance(bool enabled) =>
      _methods.invokeMethod<void>('setRootMaintenance', {'enabled': enabled});

  /// Tries to open the system SAF file browser for [scope] (`workspace` or `rootfs`).
  /// Returns false when the device hides DocumentsUI or the host doesn't support it.
  Future<bool> openDocumentsUi({String scope = 'workspace'}) async {
    try {
      return await _methods.invokeMethod<bool>('openDocumentsUi', {'scope': scope}) ?? false;
    } on MissingPluginException {
      return false;
    }
  }

  /// Takes effect on the next start; native code rejects changes while active.
  Future<void> setDirectEngine(bool enabled) => _methods.invokeMethod<void>('setDirectEngine', {'enabled': enabled});
  Future<void> setTawcEngine(bool enabled) => _methods.invokeMethod<void>('setTawcEngine', {'enabled': enabled});

  /// 主动检测设备 Root (`su`) 与隔离挂载命名空间能力。
  Future<({bool available, String detail})> probeRoot() async {
    try {
      final map = await _methods.invokeMapMethod<Object?, Object?>('probeRoot');
      return (
        available: map?['available'] == true,
        detail: (map?['detail'] as String?) ?? '',
      );
    } on MissingPluginException {
      return (available: false, detail: 'unsupported');
    }
  }

  /// 查询 Root 与 Shizuku 特权授权通道当前可用性。
  Future<PrivilegedGrantStatus> privilegedGrantStatus() async {
    try {
      final map = await _methods.invokeMapMethod<Object?, Object?>('privilegedGrantStatus');
      return PrivilegedGrantStatus.fromMap(map ?? const {});
    } on MissingPluginException {
      return const PrivilegedGrantStatus();
    }
  }

  /// 发起 Shizuku 运行时权限申请并等待结果。
  Future<({bool ok, bool granted, String? reason})> requestShizukuPermission() async {
    try {
      final map = await _methods.invokeMapMethod<Object?, Object?>('requestShizukuPermission');
      return (
        ok: map?['ok'] == true,
        granted: map?['granted'] == true,
        reason: map?['reason'] as String?,
      );
    } on MissingPluginException {
      return (ok: false, granted: false, reason: 'unsupported');
    }
  }

  /// 通过 Root 或 Shizuku 一键完成全部系统权限授权。
  Future<PrivilegedGrantResult> grantAllPermissions({
    String channel = 'auto',
    bool includeAccessibility = true,
  }) async {
    try {
      final map = await _methods.invokeMapMethod<Object?, Object?>('grantAllPermissions', {
        'channel': channel,
        'includeAccessibility': includeAccessibility,
      });
      return PrivilegedGrantResult.fromMap(map ?? const {});
    } on MissingPluginException {
      return const PrivilegedGrantResult(ok: false, channel: 'none', error: '当前平台不支持特权一键授权');
    }
  }

  /// 切换 Root 原生 chroot 模式（下次启动容器生效）。
  Future<void> setRootMode(bool enabled) => _methods.invokeMethod<void>('setRootMode', {'enabled': enabled});

  /// 切换容器内 Android 宿主命令直通桥接开关。
  Future<void> setHostBridge(bool enabled) => _methods.invokeMethod<void>('setHostBridge', {'enabled': enabled});

  /// 设置宿主命令直通的执行身份（0 = Root, 2000 = Shell）。
  Future<void> setHostExecUid(int uid) => _methods.invokeMethod<void>('setHostExecUid', {'uid': uid});

  /// 将当前容器打包导出为 `.tar.gz` 备份文件（可选脱敏排除凭据与缓存）。
  Future<({String path, int bytes, bool sanitized})> exportContainer({String? destPath, bool sanitize = false}) async {
    final map = await _methods.invokeMapMethod<Object?, Object?>(
      'exportContainer',
      {'destPath': ?destPath, 'sanitize': sanitize},
    );
    return (
      path: (map?['path'] as String?) ?? '',
      bytes: (map?['bytes'] as num?)?.toInt() ?? 0,
      sanitized: map?['sanitized'] == true,
    );
  }

  /// 读取 Root 宿主直通安全护栏配置与近期审计日志（位于 chroot 外部，容器内进程不可篡改）。
  Future<HostSecurityState> getHostSecurityState({int limit = 120}) async {
    try {
      final map = await _methods.invokeMapMethod<Object?, Object?>('getHostSecurityState', {'limit': limit});
      return HostSecurityState.fromMap(map ?? const {});
    } on MissingPluginException {
      return const HostSecurityState();
    }
  }

  /// 更新 Root 宿主高危命令护栏开关与自定义拦截词（立即生效，无需重启容器）。
  Future<HostSecurityState> setHostGuard({
    required bool enabled,
    required List<String> customDenyRules,
  }) async {
    final map = await _methods.invokeMapMethod<Object?, Object?>('setHostGuard', {
      'enabled': enabled,
      'customDenyRules': customDenyRules,
    });
    return HostSecurityState.fromMap(map ?? const {});
  }

  /// 清空宿主命令审计日志。
  Future<HostSecurityState> clearHostAudit() async {
    final map = await _methods.invokeMapMethod<Object?, Object?>('clearHostAudit');
    return HostSecurityState.fromMap(map ?? const {});
  }

  /// 导入自定义 Linux arm64 Rootfs 压缩包（`.tar.xz` / `.tar.gz` / `.tar`）。
  Future<({bool ok, String? distro, String? nodeVersion})> importRootfs(String srcPath) async {
    final map = await _methods.invokeMapMethod<Object?, Object?>('importRootfs', {'source': srcPath});
    return (
      ok: map?['ok'] == true,
      distro: map?['distro'] as String?,
      nodeVersion: map?['nodeVersion'] as String?,
    );
  }

  /// Output around the last failure, tokens masked.
  Future<List<String>> failureLog() async => (await _methods.invokeListMethod<String>('failureLog')) ?? const [];

  Future<StorageAccess> storageStatus() async =>
      StorageAccess.fromMap(await _methods.invokeMapMethod<Object?, Object?>('storageStatus') ?? const {});

  /// Shows the system storage permission prompt; resolves with the resulting access.
  Future<StorageAccess> requestStorage() async =>
      StorageAccess.fromMap(await _methods.invokeMapMethod<Object?, Object?>('requestStorage') ?? const {});

  /// Opens Android's "All files access" page for this app (fallback when legacy access is off).
  Future<bool> openAllFilesAccess() async => await _methods.invokeMethod<bool>('openAllFilesAccess') ?? false;

  /// 使用系统外部默认浏览器打开 URL（保留已有账号登录态，绝不走内置浏览器或 Custom Tab）。
  Future<bool> openExternalBrowser(String url) async {
    try {
      return await _methods.invokeMethod<bool>('openExternalBrowser', {'url': url}) ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  /// Optional native background protection; old hosts expose no switches.
  Future<BackgroundProtection?> backgroundProtection() async {
    try {
      return BackgroundProtection.fromMap(await _methods.invokeMapMethod<Object?, Object?>('backgroundProtection'));
    } on MissingPluginException {
      return null;
    }
  }

  Future<BackgroundProtection?> setBackgroundProtection({
    bool? audioEnabled,
    bool? locationEnabled,
    bool? taskEnabled,
  }) async => BackgroundProtection.fromMap(
    await _methods.invokeMapMethod<Object?, Object?>('setBackgroundProtection', {
      'audioEnabled': ?audioEnabled,
      'locationEnabled': ?locationEnabled,
      'taskEnabled': ?taskEnabled,
    }),
  );

  /// Opens the relevant system settings, without assuming permission was granted.
  Future<bool> openBackgroundProtectionSettings() async {
    try {
      return await _methods.invokeMethod<bool>('openBackgroundProtectionSettings') ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  /// Whether Android leaves DSH out of battery optimization; null without the native side.
  Future<bool?> batteryExempt() async {
    try {
      return await _methods.invokeMethod<bool>('batteryExempt');
    } on MissingPluginException {
      return null;
    }
  }

  /// Asks for the exemption (the system dialog, else the closest settings page); false if none opened.
  Future<bool?> requestBatteryExempt() async {
    try {
      return await _methods.invokeMethod<bool>('requestBatteryExempt');
    } on MissingPluginException {
      return null;
    }
  }

  /// The phone maker (`vivo`, `xiaomi`, `huawei`, `honor`, `oppo`, `samsung`, null for the
  /// rest) and the app's name as the system settings list it; null without the native side.
  Future<BackgroundSettingsInfo?> backgroundSettings() async {
    try {
      final map = await _methods.invokeMapMethod<Object?, Object?>('backgroundSettings');
      if (map == null) return null;
      return BackgroundSettingsInfo(vendor: map['vendor'] as String?, label: map['label'] as String?);
    } on MissingPluginException {
      return null;
    }
  }

  /// Opens the maker's background-running page, else the app's system details page:
  /// `vendor`, `details`, or null when nothing opened.
  Future<String?> openBackgroundSettings() async {
    try {
      return await _methods.invokeMethod<String>('openBackgroundSettings');
    } on MissingPluginException {
      return null;
    }
  }

  /// Opens the maker's page for one of its own switches ([vendorSwitch]: `background`,
  /// `autostart`, `popup`), else the app's system details page: `vendor`, `details`, or null
  /// when nothing opened (also without the native side).
  Future<String?> openVendorSettings(String vendorSwitch) async {
    try {
      return await _methods.invokeMethod<String>('openVendorSettings', {'switch': vendorSwitch});
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  /// Whether the active network is metered (mobile data); null when unknown or without the
  /// native side.
  Future<bool?> networkMetered() async {
    try {
      return await _methods.invokeMethod<bool>('networkMetered');
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  Future<void> stop() => _methods.invokeMethod<void>('stop');

  /// HarmonyOS: closes the app and opens it again, the only way to another engine start.
  Future<void> reopenApp() => _methods.invokeMethod<void>('reopenApp');

  /// iOS and Android: report a local turn to the native background protection owner.
  Future<void> setTurnRunning(bool running) => _methods.invokeMethod<void>('turnRunning', {'running': running});

  /// Android: report any active local turn regardless of selected shell host so DshService holds WakeLock.
  Future<void> setLocalWorkRunning(bool running) => _methods.invokeMethod<void>('localWorkRunning', {'running': running});

  /// Deletes the runtime with everything in /root except [keep].
  Future<void> reset({ResetKeep keep = const ResetKeep()}) => _methods.invokeMethod<void>('reset', {'keep': keep.wire});

  /// Explicit HarmonyOS reset intent. Existing uninstall calls keep the old wire.
  Future<void> resetAndReinstall({ResetKeep keep = const ResetKeep()}) =>
      _methods.invokeMethod<void>('reset', {'keep': keep.wire, 'reinstall': true});

  Future<List<String>> logs({int lines = 500}) async =>
      (await _methods.invokeListMethod<String>('getLogs', {'lines': lines})) ?? const [];

  Future<RuntimeLogSnapshot> logSnapshot({int lines = 300}) async {
    final raw = await _methods.invokeMapMethod<Object?, Object?>('getLogSnapshot', {'lines': lines});
    return RuntimeLogSnapshot(_logEntries(raw!['entries']), raw['throughSeq'] as int);
  }

  static RuntimeEvent? _parse(Map<Object?, Object?> raw) {
    switch (raw['type']) {
      case 'status':
        return RuntimeStatusEvent(RuntimeStatus.fromMap(raw['status'] as Map<Object?, Object?>));
      case 'progress':
        return RuntimeProgressEvent(
          step: raw['step'] as String? ?? 'extract',
          done: (raw['done'] as num?)?.toInt() ?? 0,
          total: (raw['total'] as num?)?.toInt() ?? 0,
        );
      case 'logs':
        return RuntimeLogsEvent(_logEntries(raw['entries']));
      case 'notice':
        final text = raw['text'] as String?;
        return text == null || text.isEmpty ? null : RuntimeNoticeEvent(text);
    }
    return null;
  }
}
