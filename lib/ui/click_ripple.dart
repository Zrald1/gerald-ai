import 'dart:math' as math;

import 'package:flutter/animation.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import '../agent/tool_visual_cue.dart';

/// Duration of one ripple wave from spawn to fully faded.
const Duration kRippleWaveDuration = Duration(milliseconds: 720);

/// Number of staggered rings in one wave.
const int kRippleRingCount = 3;

/// Stagger between successive rings inside one wave, seconds.
const double kRippleRingStaggerSeconds = 0.09;

/// Cadence at which fresh waves spawn while a click cue stays active.
///
/// A series click paces real clicks at ~80 ms; spawning a wave roughly every
/// two clicks keeps the splashing honest without strobing the window.
const Duration kRippleRespawnCadence = Duration(milliseconds: 160);

/// Furthest ring radius as a fraction of the shortest canvas side.
///
/// The presenter window is 220 px square, so the outer ring peaks around
/// a 92 px radius - big enough to read as a splash, small enough to stay
/// inside the click-through presenter bounds.
const double kRippleMaxRadiusFraction = 0.42;

/// Pure progress of one ripple ring.
///
/// [t] is seconds since the wave spawned, [delay] the ring's stagger inside
/// the wave. Expansion is ease-out cubic - fast at the droplet impact,
/// settling as the ring widens, exactly how a water surface ripple behaves.
/// Opacity fades quadratically so the ring dissolves rather than popping out.
/// Before the delay the ring contributes nothing; after [durationSeconds]
/// it is gone.
({double radius, double opacity}) rippleRingState(
  double t, {
  required double delay,
  double durationSeconds = 0.72,
}) {
  final local = t - delay;
  if (local <= 0 || local >= durationSeconds) {
    return (radius: 0.0, opacity: 0.0);
  }
  final p = local / durationSeconds;
  final expansion = 1.0 - math.pow(1.0 - p, 3).toDouble();
  final fade = (1.0 - p) * (1.0 - p);
  return (radius: expansion, opacity: fade);
}

/// Pure brightness of the central droplet flash: a brief bright core at the
/// impact point that collapses within the first 140 ms of the wave.
double rippleFlashOpacity(double t) {
  if (t <= 0 || t >= 0.14) return 0.0;
  final p = t / 0.14;
  return (1.0 - p) * (1.0 - p);
}

/// One spawned wave, tracked by spawn time so several overlap honestly.
@immutable
class RippleWave {
  const RippleWave(this.spawnedAt);

  /// Seconds on the ripple clock when this wave appeared.
  final double spawnedAt;

  /// Whether this wave still paints anything at clock time [now].
  bool isAlive(double now) {
    final last = kRippleRingStaggerSeconds * (kRippleRingCount - 1) +
        kRippleWaveDuration.inMilliseconds / 1000.0;
    return now - spawnedAt < last;
  }
}

/// Paints every live wave as concentric water rings around [center].
///
/// Colors stay in the cyan-white water family with enough alpha to read over
/// both dark and bright application windows behind the transparent presenter.
class ClickRipplePainter extends CustomPainter {
  ClickRipplePainter({required this.waves, required this.now});

  final List<RippleWave> waves;
  final double now;

  static const Color _ringColor = Color(0xFF7FD8FF);
  static const Color _flashColor = Color(0xEAF2FCFF);

  @override
  void paint(Canvas canvas, Size size) {
    if (waves.isEmpty) return;
    final center = size.center(Offset.zero);
    final maxRadius = size.shortestSide * kRippleMaxRadiusFraction;
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round;
    for (final wave in waves) {
      final t = now - wave.spawnedAt;
      if (t < 0) continue;
      final flash = rippleFlashOpacity(t);
      if (flash > 0) {
        final flashPaint = Paint()
          ..style = PaintingStyle.fill
          ..color = _flashColor.withOpacity(flash * 0.9);
        canvas.drawCircle(center, maxRadius * 0.10 * (1.0 + t * 4.0), flashPaint);
      }
      for (var ring = 0; ring < kRippleRingCount; ring++) {
        final state = rippleRingState(
          t,
          delay: ring * kRippleRingStaggerSeconds,
        );
        if (state.opacity <= 0 || state.radius <= 0) continue;
        paint
          ..color = _ringColor.withOpacity(state.opacity * 0.85)
          ..strokeWidth = 3.2 - ring * 0.7;
        final radius = maxRadius * (0.12 + 0.88 * state.radius);
        canvas.drawCircle(center, radius, paint);
      }
    }
  }

