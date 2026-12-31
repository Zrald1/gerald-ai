import 'dart:ui' show Offset, Rect, Size;

import '../window/screen_cursor_presenter.dart' show CursorPresenterWindow;

/// No-op drop-in for `OverlayWindowService`.
///
/// Used when no native window channel is available (non-Windows hosts, unit /
/// widget tests) so the companion shell can mount without touching Win32.
/// Mirrors the public contract of `lib/window/overlay_window_service.dart`.
class NullOverlayWindowService implements CursorPresenterWindow {
  /// Not `const`: the class records call arguments in mutable fields used as
  /// spies by tests, and a const constructor is only legal when every field is
  /// final.
  NullOverlayWindowService({
    this.workArea = const Rect.fromLTWH(0, 0, 1920, 1040),
    this.initialPosition = const Offset(1480, 560),
    this.idleDuration = Duration.zero,
  });

  /// Synthetic primary-display work area reported to [getWorkArea].
  final Rect workArea;

  /// Position returned by [getPosition] before any [setPosition] call.
  final Offset initialPosition;

  /// Stand-in for the Win32 session idle time. Defaults to [Duration.zero],
  /// i.e. "the user is active right now", matching the real probe's
  /// fail-closed behaviour when Win32 is unavailable.
  Duration idleDuration;

  /// How many times [getSystemIdleDuration] was read (spy for tests that want
  /// to assert the caller polls slowly instead of per frame).
  int idleDurationReads = 0;

  /// Last values forwarded to [configureOverlay] (inspectable in tests).
  bool? lastTransparent;
  bool? lastConfiguredAlwaysOnTop;

  /// Last value forwarded to [setAlwaysOnTop].
  bool? lastAlwaysOnTop;

  /// Last position written through [setPosition] / [resetToBottomRight].
  Offset? lastPosition;

  /// Size passed to the most recent [resetToBottomRight].
  Size? lastResetWindowSize;

  /// Last outer bounds written through [setBounds] / model bounds.
  Rect? lastBounds;

  /// Last value forwarded to [setIgnoreMouseEvents].
  bool? lastIgnoreMouseEvents;

  /// Last `forward` flag forwarded alongside [lastIgnoreMouseEvents].
  bool? lastIgnoreMouseForward;

  /// Whether the service is in the temporary screen-cursor presenter mode.
  bool presenting = false;

  Offset? _position;
  Size _size = const Size(360, 420);
  Rect? _presenterSavedBounds;

  Future<void> configureOverlay({
    required bool transparent,
    required bool alwaysOnTop,
  }) async {
    lastTransparent = transparent;
    lastConfiguredAlwaysOnTop = alwaysOnTop;
  }

  @override
  Future<void> setAlwaysOnTop(bool value) async {
    lastAlwaysOnTop = value;
  }

  /// Mirrors [presenting]: whether the service is in cursor-presenter mode.
  @override
  bool get isPresenting => presenting;

  Future<void> setPosition(Offset position) async {
    _position = position;
    lastPosition = position;
  }

  Future<Offset?> getPosition() async => _position ?? initialPosition;

  /// Current outer bounds, synthesised from the tracked position and size.
  @override
  Future<Rect?> getBounds() async {
    final position = _position ?? initialPosition;
    return Rect.fromLTWH(
      position.dx,
      position.dy,
      _size.width,
      _size.height,
    );
  }

  /// Current outer size (starts at the default companion footprint).
  @override
  Future<Size?> getSize() async => _size;

  Future<void> setSize(Size size) async {
    _size = size;
    lastBounds = Rect.fromLTWH(
      (_position ?? initialPosition).dx,
      (_position ?? initialPosition).dy,
      size.width,
      size.height,
    );
  }

  Future<void> setBounds(Rect bounds) async {
    lastBounds = bounds;
    _position = bounds.topLeft;
    lastPosition = bounds.topLeft;
    _size = bounds.size;
  }

  Future<void> setIgnoreMouseEvents(bool ignore, {bool forward = false}) async {
    lastIgnoreMouseEvents = ignore;
    lastIgnoreMouseForward = ignore && forward;
  }

  @override
  Future<void> enterCursorPresenter(Rect presenterBounds) async {
    _presenterSavedBounds ??= await getBounds();
    presenting = true;
    await setBounds(presenterBounds);
    await setIgnoreMouseEvents(true, forward: true);
  }

  @override
  Future<void> exitCursorPresenter() async {
    final saved = _presenterSavedBounds;
    if (saved == null) return;
    _presenterSavedBounds = null;
    presenting = false;
    await setBounds(saved);
    await setIgnoreMouseEvents(false);
  }

  Future<Duration> getSystemIdleDuration() async {
    idleDurationReads++;
    return idleDuration;
  }

  @override
  Future<Rect?> getWorkArea() async => workArea;

  Future<void> resetToBottomRight(Size windowSize) async {
    lastResetWindowSize = windowSize;
    _position = Offset(
      workArea.right - windowSize.width - 24,
      workArea.bottom - windowSize.height - 24,
    );
    lastPosition = _position;
  }

  Future<void> startDragging() async {}

  Future<void> close() async {}
}
