import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

/// World-space half-extent of the volume the cursor is allowed to travel in.
///
/// The scene frames roughly a 1.5 unit tall composition (see
/// `GeraldSceneController`), so a target offset inside this box always stays
/// comfortably inside the window while still reading as a pointer moving
/// around Gerald rather than pinned to the centre.
const double kCueTargetExtent = 0.42;

/// Smallest rendered world radius of the 3D pointer, before pulses.
const double kCueMinRadius = 0.10;

/// Largest rendered world radius of the 3D pointer, before pulses.
const double kCueMaxRadius = 0.16;

/// Depth offset that keeps the pointer slightly in front of the spheres
/// (the camera looks down +Z from negative Z, so larger Z is nearer).
const double kCursorDepthOffset = 0.62;

/// Which kind of pointer gesture a tool call represents.
///
/// The mapping is deliberately honest: a tool that only reads data never
/// produces a cue, because Gerald is not touching the pointer for it.
enum ToolVisualAction {
  /// Pointer travels to a position, no button involved.
  move,

  /// Pointer travels to a position and presses a button.
  click,

  /// Pointer stays near its target while scrolling.
  scroll,

  /// Repeated small taps, as if typing.
  type,

  /// A short keyboard/wiggle gesture at the pointer.
  key,

  /// Pointer sweeps in from the edge of the scene and back out.
  navigate,
}

/// Mouse button a click cue represents, when the tool told us one.
enum ToolVisualButton { left, middle, right, none }

/// Provider-neutral description of the pointer gesture Gerald is performing.
///
/// Security: this type is the *only* thing the tool layer is allowed to hand
/// to the visual layer. It carries a tool name, an action kind, an optional
/// button kind, a bounded sequence number, and — **only** for
/// `input_mouse_move` / `input_mouse_click` — the two integers of the pointer
/// destination. It never carries raw argument strings, selectors, URLs, page
/// text or anything else the model wrote, so it can never leak a tool argument
/// into the scene layer, a log line or a widget key.
@immutable
class ToolVisualCue {
  const ToolVisualCue({
    required this.toolName,
    required this.action,
    this.sequence = 0,
    this.rawX,
    this.rawY,
    this.button = ToolVisualButton.none,
    this.onScreen = false,
  });

  /// Name of the tool whose execution this cue visualises.
  final String toolName;

  /// Gesture kind, derived from [toolName] only.
  final ToolVisualAction action;

  /// Monotonic per-tool-call counter, used to tell two identical calls apart.
  final int sequence;

  /// Raw pointer X destination in source-screen pixels, when the tool has one.
  final int? rawX;

  /// Raw pointer Y destination in source-screen pixels, when the tool has one.
  final int? rawY;

  /// Which mouse button a click cue presses.
  final ToolVisualButton button;

  /// True when [rawX]/[rawY] address a real desktop point that the
  /// screen-level cursor presenter should show the 3D pointer at.
  ///
  /// Companion-scene cues leave this false: their coordinates are only a
  /// squash into the little companion window's travel box. A post-call
  /// landing cue built from a browser pointer result sets it true, as do
  /// desktop `input_mouse_move` / `input_mouse_click` / `input_mouse_scroll`
  /// calls with coordinates.
  final bool onScreen;

  /// True when this cue carries a pointer destination to glide toward.
  ///
  /// Browser clicks address elements rather than coordinates, so they usually
  /// have none and fall back to a computed target instead.
  bool get hasRawTarget => rawX != null || rawY != null;

  /// The bounded screen point this cue targets, when it is a real screen
  /// point (both coordinates present and [onScreen] set).
  CueScreenPoint? get onScreenPoint {
    final x = rawX;
    final y = rawY;
    if (!onScreen || x == null || y == null) return null;
    return CueScreenPoint(x: x, y: y);
  }

  /// Identity of the gesture, ignoring [sequence].
  ///
  /// Two consecutive calls of the same `browser_click` share an identity, which
  /// lets the scene treat them as one continuous gesture instead of restarting
  /// the motion, so rapid repeated clicks do not strobe.
  Object get identity => Object.hash(
    toolName,
    action,
    rawX,
    rawY,
    button,
    onScreen,
  );

