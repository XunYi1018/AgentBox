import 'dart:async';
import 'dart:convert';
import 'dart:io' show IOException;
import 'dart:math';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../desktop/dsh_presence.dart';
import '../l10n/l10n.dart';
import '../share_code/image_shrink.dart';
import 'agent_backends_scan_state.dart';
import 'agent_known_state.dart';
import 'agent_settings_state.dart';
import 'agent_transcript_cache.dart';
import 'attachments.dart' show DraftAttachment, withUploadedFiles;
import 'chat_state.dart' show PendingPrompt, SendMode;
import 'connection_state.dart';
import 'hosts_state.dart';
import 'sessions_state.dart';
import 'workspaces_state.dart';

export 'agent_backends_scan_state.dart'
    show
        AgentBackendsScanController,
        AgentBackendsScanState,
        agentBackendsConnectionProvider,
        agentBackendsScanProvider,
        agentDetectErrorReason,
        agentScanClockProvider;

String get _lang => appL10n.localeName.startsWith('zh') ? 'zh' : 'en';

/// Whether opening or returning to an Agent chat automatically wakes/pre-warms
/// the active Agent session in the background (0 messages sent, 0 tokens spent).
const agentAutoWakePrefsKey = 'agent_auto_wake.v1';

/// Reads the persisted auto-wake preference directly from [SharedPreferences]
/// (defaults to `true` so reopening an Agent never requires sending "hi").
Future<bool> readAgentAutoWake() async {
  try {
    final prefs = await SharedPreferences.getInstance();
    final stored = prefs.getBool(agentAutoWakePrefsKey) ?? true;
    AgentAutoWakeController._cached = stored;
    return stored;
  } catch (_) {
    return AgentAutoWakeController._cached ?? true;
  }
}

class AgentAutoWakeController extends Notifier<bool> {
  static bool? _cached;
  int _seq = 0;

  @visibleForTesting
  static void resetCache() => _cached = null;

  @override
  bool build() {
    final seq = ++_seq;
    final initial = _cached ?? true;
    unawaited(_load(seq));
    return initial;
  }

  Future<void> _load(int seq) async {
    final stored = await readAgentAutoWake();
    if (ref.mounted && _seq == seq && state != stored) {
      state = stored;
    }
  }

  Future<void> set(bool enabled) async {
    ++_seq;
    _cached = enabled;
    state = enabled;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(agentAutoWakePrefsKey, enabled);
    } catch (_) {}
  }
}

final agentAutoWakeProvider = NotifierProvider<AgentAutoWakeController, bool>(
  AgentAutoWakeController.new,
);

/// Default send behavior while an external Agent turn is running
/// (`steer` = 插话，默认；`queue` = 排队；`interrupt` = 停下先处理).
const agentBusySendModePrefsKey = 'agent_busy_send_mode.v1';

class AgentBusySendModeController extends Notifier<SendMode> {
  static SendMode? _cached;
  int _seq = 0;

  @visibleForTesting
  static void resetCache() => _cached = null;

  static SendMode _parse(String? raw) => switch (raw) {
    'queue' => SendMode.queue,
    'interrupt' => SendMode.interrupt,
    _ => SendMode.steer,
  };

  @override
  SendMode build() {
    final seq = ++_seq;
    final initial = _cached ?? SendMode.steer;
    unawaited(_load(seq));
    return initial;
  }

  Future<void> _load(int seq) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final stored = _parse(prefs.getString(agentBusySendModePrefsKey));
      _cached = stored;
      if (ref.mounted && _seq == seq && state != stored) {
        state = stored;
      }
    } catch (_) {}
  }

  Future<void> set(SendMode mode) async {
    final clean = switch (mode) {
      SendMode.queue => SendMode.queue,
      SendMode.interrupt => SendMode.interrupt,
      _ => SendMode.steer,
    };
    ++_seq;
    _cached = clean;
    state = clean;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(agentBusySendModePrefsKey, clean.name);
    } catch (_) {}
  }
}

final agentBusySendModeProvider = NotifierProvider<AgentBusySendModeController, SendMode>(
  AgentBusySendModeController.new,
);

/// Sentinel stored in `startup_agent.<kind>.<id>` to always launch into native DSH.
const dshStartupAgentId = 'dsh';

/// Per-host default startup engine preference:
/// - `null` (default): follow the last used engine (`agent_backend.<kind>.<id>`).
/// - [dshStartupAgentId] (`'dsh'`): always launch into native DSH.
/// - any other backend id (`'acp:agy'`, `'codex'`, `'claude'`…): always launch into it.
class StartupAgentController extends Notifier<String?> {
  static String keyFor(HostRef host) => 'startup_agent.${host.kind.name}.${host.id}';
  String _key = '';
  int _seq = 0;

  @override
  String? build() {
    final host = ref.watch(activeHostProvider);
    final key = keyFor(host);
    _key = key;
    if (AgentBackendChoiceController._preloadedHosts.contains(host)) {
      return AgentBackendChoiceController._initialStartups[key];
    }
    unawaited(_load(key, ++_seq));
    return null;
  }

  Future<void> _load(String key, int seq) async {
    try {
      final stored = (await SharedPreferences.getInstance()).getString(key);
      if (ref.mounted && _key == key && _seq == seq) {
        state = (stored == null || stored.isEmpty) ? null : stored;
      }
    } catch (_) {}
  }

  Future<void> set(String? startupId) async {
    ++_seq;
    final key = _key;
    final clean = (startupId == null || startupId.isEmpty) ? null : startupId;
    state = clean;
    if (clean == null) {
      AgentBackendChoiceController._initialStartups.remove(key);
    } else {
      AgentBackendChoiceController._initialStartups[key] = clean;
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      clean == null ? await prefs.remove(key) : await prefs.setString(key, clean);
      // When switching back to "follow last used", persist the currently active engine
      // so the next launch returns here instead of an older pre-override choice.
      if (clean == null && ref.mounted) {
        final active = ref.read(agentBackendChoiceProvider);
        final choiceKey = AgentBackendChoiceController.keyFor(ref.read(activeHostProvider));
        if (active == null) {
          AgentBackendChoiceController._initialChoices.remove(choiceKey);
          await prefs.remove(choiceKey);
        } else {
          AgentBackendChoiceController._initialChoices[choiceKey] = active;
          await prefs.setString(choiceKey, active);
        }
      }
    } catch (_) {}
  }
}

final startupAgentProvider = NotifierProvider<StartupAgentController, String?>(
  StartupAgentController.new,
);

/// The agent engine the chat uses on the active Host: null is DSH itself,
/// else an external backend id (`claude`, `codex`, `acp:agy`…). Kept per Host.
///
/// Separate from [startupAgentProvider]: switching chats or opening a DSH
/// session updates only `agent_backend.<kind>.<id>` and never overwrites the
/// configured startup engine.
class AgentBackendChoiceController extends Notifier<String?> {
  static String keyFor(HostRef host) => 'agent_backend.${host.kind.name}.${host.id}';

  static final Set<HostRef> _preloadedHosts = {};
  static final Map<String, String> _initialChoices = {};
  static final Map<String, String> _initialStartups = {};

  /// Resolves the engine to enter on launch from per-host startup and last-used prefs.
  static String? resolveInitialChoice({required String? startup, required String? lastUsed}) =>
      startup == dshStartupAgentId ? null : (startup ?? lastUsed);

  /// Preloads the startup host's startup/last-used preferences before `runApp()`
  /// so frame 1 enters the chosen engine directly without flashing DSH.
  static Future<void> preload({required HostRef defaultHost}) async {
    _preloadedHosts.clear();
    _initialChoices.clear();
    _initialStartups.clear();
    try {
      final prefs = await SharedPreferences.getInstance();
      final autoConnect = prefs.getBool(RemoteAutoConnectController.prefsKey) ?? true;
      final decoded = HostRef.decode(prefs.getString(ActiveHostController.prefsKey), defaultHost);
      final normalized = decoded.isLocal && defaultHost.isThisComputer ? defaultHost : decoded;
      final hosts = <HostRef>{defaultHost, if (autoConnect) normalized};
      for (final host in hosts) {
        _preloadedHosts.add(host);
        final startupKey = StartupAgentController.keyFor(host);
        final choiceKey = keyFor(host);
        final startup = prefs.getString(startupKey);
        final choice = prefs.getString(choiceKey);
        if (startup != null && startup.isNotEmpty) _initialStartups[startupKey] = startup;
        if (choice != null && choice.isNotEmpty) _initialChoices[choiceKey] = choice;
      }
    } catch (_) {}
  }

  @visibleForTesting
  static void resetPreload() {
    _preloadedHosts.clear();
    _initialChoices.clear();
    _initialStartups.clear();
  }

  final Set<String> _appliedStartupKeys = {};
  String _key = '';
  int _seq = 0;

  @override
  String? build() {
    final host = ref.watch(activeHostProvider);
    final key = keyFor(host);
    final startupKey = StartupAgentController.keyFor(host);
    _key = key;
    final applyStartup = _appliedStartupKeys.add(startupKey);
    if (_preloadedHosts.contains(host)) {
      final lastUsed = _initialChoices[key];
      final startup = applyStartup ? _initialStartups[startupKey] : null;
      final resolved = applyStartup ? resolveInitialChoice(startup: startup, lastUsed: lastUsed) : lastUsed;
      if (startup != null && resolved != lastUsed) {
        unawaited(_persistLastUsed(key, resolved));
      }
      return resolved;
    }
    unawaited(_load(key, startupKey, applyStartup, ++_seq));
    return null;
  }

  Future<void> _persistLastUsed(String key, String? backendId) async {
    if (backendId == null) {
      _initialChoices.remove(key);
    } else {
      _initialChoices[key] = backendId;
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      backendId == null ? await prefs.remove(key) : await prefs.setString(key, backendId);
    } catch (_) {}
  }

  Future<void> _load(String key, String startupKey, bool applyStartup, int seq) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final lastUsed = prefs.getString(key);
      final cleanLast = (lastUsed == null || lastUsed.isEmpty) ? null : lastUsed;
      final rawStartup = applyStartup ? prefs.getString(startupKey) : null;
      final cleanStartup = (rawStartup == null || rawStartup.isEmpty) ? null : rawStartup;
      final resolved = applyStartup
          ? resolveInitialChoice(startup: cleanStartup, lastUsed: cleanLast)
          : cleanLast;
      if (cleanStartup != null && resolved != cleanLast) {
        await _persistLastUsed(key, resolved);
      }
      if (ref.mounted && _key == key && _seq == seq) {
        state = resolved;
      }
    } catch (_) {}
  }

  Future<void> select(String? backendId) async {
    ++_seq;
    final key = _key;
    state = backendId;
    if (backendId == null) {
      _initialChoices.remove(key);
    } else {
      _initialChoices[key] = backendId;
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      backendId == null ? await prefs.remove(key) : await prefs.setString(key, backendId);
    } catch (_) {}
  }
}

