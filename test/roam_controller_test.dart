import 'dart:ui' show Offset, Rect, Size;

import 'package:flutter_test/flutter_test.dart';
import 'package:gerald_overlay/window/roam_controller.dart';

void main() {
  const windowSize = Size(360, 420);
  const workArea = Rect.fromLTWH(0, 0, 1920, 1040);

  group('RoamController.initialPosition', () {
    test('parks the window at the bottom-right inside the margin', () {
      final controller = RoamController(margin: 24);
      final position = controller.initialPosition(windowSize, workArea);

      expect(position.dx, 1920 - 360 - 24);
      expect(position.dy, 1040 - 420 - 24);
      expect(controller.direction, -1);
    });

    test('clamps inside a work area smaller than the window', () {
      final controller = RoamController(margin: 24);
      const tiny = Size(200, 150);
      const smallWorkArea = Rect.fromLTWH(10, 20, 180, 120);
      final position = controller.initialPosition(tiny, smallWorkArea);

      expect(position.dx, 10 + 24);
      expect(position.dy, 20);
    });

    test('respects a work area offset by a secondary display origin', () {
      final controller = RoamController(margin: 24);
      const offsetArea = Rect.fromLTWH(-1920, 0, 1920, 1000);
      final position = controller.initialPosition(windowSize, offsetArea);

      expect(position.dx, -1920 + 1920 - 360 - 24);
      expect(position.dy, 1000 - 420 - 24);
    });
  });

  group('RoamController.nextPosition', () {
    test('moves left at the configured speed and stays on the bottom edge', () {
      final controller = RoamController(speedPixelsPerSecond: 55, margin: 24);
      final start = Offset(1000, 100); // dy is ignored, re-pinned to bottom
      // 0.25s is the longest integration step the controller honours (it caps
      // dt so a stalled tick cannot teleport the window), so this tick spends
      // the full per-tick budget: 55 px/s * 0.25 s = 13.75 px of travel.
      final next = controller.nextPosition(
        current: start,
        windowSize: windowSize,
        workArea: workArea,
        dtSeconds: 0.25,
      );

      expect(next.dx, closeTo(1000 - 55 * 0.25, 1e-9));
      expect(next.dy, 1040 - 420 - 24);
      expect(controller.direction, -1);
    });

    test('caps the integration step when dt exceeds a quarter second', () {
      final controller = RoamController(speedPixelsPerSecond: 55, margin: 24);
      final next = controller.nextPosition(
        current: const Offset(1000, 0),
        windowSize: windowSize,
        workArea: workArea,
        dtSeconds: 1,
      );

      // Same travel as the 0.25s tick above, not 55px.
      expect(next.dx, closeTo(1000 - 55 * 0.25, 1e-9));
    });

    test('scales movement with dt', () {
      final controller = RoamController(speedPixelsPerSecond: 50, margin: 10);
      final next = controller.nextPosition(
        current: const Offset(500, 0),
        windowSize: windowSize,
        workArea: workArea,
        dtSeconds: 0.1,
      );
      expect(next.dx, closeTo(495, 1e-9));
    });

    test('returns the clamped position for zero or negative dt', () {
      final controller = RoamController(margin: 24);
      final zero = controller.nextPosition(
        current: const Offset(-500, 0),
        windowSize: windowSize,
        workArea: workArea,
        dtSeconds: 0,
      );
      expect(zero.dx, 24);
      expect(zero.dy, 1040 - 420 - 24);

      final negative = controller.nextPosition(
        current: const Offset(500, 0),
        windowSize: windowSize,
        workArea: workArea,
        dtSeconds: -2,
      );
      expect(negative.dx, 500);
    });

    test('reverses at the left boundary and stays clamped', () {
      final controller = RoamController(speedPixelsPerSecond: 100, margin: 24);
      expect(controller.direction, -1);

      // 10 px of travel left from x=30 reaches minX=24 with 4 px leftover, which
      // is reflected to the right: x = 28 with direction flipped to +1.
      final bounced = controller.nextPosition(
        current: const Offset(30, 0),
        windowSize: windowSize,
        workArea: workArea,
        dtSeconds: 0.1,
      );
      expect(controller.direction, 1);
      expect(bounced.dx, closeTo(24 + 4, 1e-9));

      // The next tick keeps heading right at full speed (10 px) and does not
      // re-enter the wall it just bounced off.
      final afterBounce = controller.nextPosition(
        current: bounced,
        windowSize: windowSize,
        workArea: workArea,
        dtSeconds: 0.1,
      );
      expect(controller.direction, 1);
      expect(afterBounce.dx, closeTo(28 + 10, 1e-9));
    });

    test('keeps clamping to the left inset when already past it', () {
      final controller = RoamController(speedPixelsPerSecond: 100, margin: 24);
      // Starting 20 px left of the inset: the current position clamps to minX
      // first, then the whole 10 px step reflects right off the wall.
      final next = controller.nextPosition(
        current: const Offset(4, 0),
        windowSize: windowSize,
        workArea: workArea,
        dtSeconds: 0.1,
      );
      expect(next.dx, closeTo(24 + 10, 1e-9));
      expect(controller.direction, 1);
    });

    test('reverses at the right boundary', () {
      final controller = RoamController(speedPixelsPerSecond: 100, margin: 24);
      final maxX = workArea.right - 24 - windowSize.width;

      // Bounce off the left wall first so the controller is travelling right;
      // a fresh controller moves left and would never touch the right inset.
      controller.nextPosition(
        current: const Offset(24, 0),
        windowSize: windowSize,
        workArea: workArea,
        dtSeconds: 0.1,
      );
      expect(controller.direction, 1);

      // 10 px of travel right from maxX - 4 overshoots the inset by 6 px, which
      // is reflected back to the left: x = maxX - 6 with direction flipped.
      final bounced = controller.nextPosition(
        current: Offset(maxX - 4, 0),
        windowSize: windowSize,
        workArea: workArea,
        dtSeconds: 0.1,
      );
      expect(controller.direction, -1);
      expect(bounced.dx, closeTo(maxX - 6, 1e-9));
      expect(bounced.dx, lessThanOrEqualTo(maxX));

      // The following tick keeps heading left at full speed.
      final afterBounce = controller.nextPosition(
        current: bounced,
        windowSize: windowSize,
        workArea: workArea,
        dtSeconds: 0.1,
      );
      expect(controller.direction, -1);
      expect(afterBounce.dx, closeTo(maxX - 16, 1e-9));
    });

    test('does not teleport when dt is huge', () {
      final controller = RoamController(speedPixelsPerSecond: 55, margin: 24);
      final maxX = workArea.right - 24 - windowSize.width;
      final next = controller.nextPosition(
        current: Offset(maxX - 10, 0),
        windowSize: windowSize,
        workArea: workArea,
        dtSeconds: 3600,
      );
      expect(next.dx, greaterThanOrEqualTo(24));
      expect(next.dx, lessThanOrEqualTo(maxX));
    });

    test('stays inside the work area over a long simulated patrol', () {
      final controller = RoamController(speedPixelsPerSecond: 55, margin: 24);
      var position = controller.initialPosition(windowSize, workArea);
      final minX = workArea.left + 24;
      final maxX = workArea.right - 24 - windowSize.width;
      final bottomY = workArea.bottom - 24 - windowSize.height;

      var reversals = 0;
      var previousDirection = controller.direction;
      for (var i = 0; i < 12000; i++) {
        final next = controller.nextPosition(
          current: position,
          windowSize: windowSize,
          workArea: workArea,
          dtSeconds: 1 / 60,
        );
        expect(next.dx, greaterThanOrEqualTo(minX - 1e-9));
        expect(next.dx, lessThanOrEqualTo(maxX + 1e-9));
        expect(next.dy, closeTo(bottomY, 1e-9));
        if (controller.direction != previousDirection) {
          reversals++;
          previousDirection = controller.direction;
        }
        position = next;
      }

      // ~200s at 55px/s over ~1536px of travel should bounce several times.
      expect(reversals, greaterThan(2));
    });

    test('pins to the left inset when the window is wider than the work area', () {
      final controller = RoamController(margin: 24);
      const narrow = Rect.fromLTWH(0, 0, 300, 400);
      final next = controller.nextPosition(
        current: const Offset(10, 0),
        windowSize: const Size(360, 420),
        workArea: narrow,
        dtSeconds: 1,
      );
      expect(next.dx, 24);
      expect(next.dy, 0);
    });
  });
}