  @override
  String toString() =>
      'ToolVisualCue($toolName, $action, seq: $sequence, '
      'raw: ${rawX ?? '-'},${rawY ?? '-'}, button: ${button.name}'
      '${onScreen ? ', onScreen' : ''})';
}

/// Maps a tool name to the gesture it represents, or null when the tool does
/// not move the pointer at all (filesystem, shell, window listing, …).
///
/// Pure and total: matching is exact on the canonical tool name, so a
/// malformed or unknown name honestly yields "no cue" instead of a guess.
ToolVisualAction? toolVisualActionForName(String toolName) {
  switch (toolName.trim()) {
    case 'input_mouse_move':
      return ToolVisualAction.move;
    case 'input_mouse_click':
    case 'input_mouse_click_series':
    case 'input_mouse_click_parallel':
    case 'browser_click':
      return ToolVisualAction.click;
    case 'input_mouse_scroll':
    case 'browser_scroll':
      return ToolVisualAction.scroll;
    case 'input_type_text':
    case 'browser_type_text':
      return ToolVisualAction.type;
    case 'input_press_key':
    case 'input_hotkey':
    case 'browser_press_key':
      return ToolVisualAction.key;
    case 'browser_open_tab':
    case 'browser_navigate':
    case 'browser_search':
    case 'browser_switch_tab':
      return ToolVisualAction.navigate;
    default:
      return null;
  }
}

/// Builds the cue for one tool call, or null when the tool has no visual cue.
///
/// Only the two integer pointer coordinates are read from [arguments]; every
/// other entry is ignored here. Coordinates are range-checked against
/// [kMaxCueCoordinate] so a nonsense value can never reach the scene graph as
/// NaN/Infinity or as an oversized number.
ToolVisualCue? buildToolVisualCue({
  required String toolName,
  required Map<String, Object?> arguments,
  required int sequence,
}) {
  final action = toolVisualActionForName(toolName);
  if (action == null) return null;

  // Only the desktop pointer tools address real screen coordinates. Browser
  // tools take selectors/refs, so their numeric arguments must never be
  // mistaken for a pointer position.
  final canonical = toolName.trim();
  final isBatchClick = canonical == 'input_mouse_click_series' ||
      canonical == 'input_mouse_click_parallel';
  final takesCoordinates = canonical == 'input_mouse_move' ||
      canonical == 'input_mouse_click' ||
      canonical == 'input_mouse_scroll' ||
      isBatchClick;

  var rawX = takesCoordinates ? _boundedCoordinate(arguments['x']) : null;
  var rawY = takesCoordinates ? _boundedCoordinate(arguments['y']) : null;
  // Batch clicks address a points list; the first point anchors the presenter.
  // Parallel clicks land at every point at once, but the single presenter
  // window can only be in one place, so the splash shows at the first target
  // - documented honestly in the tool catalogue entry.
  if (isBatchClick && rawX == null && rawY == null) {
    final points = arguments['points'];
    if (points is List && points.isNotEmpty) {
      final first = points.first;
      if (first is Map) {
        rawX = _boundedCoordinate(first['x']);
        rawY = _boundedCoordinate(first['y']);
      }
    }
  }

  return ToolVisualCue(
    toolName: canonical,
    action: action,
    sequence: sequence,
    rawX: rawX,
    rawY: rawY,
    button: action == ToolVisualAction.click
        ? _buttonFor(arguments['button'])
        : ToolVisualButton.none,
    // A real screen point only when both integers are present: a lone x or y
    // would otherwise pin the presenter to an edge.
    onScreen: rawX != null && rawY != null,
  );
}

/// Builds the short post-call landing cue for a browser pointer tool that
/// returned a bounded screen point.
///
/// Returns null when the tool has no cue action or the point is absent. The
/// cue carries no coordinates when [point] is null, so callers can also ask
/// "is this a landing-capable tool?" without inventing a point.
ToolVisualCue? buildLandingCue({
  required String toolName,
  required CueScreenPoint? point,
  required int sequence,
}) {
  final action = toolVisualActionForName(toolName);
  if (action == null || point == null) return null;
  final x = point.x.clamp(-kMaxCueCoordinate, kMaxCueCoordinate);
  final y = point.y.clamp(-kMaxCueCoordinate, kMaxCueCoordinate);
  return ToolVisualCue(
    toolName: toolName.trim(),
    action: action,
    sequence: sequence,
    rawX: x,
    rawY: y,
    onScreen: true,
  );
}