final agentBackendChoiceProvider = NotifierProvider<AgentBackendChoiceController, String?>(
  AgentBackendChoiceController.new,
);

/// Bumped to look again past the Host's detection cache (after an install).
class AgentBackendsRefresh extends Notifier<int> {
  @override
  int build() => 0;

  void refresh() => state++;
}

final agentBackendsRefreshProvider = NotifierProvider<AgentBackendsRefresh, int>(AgentBackendsRefresh.new);

/// What the active Host has: null when it cannot run external agents (an
/// older bridge, a relay Host for now, not connected).
///
/// Backed by [agentBackendsScanProvider] for Stale-While-Revalidate instant
/// display and two-phase progressive per-backend probing.
final agentBackendsProvider = FutureProvider.autoDispose<AgentBackendsSnapshot?>((ref) {
  final connection = ref.watch(agentBackendsConnectionProvider);
  if (connection == null || !connection.client.canReachAgentBackends) return null;
  final controller = ref.read(agentBackendsScanProvider.notifier);
  controller.ensureActivated();
  final scan = ref.watch(agentBackendsScanProvider);
  if (!scan.supported) return null;
  if (scan.snapshot != null) return scan.snapshot;
  if (scan.error != null) {
    return Future<AgentBackendsSnapshot?>.error(scan.error!, scan.stackTrace ?? StackTrace.current);
  }
  return Completer<AgentBackendsSnapshot?>().future;
}, retry: (_, _) => null);

/// Whether the active Host offers native DSH web, without eagerly opening
/// [activeConnectionProvider] (`dsh web`) on `HostRef.thisComputer`.
final activeHostHasNativeDshProvider = Provider<bool>((ref) {
  final host = ref.watch(activeHostProvider);
  if (host.isThisComputer) {
    if (ref.exists(activeConnectionProvider)) {
      final connHasDsh = ref.watch(activeConnectionProvider.select((c) => c.value?.hasDsh));
      if (connHasDsh == true) return true;
    }
    return hostHasNativeDsh(connectionHasDsh: ref.watch(dshPresenceProvider).value?.installed);
  }
  return hostHasNativeDsh(
    connectionHasDsh: ref.watch(activeConnectionProvider.select((c) => c.value?.hasDsh)),
  );
});

/// The external backend the chat shows, when one is chosen (or automatically picked on any
/// host that has no native DSH, including the local AgentBox slim container) and the Host
/// either can run external agents or is still connecting.
final activeAgentBackendProvider = Provider<String?>((ref) {
  final choice = ref.watch(agentBackendChoiceProvider);
  final connection = ref.watch(agentBackendsConnectionProvider);
  if (choice != null) {
    if (connection == null) return choice;
    return connection.client.canReachAgentBackends ? choice : null;
  }
  final hasNativeDsh = ref.watch(activeHostHasNativeDshProvider);
  if (hasNativeDsh) return null;
  if (connection != null && !connection.client.canReachAgentBackends) return null;
  final backends = ref.watch(agentBackendsProvider.select((s) => s.value?.backends));
  if (backends != null) {
    final ready = backends.where((b) => b.installed && !b.signInMissing).firstOrNull;
    if (ready != null) return ready.id;
    final installed = backends.where((b) => b.installed).firstOrNull;
    if (installed != null) return installed.id;
  }
  return ref.watch(knownAgentsProvider).firstOrNull?.id;
});

/// The folder a new agent session starts in: the drawer's workspace, else the
/// Host's default (null: the Host's home).
final agentNewChatCwdProvider = Provider<String?>((ref) {
  final workspace = ref.watch(selectedWorkspaceProvider);
  if (workspace != null) return workspace.path;
  // On this computer the connection has no working directory; avoid triggering
  // ComputerLink.open() (and dsh web boot) from an external agent's empty state.
  if (ref.watch(activeHostProvider).isThisComputer) return null;
  final connection = ref.watch(activeConnectionProvider).value;
  if (connection?.isLocal == true) return localWorkspaceDir;
  return connection?.workingDirectory;
});

/// A saved conversation of an agent, as its session list names it.
typedef AgentConversation = ({String sessionId, String cwd, String title});

/// What [AgentChatScreen] draws: a snapshot of the session's transcript.
@immutable
class AgentChatView {
  AgentChatView({
    required this.backendId,
    AgentTranscript? transcript,
    this.revision = 0,
    this.pending,
    this.session,
    this.saved,
    this.pendingMode,
    this.capabilities = const AgentSessionCapabilities(),
    this.opening = false,
    this.waking = false,
    this.loading = false,
    this.stopping = false,
    this.connected = true,
    this.error,
    this.retryable = false,
    this.conversation = 0,
  }) : transcript = transcript ?? AgentTranscript(),
       items = (transcript ?? AgentTranscript()).items,
       turns = (transcript ?? AgentTranscript()).turns,
       approvals = (transcript ?? AgentTranscript()).approvals,
       questions = (transcript ?? AgentTranscript()).questions;

  final String backendId;

  /// The live transcript (lanes, tasks, compactions…); [revision] changes
  /// whenever it does.
  final AgentTranscript transcript;
  final int revision;
  final List<ChatItem> items;
  final List<TurnTrace> turns;
  final List<ApprovalRequest> approvals;
  final List<UserQuestionRequest> questions;

  /// The message sent but not yet recorded by the backend.
  final PendingPrompt? pending;
  final AgentLiveSession? session;

  /// The conversation on screen while its session is not attached: it is
  /// opening, or it does not run on the Host (what the phone kept of it
  /// shows: see [asleep]). Null with [session], and on a new chat.
  final AgentConversation? saved;

  /// Per-conversation permission mode chosen while [asleep], applied on resume.
  final String? pendingMode;
  final AgentSessionCapabilities capabilities;

  /// Starting the session (the agent process is launching), or attaching to it.
  final bool opening;

  /// [opening] a conversation that was asleep: its agent is being started
  /// again, for a message or because it was asked to.
  final bool waking;

  /// Nothing of the conversation is here yet: its log is on the way.
  final bool loading;
  final bool stopping;
  final bool connected;

  /// The last failure to show above the composer (cleared by the next action).
  final String? error;

  /// [error] is an open that can be tried again ([AgentChatController.retry]).
  final bool retryable;

  /// Changes when another conversation takes the screen; a new chat getting
  /// its session, or a saved one its live session, goes on being the same.
  final int conversation;

  bool get started => session != null;

  /// A conversation with no process on the Host: what the phone kept of it
  /// is on screen, and its agent starts again with the next message. Looking
  /// at a conversation never starts one.
  bool get asleep => session == null && saved != null && !opening;

  /// The conversation's id among the agent's sessions (null: a new chat).
  String? get sessionId => session?.sessionId ?? saved?.sessionId;

  /// As [AgentLiveSession.key], known before the session is attached.
  String? get conversationKey => session?.key ?? (saved == null ? null : '$backendId/${saved!.sessionId}');

  /// The folder the conversation runs in.
  String? get cwd {
    final cwd = transcript.cwd ?? session?.cwd ?? saved?.cwd;
    return cwd == null || cwd.isEmpty ? null : cwd;
  }

  /// This view with [capabilities] in place of the session's (the controls
  /// of a chat that has none yet: agentChatControlsProvider).
  AgentChatView withCapabilities(AgentSessionCapabilities capabilities) => AgentChatView(
    backendId: backendId,
    transcript: transcript,
    revision: revision,
    pending: pending,
    session: session,
    saved: saved,
    pendingMode: pendingMode,
    capabilities: capabilities,
    opening: opening,
    waking: waking,
    loading: loading,
    stopping: stopping,
    connected: connected,
    error: error,
    retryable: retryable,
    conversation: conversation,
  );
  bool get running => transcript.running;

  /// The session's own title; until its log says one, the list's.
  String? get title {
    final title = transcript.title;
    if (title != null && title.isNotEmpty) return title;
    return session?.title ?? saved?.title;
  }

  String? get model => transcript.model ?? capabilities.model;
  String? get mode => pendingMode ?? transcript.mode ?? capabilities.mode;
  String? get effort => transcript.effort ?? capabilities.effort;
  String? get contextWindow {
    final max = transcript.contextMax;
    if (max != null && capabilities.contextWindows.any((o) => o.id == '$max')) return '$max';
    return capabilities.contextWindow;
  }
  bool get isBypassMode => agentModeIsBypass(mode);
  bool get syntheticBypass => isBypassMode && (transcript.syntheticBypass || capabilities.syntheticBypass);

  /// True when the backend officially accepts mid-turn steering directly into
  /// the active turn (Claude, Codex, Antigravity official concurrent ACP prompt,
  /// MiniMax Code `mcode/session/steer`, Pi `_session/steering`).
  bool get nativeSteersWhileRunning => capabilities.steer || !backendId.startsWith('acp:');

  /// A message sent while a turn runs waits for it: in the agent's own queue,
  /// or in the Host's for an ACP agent (an older Host keeps none).
  bool get queuesWhileRunning => nativeSteersWhileRunning || capabilities.queues;

  /// True whenever mid-turn 「插话」 is available: native mid-turn steer when
  /// supported, otherwise non-intrusive Host priority interjection queue.
  bool get steersWhileRunning => nativeSteersWhileRunning || queuesWhileRunning;

  double? get contextFraction {
    final used = transcript.contextUsed;
    final max = transcript.contextMax;
    if (used == null || max == null || max <= 0) return null;
    return (used / max).clamp(0.0, 1.0);
  }
}

/// One external-agent conversation on the active Host. The session lives on
/// the Host: leaving the screen or losing the socket only detaches, and the
/// controller attaches again to read what happened meanwhile.
///
/// A conversation opens on screen at once, from what the phone kept of it
/// ([AgentTranscriptCache]); where it still runs on the Host, the Host's log
/// takes its place when it arrives. A later open, new chat or engine
/// supersedes one still on its way.
///
/// Looking never starts an agent: a conversation that does not run on the
/// Host stays asleep on screen ([AgentChatView.asleep]) and is resumed by
/// the next message ([wake]: or when asked), and only where the phone kept
/// nothing of it is it resumed to be read. Only [newChat] starts another
/// session. While the app is in the background an idle conversation is
/// detached, so the Host can count it idle and close it.
class AgentChatController extends Notifier<AgentChatView> {
  static String _keyPref(HostRef host, String backend) => 'agent_session.${host.kind.name}.${host.id}.$backend';

