import 'dart:async';
import 'dart:io' show Platform;
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

// WS2 contracts (window service + roaming physics + idle gating).
import 'window/overlay_window_service.dart';
import 'window/roam_controller.dart';
import 'window/idle_roam_policy.dart';
import 'window/screen_cursor_presenter.dart';

// Provider-neutral agent tool layer (WS2/WS3). Meta is just the first
// provider adapter; the tool surface itself comes from the Python MCP daemon.
import 'agent/agent_tool_loop.dart';
import 'agent/composite_tool_runtime.dart';
import 'agent/gerald_context_service.dart';
import 'agent/llm_provider_adapter.dart';
import 'agent/main_agent_provider.dart';
import 'agent/mcp_tool_runtime.dart';
import 'agent/meta_provider_adapter.dart';
import 'agent/subagent/subagent_manager.dart';
import 'agent/subagent/subagent_provider_config.dart';
import 'agent/tool_approval_coordinator.dart';
import 'agent/tool_runtime.dart';
import 'voice/meta_model_client.dart';
import 'voice/voice_settings.dart';

// WS1 contract (3D viewport).
import 'ui/companion_viewport.dart';
import 'ui/gerald_service_status_note.dart';
import 'ui/tool_approval_overlay.dart';
import 'ui/voice_settings_panel.dart';
import 'ui/voice_status_overlay.dart';

import 'models/companion_state.dart';
import 'voice/global_hotkey_service.dart';
import 'voice/voice_conversation_controller.dart';

/// Default allowed roots handed to the local tool daemon.
///
/// The Python side is the hard boundary (canonicalisation, symlink checks,
/// protected/system paths, `.git` internals); this list only mirrors the
/// documented defaults so the daemon starts with a narrow, useful scope that
/// never includes a drive root or the whole user profile.
List<String> defaultToolAllowedRoots() {
  final env = Platform.environment;
  final rawHome = env['USERPROFILE'] ?? env['HOME'] ?? r'C:\Users\Zrald';
  var home = rawHome.replaceAll('\\', '/');
  while (home.length > 1 && home.endsWith('/')) {
    home = home.substring(0, home.length - 1);
  }
  return <String>[
    '$home/GeraldWork',
    '$home/Desktop',
    '$home/Documents',
    '$home/Downloads',
    '$home/Gerald-ai',
  ];
}

/// Reads the worker sub-agent provider configuration from current settings.
///
/// The worker provider is configuration only ("the same architecture, a
/// different AI provider"): the three `VoiceSettings.subagent*` fields point
/// the same Chat-Completions adapter at a second endpoint, and a blank value
/// lets [SubAgentProviderConfig.resolve] pick its documented default or fall
/// back to the Meta credentials.
typedef SubAgentSettingsReader = SubAgentProviderConfig Function();

/// Resolves the worker provider config from [VoiceSettings], falling back to
/// the Meta credentials when no dedicated sub-agent key is configured.
///
/// Typed property reads only — no `dynamic`, so a rename is a compile error
/// instead of a silent fallback. The `try` stays: a settings object that is
/// unavailable at construction time must degrade to the documented defaults
/// rather than throw out of the agent stack.
SubAgentProviderConfig resolveSubAgentProviderConfig(VoiceSettings? settings) {
  if (settings == null) return SubAgentProviderConfig.resolve();
  try {
    final metaModel = settings.metaModel.trim();
    return SubAgentProviderConfig.resolve(
      subagentBaseUrl: settings.subagentBaseUrl,
      subagentApiKey: settings.subagentApiKey,
      subagentModel: settings.subagentModel,
      metaApiKey: settings.metaApiKey,
      // A blank model would make the fallback config unusable; keep the
      // documented default instead of overriding it with an empty string.
      metaModel: metaModel.isEmpty
          ? SubAgentProviderConfig.defaultModel
          : metaModel,
      reasoningEffort: settings.reasoningEffort,
    );
  } catch (_) {
    return SubAgentProviderConfig.resolve();
  }
}

/// [LlmProviderAdapter] for worker sub-agents: the same Chat-Completions
/// adapter Gerald uses, pointed at the worker endpoint.
///
/// "Same architecture, a different AI provider" is configuration only, so this
/// is a thin switch over [MetaProviderAdapter] instances keyed by base URL —
/// a settings change to the worker endpoint needs no rebuild of the manager.
class _SubAgentWorkerProvider implements LlmProviderAdapter {
  _SubAgentWorkerProvider(this._config);

  final SubAgentProviderConfig Function() _config;

  final Map<String, MetaProviderAdapter> _adapters = {};

