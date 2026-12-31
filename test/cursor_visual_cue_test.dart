import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:gerald_overlay/agent/tool_visual_cue.dart';

/// Runs [seconds] of choreography at 60 fps and returns the last placement.
CursorPlacement _run(
  CursorCueChoreography choreography,
  ToolVisualCue? cue,
  double seconds, {
  double fps = 60.0,
}) {
  final step = 1.0 / fps;
  final frames = (seconds * fps).round();
  var placement = choreography.step(cue, step);
  for (var i = 1; i < frames; i++) {
    placement = choreography.step(cue, step);
  }
  return placement;
}

ToolVisualCue _cue(
  String tool, {
  int sequence = 1,
  int? x,
  int? y,
  ToolVisualAction? action,
}) {
  final resolved = action ?? toolVisualActionForName(tool)!;
  return ToolVisualCue(
    toolName: tool,
    action: resolved,
    sequence: sequence,
    rawX: x,
    rawY: y,
  );
}

void main() {
  group('pointer visibility', () {
    test('starts hidden and stays hidden while no tool is running', () {
      final choreography = CursorCueChoreography();
      for (var i = 0; i < 120; i++) {
        final placement = choreography.step(null, 1 / 60);
        expect(placement.visible, isFalse, reason: 'frame $i');
        expect(placement.radius, 0.0, reason: 'frame $i');
      }
    });

    test('appears within a few frames of a cue', () {
      final choreography = CursorCueChoreography();
      final cue = _cue('input_mouse_move', x: 400, y: 300);
      final placement = _run(choreography, cue, 0.25);
      expect(placement.visible, isTrue);
      expect(placement.radius, greaterThan(kCueMinRadius * 0.5));
    });

    test('radius stays inside the non-dominant 0.10-0.16 budget', () {
      final choreography = CursorCueChoreography();
      for (final tool in cueToolNames) {
        choreography.reset();
        final cue = _cue(tool, sequence: 3);
        var maxRadius = 0.0;
        var minRadius = double.infinity;
        for (var i = 0; i < 180; i++) {
          final placement = choreography.step(cue, 1 / 60);
          // Skip the first 0.4 s: that is the eased fade-in, where the pointer
          // is legitimately smaller than its steady-state size.
          if (i < 24 || !placement.visible) continue;
          maxRadius = math.max(maxRadius, placement.radius);
          minRadius = math.min(minRadius, placement.radius);
        }
        expect(minRadius, greaterThan(kCueMinRadius * 0.6), reason: tool);
        // A pulse may shave a little off, a navigate swell a little on, but the
        // pointer must never grow into a second sphere.
        expect(maxRadius, lessThan(kCueMaxRadius * 1.2), reason: tool);
      }
    });

    test('hides again after the cue clears', () {
      final choreography = CursorCueChoreography();
      final cue = _cue('input_mouse_click', x: 500, y: -100);
      final shown = _run(choreography, cue, 0.5);
      expect(shown.visible, isTrue);

      final hidden = _run(choreography, null, 1.0);
      expect(hidden.visible, isFalse);
      expect(hidden.radius, 0.0);
    });

    test('fades out instead of snapping to zero', () {
      final choreography = CursorCueChoreography();
      final cue = _cue('input_mouse_move', x: 800, y: 600);
      _run(choreography, cue, 0.5);

      // One frame after the cue clears the pointer is still slightly visible,
      // which is what makes the hide read as an ease rather than a pop.
      final firstFrame = choreography.step(null, 1 / 60);
      expect(firstFrame.visible, isTrue);
      expect(firstFrame.radius, greaterThan(0.0));
      expect(firstFrame.radius, lessThan(kCueMaxRadius));
    });
  });

  group('target and depth', () {
    test('sits slightly in front of the composition', () {
      final choreography = CursorCueChoreography();
      final placement = _run(
        choreography,
        _cue('input_mouse_move', x: 100, y: 100),
        0.5,
      );
      expect(placement.z, kCursorDepthOffset);
      expect(placement.z, greaterThan(0.0));
    });

    test('move glides to the requested point and stays there', () {
      final choreography = CursorCueChoreography();
      final cue = _cue('input_mouse_move', x: 1280, y: -640);
      final early = choreography.step(cue, 1 / 60);
      final target = cueTargetFor(cue);

      final settled = _run(choreography, cue, 1.2);
      expect(early.x.abs(), lessThan(target.x.abs()));
      expect(settled.x, closeTo(target.x, 0.01));
      expect(settled.y, closeTo(target.y, 0.01));
    });

    test('an un-coordinated cue still glides to a bounded slot', () {
      final choreography = CursorCueChoreography();
      final cue = _cue('browser_click');
      final target = cueTargetFor(cue);
      final settled = _run(choreography, cue, 1.2);
      expect(settled.x, closeTo(target.x, 0.01));
      expect(settled.y, closeTo(target.y, 0.01));
      expect(settled.x.abs(), lessThanOrEqualTo(kCueTargetExtent + 1e-6));
      expect(settled.y.abs(), lessThanOrEqualTo(kCueTargetExtent + 1e-6));
    });

    test('pointer never leaves the safe travel box, even for absurd input', () {
      final choreography = CursorCueChoreography();
      final cue = _cue('input_mouse_move', x: 999999, y: -999999);
      var maxExtent = 0.0;
      for (var i = 0; i < 240; i++) {
        final placement = choreography.step(cue, 1 / 60);
        maxExtent = math.max(
          maxExtent,
          math.max(placement.x.abs(), placement.y.abs()),
        );
      }
      expect(maxExtent, lessThanOrEqualTo(kCueTargetExtent + 1e-6));
    });

    test('a huge delta is clamped to one safe step', () {
      final choreography = CursorCueChoreography();
      final cue = _cue('input_mouse_move', x: 2000, y: 0);
      choreography.step(cue, 1 / 60);
      final teleport = choreography.step(cue, 30.0);
      final target = cueTargetFor(cue);
      // One clamped 0.1 s step covers most, but never all, of the distance.
      expect(teleport.x.abs(), lessThan(target.x.abs()));
      expect(teleport.x.isFinite, isTrue);
      expect(teleport.y.isFinite, isTrue);
    });

    test('a non-finite delta is ignored', () {
      final choreography = CursorCueChoreography();
      final cue = _cue('input_mouse_move', x: 400, y: 400);
      final before = choreography.step(cue, 1 / 60);
      final after = choreography.step(cue, double.nan);
      expect(after.x, closeTo(before.x, 1e-9));
      expect(after.y, closeTo(before.y, 1e-9));
    });
  });

  group('per-action motion', () {
    test('click adds a short press pulse that move does not have', () {
      final moveChoreography = CursorCueChoreography();
      final clickChoreography = CursorCueChoreography();
      final moveCue = _cue('input_mouse_move', x: 900, y: 400);
      final clickCue = _cue(
        'input_mouse_click',
        x: 900,
        y: 400,
        action: ToolVisualAction.click,
      );

      // Sample the press window (about 0.15 s in) where the pulse is deepest.
      var moveRadius = 0.0;
      var clickRadius = 0.0;
      for (var i = 0; i < 10; i++) {
        moveRadius = moveChoreography.step(moveCue, 1 / 60).radius;
        clickRadius = clickChoreography.step(clickCue, 1 / 60).radius;
      }
      expect(clickRadius, lessThan(moveRadius));
    });

    test('click pulse recovers afterwards', () {
      final choreography = CursorCueChoreography();
      final cue = _cue('input_mouse_click', x: 900, y: 400);
      var smallest = double.infinity;
      for (var i = 0; i < 10; i++) {
        smallest = math.min(smallest, choreography.step(cue, 1 / 60).radius);
      }
      final settled = _run(choreography, cue, 1.5);
      expect(settled.radius, greaterThan(smallest));
      expect(settled.radius, closeTo(CursorCueChoreography.baseRadius, 0.01));
    });

    test('scroll bobs vertically around the target', () {
      final choreography = CursorCueChoreography();
      final cue = _cue(
        'browser_scroll',
        action: ToolVisualAction.scroll,
      );
      final targetY = cueTargetFor(cue).y;
      var minY = double.infinity;
      var maxY = double.negativeInfinity;
      for (var i = 0; i < 240; i++) {
        final placement = choreography.step(cue, 1 / 60);
        minY = math.min(minY, placement.y);
        maxY = math.max(maxY, placement.y);
      }
      // Visible vertical travel, but only a subtle wobble.
      expect(maxY - minY, greaterThan(0.01));
      expect(maxY - minY, lessThan(0.12));
      expect((minY + maxY) / 2, closeTo(targetY, 0.05));
    });

    test('type keeps tapping instead of freezing', () {
      final choreography = CursorCueChoreography();
      final cue = _cue('input_type_text', action: ToolVisualAction.type);
      final radius = <double>[];
      for (var i = 0; i < 180; i++) {
        radius.add(choreography.step(cue, 1 / 60).radius);
      }
      final tail = radius.sublist(60);
      final low = tail.reduce(math.min);
      final high = tail.reduce(math.max);
      expect(high - low, greaterThan(0.002));
      expect(high - low, lessThan(0.05));
    });

    test('key gesture wiggles the pointer orientation', () {
      final choreography = CursorCueChoreography();
      final keyCue = _cue('browser_press_key', action: ToolVisualAction.key);
      var maxSpin = 0.0;
      for (var i = 0; i < 180; i++) {
        maxSpin = math.max(maxSpin, choreography.step(keyCue, 1 / 60).spinRadians.abs());
      }
      expect(maxSpin, greaterThan(0.01));
      expect(maxSpin, lessThan(0.4));

      // A pure move never spins the pointer.
      final moveChoreography = CursorCueChoreography();
      final moveCue = _cue('input_mouse_move', x: 300, y: 300);
      var moveSpin = 0.0;
      for (var i = 0; i < 180; i++) {
        moveSpin = math.max(
          moveSpin,
          moveChoreography.step(moveCue, 1 / 60).spinRadians.abs(),
        );
      }
      expect(moveSpin, lessThan(1e-6));
    });

    test('navigate sweeps from the edge toward the centre and returns', () {
      final choreography = CursorCueChoreography();
      final cue = _cue('browser_navigate', action: ToolVisualAction.navigate);
      final target = cueTargetFor(cue);
      final edgeDistance = math.sqrt(
        target.x * target.x + target.y * target.y,
      );
      expect(edgeDistance, greaterThan(kCueTargetExtent * 0.5));

      double radiusFromCentre() {
        final p = choreography.step(cue, 1 / 60);
        return math.sqrt(p.x * p.x + p.y * p.y);
      }

      // Halfway through one sweep the pointer is much closer to the centre.
      var closest = double.infinity;
      for (var i = 0; i < 30; i++) {
        closest = math.min(closest, radiusFromCentre());
      }
      expect(closest, lessThan(edgeDistance * 0.5));

      // A full cycle brings it back out toward the edge.
      var furthest = 0.0;
      for (var i = 0; i < 90; i++) {
        furthest = math.max(furthest, radiusFromCentre());
      }
      expect(furthest, greaterThan(edgeDistance * 0.5));
    });

    test('a new sequence restarts the gesture clock', () {
      final choreography = CursorCueChoreography();
      final first = _cue('input_mouse_click', sequence: 1, x: 800, y: 0);
      _run(choreography, first, 0.5);
      expect(choreography.elapsedSeconds, greaterThan(0.4));

      final second = _cue('input_mouse_click', sequence: 2, x: 800, y: 0);
      choreography.step(second, 1 / 60);
      expect(choreography.elapsedSeconds, lessThan(0.05));
    });

    test('reset clears all motion state', () {
      final choreography = CursorCueChoreography();
      _run(choreography, _cue('input_mouse_move', x: 900, y: 900), 0.5);
      choreography.reset();
      final placement = choreography.step(null, 1 / 60);
      expect(placement.visible, isFalse);
      expect(placement.x, 0.0);
      expect(placement.y, 0.0);
      expect(placement.spinRadians, 0.0);
      expect(choreography.elapsedSeconds, lessThan(0.05));
    });
  });

  group('tick helpers', () {
    test('cueTickDelta derives seconds from two readings', () {
      expect(
        cueTickDelta(
          const Duration(milliseconds: 16),
          const Duration(milliseconds: 0),
        ),
        closeTo(0.016, 1e-9),
      );
      expect(
        cueTickDelta(
          const Duration(milliseconds: 16),
          const Duration(milliseconds: 16),
        ),
        0.0,
      );
      expect(
        cueTickDelta(
          const Duration(milliseconds: 5),
          const Duration(milliseconds: 16),
        ),
        0.0,
      );
    });

    test('recommended tick fps is a sane 60', () {
      expect(CursorCueChoreography.recommendedTickFps, 60.0);
    });
  });
}
