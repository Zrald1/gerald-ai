import 'dart:async';
import 'dart:ui' show Offset, Rect, Size;

import 'package:flutter/foundation.dart';

import '../agent/tool_approval_coordinator.dart';
import '../agent/tool_visual_cue.dart';

/// Minimal window surface the presenter drives.
///
/// Implemented by [OverlayWindowService] (real `window_manager`) and by
/// `NullOverlayWindowService` (tests / headless hosts). Kept as an abstract
/// interface so the presenter can be unit-tested without touching Win32.
abstract class CursorPresenterWindow {
  /// Current outer bounds of the overlay window, or null when unavailable.
  Future<Rect?> getBounds();

  /// Current outer size, or null when unavailable.
  Future<Size?> getSize();

  /// Primary-display work area, or null when unavailable.
  Future<Rect?> getWorkArea();

  /// Moves/resizes the overlay to [bounds] and enters click-through
  /// always-on-top presenter mode, saving the previous bounds for
  /// [exitCursorPresenter].
  Future<void> enterCursorPresenter(Rect bounds);

  /// Restores the bounds saved by [enterCursorPresenter] and clears
  /// click-through. Safe no-op when not presenting.
  Future<void> exitCursorPresenter();

  /// Whether the window is currently in presenter mode.
  bool get isPresenting;

  /// Applies always-on-top (used to restore the companion's preference after
  /// the presenter has finished).
  Future<void> setAlwaysOnTop(bool value);
}

/// Real-screen 3D cursor presenter.
///
/// Listens to the tool loop's [ToolVisualCue] notifier and, while a cue
/// carries a bounded real screen point ([ToolVisualCue.onScreenPoint]),
/// temporarily turns the existing overlay window into a small, transparent,
/// always-on-top, click-through cursor presenter around that point. The
/// companion window's bounds are saved before entering and restored on cue
/// clear, watchdog timeout, approval-card interruption, cancel or dispose.
///
/// Security: this class reads only [ToolVisualCue.onScreenPoint] — two
/// bounded integers — plus the action kind. It never sees tool arguments,
/// results, selectors, URLs or text.
class ScreenCursorPresenter extends ChangeNotifier {
  ScreenCursorPresenter({
    required this.window,
    required this.isApprovalPending,
    CursorPresenterWindow? presenterWindow,
    this.pointerAnchor = defaultPointerAnchor,
  }) : _win = presenterWindow ?? window;

  /// The overlay window service (kept for callers/diagnostics).
  final CursorPresenterWindow window;

  /// Hard cap on how long a single presenter activation may stay on screen
  /// before it is forcibly restored.
  static const Duration watchdogTimeout = Duration(seconds: 2);

  /// The transient presenter window the presenter actually drives.
  final CursorPresenterWindow _win;

  /// Whether an approval card is currently pending; the presenter suppresses
  /// itself while it is true so the approval UI is never hidden.
  final bool Function() isApprovalPending;

  /// Default size of the square presenter window around the target point.
  static const Size presenterSize = Size(220, 220);

  /// Default (fraction of the presenter window) position of the target point
  /// inside the presenter window: the 3D pointer is centred, so the real
  /// point sits at the window centre.
  static const Offset defaultPointerAnchor = Offset(0.5, 0.5);

  /// Where inside the presenter window the target screen point sits.
  final Offset pointerAnchor;

  ValueListenable<ToolVisualCue?>? _cueListenable;
  VoidCallback? _listener;

  Timer? _watchdog;
  int _activationToken = 0;
  bool _presenting = false;
  CueScreenPoint? _activePoint;
  ToolVisualAction? _activeAction;
  bool _disposed = false;
  Future<void> _chain = Future<void>.value();

  /// Whether the presenter is currently active (window moved/click-through).
  bool get presenting => _presenting;

  /// The bounded screen point the presenter is currently showing, if any.
  CueScreenPoint? get activePoint => _activePoint;

  /// The gesture kind currently being presented.
  ToolVisualAction? get activeAction => _activeAction;

  /// Attaches the presenter to [cueListenable] (the tool loop's
  /// `toolVisualCueNotifier`). Only one listenable may be attached at a time;
  /// re-attaching detaches the previous listener first.
  void attach(ValueListenable<ToolVisualCue?>? cueListenable) {
    if (_disposed) return;
    if (identical(_cueListenable, cueListenable)) return;
    detach();
    _cueListenable = cueListenable;
    if (cueListenable == null) return;
    _listener = () => _onCueChanged(cueListenable.value);
    cueListenable.addListener(_listener!);
    // Seed the current value so a cue emitted before attach is still shown.
    _onCueChanged(cueListenable.value);
  }

  /// Detaches the current cue listener without restoring the window (used
  /// when re-attaching or during teardown).
  void detach() {
    final listenable = _cueListenable;
    final listener = _listener;
    if (listenable != null && listener != null) {
      listenable.removeListener(listener);
    }
    _cueListenable = null;
    _listener = null;
  }