/// Extracts a bounded screen point from a tool result payload.
///
/// Security: this reads **only** the whitelisted numeric keys — `screen_x` /
/// `screen_y`, `screenX` / `screenY`, or a nested `screen: {x, y}` — plus the
/// same shape under `result` / `structuredContent` wrappers. Nothing else in
/// the payload (selectors, URLs, text, tokens…) is read, so the visual layer
/// can never receive anything but two bounded integers from a tool result.
CueScreenPoint? extractCueScreenPoint(Object? payload) {
  Object? decoded = payload;
  if (decoded is String) {
    final trimmed = decoded.trim();
    if (!trimmed.startsWith('{')) return null;
    try {
      decoded = jsonDecode(trimmed);
    } on FormatException {
      return null;
    }
  }
  if (decoded is! Map) return null;
  final direct = _screenPointFromMap(decoded);
  if (direct != null) return direct;
  for (final key in const ['result', 'structuredContent']) {
    final inner = decoded[key];
    if (inner is Map) {
      final nested = _screenPointFromMap(inner);
      if (nested != null) return nested;
    } else if (inner is String) {
      final nested = extractCueScreenPoint(inner);
      if (nested != null) return nested;
    }
  }
  return null;
}

CueScreenPoint? _screenPointFromMap(Map<dynamic, dynamic> map) {
  final snakeX = _boundedCoordinate(map['screen_x']);
  final snakeY = _boundedCoordinate(map['screen_y']);
  if (snakeX != null && snakeY != null) {
    return CueScreenPoint(x: snakeX, y: snakeY);
  }
  final camelX = _boundedCoordinate(map['screenX']);
  final camelY = _boundedCoordinate(map['screenY']);
  if (camelX != null && camelY != null) {
    return CueScreenPoint(x: camelX, y: camelY);
  }
  final screen = map['screen'];
  if (screen is Map) {
    final x = _boundedCoordinate(screen['x']);
    final y = _boundedCoordinate(screen['y']);
    if (x != null && y != null) return CueScreenPoint(x: x, y: y);
  }
  return null;
}

/// A bounded screen-pixel point a pointer action targets.
///
/// Carries only two clamped integers, never anything the model wrote.
@immutable
class CueScreenPoint {
  const CueScreenPoint({required this.x, required this.y});

  final int x;
  final int y;

  @override
  bool operator ==(Object other) =>
      other is CueScreenPoint && other.x == x && other.y == y;

  @override
  int get hashCode => Object.hash(x, y);

  @override
  String toString() => 'CueScreenPoint($x, $y)';
}

/// Largest magnitude accepted for a raw pointer coordinate (10,000 px).
const int kMaxCueCoordinate = 10000;

int? _boundedCoordinate(Object? value) {
  int? parsed;
  if (value is int) {
    parsed = value;
  } else if (value is double) {
    if (!value.isFinite) return null;
    parsed = value.round();
  } else if (value is String) {
    parsed = int.tryParse(value.trim());
  }
  if (parsed == null) return null;
  return parsed.clamp(-kMaxCueCoordinate, kMaxCueCoordinate);
}

ToolVisualButton _buttonFor(Object? value) {
  if (value is! String) return ToolVisualButton.none;
  switch (value.trim().toLowerCase()) {
    case 'left':
      return ToolVisualButton.left;
    case 'middle':
      return ToolVisualButton.middle;
    case 'right':
      return ToolVisualButton.right;
    default:
      return ToolVisualButton.none;
  }
}

/// Reference distance (in source pixels) at which a raw pointer coordinate is
/// "well out toward the edge": one [kCueVirtualAxisExtent] maps to ~0.63 of the
/// travel box, so a pointer at the edge of a 1920 px desktop lands near the
/// rim of the scene without ever leaving it.
///
/// v1 has no screen-size telemetry, so this single constant stands in for
/// "half a desktop"; it only has to be monotonic, not exact.
const double kCueVirtualAxisExtent = 1200.0;