  @override
  Future<ProviderTurnResult> completeTurn({
    required String apiKey,
    required String model,
    required String reasoningEffort,
    required List<VoiceChatMessage> messages,
    required List<AgentToolSpec> tools,
  }) {
    final baseUrl = _config().baseUrl.trim();
    final key = baseUrl.isEmpty ? SubAgentProviderConfig.metaBaseUrl : baseUrl;
    final adapter = _adapters.putIfAbsent(
      key,
      () => MetaProviderAdapter(client: MetaModelClient(baseUrl: key)),
    );
    return adapter.completeTurn(
      apiKey: apiKey,
      model: model,
      reasoningEffort: reasoningEffort,
      messages: messages,
      tools: tools,
    );
  }
}

/// Root of the Gerald desktop companion overlay.
///
/// The app paints **only** the 3D models: no card, no panel, no buttons and no
/// text. The window stays fully transparent so the desktop/wallpaper shows
/// through everywhere the glTF contents do not cover.
class GeraldOverlayApp extends StatelessWidget {
  const GeraldOverlayApp({
    super.key,
    required this.state,
    required this.windowService,
    required this.roamController,
  });

  final CompanionState state;
  final OverlayWindowService windowService;
  final RoamController roamController;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Gerald Companion',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        brightness: Brightness.dark,
        scaffoldBackgroundColor: Colors.transparent,
        useMaterial3: true,
      ),
      home: GeraldCompanionShell(
        state: state,
        windowService: windowService,
        roamController: roamController,
      ),
    );
  }
}

/// Frameless, chrome-free overlay shell: mounts the 3D viewport only, owns the
/// invisible keyboard shortcuts, drag-to-move and the idle-only roaming loop.
///
/// Everything visible is the models. Shortcuts (no UI):
///  * `Space` — pause/resume the whole internal motion (tumble, orbit, swap)
///  * `R` — enable/disable *idle roaming permission* (never moves the window
///    while the session is in use; only allows movement after 30 idle minutes)
///  * `T` — toggle always-on-top
///  * `Ctrl+1` — settings panel
///  * `Esc` — deny a pending tool approval, otherwise quit
///  * `Ctrl+Q` — quit
///
/// Windowing rules:
///  * While the user is active, the window never moves itself — only the glTF
///    scene animates.
///  * Session idle time is polled about once a second (cheap Win32 tick diff).
///  * Automatic roaming starts only after [IdleRoamPolicy.defaultIdleThreshold]
///    of session idle time, and stops within one poll as soon as input returns.
///  * Dragging always pauses roaming and never fights the user; the position a
///    drag ends on becomes the new "home" position.
///  * If idle roaming displaced the window, activity snaps it back to home.
class GeraldCompanionShell extends StatefulWidget {
  const GeraldCompanionShell({
    super.key,
    required this.state,
    required this.windowService,
    required this.roamController,
  });

  final CompanionState state;
  final OverlayWindowService windowService;
  final RoamController roamController;

  @override
  State<GeraldCompanionShell> createState() => _GeraldCompanionShellState();
}

class _GeraldCompanionShellState extends State<GeraldCompanionShell> {
  static const Duration _roamTick = Duration(milliseconds: 33);
  static const Duration _idlePoll = Duration(seconds: 1);
  static const double _minMoveDistance = 0.6;

  final FocusNode _focusNode = FocusNode(debugLabel: 'gerald-shell');
  final IdleRoamPolicy _policy = IdleRoamPolicy();
  final GlobalHotkeyService _hotkeyService = GlobalHotkeyService();

  /// Owns the single pending high-risk tool approval shown in the overlay.
  final ToolApprovalCoordinator _approvalCoordinator = ToolApprovalCoordinator();

  /// Python MCP daemon bridge (may stay unconnected until the first call).
  AgentToolRuntime? _toolRuntime;

  /// Owner of the worker sub-agents behind `delegate_start|status|collect|cancel`.
  /// Created together with the agent stack and disposed by the shell.
  SubAgentManager? _subAgentManager;

  /// Bounded agent loop handed to the voice controller; owned (and disposed)
  /// by the shell so the controller never tears down a shared instance.
  AgentToolLoop? _toolLoop;

  /// Real-screen 3D cursor presenter: turns the overlay window into a small
  /// click-through presenter around a pointer tool's real screen point while
  /// a cue is active, then restores it. Listens to the same cue notifier the
  /// companion viewport uses (bounded coordinates only).
  ScreenCursorPresenter? _cursorPresenter;

  /// Mirrors [_cursorPresenter]?.presenting into a [ValueListenable<bool>] the
  /// companion viewport consumes to switch into cursor-only presenter mode.
  final ValueNotifier<bool> _presenterModeNotifier = ValueNotifier<bool>(
    false,
  );

  /// Daily context/memory service (`Documents/Gerald Context`); owned and
  /// disposed by the shell. Construction does no filesystem work.
  GeraldContextService? _contextService;

  late final VoiceConversationController _voiceController;

  bool _settingsVisible = false;
  bool _capsLockArming = false;