  /// The remembered conversations as last read or written (by [_keyPref]):
  /// going back to an engine shows its conversation without a wait.
  static final _recalled = <String, AgentConversation?>{};

  final _transcript = AgentTranscript();
  final _toasts = StreamController<String>.broadcast();
  /// Coalescing window for pure streaming deltas, matching [ChatController].
  static const _streamBatchWindow = Duration(milliseconds: 32);

  AgentChannel? _channel;
  StreamSubscription<AgentChannelPush>? _pushes;
  PendingPrompt? _pending;
  Timer? _retryTimer;
  Timer? _flushTimer;
  var _revision = 0;
  var _commandsRevision = 0;
  Completer<void>? _idle;

  /// The running turn as last seen: what 停止 names.
  AgentTurnTarget? _turn;
  late HostRef _host;
  late String _backend;
  late AgentTranscriptCache _cache;

  /// The log [_transcript] was made of, and the conversation it is of (as
  /// [AgentLiveSession.key]; null: a new chat).
  List<AgentEvent> _events = [];
  String? _key;

  /// [_events] has grown since the cache took it; its length when the deltas
  /// it no longer needs were last dropped.
  var _unsaved = false;
  var _settledAt = 0;

  /// [_transcript] says something its log does not (a status set here).
  var _touched = false;

  /// The open in charge of the screen: a later one makes the answer to an
  /// earlier one stale.
  var _generation = 0;
  var _conversation = 0;
  var _reattaching = false;
  Future<bool>? _attaching;

  /// Detached while the app is away ([_park]); attached again on the way back.
  var _parked = false;
  Timer? _parkTimer;

  /// Grace period before backgrounding detaches an idle live session, so quick
  /// app switches, notification checks, or file pickers keep the session warm.
  @visibleForTesting
  static Duration parkGraceDelay = const Duration(minutes: 5);

  /// Suppresses automatic re-wake after the user or Host explicitly ended the
  /// session, until the user manually wakes, sends, switches chats, or starts a new chat.
  var _suppressAutoWake = false;

  /// Ensures automatic wake runs at most once per fresh/unattached generation
  /// unless workspace or user action resets it.
  var _autoWakeAttempted = false;

  /// In-flight wake/pre-warm future so concurrent taps or immediate `send()`
  /// coalesce onto the same session open instead of spawning duplicate processes.
  Future<bool>? _wakingFuture;
  var _wakingGeneration = -1;
  var _activeWakeSilent = false;

  /// Session key of a 0-message pre-warmed blank session so switching away or
  /// disposing cleanly retires it instead of burning a `maxLive` slot.
  String? _prewarmedKey;

  /// What 重试 does.
  Future<void> Function()? _again;

  /// Per-conversation mode override picked while asleep; cleared on adopt or chat switch.
  String? _pendingMode;

  /// Transient lines (a retry, a reconnect) for a snack bar.
  Stream<String> get toasts => _toasts.stream;

  String get _hostKey => '${_host.kind.name}.${_host.id}';

  bool get _hasConversationContent =>
      _events.any((e) => e['type'] == 'user.message' || e['type'] == 'assistant.message') || _pending != null;

  @override
  AgentChatView build() {
    final backend = ref.watch(activeAgentBackendProvider);
    final connection = ref.watch(agentBackendsConnectionProvider);
    _host = ref.watch(activeHostProvider);
    _backend = backend ?? '';
    _cache = ref.read(agentTranscriptCacheProvider);
    // The notifier outlives a rebuild: nothing of the last engine or Host stays.
    final generation = ++_generation;
    _conversation++;
    _parked = false;
    _cancelPark();
    _attaching = null;
    _suppressAutoWake = false;
    _autoWakeAttempted = false;
    _wakingFuture = null;
    _wakingGeneration = -1;
    _activeWakeSilent = false;
    _prewarmedKey = null;
    _blank();
    if (backend == null || connection == null) return _fresh();

    final channel = connection.client.openAgentChannel();
    _channel = channel;
    _pushes = channel.pushes.listen(_onPush);
    final lifecycle = AppLifecycleListener(
      onResume: _onAppResume,
      onRestart: _onAppResume,
      onShow: _cancelPark,
      onPause: _park,
      onStateChange: (lifecycleState) {
        if (lifecycleState == AppLifecycleState.resumed) _onAppResume();
      },
    );
    // If backend scan completes slightly after build() and reveals the active
    // backend is installed and signed in, trigger one-shot silent auto-wake.
    ref.listen<AsyncValue<AgentBackendsSnapshot?>>(agentBackendsProvider, (_, next) {
      final info = next.value?.backends.where((b) => b.id == _backend).firstOrNull;
      if (info != null && _isBackendAutoWakeReady(info) && state.session == null && !state.opening) {
        unawaited(_maybeAutoWake(channel, _generation));
      }
    });
    // If the user switches workspace on a pre-warmed blank new chat (0 messages),
    // retire the stale-cwd empty session and re-warm in the newly chosen folder.
    ref.listen<String?>(agentNewChatCwdProvider, (previous, next) {
      final session = state.session;
      if (session == null || next == null || next.isEmpty || next == session.cwd) return;
      if (_hasConversationContent || state.running || state.saved != null) return;
      final oldKey = session.key;
      final nextGen = ++_generation;
      _suppressAutoWake = false;
      _autoWakeAttempted = true;
      _prewarmedKey = null;
      _blank();
      state = _fresh(connected: state.connected, opening: true);
      unawaited(
        _trackWake(nextGen, true, () async {
          await channel.close(oldKey).catchError((_) {});
          if (!ref.mounted || nextGen != _generation || !identical(channel, _channel)) return false;
          return _runWake(channel, nextGen);
        }),
      );
    });
    ref.onDispose(() {
      lifecycle.dispose();
      _cancelPark();
      _retryTimer?.cancel();
      _cancelFlush();
      _save();
      unawaited(_cache.flush());
      unawaited(_pushes?.cancel());
      final unusedPrewarm = _prewarmedKey;
      _prewarmedKey = null;
      if (unusedPrewarm != null) {
        unawaited(
          channel
              .close(unusedPrewarm)
              .catchError((_) {})
              .timeout(const Duration(seconds: 2), onTimeout: () {})
              .whenComplete(() => channel.dispose()),
        );
      } else {
        unawaited(channel.dispose());
      }
      if (identical(_channel, channel)) _channel = null;
    });
    final name = _keyPref(_host, backend);
    final known = _recalled.containsKey(name);
    final saved = _recalled[name];
    if (known && saved == null) {
      unawaited(Future.microtask(() => _maybeAutoWake(channel, generation)));
      return _fresh();
    }
    unawaited(Future.microtask(() => _restore(channel, generation)));
    // Remembered and known already: there in the first frame. Not read yet:
    // nothing shows for the moment that takes, rather than a new chat.
    return saved == null ? _fresh(loading: true) : _shown(saved);
  }

  void _cancelPark() {
    _parkTimer?.cancel();
    _parkTimer = null;
  }

  void _onAppResume() {
    _cancelPark();
    unawaited(_reattach());
  }

  /// Nothing of a conversation in hand.
  void _blank() {
    _cancelPark();
    _cancelFlush();
    _transcript.reset(const []);
    _events = [];
    _key = null;
    _unsaved = false;
    _settledAt = 0;
    _touched = false;
    _pending = null;
    _turn = null;
    _again = null;
    _pendingMode = null;
    _commandsRevision = 0;
  }

  /// A new chat.
  AgentChatView _fresh({bool loading = false, bool connected = true, bool opening = false, String? error}) =>
      AgentChatView(
        backendId: _backend,
        transcript: _transcript,
        revision: ++_revision,
        loading: loading,
        opening: opening,
        waking: opening,
        connected: connected,
        error: error,
        conversation: _conversation,
      );

  /// [saved] takes the screen, with what memory kept of it, while the Host is
  /// asked for its session ([_open]).
  AgentChatView _shown(AgentConversation saved, {bool connected = true}) {
    _blank();
    final key = _key = '$_backend/${saved.sessionId}';
    final kept = _cache.peek(_hostKey, key);
    if (kept != null && kept.isNotEmpty) _take(kept);
    return AgentChatView(
      backendId: _backend,
      transcript: _transcript,
      revision: ++_revision,
      saved: saved,
      opening: true,
      loading: _events.isEmpty,
      connected: connected,
      conversation: _conversation,
    );
  }

  void _take(List<AgentEvent> events) {
    _transcript.reset(events);
    _events = events;
    _settledAt = events.length;
    _touched = false;
    _commandsRevision = _transcript.commandsRevision;
    // Kept, not attached: whatever it was doing when it was kept, it shows at rest.
    _rest();
  }

  /// What the disk kept of the conversation on its way, unless the Host has
  /// answered first.
  Future<void> _fill(int generation) async {
    final key = _key;
    if (key == null || _events.isNotEmpty) return;
    final kept = await _cache.read(_hostKey, key);
    if (!ref.mounted || generation != _generation || key != _key) return;
    if (kept == null || kept.isEmpty || _events.isNotEmpty || state.session != null) return;
    _take(kept);
    state = _view(opening: state.opening, waking: state.waking, error: state.error, retryable: state.retryable);
  }

  static bool _isBackendAutoWakeReady(AgentBackendInfo info) =>
      info.installed && !info.signInMissing && !info.isBroken && !info.isChecking && !info.isNotInstalled;

  /// Whether automatic silent wake should proceed for the current backend.
  /// Returns false if detection explicitly reports missing install / sign-in /
  /// broken CLI, or is mid-check (a listener retries once detection settles).
  bool _canAutoWakeBackend() {
    final snapshot = ref.read(agentBackendsProvider);
    if (snapshot.hasError) return false;
    final backends = snapshot.value?.backends;
    if (backends == null) {
      // If a scan explicitly determined this host does not support agents, skip;
      // otherwise allow silent wake (e.g. cold boot before scan cache or tests).
      return !snapshot.hasValue;
    }
    final info = backends.where((b) => b.id == _backend).firstOrNull;
    if (info == null) return true;
    return _isBackendAutoWakeReady(info);
  }