/// Normalises a raw source pixel coordinate to `-1 .. 1`.
///
/// v1 has no screen-size telemetry, so this is a monotonic, bounded squash
/// rather than a true mapping: `1 - e^(-|x| / extent)` is strictly increasing
/// (a 4K pointer still moves further than a 1080p one), approaches but never
/// exceeds ±1, keeps the sign, and sends missing/non-finite input to the
/// centre. A pointer therefore always stays inside the travel box.
double normalizeRawAxis(num? value) {
  if (value == null || !value.isFinite) return 0.0;
  final raw = value.toDouble();
  final mapped = 1.0 - math.exp(-raw.abs() / kCueVirtualAxisExtent);
  return raw < 0 ? -mapped : mapped;
}

/// Deterministic target slot for cues that carry no pointer coordinates.
///
/// Browser tools address elements, not pixels, so the pointer needs a plausible
/// place to be. Successive calls step around a ring so the motion is visible
/// instead of the pointer sitting still.
int _slotIndex(ToolVisualCue cue) {
  final base = switch (cue.action) {
    ToolVisualAction.move => 0,
    ToolVisualAction.click => 1,
    ToolVisualAction.scroll => 2,
    ToolVisualAction.type => 3,
    ToolVisualAction.key => 4,
    ToolVisualAction.navigate => 5,
  };
  return base + cue.sequence;
}

/// Number of distinct slots on the deterministic ring.
const int _slotCount = 7;

/// Unit vector on the deterministic ring for slot [index]: cosine on X, sine on
/// Y, so the seven slots spread around the frame instead of lining up on an
/// axis and any two consecutive slots are visibly far apart.
List<double> _slotVector(int index) {
  final angle = (index % _slotCount) * (2 * math.pi / _slotCount) + 0.6;
  return <double>[math.cos(angle), math.sin(angle)];
}

/// X of the target the pointer glides toward for [cue], in world units
/// relative to the scene centre. Always within ±[kCueTargetExtent].
///
/// Exactly one input determines the target, in priority order:
///  1. explicit pointer coordinates (desktop pointer tools),
///  2. an unpinned deterministic slot for everything else.
///
/// Navigate cues get a slot at the full extent on purpose: their sweep
/// animation carries the pointer from that edge toward the centre and back
/// out, while every other gesture uses a slightly tighter ring.
double cueTargetX(ToolVisualCue cue) {
  if (cue.hasRawTarget) return normalizeRawAxis(cue.rawX) * kCueTargetExtent;
  final slot = _slotVector(_slotIndex(cue));
  final scale = cue.action == ToolVisualAction.navigate ? 1.0 : 0.72;
  return slot[0] * kCueTargetExtent * scale;
}

/// Y of the target the pointer glides toward for [cue]. See [cueTargetX].
double cueTargetY(ToolVisualCue cue) {
  if (cue.hasRawTarget) return normalizeRawAxis(cue.rawY) * kCueTargetExtent;
  final slot = _slotVector(_slotIndex(cue));
  final scale = cue.action == ToolVisualAction.navigate ? 1.0 : 0.72;
  return slot[1] * kCueTargetExtent * scale;
}

/// Pure, GPU-free placement of the pointer for one frame.
@immutable
class CursorPlacement {
  const CursorPlacement({
    required this.x,
    required this.y,
    required this.z,
    required this.radius,
    required this.visible,
    required this.spinRadians,
  });

  /// World-space position of the pointer's centre.
  final double x;
  final double y;
  final double z;

  /// Rendered world radius, already multiplied by the appearance scale and the
  /// current gesture pulse. Zero means "fully hidden".
  final double radius;

  /// Whether anything should be drawn at all.
  final bool visible;

  /// Spin around the pointer's own Z axis, radians (the "wobble").
  final double spinRadians;

  @override
  String toString() =>
      'CursorPlacement(x: $x, y: $y, z: $z, radius: $radius, '
      'visible: $visible, spin: $spinRadians)';
}