  /// Interactive overlay surfaces whose window-space rectangles are published
  /// to the runner as the click-through hit mask's "always clickable" regions.
  ///
  /// Measured from the real layout (not guessed) once per frame, so the mask
  /// matches exactly what is on screen.
  final GlobalKey _shellKey = GlobalKey(debugLabel: 'gerald-shell');
  final GlobalKey _approvalKey = GlobalKey(debugLabel: 'gerald-approval');
  final GlobalKey _statusKey = GlobalKey(debugLabel: 'gerald-status');
  final GlobalKey _settingsKey = GlobalKey(debugLabel: 'gerald-settings');

  /// Window-logical rectangles of the interactive children. Empty when nothing
  /// is showing. Consumed by `CompanionViewport` (pushed to the runner).
  final ValueNotifier<List<Rect>> _interactiveRegions =
      ValueNotifier<List<Rect>>(const <Rect>[]);

  /// Invalidates a stale hold timer (a newer Caps Lock press supersedes it).
  int _capsLockGeneration = 0;

  /// Hold threshold shared with the native Windows hook and the runner
  /// (`windows/runner/flutter_window.cpp` `kCapsLockHoldThresholdMs`): held
  /// shorter replays a Caps Lock toggle / is treated as a tap, held longer is
  /// the Gerald gesture.
  static const int _capsLockHoldThresholdMs = 500;

  Timer? _roamTimer;
  Timer? _idleTimer;
  DateTime _lastTick = DateTime.now();

  bool _draggingWindow = false;
  bool _roamTickInFlight = false;
  bool _idlePollInFlight = false;
  Offset? _lastWrittenPosition;

  /// Last idle reading from the one-second poll. [Duration.zero] means "the
  /// user is active" and is also what a failed/non-Windows probe reports, so
  /// the default state fails closed.
  Duration _idleDuration = Duration.zero;

  /// Whether automatic roaming is currently displacing the window.
  bool _roamingActive = false;

  /// The user's own resting position: captured at startup and refreshed each
  /// time a drag completes. Restored when idle roaming stops.
  Offset? _homePosition;

  int _seenAlwaysOnTopChanges = 0;