  /// Automatically wakes/pre-warms ONLY the currently active Agent when the
  /// user's auto-wake preference is enabled and the session was not manually ended.
  Future<void> _maybeAutoWake(AgentChannel channel, int generation) async {
    if (!ref.mounted || generation != _generation || !identical(channel, _channel)) return;
    if (_suppressAutoWake || _autoWakeAttempted || state.session != null || state.opening || !state.connected) return;
    if (!await readAgentAutoWake()) return;
    if (!ref.mounted || generation != _generation || !identical(channel, _channel)) return;
    if (_suppressAutoWake || _autoWakeAttempted || state.session != null || state.opening || !state.connected) return;
    if (!_canAutoWakeBackend()) return;
    _autoWakeAttempted = true;
    await wake(silent: true);
  }

  /// Tracks an in-flight wake/resume operation so concurrent `wake()` taps or
  /// an immediate `send()` coalesce cleanly onto the same Host session open.
  Future<bool> _trackWake(int generation, bool silent, Future<bool> Function() run) async {
    _wakingGeneration = generation;
    _activeWakeSilent = silent;
    final future = run();
    _wakingFuture = future;
    try {
      return await future;
    } finally {
      if (identical(_wakingFuture, future)) {
        _wakingFuture = null;
        _wakingGeneration = -1;
        _activeWakeSilent = false;
      }
    }
  }

  /// The conversation this engine was last on, back on screen: attached where
  /// it still runs, automatically woken when [agentAutoWakeProvider] is enabled,
  /// else asleep.
  Future<void> _restore(AgentChannel channel, int generation) async {
    final backend = _backend;
    final name = _keyPref(_host, backend);
    if (!_recalled.containsKey(name)) {
      try {
        final stored = (await SharedPreferences.getInstance()).getString(name);
        _recalled.putIfAbsent(name, () => _decode(stored, backend));
      } catch (_) {
        // No preferences here, or an unreadable value: nothing is remembered.
      }
    }
    if (!ref.mounted || generation != _generation || !identical(channel, _channel)) return;
    final saved = _recalled[name];
    final autoWake = !_suppressAutoWake && await readAgentAutoWake();
    if (!ref.mounted || generation != _generation || !identical(channel, _channel)) return;
    if (saved == null) {
      if (state.loading) state = _view();
      if (autoWake) await _maybeAutoWake(channel, generation);
      return;
    }
    if (state.saved != saved) state = _shown(saved);
    final shouldWake = autoWake && _canAutoWakeBackend();
    if (shouldWake) _autoWakeAttempted = true;
    // Asleep with nothing kept to show is a new chat: it is in the list still.
    final ok = shouldWake
        ? await _trackWake(
            generation,
            true,
            () => _open(saved, generation, wake: _Wake.always, quiet: true, isSilent: () => _activeWakeSilent),
          )
        : await _open(saved, generation, wake: _Wake.never, quiet: true);
    if (!ref.mounted || generation != _generation || !identical(channel, _channel)) return;
    // If the remembered session had no kept history and was reset to a fresh chat,
    // pre-warm the new chat cleanly when auto-wake is enabled.
    if (ok && state.session == null && state.saved == null && autoWake) {
      _autoWakeAttempted = false;
      await _maybeAutoWake(channel, generation);
    }
  }

  static AgentConversation? _decode(String? stored, String backend) {
    if (stored == null || stored.isEmpty) return null;
    if (!stored.startsWith('{')) {
      // From before the folder and title were kept beside it: the session's key.
      final prefix = '$backend/';
      return stored.startsWith(prefix) ? (sessionId: stored.substring(prefix.length), cwd: '', title: '') : null;
    }
    final map = jsonDecode(stored) as Map;
    final id = map['sessionId'];
    if (id is! String || id.isEmpty) return null;
    return (sessionId: id, cwd: map['cwd'] as String? ?? '', title: map['title'] as String? ?? '');
  }

  Future<void> _remember(AgentConversation? saved) async {
    final name = _keyPref(_host, _backend);
    if (_recalled.containsKey(name) && _recalled[name] == saved) return;
    _recalled[name] = saved;
    try {
      final prefs = await SharedPreferences.getInstance();
      saved == null
          ? await prefs.remove(name)
          : await prefs.setString(
              name,
              jsonEncode({'sessionId': saved.sessionId, 'cwd': saved.cwd, 'title': saved.title}),
            );
    } catch (_) {}
  }

  /// [session] as its list would name it, to open it again.
  AgentConversation _conversationOf(AgentLiveSession session) {
    final known = _recalled[_keyPref(_host, _backend)];
    final same = known != null && known.sessionId == session.sessionId;
    final title = _transcript.title;
    return (
      sessionId: session.sessionId,
      // The folder it was opened from: where the agent keeps it.
      cwd: same && known.cwd.isNotEmpty ? known.cwd : session.cwd,
      title: title != null && title.isNotEmpty ? title : session.title ?? (same ? known.title : ''),
    );
  }

  /// [saved]'s session where it runs on the Host; null where it does not (the
  /// ordinary answer for a conversation left a while ago).
  Future<AgentAttachment?> _attach(AgentChannel channel, AgentConversation saved) async {
    try {
      return await channel.attach('$_backend/${saved.sessionId}');
    } on DshRemoteException catch (error) {
      if (!_notLive(error)) rethrow;
      return null;
    }
  }

  /// [saved]'s recent history without starting its agent; null where the
  /// Host has none to give (an agent that keeps no readable history, an older
  /// Host, a file it cannot read), and the conversation is resumed instead.
  Future<AgentSessionPreview?> _preview(AgentChannel channel, AgentConversation saved) async {
    try {
      return await channel.preview(_backend, saved.sessionId, cwd: saved.cwd.isEmpty ? null : saved.cwd);
    } catch (_) {
      return null;
    }
  }

  /// Starts [saved]'s agent again on the Host, with its history.
  Future<AgentAttachment> _resume(AgentChannel channel, AgentConversation saved, {String? mode}) =>
      channel.resume(_backend, saved.sessionId, cwd: saved.cwd.isEmpty ? null : saved.cwd, lang: _lang, mode: mode);

  /// Settles [saved] on screen: attached where it runs on the Host; where it
  /// does not, asleep with what the phone kept of it, or resumed as [wake]
  /// says. False when that failed: the screen says why, unless another
  /// conversation has taken it meanwhile. [quiet]: with nothing to show (not
  /// running and nothing kept, or gone from the Host) it is a new chat
  /// without a word.
  Future<bool> _open(
    AgentConversation saved,
    int generation, {
    required _Wake wake,
    bool quiet = false,
    bool silentFailure = false,
    bool Function()? isSilent,
  }) async {
    final channel = _channel;
    if (channel == null) return false;
    // What the disk kept of it says whether its history has to be fetched.
    final filling = _fill(generation);
    try {
      var attachment = await _attach(channel, saved);
      if (attachment == null) {
        await filling;
        if (!ref.mounted || !identical(channel, _channel) || generation != _generation) return false;
        if (wake == _Wake.never || (wake == _Wake.unlessKept && _events.isNotEmpty)) {
          if (_events.isEmpty && quiet) {
            _conversation++;
            _blank();
            state = _fresh();
            unawaited(_remember(null));
          } else {
            _sleep(saved);
          }
          return true;
        }
        if (wake == _Wake.unlessKept) {
          // Nothing kept of it: the Host reads its history off the disk, and
          // its agent stays asleep until there is something to tell it.
          final preview = await _preview(channel, saved);
          if (!ref.mounted || !identical(channel, _channel) || generation != _generation) return false;
          if (preview != null && preview.events.isNotEmpty) {
            _take(List.of(preview.events));
            _unsaved = true;
            _sleep(saved);
            _save();
            return true;
          }
        }
        if (!state.waking) state = _view(opening: true, waking: true, loading: _events.isEmpty);
        attachment = await _resume(channel, saved, mode: _pendingMode);
      }
      if (!ref.mounted || !identical(channel, _channel)) return false;
      // An older open of the conversation the screen still waits for will do.
      if (generation != _generation && !(state.session == null && state.saved?.sessionId == saved.sessionId)) {
        _letGo(channel, attachment);
        return false;
      }
      final pendingMode = _pendingMode;
      _adopt(attachment);
      if (pendingMode != null && state.mode != pendingMode) await setMode(pendingMode);
      return true;
    } catch (error) {
      if (!ref.mounted || !identical(channel, _channel) || generation != _generation) return false;
      _openFailed(saved, error, wake: wake, quiet: quiet, silentFailure: isSilent?.call() ?? silentFailure);
      return false;
    }
  }

  /// [saved] does not run on the Host: it stays on screen as the phone has it.
  void _sleep(AgentConversation saved) {
    _rest();
    _again = null;
    state = _view(session: null, saved: saved, connected: true);
  }

  /// Wakes the active Agent on the Host without sending any message or spending
  /// tokens: resumes an asleep historical conversation (`saved != null`) or
  /// pre-warms a brand-new session (`saved == null && session == null`).
  ///
  /// When [silent] is true (background auto-wake), non-fatal failures quietly
  /// leave the conversation ready for manual wake or direct send without error
  /// banner spam.
  Future<bool> wake({bool silent = false}) async {
    final channel = _channel;
    if (channel == null) return false;
    if (state.session != null) return true;
    if (!silent) {
      _suppressAutoWake = false;
      _autoWakeAttempted = false;
    }
    if (_wakingFuture != null && _wakingGeneration == _generation) {
      if (!silent) _activeWakeSilent = false;
      return _wakingFuture!;
    }
    if (state.opening) return false;
    final generation = _generation;
    return _trackWake(generation, silent, () => _runWake(channel, generation));
  }

  Future<bool> _runWake(AgentChannel channel, int generation) async {
    if (!await _reattach()) {
      if (!_activeWakeSilent && ref.mounted && generation == _generation) {
        _again = () => wake();
        state = _view(connected: false, error: appL10n.agentBackendOffline, retryable: true);
      }
      return false;
    }
    if (!ref.mounted || !identical(channel, _channel) || generation != _generation) return false;
    if (state.session != null) return true;

    final saved = state.saved;
    if (saved != null) {
      state = _view(opening: true, waking: true, loading: _events.isEmpty);
      return _open(
        saved,
        generation,
        wake: _Wake.always,
        quiet: _activeWakeSilent,
        isSilent: () => _activeWakeSilent,
      );
    }

    // A concurrent send() is already driving session creation after waiting on _wakingFuture.
    if (_pending != null) return false;
    state = _view(opening: true, waking: true);
    try {
      await _create(channel, generation, remember: false);
      return ref.mounted && generation == _generation && state.session != null;
    } on _Superseded {
      return false;
    } catch (error) {
      if (!ref.mounted || !identical(channel, _channel) || generation != _generation) return false;
      if (_activeWakeSilent) {
        state = _view(session: null, saved: null, connected: _problemOf(error) != _Problem.offline);
        return false;
      }
      _again = () => wake();
      state = _view(
        session: null,
        saved: null,
        connected: _problemOf(error) != _Problem.offline,
        error: _describe(error),
        retryable: true,
      );
      return false;
    }
  }

