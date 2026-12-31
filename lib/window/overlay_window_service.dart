import 'dart:ffi' hide Size;
import 'dart:io' show Platform, exit;
import 'dart:ui' show Color, Offset, Rect, Size;
// `toNative()` / `toRect()` / `toSize()` / `toOffset()` conversion
// extensions are re-exported by `package:window_manager/window_manager.dart`.

// `calloc` / `sizeOf` for the one Win32 struct read below.
import 'package:ffi/ffi.dart' show calloc;
// `DisplayManager` is not re-exported by window_manager, so it is imported
// with a prefix from nativeapi (a direct dependency of window_manager 0.7.x).
// ignore: depend_on_referenced_packages
import 'package:nativeapi/nativeapi.dart' as na;
import 'package:window_manager/window_manager.dart';

import 'screen_cursor_presenter.dart' show CursorPresenterWindow;

// ---------------------------------------------------------------- Win32 FFI
//
// Only two calls are bound directly, so the whole `win32` package stays out of
// the dependency tree:
//   * `GetLastInputInfo` (user32.dll) — session-specific last input tick.
//   * `GetTickCount` (kernel32.dll) — milliseconds since system startup.
// The difference is the session idle time, exactly as documented:
// https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-getlastinputinfo

/// `LASTINPUTINFO` from `winuser.h`:
/// ```c
/// typedef struct tagLASTINPUTINFO {
///   UINT cbSize;  // must be set to sizeof(LASTINPUTINFO)
///   DWORD dwTime; // tick count when the last input event was received
/// } LASTINPUTINFO;
/// ```
final class _LastInputInfo extends Struct {
  @Uint32()
  external int cbSize;

  @Uint32()
  external int dwTime;
}

typedef _GetLastInputInfoNative = Int32 Function(Pointer<_LastInputInfo>);
typedef _GetLastInputInfoDart = int Function(Pointer<_LastInputInfo>);

typedef _GetTickCountNative = Uint32 Function();
typedef _GetTickCountDart = int Function();

/// Lazily resolved Win32 entry points.
///
/// Resolution is attempted at most once: on non-Windows hosts, or if either
/// library or symbol is unavailable, both stay `null` and the idle probe
/// reports zero idle time (fail-closed => treated as "user is active").
class _IdleProbe {
  static bool _resolved = false;
  static _GetLastInputInfoDart? _getLastInputInfo;
  static _GetTickCountDart? _getTickCount;

  static void _ensureResolved() {
    if (_resolved) return;
    _resolved = true;
    if (!Platform.isWindows) return;
    try {
      final user32 = DynamicLibrary.open('user32.dll');
      final kernel32 = DynamicLibrary.open('kernel32.dll');
      _getLastInputInfo = user32
          .lookupFunction<_GetLastInputInfoNative, _GetLastInputInfoDart>(
            'GetLastInputInfo',
          );
      _getTickCount = kernel32
          .lookupFunction<_GetTickCountNative, _GetTickCountDart>(
            'GetTickCount',
          );
    } catch (_) {
      _getLastInputInfo = null;
      _getTickCount = null;
    }
  }

  /// Session idle time, or [Duration.zero] when it cannot be determined.
  static Duration read() {
    _ensureResolved();
    final getLastInputInfo = _getLastInputInfo;
    final getTickCount = _getTickCount;
    if (getLastInputInfo == null || getTickCount == null) {
      return Duration.zero;
    }

    final info = calloc<_LastInputInfo>();
    try {
      // cbSize MUST be sizeof(LASTINPUTINFO) or the call fails.
      info.ref.cbSize = sizeOf<_LastInputInfo>();
      info.ref.dwTime = 0;
      final ok = getLastInputInfo(info);
      if (ok == 0) return Duration.zero;
      final lastInput = info.ref.dwTime;
      final now = getTickCount();
      // Both are 32-bit millisecond tick counts that wrap after ~49.7 days;
      // the unsigned subtraction inside the mask yields the correct elapsed
      // milliseconds even across a wrap.
      final elapsed = (now - lastInput) & 0xffffffff;
      return Duration(milliseconds: elapsed);
    } catch (_) {
      return Duration.zero;
    } finally {
      calloc.free(info);
    }
  }
}