  @override
  void initState() {
    super.initState();
    _voiceController = _createVoiceController();
    _startCursorPresenter();
    unawaited(_voiceController.initialize());
    _hotkeyService.start(
      onSettingsPressed: _toggleSettingsPanel,
      onCapsLockPressed: _onCapsLockHotkey,
    );
    _seenAlwaysOnTopChanges = widget.state.alwaysOnTopChanges;
    widget.state.addListener(_onStateChanged);
    // Start with no home; the first successful position read establishes it
    // (before any automatic movement is possible, since idle starts at zero).
    _startIdlePoll();
    _syncRoamTimer();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _focusNode.requestFocus();
    });
  }

  /// Builds the voice controller with the provider-neutral agent stack injected.
  ///
  /// The stack is `McpToolRuntime` (Python daemon over stdio) ->
  /// `MetaProviderAdapter` (first provider) -> `AgentToolLoop`, with the shell's
  /// [ToolApprovalCoordinator] gating high-risk tools. Any failure to construct
  /// the stack degrades to voice-only: a missing Python install must never
  /// break the voice loop.
  VoiceConversationController _createVoiceController() {
    // Lazy: construction does no filesystem work and never throws.
    _contextService ??= GeraldContextService();
    AgentToolLoop? loop;
    try {
      // Timeout ladder (WS3 owns the same defaults in `McpToolRuntime`; they
      // are pinned here too so app wiring is explicit):
      //   provider call     90 s × 2 attempts (inside AgentToolLoop)
      //   MCP tool call     60 s   (a browser bridge deadline is always shorter,
      //                            so the daemon fails first with a clean envelope)
      //   daemon start      30 s
      // Browser bridge configuration (port, token file, search template) is
      // daemon-side environment only and deliberately absent from
      // `VoiceSettings`, so it can never reach the model.
      final mcpRuntime = McpToolRuntime(
        allowedRoots: defaultToolAllowedRoots(),
        requestTimeout: const Duration(seconds: 60),
        connectTimeout: const Duration(seconds: 30),
      );
      // Delegation: Gerald orchestrates, workers do the hands-on tool work on
      // a second (OpenAI-compatible) provider — the same architecture, a
      // different endpoint. Workers dispatch through the same MCP runtime, so
      // the composite wrapper serializes their calls behind one mutex.
      final manager = SubAgentManager(
        baseRuntime: mcpRuntime,
        workerProvider: _SubAgentWorkerProvider(_currentSubAgentProviderConfig),
        providerConfig: _currentSubAgentProviderConfig,
      );
      _subAgentManager = manager;
      final runtime = CompositeToolRuntime(
        mcp: mcpRuntime,
        manager: manager,
      );
      _toolRuntime = runtime;
      // Multi-provider: the router resolves the main-agent provider at turn
      // start from the live settings (Meta by default, byte-identical to the
      // previous Meta-only wiring; blank/incomplete selections fall back to
      // Meta with one log line). Reads settings defensively because the
      // controller is created right after this block.
      final adapter = MainAgentProviderRouter(
        settings: _currentMainProviderSettings,
      );
      loop = AgentToolLoop(
        runtime: runtime,
        provider: adapter,
        approvalCoordinator: _approvalCoordinator,
      );
      _toolLoop = loop;
    } catch (error, stack) {
      debugPrint('Gerald overlay: local tools unavailable: $error\n$stack');
      loop = null;
    }
    return VoiceConversationController(
      toolLoop: loop,
      contextService: _contextService,
      // The shell's coordinator owns the approval card: without this the
      // persisted `Always allow tool actions` preference could never reach it.
      approvalCoordinator: _approvalCoordinator,
      // Worker milestones are drained by the controller and reported to the
      // user: spoken as one-liners when Gerald is idle, folded into the reply
      // summary while he is thinking.
      subAgentManager: _subAgentManager,
    );
  }

  /// Current worker sub-agent provider config, read from the live settings.
  ///
  /// Reads `_voiceController.settings` defensively: the controller is created
  /// right after the manager, so an early call (before the field is assigned)
  /// degrades to the Meta fallback instead of throwing.
  SubAgentProviderConfig _currentSubAgentProviderConfig() {
    VoiceSettings? settings;
    try {
      settings = _voiceController.settings;
    } catch (_) {
      settings = null;
    }
    return resolveSubAgentProviderConfig(settings);
  }

  /// Current main-agent provider settings, read from the live controller.
  ///
  /// Same defensive read as [_currentSubAgentProviderConfig]: the router is
  /// built before the controller field is assigned, so an early call degrades
  /// to the default [VoiceSettings] (Meta) instead of throwing.
  VoiceSettings _currentMainProviderSettings() {
    try {
      return _voiceController.settings;
    } catch (_) {
      return const VoiceSettings();
    }
  }

  /// Creates the real-screen cursor presenter and attaches it to the tool
  /// loop's cue notifier plus the approval coordinator.
  ///
  /// The presenter receives only the bounded screen point/action of a cue; it
  /// never sees tool arguments or results.
  void _startCursorPresenter() {
    final presenter = ScreenCursorPresenter(
      window: widget.windowService,
      isApprovalPending: () => _approvalCoordinator.hasPendingRequest,
    );
    _cursorPresenter = presenter;
    presenter.attach(_toolLoop?.toolVisualCueNotifier);
    presenter.addListener(_onPresenterChanged);
    _approvalCoordinator.addListener(_onApprovalCoordinatorChanged);
  }

  /// Whether the overlay is currently the small click-through cursor
  /// presenter. While true the companion shell must not drag, roam, capture a
  /// home position or paint chrome (voice/status/approval overlays).
  bool get _presenting => _cursorPresenter?.presenting ?? false;

  void _onPresenterChanged() {
    if (!mounted) return;
    _presenterModeNotifier.value = _presenting;
    // A presenter activation must never coexist with an active roam tick or
    // home capture; both are suppressed via [_presenting].
    if (_presenting) {
      _lastWrittenPosition = null;
      _roamTimer?.cancel();
      _roamTimer = null;
    } else {
      // The presenter forces always-on-top while active; restore the user's
      // preference once the companion window is back.
      unawaited(
        _guard(widget.windowService.setAlwaysOnTop(widget.state.alwaysOnTop)),
      );
      _syncRoamTimer();
    }
    setState(() {});
  }

  void _onApprovalCoordinatorChanged() {
    if (_approvalCoordinator.hasPendingRequest) {
      // An approval card must never be hidden behind the presenter window.
      _cursorPresenter?.interruptForApproval();
    }
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _approvalCoordinator.removeListener(_onApprovalCoordinatorChanged);
    final presenter = _cursorPresenter;
    _cursorPresenter = null;
    if (presenter != null) {
      presenter.removeListener(_onPresenterChanged);
      presenter.detach();
      presenter.dispose();
    }
    _presenterModeNotifier.dispose();
    _interactiveRegions.dispose();
    widget.state.removeListener(_onStateChanged);
    _roamTimer?.cancel();
    _roamTimer = null;
    _idleTimer?.cancel();
    _idleTimer = null;
    _focusNode.dispose();
    // Resolve any pending approval as denied before tearing the layer down, so
    // a waiting agent loop can never hang on a dead coordinator.
    if (_approvalCoordinator.activeRequest != null) {
      _approvalCoordinator.deny();
    }
    // The controller disposes an injected tool loop itself; drop our reference
    // first so the shell never double-disposes it.
    final loop = _toolLoop;
    _toolLoop = null;
    _approvalCoordinator.dispose();
    _voiceController.dispose();
    final contextService = _contextService;
    _contextService = null;
    contextService?.dispose();
    loop?.dispose();
    final manager = _subAgentManager;
    _subAgentManager = null;
    manager?.dispose();
    final runtime = _toolRuntime;
    _toolRuntime = null;
    if (runtime != null) unawaited(runtime.dispose());
    unawaited(_hotkeyService.stop());
    super.dispose();
  }

  void _onStateChanged() {
    if (!mounted) return;
    _syncRoamTimer();
    setState(() {});
    _applyNativeSideEffects();
  }

  /// Applies native window changes that result from state toggles.
  ///
  /// The overlay is always transparent: there is no card/backdrop variant any
  /// more, so [CompanionState.studioBackdrop] no longer reaches the window.
  void _applyNativeSideEffects() {
    final state = widget.state;
    if (state.alwaysOnTopChanges != _seenAlwaysOnTopChanges) {
      _seenAlwaysOnTopChanges = state.alwaysOnTopChanges;
      unawaited(_guard(widget.windowService.setAlwaysOnTop(state.alwaysOnTop)));
    }
  }

  Future<void> _guard(Future<void> future) async {
    try {
      await future;
    } catch (error, stack) {
      debugPrint('Gerald overlay: native call failed: $error\n$stack');
    }
  }

  // -------------------------------------------------------- idle-only roaming

  /// True when the window is currently allowed to move itself: the session has
  /// been idle for >= 30 minutes, roaming permission is on and no drag is in
  /// progress. Everything else keeps the window exactly where it is.
  bool get _shouldRoam =>
      !_presenting &&
      // An open settings surface must never wander: the large rectangle is a
      // workspace, not the roaming orb.
      !_settingsVisible &&
      _policy.shouldRoam(
        idleDuration: _idleDuration,
        roamingEnabled: widget.state.roaming,
        dragging: _draggingWindow,
      );

  /// Starts the slow (~1 s) idle probe. It runs for the whole lifetime of the
  /// shell because it is the only way to notice that the session went idle;
  /// each tick is one cheap Win32 tick diff, never a per-frame call.
  void _startIdlePoll() {
    _idleTimer?.cancel();
    _idleTimer = Timer.periodic(_idlePoll, (_) => _onIdlePollTick());
  }

  Future<void> _onIdlePollTick() async {
    if (!mounted || _idlePollInFlight) return;
    _idlePollInFlight = true;
    try {
      Duration idle;
      try {
        idle = await widget.windowService.getSystemIdleDuration();
      } catch (error, stack) {
        // Fail closed: a failed probe means "treat as active", never roam.
        debugPrint('Gerald overlay: idle probe failed: $error\n$stack');
        idle = Duration.zero;
      }
      if (!mounted) return;
      _idleDuration = idle;
      await _captureHomeIfMissing();
      if (!mounted) return;
      _syncRoamTimer();
    } finally {
      _idlePollInFlight = false;
    }
  }

  /// Records the user's home position once, from wherever the window sits
  /// before any automatic movement has happened.
  Future<void> _captureHomeIfMissing() async {
    if (_homePosition != null) return;
    // Never sample the window while it may be displaced by idle roaming or
    // moved/resized into the cursor-presenter rect.
    if (_presenting || _roamingActive || _roamTimer != null) return;
    try {
      final position = await widget.windowService.getPosition();
      if (position != null) _homePosition = position;
    } catch (_) {
      // Leave it null; the next poll retries.
    }
  }

  /// Starts/stops the fast (~30 Hz) movement ticker to match the policy, and
  /// handles the "roaming just stopped" cleanup (home restore).
  void _syncRoamTimer() {
    final shouldRoam = _shouldRoam;
    // 1. Kill the fast ticker the moment roaming is not allowed, so the window
    //    never coasts after input returns, a drag starts or `R` turns it off.
    if (!shouldRoam) {
      _roamTimer?.cancel();
      _roamTimer = null;
    } else if (_roamTimer == null) {
      _lastTick = DateTime.now();
      _roamTimer = Timer.periodic(_roamTick, (_) => _onRoamTick());
    }

    // 2. Decide whether a window that idle roaming displaced must go home.
    //    (False while dragging or presenting: the window is not ours to move.)
    final restoreHome =
        !_presenting &&
        _policy.shouldRestoreHome(
          roamedAway: _roamingActive,
          dragging: _draggingWindow,
        );
    _roamingActive = shouldRoam;
    if (!shouldRoam) _lastWrittenPosition = null;
    if (restoreHome) unawaited(_restoreHome());
  }

  /// Snaps the window back to the user's home position after idle roaming
  /// moved it away. Never runs during a drag: the user owns the window then.
  Future<void> _restoreHome() async {
    final home = _homePosition;
    if (home == null || _draggingWindow || _presenting) return;
    try {
      final current = await widget.windowService.getPosition();
      if (!mounted || _draggingWindow) return;
      if (current != null && (current - home).distance < 0.5) return;
      await _guard(widget.windowService.setPosition(home));
    } catch (error, stack) {
      debugPrint('Gerald overlay: home restore failed: $error\n$stack');
    }
  }

  Future<void> _onRoamTick() async {
    if (!mounted || !_shouldRoam || _presenting) return;
    // The ticker is throttled (~30 Hz) and skips sub-pixel writes so we never
    // hammer Win32 SetWindowPos.
    if (_roamTickInFlight) return;
    _roamTickInFlight = true;
    try {
      final now = DateTime.now();
      final dtSeconds = math.min(
        (now.difference(_lastTick).inMicroseconds) / 1e6,
        0.25,
      );
      _lastTick = now;
      if (dtSeconds <= 0) return;

      final service = widget.windowService;
      final Offset? current = await service.getPosition();
      final Rect? workArea = await service.getWorkArea();
      if (!mounted || current == null || workArea == null) return;
      // Re-check after the awaits: activity may have resumed mid-tick.
      if (!_shouldRoam) return;

      final next = widget.roamController.nextPosition(
        current: current,
        windowSize: _windowLogicalSize(),
        workArea: workArea,
        dtSeconds: dtSeconds,
      );

      final last = _lastWrittenPosition;
      if (last != null && (next - last).distance < _minMoveDistance) return;

      _lastWrittenPosition = next;
      _roamingActive = true; // the window is displaced: it owes a home restore
      await _guard(service.setPosition(next));
    } finally {
      _roamTickInFlight = false;
    }
  }

  Size _windowLogicalSize() {
    // While presenting, the render box is the tiny presenter rect: report the
    // companion footprint so roam planning never treats the presenter as home.
    if (_presenting) return const Size(360, 420);
    final renderObject = context.findRenderObject();
    if (renderObject is RenderBox && renderObject.hasSize) {
      return renderObject.size;
    }
    return const Size(360, 420);
  }

  // ---------------------------------------------------------------- actions

  void _toggleSpinning() => widget.state.toggleSpinning();

  /// Toggles **permission** for automatic idle roaming. Turning it on does not
  /// move the window: movement still requires 30 minutes of session idle.
  void _toggleRoaming() => widget.state.toggleRoaming();
  void _toggleAlwaysOnTop() => widget.state.toggleAlwaysOnTop();

  Future<void> _quit() async {
    await _guard(widget.windowService.close());
  }

  /// `Esc` never silently quits while a high-risk tool is waiting on the human:
  /// the first press denies the pending approval, later presses quit as before.
  void _onEscape() {
    final pending = _approvalCoordinator.activeRequest;
    if (pending != null) {
      _approvalCoordinator.deny();
      if (mounted) setState(() {});
      return;
    }
    unawaited(_quit());
  }

  void _toggleSettingsPanel() {
    if (!mounted) return;
    setState(() => _settingsVisible = !_settingsVisible);
    if (_settingsVisible) {
      unawaited(_expandWindowForSettings());
    } else {
      unawaited(_restoreWindowAfterSettings());
      _focusNode.requestFocus();
    }
    _syncRoamTimer();
  }

  /// Companion bounds saved before the settings expansion so closing the
  /// panel restores the orb exactly where it was.
  Rect? _preSettingsBounds;

  /// Grows the small companion window into the large rectangular control
  /// surface the panel needs: centred in the work area, capped so it never
  /// becomes a fullscreen takeover. The presenter is interrupted first so
  /// its own restore cannot fight the expansion.
  Future<void> _expandWindowForSettings() async {
    _cursorPresenter?.interruptForApproval();
    final service = widget.windowService;
    final current = await service.getBounds();
    if (current != null) _preSettingsBounds = current;
    final work = await service.getWorkArea();
    if (work == null) return;
    final width = math.min(work.width * 0.72, 1060.0);
    final height = math.min(work.height * 0.82, 780.0);
    final left = work.left + (work.width - width) / 2;
    final top = work.top + (work.height - height) / 2;
    await _guard(
      service.setBounds(Rect.fromLTWH(left, top, width, height)),
    );
  }

  Future<void> _restoreWindowAfterSettings() async {
    final saved = _preSettingsBounds;
    _preSettingsBounds = null;
    if (saved == null) return;
    await _guard(widget.windowService.setBounds(saved));
    _lastWrittenPosition = null;
  }

  /// Caps Lock voice interaction:
  ///  * outside listening, the key must remain down for ~500 ms so accidental
  ///    taps do not open the microphone;
  ///  * while listening, the next press is the explicit stop/send action;
  ///  * while Gerald is speaking, the next press is an immediate barge-in: TTS
  ///    stops and recording starts without the hold delay;
  ///  * while a turn is live (`thinking`, or a tool loop still running after
  ///    the phase moved on), the press cancels the turn at once, and keeping
  ///    the key held past the same hold threshold starts a fresh capture.
  void _onCapsLockHotkey() {
    if (!mounted) return;
    final action = resolveCapsLockAction(
      _voiceController.phase,
      hasActiveTurn: _voiceController.hasActiveTurn,
    );
    switch (action) {
      case CapsLockVoiceAction.stopAndSend:
        unawaited(_voiceController.stopListeningAndSend());
        return;
      case CapsLockVoiceAction.interruptAndListen:
        unawaited(_voiceController.interruptSpeakingAndListen());
        return;
      case CapsLockVoiceAction.ignore:
        return;
      case CapsLockVoiceAction.cancelAndListen:
        _armCapsLockCancelAndListen();
        return;
      case CapsLockVoiceAction.holdToStart:
        break;
    }
    _armCapsLockHoldToStart();
  }

  /// Cancels the running turn and, only if the key is STILL down after the
  /// shared hold threshold, waits for the cancel to settle and then starts a
  /// fresh capture for the new task. A short press therefore cancels only.
  void _armCapsLockCancelAndListen() {
    if (_capsLockArming) return;
    _capsLockArming = true;
    final generation = ++_capsLockGeneration;
    // Cancel immediately: the press itself is the intent to stop the turn.
    unawaited(_voiceController.cancel());
    Timer(const Duration(milliseconds: _capsLockHoldThresholdMs), () async {
      if (!mounted || generation != _capsLockGeneration) return;
      _capsLockArming = false;
      if (!_hotkeyService.isCapsLockDown()) return;
      // Wait for the cancel to settle (bounded), then reuse the exact same
      // hold-to-start entry point an idle press uses.
      await _waitForCancelToSettle();
      if (!mounted || generation != _capsLockGeneration) return;
      if (!_hotkeyService.isCapsLockDown()) return;
      _startListeningIfPermitted();
    });
  }

  /// Hold-to-start: open the microphone only after the key stays down for the
  /// shared threshold, so accidental taps never open the mic.
  void _armCapsLockHoldToStart() {
    if (_capsLockArming) return;
    _capsLockArming = true;
    final generation = ++_capsLockGeneration;
    Timer(const Duration(milliseconds: _capsLockHoldThresholdMs), () {
      if (!mounted || generation != _capsLockGeneration) return;
      _capsLockArming = false;
      if (!_hotkeyService.isCapsLockDown()) return;
      _startListeningIfPermitted();
    });
  }

  /// Polls in 50 ms steps for at most 500 ms until the cancelled turn is no
  /// longer active. Never throws and never starts listening itself.
  Future<void> _waitForCancelToSettle() async {
    const step = Duration(milliseconds: 50);
    const maxSteps = 10;
    for (var i = 0; i < maxSteps; i++) {
      if (!_voiceController.hasActiveTurn &&
          (_voiceController.isIdle ||
              _voiceController.phase == VoicePhase.error)) {
        return;
      }
      await Future<void>.delayed(step);
      if (!mounted) return;
    }
  }

  void _startListeningIfPermitted() {
    final canStart =
        _voiceController.isIdle || _voiceController.phase == VoicePhase.error;
    if (canStart) unawaited(_voiceController.startListening());
  }

  Future<void> _beginDrag() async {
    if (_draggingWindow || _presenting) return;
    _draggingWindow = true;
    // Dragging pauses all automatic roaming immediately, without snapping the
    // window anywhere (roamedAway is irrelevant while dragging).
    _lastWrittenPosition = null;
    _syncRoamTimer();
    await _guard(widget.windowService.startDragging());
    if (!mounted) return;
    _draggingWindow = false;
    // A drag is real user input: the session is not idle any more, so drop the
    // stale reading before re-evaluating or the window would resume roaming
    // right after the user placed it.
    _idleDuration = Duration.zero;
    await _adoptDraggedPositionAsHome();
    if (!mounted) return;
    _syncRoamTimer();
  }

  /// The position a drag finishes on becomes the user's new home position.
  Future<void> _adoptDraggedPositionAsHome() async {
    try {
      final position = await widget.windowService.getPosition();
      if (position != null) _homePosition = position;
    } catch (error, stack) {
      debugPrint('Gerald overlay: could not read dragged position: $error\n$stack');
    }
  }

  // --------------------------------------------------- click-through regions

  /// Measures the interactive children's rectangles in window-logical
  /// coordinates and publishes them to [_interactiveRegions], which
  /// `CompanionViewport` forwards to the runner's hit mask.
  ///
  /// Runs post-frame (layout must be settled first) and only when the result
  /// actually changed, so it costs one comparison per rebuild and zero channel
  /// traffic in the steady state.
  void _publishInteractiveRegions() {
    if (!mounted) return;
    final screen = context.findRenderObject();
    if (screen is! RenderBox || !screen.hasSize) return;

    final regions = <Rect>[];
    void addBox(GlobalKey key) {
      final object = key.currentContext?.findRenderObject();
      if (object is! RenderBox || !object.hasSize || !object.attached) return;
      final topLeft = object.localToGlobal(Offset.zero, ancestor: screen);
      final size = object.size;
      if (size.width <= 0 || size.height <= 0) return;
      regions.add(topLeft & size);
    }

    if (_presenting) {
      // Presenter mode is whole-window click-through (`setIgnoreMouseEvents`)
      // and paints no chrome: nothing to keep clickable.
    } else {
      // Painted chrome stays clickable: the approval card (the one truly
      // interactive surface), the settings panel when open, and the read-only
      // status bubble, which is visibly opaque even though it ignores pointers.
      addBox(_approvalKey);
      if (_settingsVisible) addBox(_settingsKey);
      addBox(_statusKey);
    }

    final next = List<Rect>.unmodifiable(regions);
    final previous = _interactiveRegions.value;
    if (next.length == previous.length) {
      var same = true;
      for (var i = 0; i < next.length; i++) {
        if (next[i] != previous[i]) {
          same = false;
          break;
        }
      }
      if (same) return;
    }
    _interactiveRegions.value = next;
  }

  /// Schedules a region measurement for the end of the current frame.
  void _scheduleRegionPublish() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _publishInteractiveRegions();
    });
  }

  // ------------------------------------------------------------------ build

  @override
  Widget build(BuildContext context) {
    final state = widget.state;
    // The approval card, settings panel and status bubble are painted by this
    // build, so their rectangles must be republished whenever it runs.
    _scheduleRegionPublish();
    final presenting = _presenting;
    final presenterMode = _cursorPresenter == null
        ? null
        : _presenterModeNotifier;
    // Always mount the SAME CompanionViewport (same tree position) so the
    // loaded GLB scene is never torn down and reloaded when the overlay
    // switches between companion and cursor-presenter modes. While presenting,
    // only the pointer is shown and no chrome, drag or shortcuts apply.
    return CallbackShortcuts(
      bindings: <ShortcutActivator, VoidCallback>{
        const SingleActivator(LogicalKeyboardKey.space): _toggleSpinning,
        const SingleActivator(LogicalKeyboardKey.keyR): _toggleRoaming,
        const SingleActivator(LogicalKeyboardKey.keyT): _toggleAlwaysOnTop,
        const SingleActivator(LogicalKeyboardKey.digit1, control: true): _toggleSettingsPanel,
        // Esc denies a pending tool approval first; otherwise it quits.
        const SingleActivator(LogicalKeyboardKey.escape): _onEscape,
        const SingleActivator(LogicalKeyboardKey.keyQ, control: true): _quit,
      },
      child: Focus(
        focusNode: _focusNode,
        autofocus: true,
        child: ColoredBox(
          // Fully transparent root: nothing is painted behind the model.
          color: const Color(0x00000000),
          child: Stack(
            fit: StackFit.expand,
            children: [
              // Same widget type at the same slot in both modes, so the
              // loaded GLB scene survives the mode switch untouched; only the
              // drag handler and presenter flag change.
              GestureDetector(
                behavior: HitTestBehavior.opaque,
                onPanStart: presenting ? null : (_) => _beginDrag(),
                child: CompanionViewport(
                  spinning: state.spinningNotifier,
                  // Pointer gestures come straight from the agent tool loop,
                  // so the 3D cursor moves exactly while a pointer tool runs.
                  toolCue: _toolLoop?.toolVisualCueNotifier,
                  presenterMode: presenterMode,
                  // Rectangles of the interactive/heavily painted children, so
                  // the runner's hit mask keeps them clickable while the
                  // transparent remainder of the viewport falls through.
                  interactiveRegions: _interactiveRegions,
                ),
              ),
              if (!presenting) ...<Widget>[
                Positioned(
                  key: _statusKey,
                  left: 20,
                  right: 20,
                  bottom: 8,
                  child: VoiceStatusOverlay(controller: _voiceController),
                ),
                // Interactive approval card: deliberately NOT inside an
                // IgnorePointer, and painted above the read-only status bubble.
                Positioned(
                  key: _approvalKey,
                  left: 12,
                  right: 12,
                  bottom: 8,
                  child: ToolApprovalOverlay(
                    coordinator: _approvalCoordinator,
                  ),
                ),
                if (_settingsVisible)
                  Positioned.fill(
                    key: _settingsKey,
                    child: VoiceSettingsPanel(
                      controller: _voiceController,
                      onClose: _toggleSettingsPanel,
                      // Read-only hint only: never the bridge token, never page
                      // or memory content. Pairing lives in the extension popup.
                      serviceStatusNote: const GeraldServiceStatusNote(),
                    ),
                  ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