  @override
  bool shouldRepaint(ClickRipplePainter oldDelegate) =>
      oldDelegate.now != now || !listEquals(oldDelegate.waves, waves);
}

/// Water-splash ripple overlay driven by the tool-cue channel.
///
/// While a click-action cue is active the overlay spawns a wave immediately
/// for each new cue sequence and keeps spawning at [kRippleRespawnCadence]
/// for as long as the click continues, so a series click reads as continuous
/// splashing at the real click point. When the cue clears, live waves finish
/// their expansion and fade instead of snapping away.
///
/// The ripple is centred in its canvas on purpose: the screen cursor
/// presenter positions the overlay window so the real click point is at the
/// window centre, so centring the splash here lands it exactly on the pixel
/// the tool clicked.
class ClickRippleOverlay extends StatefulWidget {
  const ClickRippleOverlay({super.key, required this.toolCue});

  /// The tool loop's cue notifier; only the action kind and sequence are read.
  final ValueListenable<ToolVisualCue?> toolCue;

  @override
  State<ClickRippleOverlay> createState() => ClickRippleOverlayState();
}

@visibleForTesting
class ClickRippleOverlayState extends State<ClickRippleOverlay>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ticker;
  final List<RippleWave> _waves = <RippleWave>[];
  double _clock = 0.0;
  double _lastSpawn = -1.0;
  int _lastSequence = -1;
  bool _disposed = false;

  /// Live waves, exposed for tests.
  List<RippleWave> get waves => List<RippleWave>.unmodifiable(_waves);

  @override
  void initState() {
    super.initState();
    _ticker = AnimationController(
      vsync: this,
      duration: const Duration(days: 1),
    )..addListener(_onTick);
    widget.toolCue.addListener(_onCueChanged);
    _onCueChanged();
  }

  @override
  void didUpdateWidget(covariant ClickRippleOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.toolCue != widget.toolCue) {
      oldWidget.toolCue.removeListener(_onCueChanged);
      widget.toolCue.addListener(_onCueChanged);
    }
  }

  bool get _clickActive {
    final cue = widget.toolCue.value;
    return cue != null && cue.action == ToolVisualAction.click;
  }

  void _onCueChanged() {
    if (_disposed) return;
    final cue = widget.toolCue.value;
    if (cue != null &&
        cue.action == ToolVisualAction.click &&
        cue.sequence != _lastSequence) {
      _lastSequence = cue.sequence;
      _spawnWave();
    }
    if (cue == null) _lastSequence = -1;
    _syncTicker();
  }

  void _syncTicker() {
    final needsPaint = _clickActive || _waves.isNotEmpty;
    if (needsPaint && !_ticker.isAnimating) {
      _ticker.repeat();
    } else if (!needsPaint && _ticker.isAnimating) {
      _ticker.stop();
    }
  }

  void _spawnWave() {
    _waves.add(RippleWave(_clock));
    _lastSpawn = _clock;
  }

  void _onTick() {
    if (_disposed) return;
    _clock += 1.0 / 60.0;
    if (_clickActive && _clock - _lastSpawn >= _cadenceSeconds()) {
      _spawnWave();
    }
    _waves.removeWhere((wave) => !wave.isAlive(_clock));
    _syncTicker();
    if (mounted) setState(() {});
  }

  double _cadenceSeconds() =>
      kRippleRespawnCadence.inMilliseconds / 1000.0;

  @override
  void dispose() {
    _disposed = true;
    widget.toolCue.removeListener(_onCueChanged);
    _ticker.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      child: CustomPaint(
        painter: ClickRipplePainter(waves: _waves, now: _clock),
        size: Size.infinite,
      ),
    );
  }
}
