import 'dart:math' as math;
import 'dart:ui' show Offset, Rect, Size;

/// A screen-space circle covering pixels that must stay clickable.
///
/// The companion is built from spheres (and an optional 3D pointer), each of
/// which projects to a circle on screen, so one analytic circle per body is an
/// exact-enough footprint with no GPU readback anywhere.
class HitCircle {
  const HitCircle({
    required this.centerX,
    required this.centerY,
    required this.radius,
  });

  /// Centre in viewport-logical pixels (0,0 = viewport top-left).
  final double centerX;
  final double centerY;

  /// Radius in viewport-logical pixels.
  final double radius;

  /// Whether [point] (viewport-logical) falls inside this circle.
  bool contains(Offset point) {
    if (radius <= 0.0) return false;
    final dx = point.dx - centerX;
    final dy = point.dy - centerY;
    return dx * dx + dy * dy <= radius * radius;
  }

  bool approximatelyEquals(HitCircle other, {double tolerance = 0.5}) {
    return (centerX - other.centerX).abs() <= tolerance &&
        (centerY - other.centerY).abs() <= tolerance &&
        (radius - other.radius).abs() <= tolerance;
  }

  @override
  String toString() => 'HitCircle(cx: $centerX, cy: $centerY, r: $radius)';
}

/// Projects a world-space sphere to its logical-pixel footprint circle.
///
/// A pinhole projection maps a sphere centred on the view axis to a circle
/// whose screen radius is `worldRadius * (viewportHeight / 2) / (tan(fovY/2) *
/// depth)`; off-axis spheres project to slightly eccentric shapes, so the
/// centre radius is used, which errs on the safe (clickable) side.
///
/// Returns null when the sphere is at or behind the camera plane (`depth <=
/// 0`) or when the inputs are degenerate.
HitCircle? sphereToHitCircle({
  required Size viewSize,
  required double fovRadiansY,
  required Offset centerScreen,
  required double depth,
  required double worldRadius,
}) {
  if (viewSize.height <= 0.0 || depth <= 1e-6 || worldRadius <= 0.0) {
    return null;
  }
  final tanHalf = math.tan(fovRadiansY * 0.5);
  if (!tanHalf.isFinite || tanHalf <= 0.0) return null;
  final radius = worldRadius * (viewSize.height * 0.5) / (tanHalf * depth);
  if (!centerScreen.dx.isFinite ||
      !centerScreen.dy.isFinite ||
      !radius.isFinite ||
      radius <= 0.0) {
    return null;
  }
  return HitCircle(
    centerX: centerScreen.dx,
    centerY: centerScreen.dy,
    radius: radius,
  );
}

/// Compact description of which viewport pixels are clickable.
///
/// Two families of shapes, both in viewport-logical coordinates:
///  * [regions] — interactive widgets (approval card, settings panel, status
///    bubble). They always win over everything else.
///  * [footprint] — the rendered companion's screen-space circles, which is
///    also the drag surface.
///
/// Everything else in the viewport is fully transparent and must let clicks
/// fall through to the window behind (when [enabled] is true).
class ViewportHitMask {
  const ViewportHitMask({
    this.enabled = false,
    this.size = Size.zero,
    this.regions = const <Rect>[],
    this.footprint = const <HitCircle>[],
  });

  /// The mask that makes the whole window clickable (the native default).
  static const ViewportHitMask disabled = ViewportHitMask();

  /// Whether per-pixel click-through is active. When false the native side
  /// reports HTCLIENT for every point, i.e. exactly the pre-feature behavior.
  final bool enabled;

  /// Logical size of the viewport the coordinates refer to. The native side
  /// maps its physical client rectangle onto this, so DPI scaling and
  /// multi-monitor coordinates never leak into the mask.
  final Size size;

  /// Interactive widget rectangles (logical, viewport-relative).
  final List<Rect> regions;

  /// Rendered-model circles (logical, viewport-relative).
  final List<HitCircle> footprint;

  /// Whether the mask carries usable geometry at all.
  bool get isUsable =>
      size.width.isFinite &&
      size.height.isFinite &&
      size.width > 0 &&
      size.height > 0;

  /// Whether [point] (logical, viewport-relative) must receive the mouse.
  ///
  /// Interactive regions win over the model footprint; zero-area regions are
  /// ignored so a collapsed hidden widget can never claim the pointer.
  bool contains(Offset point) {
    if (!isUsable) return false;
    for (final region in regions) {
      if (region.width <= 0.0 || region.height <= 0.0) continue;
      if (point.dx >= region.left &&
          point.dx < region.right &&
          point.dy >= region.top &&
          point.dy < region.bottom) {
        return true;
      }
    }
    for (final circle in footprint) {
      if (circle.contains(point)) return true;
    }
    return false;
  }

  /// Whether a click at [point] should fall through to the window behind.
  ///
  /// A disabled mask never lets anything through (whole-window clickable), and
  /// neither does a mask with no usable geometry.
  bool passesThrough(Offset point) => enabled && isUsable && !contains(point);

  /// Wire format pushed to the runner. Flat lists keep the message tiny:
  /// `r` is `[left, top, width, height, ...]`, `c` is `[cx, cy, r, ...]`.
  Map<String, Object?> toPayload() {
    final rects = <double>[];
    for (final region in regions) {
      if (region.width <= 0.0 || region.height <= 0.0) continue;
      rects
        ..add(region.left)
        ..add(region.top)
        ..add(region.width)
        ..add(region.height);
    }
    final circles = <double>[];
    for (final circle in footprint) {
      if (circle.radius <= 0.0) continue;
      circles
        ..add(circle.centerX)
        ..add(circle.centerY)
        ..add(circle.radius);
    }
    return <String, Object?>{
      'enabled': enabled && isUsable,
      'w': size.width,
      'h': size.height,
      'r': rects,
      'c': circles,
    };
  }

  /// Structural equality, used to push only when something actually changed.
  bool sameAs(ViewportHitMask other) {
    if (enabled != other.enabled ||
        size != other.size ||
        regions.length != other.regions.length ||
        footprint.length != other.footprint.length) {
      return false;
    }
    for (var i = 0; i < regions.length; i++) {
      if (regions[i] != other.regions[i]) return false;
    }
    for (var i = 0; i < footprint.length; i++) {
      if (!footprint[i].approximatelyEquals(other.footprint[i])) return false;
    }
    return true;
  }

  @override
  String toString() =>
      'ViewportHitMask(enabled: $enabled, size: $size, '
      'regions: ${regions.length}, footprint: ${footprint.length})';
}