/// Frame-rate-independent visual choreography for the 3D pointer.
///
/// This class holds **no** renderer state: it is plain math over the current
/// cue and elapsed seconds, which is exactly why it can be unit tested without
/// a GPU. `GeraldSceneController` feeds it a delta and copies the resulting
/// [CursorPlacement] onto the cursor pivot chain once per frame.
///
/// Honesty model: the cue is emitted by `AgentToolLoop` immediately before
/// `runtime.callTool` and cleared as soon as the call returns, so the pointer
/// moves for exactly as long as the tool is running — no more, no less. When
/// the cue clears, the pointer eases back toward the centre and fades to zero
/// radius instead of freezing mid-gesture.
class CursorCueChoreography {
  /// Frames per second assumed when reporting a recommended tick delta.
  static const double recommendedTickFps = 60.0;

  /// Exponential rate at which the pointer glides to its target, 1/s.
  static const double moveRate = 9.0;

  /// Faster rate used for the navigate sweep (snappy, not sluggish), 1/s.
  static const double sweepRate = 13.0;

  /// Exponential rate for the appearance scale, 1/s.
  static const double appearRate = 16.0;

  /// Full travel time of one navigate sweep, seconds.
  static const double sweepSeconds = 0.85;

  /// Depth of the pointer in front of the composition centre.
  static const double depth = kCursorDepthOffset;

  /// Rendered radius the pointer settles at before any pulse.
  static const double baseRadius =
      kCueMinRadius + (kCueMaxRadius - kCueMinRadius) * 0.6;

  double _x = 0.0;
  double _y = 0.0;
  double _appear = 0.0;
  double _clock = 0.0;
  double _spin = 0.0;
  int _lastSequence = -1;

  /// Elapsed seconds since the current cue started.
  double get elapsedSeconds => _clock;

  /// Advances the choreography by [dt] seconds under [cue].
  ///
  /// Safe to call every frame with the same cue, with a null cue, or with a
  /// huge/stale [dt] (it is clamped to one 0.1 s step so a stalled frame cannot
  /// teleport the pointer). While [cue] is null the pointer glides back to the
  /// centre and shrinks away, so the fade always ends fully hidden.
  ///
  /// The pointer never travels outside the ±[kCueTargetExtent] box: every
  /// target comes from [cueTargetX] / [cueTargetY], which clamp.
  CursorPlacement step(ToolVisualCue? cue, double dt) {
    final stepSeconds = dt.isFinite ? dt.clamp(0.0, 0.1) : 0.0;
    _clock += stepSeconds;

    // A new call restarts the gesture clock, so each call gets its own
    // gesture; re-reading the same cue keeps the current one flowing.
    if (cue != null && cue.sequence != _lastSequence) {
      _lastSequence = cue.sequence;
      _clock = 0.0;
    }
    if (cue == null) _lastSequence = -1;

    final active = cue != null;
    final targetAppear = active ? 1.0 : 0.0;
    final appearBlend = 1.0 - math.exp(-appearRate * stepSeconds);
    _appear += (targetAppear - _appear) * appearBlend;
    if (!active && _appear < 0.002) _appear = 0.0;
    if (active && _appear > 0.998) _appear = 1.0;

    double targetX = 0.0;
    double targetY = 0.0;
    double rate = moveRate;
    var bob = 0.0;
    var pulse = 1.0;
    var spin = 0.0;

    if (cue != null) {
      final tx = cueTargetX(cue);
      final ty = cueTargetY(cue);
      final t = _clock;

      switch (cue.action) {
        case ToolVisualAction.move:
          targetX = tx;
          targetY = ty;
        case ToolVisualAction.click:
          targetX = tx;
          targetY = ty;
          // Short press/pulse shortly after the glide starts, then a settle.
          pulse = _pressPulse(t, start: 0.10, hold: 0.05, decay: 0.16, depth: 0.22);
          rate = moveRate * 1.15;
        case ToolVisualAction.scroll:
          targetX = tx;
          targetY = ty;
          // Vertical bob around the target, continuous while scrolling.
          bob = math.sin(t * 2 * math.pi * 1.6) * 0.030 * _attack(t);
        case ToolVisualAction.type:
          targetX = tx;
          targetY = ty;
          // Repeated small taps: a looping 9 Hz pulse train plus a tiny jitter.
          pulse = 1.0 - 0.09 * _loopTaps(t, 9.0);
          bob = math.sin(t * 2 * math.pi * 3.0) * 0.007;
        case ToolVisualAction.key:
          targetX = tx;
          targetY = ty;
          pulse = 1.0 - 0.06 * _loopTaps(t, 5.0);
          spin = math.sin(t * 2 * math.pi * 4.0) * 0.16 * _attack(t);
        case ToolVisualAction.navigate:
          // Sweep from the edge slot toward the centre, then back out.
          rate = sweepRate;
          // The sweep repeats on a slow 1.7 s cycle so a long navigation is
          // still visibly a sweep rather than a frozen pointer in the middle.
          final phase = (t % (sweepSeconds * 2)) / sweepSeconds;
          final u = phase <= 1.0 ? phase : 2.0 - phase;
          final eased = 1.0 - math.pow(1.0 - u, 3).toDouble();
          // 1.0 at the edge, 0.12 at the centre.
          final radial = 1.0 - 0.88 * eased;
          targetX = tx * radial;
          targetY = ty * radial;
          pulse = 1.0 + 0.08 * math.sin(u * math.pi);
      }
    }

    final blend = 1.0 - math.exp(-rate * stepSeconds);
    _x += (targetX - _x) * blend;
    _y += ((targetY + bob) - _y) * blend;
    _spin += (spin - _spin) * appearBlend;

    final radius = _appear * baseRadius * pulse;
    final visible = radius > 0.0005;
    return CursorPlacement(
      x: _x,
      y: _y,
      z: depth,
      radius: visible ? radius : 0.0,
      visible: visible,
      spinRadians: _spin,
    );
  }

