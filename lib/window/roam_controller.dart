import 'dart:ui' show Offset, Rect, Size;

/// Pure-Dart motion planner for Gerald's slow bottom-edge patrol.
///
/// The controller never touches the operating system; callers feed it the
/// current window position and the display work area and apply the returned
/// offset through `OverlayWindowService.setPosition`.
class RoamController {
  RoamController({this.speedPixelsPerSecond = 55, this.margin = 24})
    : assert(speedPixelsPerSecond > 0),
      assert(margin >= 0);

  /// Horizontal patrol speed in logical pixels per second.
  final double speedPixelsPerSecond;

  /// Inset kept from every edge of the work area so the taskbar never covers
  /// the window and the companion does not hug the screen border.
  final double margin;

  /// +1 moving right, -1 moving left. Starts moving left because the initial
  /// position is the bottom-right corner.
  double _direction = -1;

  /// Horizontal velocity sign currently applied by [nextPosition].
  int get direction => _direction < 0 ? -1 : 1;

  /// Bottom-right resting position inside [workArea] for a window of
  /// [windowSize], clamped when the window is larger than the available area.
  Offset initialPosition(Size windowSize, Rect workArea) {
    final bounds = _horizontalBounds(windowSize, workArea);
    final y = _bottomEdgeY(windowSize, workArea);
    final x = (workArea.right - margin - windowSize.width).clamp(
      bounds.minX,
      bounds.maxX,
    );
    _direction = -1;
    return Offset(x.toDouble(), y);
  }

  /// Next patrol position after [dtSeconds] of movement.
  ///
  /// The window stays glued to the bottom edge of the work area and slides
  /// horizontally at [speedPixelsPerSecond], reversing when it reaches the
  /// left or right inset boundary.
  Offset nextPosition({
    required Offset current,
    required Size windowSize,
    required Rect workArea,
    required double dtSeconds,
  }) {
    final bounds = _horizontalBounds(windowSize, workArea);
    final y = _bottomEdgeY(windowSize, workArea);
    var x = current.dx.clamp(bounds.minX, bounds.maxX).toDouble();

    if (!dtSeconds.isFinite || dtSeconds <= 0) {
      return Offset(x, y);
    }

    // Cap the integration step so a long stall (debugger pause, app resumed
    // after sleep) cannot teleport the window across the display.
    final step = speedPixelsPerSecond * (dtSeconds > 0.25 ? 0.25 : dtSeconds);
    var remaining = step;

    // Reflect off the boundaries until the step is consumed. Each pass either
    // finishes the step or bounces once off a wall and keeps the leftover
    // distance, so the travelled distance always equals [step].
    if (bounds.minX >= bounds.maxX) {
      return Offset(bounds.minX, y);
    }
    // A step can cross at most a handful of walls; the cap only exists so a
    // degenerate range (sub-pixel span with a huge step) cannot spin forever.
    var bounces = 0;
    while (remaining > 1e-12 && bounces < 64) {
      final next = x + _direction * remaining;
      if (next < bounds.minX) {
        remaining = bounds.minX - next;
        x = bounds.minX;
        _direction = 1;
        bounces++;
      } else if (next > bounds.maxX) {
        remaining = next - bounds.maxX;
        x = bounds.maxX;
        _direction = -1;
        bounces++;
      } else {
        x = next;
        remaining = 0;
      }
    }

    return Offset(x, y);
  }

  double _bottomEdgeY(Size windowSize, Rect workArea) {
    final target = workArea.bottom - margin - windowSize.height;
    final minY = workArea.top;
    final maxBottom = workArea.bottom - margin - windowSize.height;
    if (maxBottom < minY) {
      // Window taller than the usable work area: keep its top edge visible.
      return minY;
    }
    return target.clamp(minY, maxBottom).toDouble();
  }

  ({double minX, double maxX}) _horizontalBounds(
    Size windowSize,
    Rect workArea,
  ) {
    final minX = workArea.left + margin;
    var maxX = workArea.right - margin - windowSize.width;
    if (maxX < minX) {
      // Window wider than the work area (minus margins): pin to the left inset
      // rather than producing an inverted range.
      maxX = minX;
    }
    return (minX: minX, maxX: maxX);
  }
}
