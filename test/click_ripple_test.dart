import 'package:flutter_test/flutter_test.dart';
import 'package:gerald_overlay/ui/click_ripple.dart';
import 'package:gerald_overlay/agent/tool_visual_cue.dart';

void main() {
  group('rippleRingState', () {
    test('is silent before the ring delay', () {
      final s = rippleRingState(0.05, delay: 0.09);
      expect(s.radius, 0.0);
      expect(s.opacity, 0.0);
    });

    test('expands monotonically with ease-out', () {
      var previous = 0.0;
      for (var t = 0.02; t < 0.7; t += 0.04) {
        final s = rippleRingState(t, delay: 0.0);
        expect(s.radius, greaterThanOrEqualTo(previous));
        expect(s.opacity, greaterThan(0.0));
        previous = s.radius;
      }
    });

    test('fades to zero exactly at duration end', () {
      final s = rippleRingState(0.72, delay: 0.0);
      expect(s.opacity, 0.0);
      expect(s.radius, 0.0);
    });

    test('late rings outlive early rings', () {
      final early = rippleRingState(0.75, delay: 0.0);
      final late = rippleRingState(0.75, delay: 0.18);
      expect(early.opacity, 0.0);
      expect(late.opacity, greaterThan(0.0));
    });
  });

  group('rippleFlashOpacity', () {
    test('bright at impact then gone', () {
      expect(rippleFlashOpacity(0.001), greaterThan(0.9));
      expect(rippleFlashOpacity(0.14), 0.0);
      expect(rippleFlashOpacity(0.5), 0.0);
    });
  });

  group('RippleWave lifecycle', () {
    test('dies only after the last ring finishes', () {
      const wave = RippleWave(1.0);
      expect(wave.isAlive(1.5), isTrue);
      expect(wave.isAlive(2.5), isFalse);
    });
  });

  group('batch click cue wiring', () {
    test('series tool maps to click action', () {
      expect(
        toolVisualActionForName('input_mouse_click_series'),
        ToolVisualAction.click,
      );
    });

    test('parallel tool maps to click action', () {
      expect(
        toolVisualActionForName('input_mouse_click_parallel'),
        ToolVisualAction.click,
      );
    });

    test('first points entry anchors the cue on screen', () {
      final cue = buildToolVisualCue(
        toolName: 'input_mouse_click_series',
        arguments: <String, Object?>{
          'points': <Map<String, Object?>>[
            <String, Object?>{'x': 640, 'y': 480},
            <String, Object?>{'x': 100, 'y': 100},
          ],
        },
        sequence: 7,
      );
      expect(cue, isNotNull);
      expect(cue!.rawX, 640);
      expect(cue.rawY, 480);
      expect(cue.onScreen, isTrue);
      expect(cue.action, ToolVisualAction.click);
    });

    test('missing points yields no screen pinning', () {
      final cue = buildToolVisualCue(
        toolName: 'input_mouse_click_parallel',
        arguments: <String, Object?>{},
        sequence: 3,
      );
      expect(cue, isNotNull);
      expect(cue!.onScreen, isFalse);
    });
  });
}