  /// An answer nobody waits for any more: its attachment goes back.
  void _letGo(AgentChannel channel, AgentAttachment attachment) {
    final key = attachment.session.key;
    if (key != state.conversationKey) unawaited(channel.detach(key).catchError((_) {}));
  }

  void _openFailed(
    AgentConversation saved,
    Object error, {
    required _Wake wake,
    required bool quiet,
    bool silentFailure = false,
  }) {
    // What shows of it is no longer moving.
    _rest();
    switch (_problemOf(error)) {
      case final problem && (_Problem.offline || _Problem.timeout):
        // Still wanted: it stays remembered and is tried again.
        if (silentFailure && problem == _Problem.timeout) {
          _sleep(saved);
          return;
        }
        _again = () => _open(saved, _generation, wake: wake);
        final late = problem == _Problem.timeout;
        state = _view(
          session: null,
          saved: saved,
          connected: false,
          error: late ? appL10n.agentOpenTimeout : null,
          retryable: late,
        );
        if (!_reattaching) _retry(const Duration(seconds: 2));
      case _Problem.gone:
        unawaited(_remember(null));
        _cache.drop(_hostKey, '$_backend/${saved.sessionId}');
        if (_events.isEmpty) {
          _conversation++;
          _blank();
          state = _fresh(error: quiet ? null : appL10n.agentOpenGone);
        } else {
          // Still there to read; a new chat is the way on.
          state = _view(session: null, saved: saved, connected: true, error: quiet ? null : appL10n.agentOpenGone);
        }
      default:
        if (silentFailure) {
          _sleep(saved);
          return;
        }
        _again = () => _open(saved, _generation, wake: wake);
        state = _view(session: null, saved: saved, connected: true, error: _describe(error), retryable: true);
    }
  }

  /// The banner's 重试: the open that failed, again.
  Future<void> retry() async {
    final again = _again;
    if (again == null) return;
    state = _view(opening: true, loading: true);
    await again();
  }

  /// The app goes to the background: what is on screen is kept at once, and an
  /// idle session waits [parkGraceDelay] before detaching so brief app switches,
  /// notification checks, or file pickers never prematurely trigger Host idle close.
  void _park() {
    if (!ref.mounted) return;
    _save();
    unawaited(_cache.flush());
    final session = state.session;
    final channel = _channel;
    if (session == null || channel == null || _parked || !state.connected) return;
    if (_transcript.running || _pending != null || state.approvals.isNotEmpty || state.questions.isNotEmpty) return;
    if (parkGraceDelay <= Duration.zero) {
      _completePark(session.key, channel);
      return;
    }
    _parkTimer ??= Timer(parkGraceDelay, () {
      _parkTimer = null;
      _completePark(session.key, channel);
    });
  }

  void _completePark(String key, AgentChannel channel) {
    if (!ref.mounted || !identical(channel, _channel) || _parked) return;
    final session = state.session;
    if (session == null || session.key != key) return;
    if (_transcript.running || _pending != null || state.approvals.isNotEmpty || state.questions.isNotEmpty) return;
    _parked = true;
    _retryTimer?.cancel();
    if (state.connected) {
      unawaited(channel.detach(session.key).catchError((_) {}));
    }
  }

  void _adopt(AgentAttachment attachment, {bool remember = true}) {
    final session = attachment.session;
    _turn = session.turn;
    // The log already on screen (kept from last time) changes nothing there,
    // and is in the cache as it is.
    if (_touched || _key != session.key || !_sameLog(_events, attachment.events)) {
      _transcript.reset(attachment.events);
      _touched = false;
      _unsaved = true;
    }
    _events = List.of(attachment.events);
    _settledAt = _events.length;
    _key = session.key;
    _again = null;
    _pendingMode = null;
    _commandsRevision = _transcript.commandsRevision;
    if (attachment.capabilities.mode case final mode?) _transcript.mode = mode;
    _transcript.syntheticBypass = attachment.capabilities.syntheticBypass;
    _settlePending();
    state = _view(session: session, saved: null, capabilities: attachment.capabilities, connected: true);
    if (remember || _hasConversationContent) {
      _prewarmedKey = null;
      unawaited(_remember(_conversationOf(session)));
    } else {
      _prewarmedKey = session.key;
    }
    _save();
    // The agent's settings page offers what its sessions offer.
    unawaited(ref.read(agentChatDefaultsProvider(_backend).notifier).learn(attachment.capabilities));
  }

  /// Whether [a] and [b] are one log: as long, and alike at both ends.
  static bool _sameLog(List<AgentEvent> a, List<AgentEvent> b) {
    if (a.length != b.length || a.isEmpty) return false;
    for (var i = a.length - 1; i >= 0 && i >= a.length - 16; i--) {
      if (jsonEncode(a[i]) != jsonEncode(b[i])) return false;
    }
    return jsonEncode(a.first) == jsonEncode(b.first);
  }

  /// Hands the conversation's log to the cache, without the deltas its
  /// settled messages no longer need.
  void _save() {
    final key = _key;
    if (key == null || !_unsaved || _events.isEmpty) return;
    _events = settleAgentEvents(_events);
    _settledAt = _events.length;
    _unsaved = false;
    _cache.write(_hostKey, key, _events);
  }

  /// A conversation shown without its session does not run.
  void _rest() {
    if (!_transcript.running) return;
    _transcript.status = 'idle';
    _touched = true;
  }

  /// The session is gone from the Host: the conversation stays, and explicit
  /// closes (`closed`) suppress auto-wake while involuntary closes (`idle`,
  /// `evicted`, `ended`) remain eligible for auto-wake on return.
  void _ended({String reason = 'closed'}) {
    final session = state.session;
    if (session == null) return;
    _cancelPark();
    if (reason == 'closed') _suppressAutoWake = true;
    _prewarmedKey = null;
    _transcript.status = 'disposed';
    _touched = true;
    _turn = null;
    final hasHistory = _events.isNotEmpty || _recalled[_keyPref(_host, _backend)]?.sessionId == session.sessionId;
    if (!hasHistory) {
      _blank();
      state = _fresh(connected: state.connected);
      return;
    }
    state = _view(session: null, saved: _conversationOf(session));
    _save();
  }

  /// A session for the conversation on screen, to send into: its own, woken
  /// where it sleeps (never a new one in its place), else a new chat's.
  Future<void> _session(AgentChannel channel, int generation) async {
    final saved = state.saved;
    if (saved == null) return _create(channel, generation);
    final attachment = await _attach(channel, saved) ?? await _resume(channel, saved, mode: _pendingMode);
    if (!ref.mounted || !identical(channel, _channel)) throw const _Superseded();
    if (generation != _generation) {
      _letGo(channel, attachment);
      throw const _Superseded();
    }
    final pendingMode = _pendingMode;
    _adopt(attachment);
    if (pendingMode != null && state.mode != pendingMode) await setMode(pendingMode);
  }

  /// Opens a new session, set up as the agent's settings choose for new chats.
  Future<void> _create(AgentChannel channel, int generation, {bool remember = true}) async {
    final defaults = await readAgentChatDefaults(_host, _backend);
    if (!ref.mounted || !identical(channel, _channel) || generation != _generation) throw const _Superseded();
    final attachment = await channel.create(_backend, cwd: _cwd(), lang: _lang, mode: defaults.mode);
    if (!ref.mounted || !identical(channel, _channel)) throw const _Superseded();
    if (generation != _generation) {
      // Nobody will ever talk to it: its process goes too.
      unawaited(channel.close(attachment.session.key).catchError((_) {}));
      throw const _Superseded();
    }
    _adopt(attachment, remember: remember);
    bool differs(List<AgentOption> options, String? current, String? pick) =>
        pick != null && pick != current && options.any((option) => option.id == pick);
    final caps = state.capabilities;
    final needMode =
        defaults.mode != null &&
        defaults.mode != state.mode &&
        (caps.modes.any((option) => option.id == defaults.mode) || agentModeIsBypass(defaults.mode));
    // Together: the first message waits for the slowest of them, not their sum.
    await Future.wait([
      () async {
        if (differs(caps.models, caps.model, defaults.model)) await setModel(defaults.model!);
        // After the model: its thinking levels and context window options are the ones that count.
        final now = state.capabilities;
        if (differs(now.efforts, now.effort, defaults.effort)) await setEffort(defaults.effort);
        final afterEffort = state.capabilities;
        if (differs(afterEffort.contextWindows, afterEffort.contextWindow, defaults.contextWindow)) {
          await setContextWindow(defaults.contextWindow!);
        }
      }(),
      if (needMode) setMode(defaults.mode!),
    ]);
  }

  void _retry(Duration delay) {
    _retryTimer?.cancel();
    _retryTimer = Timer(delay, () async {
      // Away: the way back attaches.
      if (!ref.mounted || state.connected || _parked) return;
      if (!await _reattach() && ref.mounted) _retry(delay < const Duration(seconds: 30) ? delay * 2 : delay);
    });
  }

  /// Whether the conversation is attached again where it runs (or there is
  /// none to attach): after the socket dropped, or the app was away. It is
  /// not woken for this: where it no longer runs, it sleeps.
  Future<bool> _reattach() => _attaching ??= _attachAgain().whenComplete(() => _attaching = null);