/// Thin wrapper around the `window_manager` 0.7.x (nativeapi-backed) primary
/// API for Gerald's frameless, always-on-top desktop overlay window.
///
/// Click-through (`setIgnoreMouseEvents`) is deliberately kept OFF in v1 so a
/// visible close control is always reachable.
///
/// The service also exposes [getSystemIdleDuration], the Windows session idle
/// time that gates automatic screen roaming. Nothing in this class moves the
/// window on its own: callers decide *when* to call [setPosition].
class OverlayWindowService implements CursorPresenterWindow {
  OverlayWindowService({
    this.defaultSize = const Size(360, 420),
    this.edgeMargin = 16,
    this.transparentBackground = const Color(0x00000000),
    this.studioBackground = const Color(0xFF12141A),
  });

  /// Window footprint used when configuring the overlay and when no explicit
  /// size is supplied to [resetToBottomRight].
  final Size defaultSize;

  /// Inset kept from the work area edges when parking the window.
  final double edgeMargin;

  /// Background used when transparent mode is requested. An alpha-0 background
  /// makes the window see-through on Windows via the compositor.
  final Color transparentBackground;

  /// Opaque dark "Studio Card" background used when transparency is off.
  final Color studioBackground;

  Window? _cachedWindow;

  /// Saved overlay bounds while the window is acting as the temporary
  /// screen-cursor presenter, or null when not presenting.
  Rect? _presenterSavedBounds;

  /// Whether the overlay is currently in the small, transparent, click-through
  /// cursor-presenter mode entered by [enterCursorPresenter].
  @override
  bool get isPresenting => _presenterSavedBounds != null;

  /// Resolves the application's main window through the primary API.
  ///
  /// Before the first window is shown, `getCurrent()` may be null on Windows;
  /// fall back to the only window the manager knows about.
  Window? _resolveWindow() {
    final cached = _cachedWindow;
    if (cached != null) return cached;
    final manager = WindowManager.instance;
    final current = manager.getCurrent();
    if (current != null) {
      _cachedWindow = current;
      return current;
    }
    final all = manager.getAll();
    if (all.isEmpty) return null;
    _cachedWindow = all.first;
    return _cachedWindow;
  }

  /// Applies the overlay look: frameless, small, always-on-top, transparent or
  /// dark, parked at the bottom-right corner of the primary work area.
  Future<void> configureOverlay({
    required bool transparent,
    required bool alwaysOnTop,
  }) async {
    final window = _resolveWindow();
    if (window == null) return;

    window.title = 'Gerald';
    // Frameless gives the whole frame to the content and hides caption
    // buttons; it also selects the hidden title-bar style.
    window.setFrameless(true);
    window.isResizable = false;
    window.isMaximizable = false;
    window.isMinimizable = false;
    window.isFullScreenable = false;
    window.isMovable = true;
    window.isAlwaysOnTop = alwaysOnTop;
    window.backgroundColor = (transparent
            ? transparentBackground
            : studioBackground)
        .toNative();
    window.hasShadow = !transparent;
    // Keep the window reachable from the taskbar (visible proof + no lockout).
    window.isVisibleInTaskbar = true;
    // Click-through stays off in v1.
    window.setIgnoreMouseEvents(false, false);

    window.setSize(defaultSize.toNative(), false);
    window.showInactive();

    await resetToBottomRight(defaultSize);
  }

  @override
  Future<void> setAlwaysOnTop(bool value) async {
    final window = _resolveWindow();
    if (window == null) return;
    window.isAlwaysOnTop = value;
  }

  Future<void> setPosition(Offset position) async {
    final window = _resolveWindow();
    if (window == null) return;
    window.position = position.toNative();
  }

  Future<Offset?> getPosition() async {
    final window = _resolveWindow();
    if (window == null) return null;
    return window.position.toOffset();
  }

  /// Current outer window bounds (position + size), or null when no window.
  @override
  Future<Rect?> getBounds() async {
    final window = _resolveWindow();
    if (window == null) return null;
    return window.bounds.toRect();
  }

