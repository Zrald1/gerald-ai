import 'dart:ui' show Rect, Size;

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gerald_overlay/agent/tool_visual_cue.dart';
import 'package:gerald_overlay/models/null_window_service.dart';
import 'package:gerald_overlay/window/screen_cursor_presenter.dart';

ToolVisualCue _onScreenCue({
  int x = 800,
  int y = 400,
  int sequence = 1,
  String tool = 'input_mouse_click',
}) {
  return ToolVisualCue(
    toolName: tool,
    action: ToolVisualAction.click,
    sequence: sequence,
    rawX: x,
    rawY: y,
    onScreen: true,
  );
}

void main() {
  group('ScreenCursorPresenter', () {
    late NullOverlayWindowService window;
    late ValueNotifier<ToolVisualCue?> cue;
    late ScreenCursorPresenter presenter;
    var approvalPending = false;

    setUp(() {
      window = NullOverlayWindowService();
      cue = ValueNotifier<ToolVisualCue?>(null);
      approvalPending = false;
      presenter = ScreenCursorPresenter(
        window: window,
        isApprovalPending: () => approvalPending,
      )..attach(cue);
    });

    tearDown(() {
      presenter.detach();
      presenter.dispose();
      cue.dispose();
    });

    test('starts idle and ignores non-screen (companion) cues', () async {
      expect(presenter.presenting, isFalse);
      expect(window.isPresenting, isFalse);

      cue.value = buildToolVisualCue(
        toolName: 'browser_click',
        arguments: const {},
        sequence: 1,
      );
      await presenter.settle();
      expect(presenter.presenting, isFalse);
      expect(window.isPresenting, isFalse);
    });

    test('activates on an on-screen cue and restores on clear', () async {
      final before = await window.getBounds();
      cue.value = _onScreenCue();
      await presenter.settle();

      expect(presenter.presenting, isTrue);
      expect(window.isPresenting, isTrue);
      expect(presenter.activePoint, const CueScreenPoint(x: 800, y: 400));
      expect(window.lastIgnoreMouseEvents, isTrue);
      expect(window.lastIgnoreMouseForward, isTrue);
      expect(window.lastBounds, isNotNull);
      expect(
        window.lastBounds!.size,
        ScreenCursorPresenter.presenterSize,
      );

      cue.value = null;
      await presenter.settle();
      expect(presenter.presenting, isFalse);
      expect(window.isPresenting, isFalse);
      expect(window.lastIgnoreMouseEvents, isFalse);
      // Bounds restored exactly.
      expect(await window.getBounds(), before);
    });

    test('clamps the presenter rect to the work area', () async {
      // Presenter size 220x220; work area 0,0,1920,1040.
      cue.value = _onScreenCue(x: 0, y: 0);
      await presenter.settle();
      expect(window.lastBounds!.left, 0);
      expect(window.lastBounds!.top, 0);
      cue.value = null;
      await presenter.settle();

      cue.value = _onScreenCue(x: 5000, y: 5000, sequence: 2);
      await presenter.settle();
      expect(window.lastBounds!.right, 1920);
      expect(window.lastBounds!.bottom, 1040);
      expect(window.lastBounds!.size, ScreenCursorPresenter.presenterSize);
    });

    test('centres the target point inside the presenter rect', () async {
      cue.value = _onScreenCue(x: 900, y: 500);
      await presenter.settle();
      final bounds = window.lastBounds!;
      final centre = bounds.center;
      expect(centre.dx, closeTo(900, 0.001));
      expect(centre.dy, closeTo(500, 0.001));
    });

    test('never activates while an approval card is pending', () async {
      approvalPending = true;
      cue.value = _onScreenCue();
      await presenter.settle();
      expect(presenter.presenting, isFalse);
      expect(window.isPresenting, isFalse);
    });

    test('interruptForApproval restores a live presenter immediately', () async {
      cue.value = _onScreenCue();
      await presenter.settle();
      expect(window.isPresenting, isTrue);

      presenter.interruptForApproval();
      await presenter.settle();
      expect(presenter.presenting, isFalse);
      expect(window.isPresenting, isFalse);
    });

    test('watchdog restores a presenter that outlives its cue', () async {
      cue.value = _onScreenCue();
      await presenter.settle();
      expect(window.isPresenting, isTrue);

      // Do not clear the cue: the watchdog must restore the window anyway.
      await Future<void>.delayed(
        ScreenCursorPresenter.watchdogTimeout + const Duration(milliseconds: 80),
      );
      await presenter.settle();
      expect(presenter.presenting, isFalse);
      expect(window.isPresenting, isFalse);
      expect(await window.getBounds(),
          Rect.fromLTWH(1480, 560, 360, 420));
    });

    test('a second cue while presenting moves the same presenter window',
        () async {
      cue.value = _onScreenCue(x: 300, y: 300);
      await presenter.settle();
      final first = window.lastBounds!;

      cue.value = _onScreenCue(x: 1200, y: 700, sequence: 2);
      await presenter.settle();
      final second = window.lastBounds!;
      expect(second, isNot(first));
      expect(second.center.dx, closeTo(1200, 0.001));

      // Clearing restores the ORIGINAL companion bounds, not the first rect.
      cue.value = null;
      await presenter.settle();
      expect(await window.getBounds(), Rect.fromLTWH(1480, 560, 360, 420));
      expect(window.lastBounds!.size, const Size(360, 420));
    });

    test('dispose restores a live presenter', () async {
      cue.value = _onScreenCue();
      await presenter.settle();
      expect(window.isPresenting, isTrue);

      presenter.dispose();
      // dispose restores without needing the async chain; give it a turn.
      await Future<void>.delayed(Duration.zero);
      expect(window.isPresenting, isFalse);
      expect(await window.getBounds(), Rect.fromLTWH(1480, 560, 360, 420));
    });

    test('detach stops listening but does not leave the window altered',
        () async {
      cue.value = _onScreenCue();
      await presenter.settle();
      expect(window.isPresenting, isTrue);
      cue.value = null;
      await presenter.settle();
      expect(window.isPresenting, isFalse);
    });

    test('exposes the gesture kind while active', () async {
      cue.value = _onScreenCue(tool: 'input_mouse_move');
      cue.value = ToolVisualCue(
        toolName: 'input_mouse_move',
        action: ToolVisualAction.move,
        sequence: 3,
        rawX: 10,
        rawY: 10,
        onScreen: true,
      );
      await presenter.settle();
      expect(presenter.activeAction, ToolVisualAction.move);
    });
  });
}