  Future<bool> _attachAgain() async {
    if ((state.connected && !_parked) || _channel == null) return true;
    _parked = false;
    final channel = _channel!;
    final generation = _generation;
    final autoWake = !_suppressAutoWake && await readAgentAutoWake();
    if (!ref.mounted || !identical(channel, _channel) || generation != _generation) return true;
    final session = state.session;
    final shown = session == null ? state.saved : _conversationOf(session);
    if (shown == null) {
      // A new chat holds nothing on the Host: reconnect cleanly and pre-warm
      // in the background if auto-wake is enabled.
      state = _view(opening: state.opening, connected: true);
      if (autoWake && state.session == null && !state.opening) {
        _autoWakeAttempted = false;
        unawaited(_maybeAutoWake(channel, generation));
      }
      return true;
    }
    final wasPrewarmedEmpty =
        session != null && !_hasConversationContent && _recalled[_keyPref(_host, _backend)]?.sessionId != session.sessionId;
    _reattaching = true;
    try {
      if (wasPrewarmedEmpty) {
        // Re-attach if still alive; if the Host reaped the idle empty pre-warmed
        // session while backgrounded, reset cleanly to a fresh chat & re-warm.
        final live = await _attach(channel, shown);
        if (!ref.mounted || !identical(channel, _channel) || generation != _generation) return true;
        if (live != null) {
          _adopt(live, remember: false);
          return true;
        }
        _blank();
        state = _fresh(connected: true);
        if (autoWake) {
          _autoWakeAttempted = false;
          unawaited(_maybeAutoWake(channel, generation));
        }
        return true;
      }
      final shouldWake = autoWake && _canAutoWakeBackend();
      if (await _open(shown, generation, wake: shouldWake ? _Wake.always : _Wake.never, silentFailure: shouldWake)) {
        return true;
      }
    } catch (error) {
      if (!ref.mounted || !identical(channel, _channel) || generation != _generation) return true;
      if (_problemOf(error) == _Problem.offline || _problemOf(error) == _Problem.timeout) {
        state = _view(session: null, saved: wasPrewarmedEmpty ? null : shown, connected: false);
      }
    } finally {
      _reattaching = false;
    }
    if (!ref.mounted) return true;
    // An answer from the Host, even a refusal, is not a lost connection; a
    // lost one is tried again, whoever asked.
    if (!state.connected && !(_retryTimer?.isActive ?? false)) _retry(const Duration(seconds: 2));
    return state.connected;
  }

  void _cancelFlush() {
    _flushTimer?.cancel();
    _flushTimer = null;
  }

  void _scheduleFlush() {
    _flushTimer ??= Timer(_streamBatchWindow, () {
      _flushTimer = null;
      if (ref.mounted) state = _view(stopping: state.stopping && _transcript.running);
    });
  }

  static bool _isStreamDelta(AgentEvent event) => switch (event['type']) {
    'assistant.delta' || 'tool.output' || 'task.output' => true,
    _ => false,
  };

  void _onPush(AgentChannelPush push) {
    switch (push) {
      case AgentEventsPush(:final key, :final events, :final turn, :final reset) when key == state.session?.key:
        _turn = turn;
        if (reset) {
          _transcript.reset(events);
          _events = List.of(events);
          _settledAt = _events.length;
        } else {
          _transcript.apply(events);
          _events.addAll(events);
        }
        _unsaved = true;
        final hadPending = _pending != null;
        _settlePending();
        final pendingSettled = hadPending && _pending == null;
        var hasToast = false;
        for (final toast in _transcript.takeToasts()) {
          hasToast = true;
          _toasts.add(toast.text);
        }
        final commandsChanged = _transcript.commandsRevision != _commandsRevision;
        final stopping = state.stopping && _transcript.running;
        // Coalesce bursty streaming deltas so fast output does not rebuild the
        // transcript on every socket frame; flush immediately for structural or
        // terminal events.
        final pureDelta =
            !reset &&
            events.isNotEmpty &&
            events.every(_isStreamDelta) &&
            _transcript.running &&
            !pendingSettled &&
            !hasToast &&
            !commandsChanged &&
            stopping == state.stopping &&
            state.error == null &&
            !state.opening &&
            !state.loading &&
            !state.waking;
        if (pureDelta) {
          _scheduleFlush();
        } else {
          state = _view(stopping: stopping);
        }
        if (!_transcript.running) {
          // A turn ended, or a fact arrived between turns (the title): kept.
          _save();
          unawaited(_remember(_conversationOf(state.session!)));
          if (_idle != null && !_idle!.isCompleted) _idle!.complete();
        } else if (_events.length - _settledAt > 4096) {
          _events = settleAgentEvents(_events);
          _settledAt = _events.length;
        }
        if (commandsChanged) {
          _commandsRevision = _transcript.commandsRevision;
          unawaited(_refreshCommands());
        }
      case AgentClosedPush(:final key, :final reason) when key == state.session?.key:
        _ended(reason: reason);
      case AgentChannelDown():
        state = _view(opening: state.opening, loading: state.loading, connected: false);
        _retry(const Duration(seconds: 2));
      default:
        break;
    }
  }

  void _settlePending() {
    final pending = _pending;
    if (pending != null && _transcript.recorded(pending.requestId)) _pending = null;
  }

  AgentChatView _view({
    Object? session = _same,
    Object? saved = _same,
    AgentSessionCapabilities? capabilities,
    bool? connected,
    bool? opening,
    bool waking = false,
    bool? loading,
    bool? stopping,
    String? error,
    bool retryable = false,
  }) {
    _cancelFlush();
    return AgentChatView(
      backendId: _backend,
      transcript: _transcript,
      revision: ++_revision,
      pending: _pending,
      session: identical(session, _same) ? state.session : session as AgentLiveSession?,
      saved: identical(saved, _same) ? state.saved : saved as AgentConversation?,
      pendingMode: _pendingMode,
      capabilities: capabilities ?? state.capabilities,
      opening: opening ?? false,
      waking: waking && (opening ?? false),
      loading: (loading ?? false) && _events.isEmpty,
      stopping: stopping ?? false,
      connected: connected ?? state.connected,
      error: error,
      retryable: retryable && error != null,
      conversation: _conversation,
    );
  }

  String? _cwd() => ref.read(agentNewChatCwdProvider);

  /// Sends [text] with [images] (fitted to what the session takes, see
  /// [fitAgentImages]). While a turn runs it waits for that turn ([steer]:
  /// told at its next step instead). False only when it surely did not go
  /// out: the composer takes it back, as DSH's does.
  /// [images]: the composer's tray, pictures and files alike.
  Future<bool> send(String text, {bool steer = false, List<DraftAttachment> images = const []}) async {
    final channel = _channel;
    final trimmed = text.trim();
    if (channel == null || (trimmed.isEmpty && images.isEmpty) || _pending != null) return false;
    if (images.isEmpty && trimmed == '/login' && await _login(channel)) return true;
    final running = state.running;
    if (running && !state.queuesWhileRunning) {
      state = _view(error: appL10n.agentBackendBusy);
      return false;
    }
    final generation = _generation;
    _suppressAutoWake = false;
    if (!await _reattach()) {
      if (ref.mounted && generation == _generation) state = _view(error: appL10n.agentBackendOffline);
      return false;
    }
    if (!ref.mounted || generation != _generation) return false;
    final id = 'm${DateTime.now().microsecondsSinceEpoch.toRadixString(36)}${Random().nextInt(1 << 20)}';
    _pending = PendingPrompt(
      requestId: id,
      text: trimmed,
      time: DateTime.now(),
      mode: running ? (steer && state.steersWhileRunning ? SendMode.steer : SendMode.queue) : SendMode.now,
      attachments: images,
    );
    state = _view(opening: state.session == null, waking: state.saved != null);
    var submitted = false;
    try {
      // Coalesce onto any in-flight background wake for this conversation so
      // sending immediately while waking never spawns a duplicate Agent process.
      if (state.session == null && _wakingFuture != null && _wakingGeneration == generation) {
        await _wakingFuture;
        if (!ref.mounted || generation != _generation) return false;
      }
      // An asleep conversation wakes first: the message goes into its own session.
      if (state.session == null) await _session(channel, generation);
      final key = state.session!.key;
      final shots = [
        for (final draft in images)
          if (draft.isImage) draft,
      ];
      final pictures = shots.isEmpty ? const <AgentInputImage>[] : await _fit(shots);
      // Files go into the session's folder on the Host; the message names them.
      final files = [
        for (final draft in images)
          if (!draft.isImage) await channel.putFile(key, draft.name, draft.bytes),
      ];
      Future<AgentSubmitReceipt> submit(String key) => channel.submit(
        key,
        withUploadedFiles(trimmed, files),
        clientMessageId: id,
        // 运行中允许全部 Agent 走「插话」(`steer`)：原生支持者直达官方 steer RPC，
        // 标准 ACP（如 Antigravity / DSH）则无侵入进入 Host 优先插队队列。
        placement: running
            ? (steer && state.steersWhileRunning ? 'steer' : 'followup')
            : (!state.nativeSteersWhileRunning && state.capabilities.queues ? 'followup' : 'turn'),
        images: pictures,
      );
      AgentSubmitReceipt receipt;
      try {
        submitted = true;
        receipt = await submit(key);
      } on DshRemoteException catch (error) {
        if (!_notLive(error)) rethrow;
        // The Host closed it meanwhile (to make room): it never got the
        // message. Woken, then sent.
        submitted = false;
        if (!ref.mounted || generation != _generation) return false;
        _ended(reason: 'not-live');
        state = _view(opening: true, waking: true);
        await _session(channel, generation);
        submitted = true;
        receipt = await submit(state.session!.key);
      }
      if (!receipt.accepted) {
        _pending = null;
        state = _view(error: receipt.reason ?? appL10n.agentBackendBusy);
        return false;
      }
      // Persist the conversation as soon as the first real message is accepted
      // (a pre-warmed blank session intentionally waits until now to remember).
      _prewarmedKey = null;
      if (state.session case final liveSession?) {
        unawaited(_remember(_conversationOf(liveSession)));
      }
      if (running) {
        // A queued message shows in the backend's own queue from here.
        _pending = null;
        state = _view();
      }
      return true;
    } on _Superseded {
      // Another conversation has the screen: this message was not for it.
      return false;
    } on AgentImageProblem catch (problem) {
      _pending = null;
      state = _view(error: problem.message);
      return false;
    } catch (error) {
      // An unknown outcome stays unknown: the bubble goes, nothing is resent
      // (true: it may have gone). Failing before that, the draft comes back.
      if (!ref.mounted || generation != _generation) return submitted;
      _pending = null;
      if (_notLive(error)) _ended(reason: 'not-live');
      if (state.session == null) _rest();
      final unsure =
          submitted &&
          switch (_problemOf(error)) {
            _Problem.unsure || _Problem.timeout || _Problem.offline => true,
            _ => false,
          };
      state = _view(error: unsure ? appL10n.agentSubmitUnsure : _describe(error));
      return submitted;
    }
  }

  /// [images] as the open session takes them.
  Future<List<AgentInputImage>> _fit(List<DraftAttachment> images) async {
    final limits = state.capabilities.imageLimits;
    if (limits == null) throw AgentImageProblem(appL10n.agentImagesUnsupported(_label));
    return fitAgentImages(images, limits);
  }

  /// The agent's name, as the Host lists it.
  String get _label =>
      ref.read(agentBackendsProvider).value?.backends.where((b) => b.id == _backend).firstOrNull?.label ?? _backend;

