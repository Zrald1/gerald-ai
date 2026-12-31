import 'dart:ui' show Offset, Rect, Size;

import 'package:flutter_scene/scene.dart' show AntiAliasingMode;
import 'package:flutter_test/flutter_test.dart';
import 'package:gerald_overlay/scene/viewport_anti_aliasing.dart';
import 'package:gerald_overlay/window/viewport_hit_mask.dart';
import 'package:gerald_overlay/window/viewport_hit_mask_service.dart';
import 'package:vector_math/vector_math.dart' show degrees2Radians;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const size = Size(360, 420);

  ViewportHitMask buildMask({
    bool enabled = true,
    List<Rect> regions = const <Rect>[],
    List<HitCircle> footprint = const <HitCircle>[],
  }) => ViewportHitMask(
    enabled: enabled,
    size: size,
    regions: regions,
    footprint: footprint,
  );

  group('ViewportHitMask classification', () {
    final mask = buildMask(
      // Interactive approval card near the bottom of the window.
      regions: const <Rect>[Rect.fromLTWH(12, 300, 336, 110)],
      // Companion body circles: the large centred body and its satellite.
      footprint: const <HitCircle>[
        HitCircle(centerX: 180, centerY: 210, radius: 80),
        HitCircle(centerX: 260, centerY: 120, radius: 30),
      ],
    );

    test('transparent corner passes clicks through', () {
      expect(mask.passesThrough(const Offset(4, 4)), isTrue);
      expect(mask.contains(const Offset(4, 4)), isFalse);
      expect(mask.passesThrough(const Offset(355, 60)), isTrue);
    });

    test('centre of the model footprint claims the click', () {
      expect(mask.contains(const Offset(180, 210)), isTrue);
      expect(mask.passesThrough(const Offset(180, 210)), isFalse);
    });

    test('inside the footprint radius but outside it diagonally is a miss', () {
      // (180 + 80, 210 + 80) is far outside the radius-80 circle.
      expect(mask.passesThrough(const Offset(260, 290)), isTrue);
      // Just inside the edge along an axis is a hit.
      expect(mask.contains(const Offset(259, 210)), isTrue);
      expect(mask.passesThrough(const Offset(260.5, 210)), isTrue);
    });

    test('satellite model circle is clickable too', () {
      expect(mask.contains(const Offset(260, 120)), isTrue);
      expect(mask.contains(const Offset(285, 120)), isTrue);
      expect(mask.passesThrough(const Offset(292, 120)), isTrue);
    });

    test('interactive region wins over everything', () {
      expect(mask.contains(const Offset(20, 310)), isTrue);
      expect(mask.passesThrough(const Offset(180, 400)), isFalse);
      // Region edge is inclusive on left/top, exclusive on right/bottom.
      expect(mask.contains(const Offset(12, 300)), isTrue);
      expect(mask.contains(const Offset(348, 300)), isFalse);
    });

    test('zero-area regions are ignored', () {
      final withHidden = buildMask(
        regions: const <Rect>[
          Rect.fromLTWH(0, 0, 0, 0),
          Rect.fromLTWH(10, 10, 0, 20),
        ],
      );
      expect(withHidden.passesThrough(const Offset(5, 5)), isTrue);
      expect(withHidden.passesThrough(const Offset(10, 10)), isTrue);
    });

    test('zero-radius footprint circles are ignored', () {
      final withHidden = buildMask(
        footprint: const <HitCircle>[HitCircle(centerX: 50, centerY: 50, radius: 0)],
      );
      expect(withHidden.passesThrough(const Offset(50, 50)), isTrue);
    });

    test('disabled mask never passes through', () {
      final off = buildMask(enabled: false);
      expect(off.passesThrough(const Offset(4, 4)), isFalse);
      // Presenter mode uses this: the presenter window is whole-window
      // click-through via setIgnoreMouseEvents, so the mask must not also fire.
      expect(off.contains(const Offset(4, 4)), isFalse);
    });

    test('unusable size passes nothing through', () {
      const empty = ViewportHitMask(enabled: true);
      expect(empty.isUsable, isFalse);
      expect(empty.passesThrough(const Offset(1, 1)), isFalse);
      expect(empty.toPayload()['enabled'], isFalse);
    });
  });

  group('ViewportHitMask payload', () {
    test('flattens shapes and drops degenerate ones', () {
      final mask = buildMask(
        regions: const <Rect>[
          Rect.fromLTWH(10, 20, 30, 40),
          Rect.fromLTWH(1, 2, 0, 4),
        ],
        footprint: const <HitCircle>[
          HitCircle(centerX: 100, centerY: 110, radius: 15),
          HitCircle(centerX: 5, centerY: 5, radius: 0),
        ],
      );
      final payload = mask.toPayload();
      expect(payload['enabled'], isTrue);
      expect(payload['w'], 360.0);
      expect(payload['h'], 420.0);
      expect(payload['r'], <double>[10, 20, 30, 40]);
      expect(payload['c'], <double>[100, 110, 15]);
    });

    test('sameAs is sensitive to region, size and footprint changes', () {
      final a = buildMask(
        regions: const <Rect>[Rect.fromLTWH(0, 0, 10, 10)],
        footprint: const <HitCircle>[HitCircle(centerX: 1, centerY: 1, radius: 1)],
      );
      final same = buildMask(
        regions: const <Rect>[Rect.fromLTWH(0, 0, 10, 10)],
        footprint: const <HitCircle>[HitCircle(centerX: 1, centerY: 1, radius: 1)],
      );
      final movedFootprint = buildMask(
        regions: const <Rect>[Rect.fromLTWH(0, 0, 10, 10)],
        footprint: const <HitCircle>[HitCircle(centerX: 2, centerY: 1, radius: 1)],
      );
      final movedRegion = buildMask(
        regions: const <Rect>[Rect.fromLTWH(5, 0, 10, 10)],
        footprint: const <HitCircle>[HitCircle(centerX: 1, centerY: 1, radius: 1)],
      );
      expect(a.sameAs(same), isTrue);
      expect(a.sameAs(movedFootprint), isFalse);
      expect(a.sameAs(movedRegion), isFalse);
      expect(a.sameAs(buildMask(enabled: false)), isFalse);
    });
  });

  group('sphereToHitCircle projection', () {
    test('radius follows the perspective scale', () {
      final circle = sphereToHitCircle(
        viewSize: size,
        fovRadiansY: 45 * degrees2Radians,
        centerScreen: const Offset(180, 210),
        depth: 3.0,
        worldRadius: 0.46,
      )!;
      // r = worldRadius * (height / 2) / (tan(fov/2) * depth)
      final expected = 0.46 * 210 / (0.4142135623730951 * 3.0);
      expect(circle.radius, closeTo(expected, 1e-6));
      expect(circle.centerX, 180);
      expect(circle.centerY, 210);
    });

    test('degenerate inputs yield null instead of a bogus circle', () {
      expect(
        sphereToHitCircle(
          viewSize: size,
          fovRadiansY: 0.8,
          centerScreen: Offset.zero,
          depth: 0.0,
          worldRadius: 1.0,
        ),
        isNull,
      );
      expect(
        sphereToHitCircle(
          viewSize: size,
          fovRadiansY: 0.8,
          centerScreen: Offset.zero,
          depth: 2.0,
          worldRadius: 0.0,
        ),
        isNull,
      );
      expect(
        sphereToHitCircle(
          viewSize: Size.zero,
          fovRadiansY: 0.8,
          centerScreen: Offset.zero,
          depth: 2.0,
          worldRadius: 1.0,
        ),
        isNull,
      );
    });
  });

  group('ViewportHitMaskService', () {
    test('pushes only on change', () async {
      final service = ViewportHitMaskService();
      final mask = buildMask(
        footprint: const <HitCircle>[HitCircle(centerX: 50, centerY: 50, radius: 20)],
      );
      // No runner handler in tests: the call is swallowed, but the dedupe
      // bookkeeping and the push counter are local and still observable.
      await service.push(mask);
      await service.push(mask);
      expect(service.pushCount, 1);
      await service.push(
        buildMask(
          footprint: const <HitCircle>[
            HitCircle(centerX: 60, centerY: 50, radius: 20),
          ],
        ),
      );
      expect(service.pushCount, 2);
    });
  });

  group('ViewportAntiAliasing', () {
    test('defaults to an anti-aliased mode with supersampling', () {
      final aa = ViewportAntiAliasing.resolve();
      expect(aa.mode, AntiAliasingMode.auto);
      expect(aa.renderScale, ViewportAntiAliasing.defaultRenderScale);
      expect(aa.isOff, isFalse);
    });

    test('dart-define escape hatch turns it off', () {
      final off = ViewportAntiAliasing.resolve(define: 'off');
      expect(off.mode, AntiAliasingMode.none);
      expect(off.renderScale, 1.0);
      expect(off.isOff, isTrue);
      // Aliases for the same hatch.
      expect(ViewportAntiAliasing.resolve(define: 'false').isOff, isTrue);
      expect(ViewportAntiAliasing.resolve(define: 'NONE').isOff, isTrue);
    });

    test('explicit modes are honoured', () {
      expect(
        ViewportAntiAliasing.resolve(define: 'msaa').mode,
        AntiAliasingMode.msaa,
      );
      expect(
        ViewportAntiAliasing.resolve(define: 'smaa').mode,
        AntiAliasingMode.smaa,
      );
      expect(
        ViewportAntiAliasing.resolve(define: 'fxaa').mode,
        AntiAliasingMode.fxaa,
      );
      // Unknown values keep the default rather than disabling AA by accident.
      expect(
        ViewportAntiAliasing.resolve(define: 'nonsense').mode,
        AntiAliasingMode.auto,
      );
    });

    test('render scale is clamped and sanitised', () {
      expect(ViewportAntiAliasing.resolve(scaleDefine: '4').renderScale, 2.0);
      expect(ViewportAntiAliasing.resolve(scaleDefine: '0.05').renderScale, 0.5);
      expect(
        ViewportAntiAliasing.resolve(scaleDefine: 'abc').renderScale,
        ViewportAntiAliasing.defaultRenderScale,
      );
      expect(
        ViewportAntiAliasing.resolve(scaleDefine: '-1').renderScale,
        ViewportAntiAliasing.defaultRenderScale,
      );
      // The escape hatch also forces the scale back to 1.0.
      expect(
        ViewportAntiAliasing.resolve(define: 'off', scaleDefine: '2').renderScale,
        1.0,
      );
    });
  });
}