  /// Current outer window size, or null when no window is available.
  @override
  Future<Size?> getSize() async {
    final window = _resolveWindow();
    if (window == null) return null;
    return window.size.toSize();
  }

  /// Sets the outer window size without animation.
  Future<void> setSize(Size size) async {
    final window = _resolveWindow();
    if (window == null) return;
    window.setSize(size.toNative(), false);
  }

  /// Sets the outer window bounds (position + size) in one call.
  Future<void> setBounds(Rect bounds) async {
    final window = _resolveWindow();
    if (window == null) return;
    window.bounds = bounds.toNative();
  }

  /// Toggles click-through for the overlay window.
  ///
  /// [forward] keeps mouse-move delivery while clicks pass through, which is
  /// what the screen-cursor presenter uses so the desktop underneath stays
  /// fully usable.
  Future<void> setIgnoreMouseEvents(bool ignore, {bool forward = false}) async {
    final window = _resolveWindow();
    if (window == null) return;
    window.setIgnoreMouseEvents(ignore, ignore && forward);
  }

  /// Switches the overlay into the temporary screen-cursor presenter rect:
  /// saves the current outer bounds, makes the window transparent +
  /// always-on-top + click-through, and moves/resizes it around [target]
  /// (top-left of the presenter rect).
  ///
  /// Idempotent while presenting: a second call only moves the presenter
  /// window and keeps the original saved bounds.
  @override
  Future<void> enterCursorPresenter(Rect presenterBounds) async {
    final window = _resolveWindow();
    if (window == null) return;
    _presenterSavedBounds ??= window.bounds.toRect();
    window.isAlwaysOnTop = true;
    window.setIgnoreMouseEvents(true, true);
    window.bounds = presenterBounds.toNative();
    window.showInactive();
  }

  /// Restores the bounds saved by [enterCursorPresenter] and turns
  /// click-through back off. Safe no-op when not presenting.
  @override
  Future<void> exitCursorPresenter() async {
    final saved = _presenterSavedBounds;
    if (saved == null) return;
    _presenterSavedBounds = null;
    final window = _resolveWindow();
    if (window == null) return;
    window.bounds = saved.toNative();
    window.setIgnoreMouseEvents(false, false);
    window.showInactive();
  }

  /// How long the Windows session has been idle (time since the last keyboard
  /// or mouse input), used to decide when automatic roaming is allowed.
  ///
  /// Reported from `GetLastInputInfo` / `GetTickCount` through direct Dart FFI;
  /// session-specific, so input in any window of this session resets it.
  /// Returns [Duration.zero] on any failure or on a non-Windows host, which the
  /// caller treats as "user is active" so roaming fails closed.
  Future<Duration> getSystemIdleDuration() async => _IdleProbe.read();

  @override
  Future<Rect?> getWorkArea() async {
    final displayManager = na.DisplayManager.instance;
    final display = displayManager.getPrimary();
    if (display != null) return display.workArea.toRect();
    final all = displayManager.getAll();
    if (all.isEmpty) return null;
    return all.first.workArea.toRect();
  }

  Future<void> resetToBottomRight(Size windowSize) async {
    final workArea = await getWorkArea();
    if (workArea == null) return;
    final x = (workArea.right - windowSize.width - edgeMargin).clamp(
      workArea.left,
      workArea.left + (workArea.width - windowSize.width).clamp(0, double.infinity),
    );
    final y = (workArea.bottom - windowSize.height - edgeMargin).clamp(
      workArea.top,
      workArea.top + (workArea.height - windowSize.height).clamp(0, double.infinity),
    );
    await setPosition(Offset(x.toDouble(), y.toDouble()));
  }

  Future<void> startDragging() async {
    final window = _resolveWindow();
    if (window == null) return;
    window.startDragging();
  }

  Future<void> close() async {
    final window = _resolveWindow();
    if (window != null && window.close()) return;
    // Fallback: make sure the process actually exits if the close request was
    // refused for any reason.
    exit(0);
  }
}