  /// `/login` runs the backend's own sign-in (its steps arrive as a card)
  /// instead of going to the model; false when the backend has none.
  Future<bool> _login(AgentChannel channel) async {
    try {
      if (state.session == null) {
        if (!await _reattach()) return false;
        state = _view(opening: true, waking: state.saved != null);
        await _session(channel, _generation);
      }
      if (!state.capabilities.login) return false;
      unawaited(
        channel.login(state.session!.key).catchError((Object error) {
          if (ref.mounted) state = _view(error: _describe(error));
        }),
      );
    } on _Superseded {
      return true;
    } catch (error) {
      if (ref.mounted) state = _view(error: _describe(error));
    }
    return true;
  }

  Future<void> stop() async {
    final key = state.session?.key;
    if (key == null) return;
    state = _view(stopping: true);
    await _guard(() => _channel!.cancel(key, turn: _turn));
  }

  /// Removes an unsent queued or interjected message before it dispatches.
  Future<bool> cancelQueued(String clientMessageId) async {
    final key = state.session?.key;
    final channel = _channel;
    if (key == null || channel == null) return false;
    try {
      return await channel.dequeue(key, clientMessageId);
    } catch (_) {
      return false;
    }
  }

  /// Stops the running turn, then starts a new one with [text] once it has
  /// ended (or after a few seconds, whatever the agent says).
  Future<bool> interruptAndSend(String text, {List<DraftAttachment> images = const []}) async {
    if (state.running) {
      final ended = Completer<void>();
      _idle = ended;
      await stop();
      await ended.future.timeout(const Duration(seconds: 8), onTimeout: () {});
      if (identical(_idle, ended)) _idle = null;
    }
    return send(text, images: images);
  }

  /// The banner's ×.
  void dismissError() {
    if (state.error != null) state = _view(opening: state.opening, loading: state.loading, stopping: state.stopping);
  }

  /// DSH's approval card answered: the backend's own option of that kind.
  Future<void> respond(ApprovalRequest request, ApprovalDecision decision, {String? message}) async {
    final kind = switch (decision) {
      ApprovalDecision.allowOnce => 'allow-once',
      _ => 'reject',
    };
    await _respond(request, kind, message: message);
  }

  Future<void> allowAlways(ApprovalRequest request, {String? optionId}) =>
      _respond(request, 'allow-always', optionId: optionId);

  /// Switches this conversation into its backend's bypass mode so subsequent
  /// tool calls run without prompting, settling [request] immediately (with an
  /// `allow-once` fallback for older Hosts). Returns null on success, or an
  /// error message if switching failed.
  Future<String?> allowForSession(ApprovalRequest request) async {
    final key = state.session?.key;
    final channel = _channel;
    if (key == null || channel == null) return null;
    final bypassMode = agentBypassModeFor(state.backendId, state.capabilities.modes);
    final error = await setMode(bypassMode);
    if (error != null) return error;
    if (!ref.mounted || state.session?.key != key) return null;
    // Updated Hosts settle parked permissions inside `setMode`; older Hosts do not.
    if (state.approvals.any((a) => a.eventId == request.eventId)) {
      final option = request.agentOptions.where((o) => o.kind == 'allow-once').firstOrNull;
      await _guard(() => channel.respondPermission(key, request.eventId, 'allow-once', optionId: option?.id));
    }
    return null;
  }

  Future<void> _respond(ApprovalRequest request, String kind, {String? optionId, String? message}) async {
    final key = state.session?.key;
    if (key == null) return;
    final option = optionId == null
        ? request.agentOptions.where((o) => o.kind == kind).firstOrNull
        : request.agentOptions.where((o) => o.id == optionId).firstOrNull;
    final fallback = kind == 'allow-always' && option == null ? 'allow-once' : kind;
    await _guard(() async {
      final already = await _channel!.respondPermission(
        key,
        request.eventId,
        fallback,
        optionId: option?.id,
        message: kind == 'reject' ? message : null,
      );
      if (already == null) return;
      _toasts.add(already.startsWith('allow') ? appL10n.agentAlreadyAllowed : appL10n.agentAlreadyRefused);
    });
  }

  Future<void> answer(UserQuestionRequest request, List<QuestionAnswer> answers) async {
    final key = state.session?.key;
    if (key == null) return;
    final byId = {for (final answer in answers) answer.id: answer};
    await _guard(
      () => _channel!.answerQuestion(key, request.eventId, [
        for (final question in request.questions)
          (selected: byId[question.id]?.selected ?? const <String>[], custom: byId[question.id]?.custom),
      ]),
    );
  }

  Future<void> dismissQuestion(UserQuestionRequest request) async {
    final key = state.session?.key;
    if (key == null) return;
    await _guard(() => _channel!.answerQuestion(key, request.eventId, null));
  }

  // The transcript's value wins in the view, so a change shows at once.
  Future<void> setModel(String model) => _control((key) async {
    final previousWindow = state.contextWindow;
    final hadNonDefaultWindow =
        previousWindow != null &&
        state.capabilities.contextWindows.length > 1 &&
        previousWindow != state.capabilities.contextWindows.first.id;
    if (!await _channel!.setModel(key, model)) return;
    _transcript.model = model;
    final fresh = await _channel!.capabilities(key).catchError((_) => state.capabilities.copyWith(model: model));
    if (!ref.mounted || state.session?.key != key) return;
    state = _view(capabilities: fresh);
    unawaited(ref.read(agentChatDefaultsProvider(_backend).notifier).learn(fresh));
    // 切换模型后，若用户在切之前主动选了非默认长窗口（如 MiniMax Code 1M）且新模型同样支持，则自动保持该窗口。
    if (hadNonDefaultWindow &&
        fresh.contextWindow != previousWindow &&
        fresh.contextWindows.any((o) => o.id == previousWindow)) {
      await setContextWindow(previousWindow);
    }
  });

  /// Stores a permission mode to apply when this asleep conversation wakes,
  /// without mutating global new-chat defaults.
  void setPendingMode(String? mode) {
    if (state.started || state.saved == null) return;
    _pendingMode = mode;
    state = _view(
      opening: state.opening,
      waking: state.waking,
      loading: state.loading,
      stopping: state.stopping,
      error: state.error,
      retryable: state.retryable,
    );
  }

  /// Switches the open session's permission mode. Returns null on success,
  /// or a user-facing error message when switching fails.
  Future<String?> setMode(String mode) async {
    final key = state.session?.key;
    final channel = _channel;
    if (key == null || channel == null) return null;
    try {
      final result = await channel.setMode(key, mode);
      if (!ref.mounted || state.session?.key != key) return null;
      _transcript.mode = result.mode;
      _transcript.syntheticBypass = result.synthetic;
      state = _view(
        capabilities: state.capabilities.copyWith(mode: result.mode, syntheticBypass: result.synthetic),
        stopping: state.stopping,
      );
      return null;
    } catch (error) {
      if (!ref.mounted) return null;
      if (_notLive(error)) _ended(reason: 'not-live');
      final message = _describe(error);
      state = _view(error: message);
      return message;
    }
  }

  Future<void> setEffort(String? effort) => _control((key) async {
    await _channel!.setEffort(key, effort);
    _transcript.effort = effort;
    state = _view(capabilities: state.capabilities.copyWith(effort: effort));
  });

  /// 实时切换当前会话的上下文窗口档位（例如 MiniMax Code `400K` / `512K` / `1M`）。
  Future<void> setContextWindow(String value) => _control((key) async {
    final fresh = await _channel!.setContextWindow(key, value);
    if (!ref.mounted || state.session?.key != key) return;
    final parsed = int.tryParse(value);
    if (parsed != null && parsed > 0) _transcript.contextMax = parsed;
    final nextCaps = fresh ?? state.capabilities.copyWith(contextWindow: value);
    state = _view(capabilities: nextCaps);
    if (fresh != null) unawaited(ref.read(agentChatDefaultsProvider(_backend).notifier).learn(fresh));
  });

  Future<void> compact() => _control((key) => _channel!.compact(key));

  Future<void> init() => _control((key) => _channel!.init(key));

  /// What this session leaves for another agent (see [continueInAgent]).
  Future<AgentHandoff> handoff() => _channel!.handoff(state.session!.key);

  Future<void> stopTask(String taskId) => _control((key) => _channel!.stopTask(key, taskId));

  Future<String?> taskOutput(String taskId) async {
    final key = state.session?.key;
    if (key == null || _channel == null) return null;
    try {
      return await _channel!.taskOutput(key, taskId);
    } catch (_) {
      return null;
    }
  }

  Future<void> setGoal(String objective) => _control((key) => _channel!.setGoal(key, objective));
  Future<void> pauseGoal() => _control(_channel!.pauseGoal);
  Future<void> resumeGoal() => _control(_channel!.resumeGoal);
  Future<void> clearGoal() => _control(_channel!.clearGoal);

  Future<void> stopSubagent(String agentId) => _control((key) async => _channel!.stopSubagent(key, agentId));

  /// A page of a subagent's saved conversation, the newest without [before].
  Future<AgentSubagentPage?> subagentHistory(String agentId, {AgentSubagentPage? before}) async {
    final key = state.session?.key;
    if (key == null || _channel == null || !state.capabilities.subagentHistory) return null;
    try {
      return await _channel!.subagentHistory(key, agentId, before: before);
    } catch (_) {
      return null;
    }
  }

  Future<void> renameSession(String title) => _control((key) => _channel!.rename(key, title));

  /// Throws what the Host answers: the page says it beside the server.
  Future<void> reconnectMcp(String server) => _channel!.reconnectMcpServer(state.session!.key, server);
  Future<void> setMcpEnabled(String server, {required bool enabled}) =>
      _channel!.setMcpServerEnabled(state.session!.key, server, enabled: enabled);

  /// With what fills each part, where the agent can tell.
  Future<AgentContextUsage?> contextUsage() async {
    final key = state.session?.key;
    if (key == null || _channel == null || !state.capabilities.context) return null;
    try {
      return await _channel!.contextUsage(key, full: true);
    } catch (_) {
      return null;
    }
  }

  Future<Map<String, Object?>?> account() async {
    final key = state.session?.key;
    if (key == null || _channel == null || !state.capabilities.account) return null;
    try {
      return await _channel!.account(key);
    } catch (_) {
      return null;
    }
  }

  /// What the open session has loaded; null without one. Throws what the
  /// Host answers (an older one: `agent-backends/unknown-op`).
  Future<AgentInventory?> inventory() async {
    final key = state.session?.key;
    if (key == null || _channel == null) return null;
    return _channel!.inventory(key);
  }

  /// One of [inventory]'s instruction files, as the Host reads it.
  Future<String> instructionFile(String path) => _channel!.instructionFile(state.session!.key, path);

  Future<void> saveInstructionFile(String path, String text) =>
      _channel!.saveInstructionFile(state.session!.key, path, text);