  /// Called from the cue listener. Interprets only the bounded screen point
  /// and action kind of [cue].
  void _onCueChanged(ToolVisualCue? cue) {
    if (_disposed) return;
    final point = cue?.onScreenPoint;
    if (cue == null || point == null) {
      _deactivate(reason: 'cue cleared');
      return;
    }
    if (isApprovalPending()) {
      // An approval card must never be hidden behind the presenter window.
      _deactivate(reason: 'approval pending');
      return;
    }
    _activate(point, cue.action);
  }

  /// Externally enforced interruption (e.g. the approval coordinator showed a
  /// request). Restores the companion window immediately.
  void interruptForApproval() {
    if (_disposed) return;
    _deactivate(reason: 'approval pending');
  }

  void _activate(CueScreenPoint point, ToolVisualAction action) {
    final token = ++_activationToken;
    _activePoint = point;
    _activeAction = action;
    _watchdog?.cancel();
    _watchdog = Timer(watchdogTimeout, () {
      if (_disposed) return;
      // A presenter that somehow outlived its cue is forces restored.
      if (token == _activationToken) _deactivate(reason: 'watchdog');
    });
    _enqueue(() async {
      if (_disposed || token != _activationToken) return;
      final target = await _presenterBoundsFor(point);
      if (_disposed || token != _activationToken) return;
      await _win.enterCursorPresenter(target);
      if (_disposed || token != _activationToken) return;
      if (!_presenting) {
        _presenting = true;
        notifyListeners();
      }
    });
  }

  void _deactivate({required String reason}) {
    _activationToken++;
    _watchdog?.cancel();
    _watchdog = null;
    _activePoint = null;
    _activeAction = null;
    final wasPresenting = _presenting;
    _presenting = false;
    _enqueue(() async {
      if (_win.isPresenting) {
        await _win.exitCursorPresenter();
      }
      if (_disposed) return;
      if (wasPresenting) notifyListeners();
    });
  }

  /// Computes the presenter rect around [point], clamped to the work area.
  Future<Rect> _presenterBoundsFor(CueScreenPoint point) async {
    final size = presenterSize;
    final work = await _workAreaFor();
    final anchorX = pointerAnchor.dx.clamp(0.0, 1.0);
    final anchorY = pointerAnchor.dy.clamp(0.0, 1.0);
    // Offset of the target point inside the presenter window.
    final leadX = size.width * anchorX;
    final leadY = size.height * anchorY;
    var left = point.x - leadX;
    var top = point.y - leadY;
    if (work != null) {
      final maxLeft = work.right - size.width;
      final maxTop = work.bottom - size.height;
      if (maxLeft >= work.left) {
        left = left.clamp(work.left, maxLeft).toDouble();
      } else {
        // Work area narrower than the presenter window: pin to its left edge.
        left = work.left;
      }
      if (maxTop >= work.top) {
        top = top.clamp(work.top, maxTop).toDouble();
      } else {
        top = work.top;
      }
    }
    return Rect.fromLTWH(left, top, size.width, size.height);
  }

  /// Primary-display work area used to clamp the presenter rect, or null when
  /// unavailable (no clamping in that case).
  Future<Rect?> _workAreaFor() async {
    try {
      return await _win.getWorkArea();
    } catch (_) {
      // Unavailable work area: the presenter still works, unclamped.
      return null;
    }
  }

  /// Serializes window transitions so overlapping activate/deactivate calls
  /// can never interleave native calls out of order.
  void _enqueue(Future<void> Function() action) {
    _chain = _chain.then((_) async {
      if (_disposed) return;
      try {
        await action();
      } catch (error) {
        debugPrint('ScreenCursorPresenter: window transition failed: $error');
      }
    });
  }

  /// Awaits all enqueued transitions (tests / teardown).
  Future<void> settle() => _chain;

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    detach();
    _watchdog?.cancel();
    _watchdog = null;
    _activePoint = null;
    _activeAction = null;
    _activationToken++;
    _presenting = false;
    // Restore synchronously so teardown never leaves the window click-through
    // or resized, even if the async chain never gets to run.
    try {
      if (_win.isPresenting) {
        unawaited(_win.exitCursorPresenter().catchError((Object _) {}));
      }
    } catch (_) {
      // Best-effort restore during teardown.
    }
    super.dispose();
  }
}

/// Convenience: attach a [ScreenCursorPresenter] to the tool-loop cue notifier
/// and the approval coordinator in one call.
ScreenCursorPresenter createScreenCursorPresenter({
  required CursorPresenterWindow window,
  required ToolApprovalCoordinator approvalCoordinator,
}) {
  return ScreenCursorPresenter(
    window: window,
    isApprovalPending: () => approvalCoordinator.hasPendingRequest,
  );
}