  /// Drops all motion state; used when the controller tears down.
  void reset() {
    _x = 0.0;
    _y = 0.0;
    _appear = 0.0;
    _clock = 0.0;
    _spin = 0.0;
    _lastSequence = -1;
  }

  /// Attack envelope for secondary motion: ramps in over 0.08 s so a gesture
  /// starts from rest instead of snapping into a sine.
  static double _attack(double t) {
    if (t <= 0) return 0.0;
    return (t / 0.08).clamp(0.0, 1.0);
  }

  /// One press pulse: holds for [start] seconds, presses for [hold], then eases
  /// back over [decay]. Returns 1.0 outside the pulse window.
  static double _pressPulse(
    double t, {
    required double start,
    required double hold,
    required double decay,
    required double depth,
  }) {
    if (t <= start) return 1.0;
    final pressed = t - start;
    if (pressed <= hold) return 1.0 - depth;
    final after = pressed - hold;
    if (after >= decay) return 1.0;
    return 1.0 - depth * (1.0 - after / decay);
  }

  /// Looping tap train, 0..1: [hz] taps per second as a squared positive sine,
  /// so the pointer keeps tapping for as long as the tool is running.
  static double _loopTaps(double t, double hz) {
    final s = math.sin(t * 2 * math.pi * hz);
    return s <= 0 ? 0.0 : s * s;
  }
}

/// Small helper for tests and callers that want the per-frame tick delta a
/// `SceneView` would produce, derived from a wall-clock [elapsed] and the
/// previous reading.
double cueTickDelta(Duration elapsed, Duration previous) {
  final micros = elapsed.inMicroseconds - previous.inMicroseconds;
  if (micros <= 0) return 0.0;
  return micros / Duration.microsecondsPerSecond;
}

/// Convenience: the tool names that produce a cue, in the order the mapping
/// documents them. Used by tests and diagnostics; never shown to the model.
List<String> get cueToolNames => const <String>[
  'input_mouse_move',
  'input_mouse_click',
  'input_mouse_scroll',
  'input_type_text',
  'input_press_key',
  'input_hotkey',
  'browser_click',
  'browser_scroll',
  'browser_type_text',
  'browser_press_key',
  'browser_open_tab',
  'browser_navigate',
  'browser_search',
  'browser_switch_tab',
];

/// Whether [toolName] produces any visual cue at all.
bool toolHasVisualCue(String toolName) =>
    toolVisualActionForName(toolName) != null;

/// Visible for tests: exposes the deterministic target computation without
/// touching the scene graph.
@visibleForTesting
({double x, double y}) cueTargetFor(ToolVisualCue cue) =>
    (x: cueTargetX(cue), y: cueTargetY(cue));
