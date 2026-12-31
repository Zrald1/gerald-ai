// Gerald overlay — lightweight smoke tests.
//
// These deliberately avoid `GeraldOverlayApp`: the real shell mounts
// `CompanionViewport`, which starts `GeraldSceneController.load()` and drives a
// `SceneView` (Flutter GPU). Neither a native Win32 window nor a GPU-backed
// engine is available in a headless `flutter test` run, so the shell cannot be
// pumped here. The tests below cover what *can* run anywhere:
//   1. the widget-test harness itself (pump + find + frame advance);
//   2. the state-driven UI contract the shell rebuilds from
//      (`CompanionState` -> widget rebuilds);
//   3. the no-op window service that stands in for Win32 in tests
//      (`NullOverlayWindowService`), including the idle-time contract the
//      shell's idle-only roaming is gated on.

import 'dart:ui' show Offset, Rect, Size;

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gerald_overlay/models/companion_state.dart';
import 'package:gerald_overlay/models/null_window_service.dart';

/// Tiny GPU-free stand-in for the companion shell: mirrors the flags the real
/// shell paints and rebuilds on `CompanionState` notifications, exactly like
/// `GeraldCompanionShell` does via `addListener`.
class _StateProbe extends StatefulWidget {
  const _StateProbe({required this.state});

  final CompanionState state;

  @override
  State<_StateProbe> createState() => _StateProbeState();
}

class _StateProbeState extends State<_StateProbe> {
  @override
  void initState() {
    super.initState();
    widget.state.addListener(_onChanged);
  }

  @override
  void dispose() {
    widget.state.removeListener(_onChanged);
    super.dispose();
  }

  void _onChanged() {
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final state = widget.state;
    return Directionality(
      textDirection: TextDirection.ltr,
      child: Column(
        children: [
          Text('spinning:${state.spinning}'),
          Text('roaming:${state.roaming}'),
          Text('alwaysOnTop:${state.alwaysOnTop}'),
          Text('studioBackdrop:${state.studioBackdrop}'),
        ],
      ),
    );
  }
}

void main() {
  group('widget harness smoke', () {
    testWidgets('pumps a widget tree, finds text and settles frames', (
      WidgetTester tester,
    ) async {
      await tester.pumpWidget(
        const Directionality(
          textDirection: TextDirection.ltr,
          child: Text('Gerald is here'),
        ),
      );

      expect(find.text('Gerald is here'), findsOneWidget);

      await tester.pump(const Duration(milliseconds: 16));
      await tester.pumpAndSettle();
      expect(find.text('Gerald is here'), findsOneWidget);
    });

    testWidgets('state toggles rebuild the shell surface', (
      WidgetTester tester,
    ) async {
      final state = CompanionState();
      addTearDown(state.dispose);

      await tester.pumpWidget(_StateProbe(state: state));
      expect(find.text('spinning:true'), findsOneWidget);
      expect(find.text('roaming:false'), findsOneWidget);
      expect(find.text('alwaysOnTop:true'), findsOneWidget);
      expect(find.text('studioBackdrop:true'), findsOneWidget);

      state.toggleRoaming();
      state.toggleStudioBackdrop();
      await tester.pump();

      expect(find.text('roaming:true'), findsOneWidget);
      expect(find.text('studioBackdrop:false'), findsOneWidget);
      expect(find.text('spinning:true'), findsOneWidget);
    });
  });

  group('NullOverlayWindowService', () {
    test('reports its configured default work area and position', () async {
      final service = NullOverlayWindowService();
      expect(await service.getPosition(), const Offset(1480, 560));
      expect(await service.getWorkArea(), const Rect.fromLTWH(0, 0, 1920, 1040));
    });

    test('records overlay and always-on-top calls instead of touching Win32',
        () async {
      final service = NullOverlayWindowService();

      await service.configureOverlay(transparent: true, alwaysOnTop: false);
      expect(service.lastTransparent, isTrue);
      expect(service.lastConfiguredAlwaysOnTop, isFalse);

      await service.setAlwaysOnTop(true);
      expect(service.lastAlwaysOnTop, isTrue);
    });

    test('tracks position writes and bottom-right reset', () async {
      final service = NullOverlayWindowService();

      await service.setPosition(const Offset(120, 240));
      expect(service.lastPosition, const Offset(120, 240));
      expect(await service.getPosition(), const Offset(120, 240));

      await service.resetToBottomRight(const Size(360, 420));
      expect(service.lastResetWindowSize, const Size(360, 420));
      expect(service.lastPosition, const Offset(1920 - 360 - 24, 1040 - 420 - 24));
      expect(await service.getPosition(), service.lastPosition);
    });

    test('drag and close are silent no-ops', () async {
      final service = NullOverlayWindowService();
      await service.startDragging();
      await service.close();
      // Reaching this line is the assertion: neither call throws.
      expect(service.lastPosition, isNull);
    });

    test('reports zero idle time by default, so roaming fails closed', () async {
      final service = NullOverlayWindowService();
      expect(service.idleDuration, Duration.zero);
      expect(await service.getSystemIdleDuration(), Duration.zero);
      expect(service.idleDurationReads, 1);
    });

    test('exposes a configurable idle duration and counts reads', () async {
      final service = NullOverlayWindowService(
        idleDuration: const Duration(minutes: 30),
      );
      expect(await service.getSystemIdleDuration(), const Duration(minutes: 30));

      service.idleDuration = const Duration(seconds: 4);
      expect(await service.getSystemIdleDuration(), const Duration(seconds: 4));
      expect(service.idleDurationReads, 2);
    });
  });

  group('roaming permission semantics', () {
    test('the overlay state grants idle-roaming permission by default', () {
      final state = CompanionState.overlay();
      addTearDown(state.dispose);

      // Permission on, but that alone never moves the window: the shell also
      // requires 30 minutes of session idle.
      expect(state.roaming, isTrue);
      expect(state.alwaysOnTop, isTrue);
      expect(state.studioBackdrop, isFalse);
      expect(state.spinning, isTrue);
    });

    test('R toggles permission without touching the scene animation', () {
      final state = CompanionState.overlay();
      addTearDown(state.dispose);

      state.toggleRoaming();
      expect(state.roaming, isFalse);
      // The 3D scene motion is independent of the window-movement permission.
      expect(state.spinning, isTrue);
      expect(state.spinningNotifier.value, isTrue);
    });
  });
}