  Future<List<int>?> image(String id) async {
    final key = state.session?.key;
    final connection = ref.read(agentBackendsConnectionProvider);
    if (key == null || connection == null) return null;
    try {
      return await connection.client.agentImage(key, id);
    } catch (_) {
      return null;
    }
  }

  Future<void> _refreshCommands() async {
    final key = state.session?.key;
    if (key == null || _channel == null) return;
    try {
      final commands = await _channel!.commands(key);
      if (!ref.mounted || key != state.session?.key) return;
      state = _view(
        capabilities: state.capabilities.copyWith(commands: commands),
        opening: state.opening,
        stopping: state.stopping,
        error: state.error,
        retryable: state.retryable,
      );
      if (commands.isNotEmpty) {
        unawaited(ref.read(agentChatDefaultsProvider(_backend).notifier).learnCommands(commands));
      }
    } catch (_) {}
  }

  Future<void> _control(Future<void> Function(String key) action) async {
    final key = state.session?.key;
    if (key == null || _channel == null) return;
    await _guard(() => action(key));
  }

  /// Leaves the session running on the Host and starts a new conversation.
  Future<void> newChat() async {
    final current = state.session;
    final key = current?.key;
    final hadHistory = _hasConversationContent;
    final targetCwd = _cwd();
    // Already on a woken 0-message blank session in the same folder: keep it as-is.
    if (current != null &&
        !hadHistory &&
        state.saved == null &&
        !state.opening &&
        (targetCwd == null || targetCwd.isEmpty || current.cwd == targetCwd)) {
      return;
    }
    final wasAwake = current != null && state.connected;
    final generation = ++_generation;
    _suppressAutoWake = false;
    _autoWakeAttempted = false;
    _prewarmedKey = null;
    _save();
    _conversation++;
    _blank();
    state = _fresh(connected: state.connected, opening: wasAwake);
    unawaited(_remember(null));
    final channel = _channel;
    if (wasAwake && channel != null) {
      _autoWakeAttempted = true;
      unawaited(
        _trackWake(generation, true, () async {
          if (key != null) {
            if (hadHistory) {
              unawaited(_guard(() => channel.detach(key), quiet: true));
            } else {
              await _guard(() => channel.close(key), quiet: true);
            }
          }
          if (!ref.mounted || generation != _generation || !identical(channel, _channel)) return false;
          return _runWake(channel, generation);
        }),
      );
      return;
    }
    if (key != null && channel != null) {
      await _guard(
        () => hadHistory ? channel.detach(key) : channel.close(key),
        quiet: true,
      );
    }
    if (channel != null && ref.mounted && generation == _generation) {
      unawaited(Future.microtask(() => _maybeAutoWake(channel, generation)));
    }
  }

  /// Opens one of the backend's saved sessions: on screen at once, from what
  /// the phone kept of it. Attached where it runs on the Host; where it does
  /// not, automatically woken when the agent was already awake or
  /// [agentAutoWakeProvider] is enabled, else it stays asleep until woken or messaged.
  Future<void> resume(AgentSessionSummary summary) async {
    final channel = _channel;
    if (channel == null) return;
    final here = summary.id == state.sessionId;
    // Already here (attached, or asleep with something to read), or on its way.
    if (here && (state.session != null || state.opening || _events.isNotEmpty)) return;
    final previous = state.session?.key;
    final wasAwake = previous != null && state.connected;
    final previousHadHistory = _hasConversationContent;
    final generation = ++_generation;
    _suppressAutoWake = false;
    _autoWakeAttempted = false;
    _prewarmedKey = null;
    final saved = (sessionId: summary.id, cwd: summary.cwd, title: summary.title);
    if (here) {
      // Its last open failed: again, in place.
      _pending = null;
      state = _view(saved: saved, opening: true, loading: true);
    } else {
      _save();
      _conversation++;
      state = _shown(saved, connected: state.connected);
    }
    unawaited(_remember(saved));
    if (previous != null) {
      unawaited((previousHadHistory ? channel.detach(previous) : channel.close(previous)).catchError((_) {}));
    }
    await _trackWake(generation, true, () async {
      final autoWake = await readAgentAutoWake();
      if (!ref.mounted || !identical(channel, _channel) || generation != _generation) return false;
      final shouldWake = !_activeWakeSilent || ((wasAwake || autoWake) && _canAutoWakeBackend());
      if (shouldWake) {
        return _open(saved, generation, wake: _Wake.always, isSilent: () => _activeWakeSilent);
      }
      return _open(saved, generation, wake: _Wake.unlessKept);
    });
  }

  Future<void> _guard(Future<void> Function() action, {bool quiet = false}) async {
    try {
      await action();
    } catch (error) {
      if (!ref.mounted) return;
      // Asked of a session the Host has closed meanwhile.
      if (_notLive(error)) _ended(reason: 'not-live');
      if (!quiet) state = _view(error: _describe(error));
    }
  }

  static bool _notLive(Object error) => error is DshRemoteException && error.code == 'agent-backends/not-live';

  /// What went wrong, in the user's words; the Host's own where the App has none.
  String _describe(Object error) => switch (_problemOf(error)) {
    _Problem.tooMany => appL10n.agentOpenTooMany,
    _Problem.notInstalled => appL10n.agentOpenNotInstalled(_label),
    _Problem.signIn => appL10n.agentOpenSignIn(_label),
    _Problem.timeout => appL10n.agentOpenTimeout,
    _Problem.offline => appL10n.agentBackendOffline,
    _Problem.gone => appL10n.agentOpenGone,
    _Problem.ended => appL10n.agentSessionEnded,
    _Problem.unsure => appL10n.agentSubmitUnsure,
    _Problem.other => switch (error) {
      DshException(:final message) when message.isNotEmpty => message,
      _ => '$error',
    },
  };
}

/// What to do with a conversation that does not run on the Host: leave it
/// asleep, resume it only when the phone kept nothing of it to show, or
/// resume it.
enum _Wake { never, unlessKept, always }

/// Another conversation took the screen while this one's session was coming.
class _Superseded implements Exception {
  const _Superseded();
}

enum _Problem { tooMany, notInstalled, signIn, timeout, offline, gone, ended, unsure, other }

final _saysGone = RegExp(
  r'(找不到|未找到).*(会话|转录)|(session|thread|conversation|transcript)[^.]* not found|no conversation found',
  caseSensitive: false,
);
final _saysNotInstalled = RegExp(r'未安装|未找到|not installed|was not found|command not found|ENOENT', caseSensitive: false);
final _saysSignIn = RegExp(
  r'未登录|请先登录|not (logged|signed) in|log ?in required|sign in to|unauthori[sz]ed|authentication (failed|required)',
  caseSensitive: false,
);

/// What an error on the Host's agent channel amounts to. The Host names its
/// own refusals by code; an agent's own failure only has its words.
_Problem _problemOf(Object error) {
  if (error is DshRemoteException) {
    switch (error.code.substring(error.code.indexOf('/') + 1)) {
      case 'too-many-sessions':
        return _Problem.tooMany;
      case 'not-installed':
        return _Problem.notInstalled;
      case 'login-required':
        return _Problem.signIn;
      case 'not-found':
        return _Problem.gone;
      case 'not-live':
        return _Problem.ended;
      case 'submission-unknown':
        return _Problem.unsure;
      case 'failed' || 'agents-unavailable':
        final message = error.message;
        if (_saysGone.hasMatch(message)) return _Problem.gone;
        if (_saysNotInstalled.hasMatch(message)) return _Problem.notInstalled;
        if (_saysSignIn.hasMatch(message)) return _Problem.signIn;
    }
    return _Problem.other;
  }
  if (error is TimeoutException || (error is DshTransportException && error.message.contains('timed out'))) {
    return _Problem.timeout;
  }
  if (error is DshProtocolException) return _Problem.other;
  if (error is DshException || error is IOException) return _Problem.offline;
  return _Problem.other;
}

const _same = Object();

/// Why pictures could not go with an input, in the user's words.
class AgentImageProblem implements Exception {
  const AgentImageProblem(this.message);
  final String message;
}

/// The longest side a picture is sent at, however much more a session takes:
/// a model gains nothing past it.
const _agentImageSide = 2048;

/// Pictures smaller than this side are not worth sending: fewer of them must go.
const _agentImageMinSide = 512;

/// [images] as [limits] admit them: scaled down together, a step at a time,
/// until each is within the session's sides and pixels and all of them share
/// the bytes one input may carry. Throws [AgentImageProblem].
Future<List<AgentInputImage>> fitAgentImages(List<DraftAttachment> images, AgentImageLimits limits) async {
  if (images.length > limits.maxImagesPerMessage) {
    throw AgentImageProblem(appL10n.chatAttachmentLimit(limits.maxImagesPerMessage));
  }
  final share = min(limits.maxImageBytes, limits.maxMessageImageBytes ~/ max(1, images.length));
  var side = min(_agentImageSide, min(limits.maxImageDimension, sqrt(limits.maxImagePixels).floor()));
  while (true) {
    final fitted = <AgentInputImage>[];
    for (final image in images) {
      final shrunk = await shrinkImage(image.bytes, maxSide: side);
      if (shrunk == null) throw AgentImageProblem(appL10n.chatReadImageFailed);
      if (shrunk.bytes.length > share) break;
      fitted.add((mediaType: shrunk.mediaType, bytes: shrunk.bytes, name: image.name.length > 256 ? null : image.name));
    }
    if (fitted.length == images.length) return fitted;
    if (side <= _agentImageMinSide) throw AgentImageProblem(appL10n.agentImagesTooLarge);
    side = max(_agentImageMinSide, (side * 0.75).round());
  }
}

final agentChatProvider = NotifierProvider<AgentChatController, AgentChatView>(AgentChatController.new);

/// Text waiting for the agent composer (a handoff); the chat screen takes it once.
class AgentDraft extends Notifier<String?> {
  @override
  String? build() => null;

  void put(String? text) => state = text;
}

final agentDraftProvider = NotifierProvider<AgentDraft, String?>(AgentDraft.new);

/// Opens [backend] on a fresh chat with [text] in the composer; nothing is
/// sent until the user sends it.
Future<void> continueInAgent(WidgetRef ref, String backend, String text) async {
  final name = AgentChatController._keyPref(ref.read(activeHostProvider), backend);
  AgentChatController._recalled[name] = null;
  try {
    (await SharedPreferences.getInstance()).remove(name);
  } catch (_) {}
  ref.read(agentDraftProvider.notifier).put(text);
  await ref.read(agentBackendChoiceProvider.notifier).select(backend);
}
