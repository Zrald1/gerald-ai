import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:gerald_overlay/agent/tool_visual_cue.dart';

void main() {
  group('tool -> cue mapping', () {
    test('pointer tools map to their honest action kind', () {
      expect(toolVisualActionForName('input_mouse_move'), ToolVisualAction.move);
      expect(
        toolVisualActionForName('input_mouse_click'),
        ToolVisualAction.click,
      );
      expect(toolVisualActionForName('browser_click'), ToolVisualAction.click);
      expect(
        toolVisualActionForName('input_mouse_scroll'),
        ToolVisualAction.scroll,
      );
      expect(toolVisualActionForName('browser_scroll'), ToolVisualAction.scroll);
      expect(toolVisualActionForName('input_type_text'), ToolVisualAction.type);
      expect(
        toolVisualActionForName('browser_type_text'),
        ToolVisualAction.type,
      );
      expect(toolVisualActionForName('input_press_key'), ToolVisualAction.key);
      expect(toolVisualActionForName('input_hotkey'), ToolVisualAction.key);
      expect(
        toolVisualActionForName('browser_press_key'),
        ToolVisualAction.key,
      );
      expect(
        toolVisualActionForName('browser_open_tab'),
        ToolVisualAction.navigate,
      );
      expect(
        toolVisualActionForName('browser_navigate'),
        ToolVisualAction.navigate,
      );
      expect(
        toolVisualActionForName('browser_search'),
        ToolVisualAction.navigate,
      );
      expect(
        toolVisualActionForName('browser_switch_tab'),
        ToolVisualAction.navigate,
      );
    });

    test('read-only and unknown tools never produce a cue', () {
      for (final name in const [
        'fs_read_file',
        'fs_write_file',
        'fs_list_dir',
        'shell_run_command',
        'win_list',
        'win_focus',
        'browser_status',
        'browser_read_page',
        'browser_screenshot',
        'memory_recall',
        '',
        'unknown_tool',
        'input_mouse_move_now',
      ]) {
        expect(toolVisualActionForName(name), isNull, reason: name);
        expect(toolHasVisualCue(name), isFalse, reason: name);
        expect(
          buildToolVisualCue(toolName: name, arguments: const {}, sequence: 1),
          isNull,
          reason: name,
        );
      }
    });

    test('every advertised cue tool really maps', () {
      // 14 pointer/browser tools; the new window/workspace tools are
      // deliberately not pointer cues (they move no mouse pointer).
      expect(cueToolNames, hasLength(14));
      for (final name in cueToolNames) {
        expect(toolHasVisualCue(name), isTrue, reason: name);
      }
    });

    test('new window and workspace tools produce no pointer cue', () {
      for (final name in const [
        'screen_work_area',
        'win_get',
        'win_move_resize',
        'win_show_state',
        'win_snap',
        'desktop_arrange',
        'browser_list_windows',
        'browser_get_window',
        'browser_get_tab_metrics',
        'browser_window_update',
        'browser_window_create',
        'browser_detach_tabs',
        'browser_move_tab',
        'browser_focus_window',
        'browser_restore_windows',
        'browser_window_close',
        'browser_workspace_arrange',
      ]) {
        expect(toolVisualActionForName(name), isNull, reason: name);
        expect(
          buildToolVisualCue(toolName: name, arguments: const {}, sequence: 1),
          isNull,
          reason: name,
        );
      }
    });

    test('surrounding whitespace in the tool name is tolerated', () {
      expect(
        toolVisualActionForName('  browser_click '),
        ToolVisualAction.click,
      );
      final cue = buildToolVisualCue(
        toolName: ' input_mouse_move ',
        arguments: const {'x': 10, 'y': 20},
        sequence: 3,
      );
      expect(cue, isNotNull);
      expect(cue!.toolName, 'input_mouse_move');
      expect(cue.rawX, 10);
    });
  });

  group('no argument leakage', () {
    test('only bounded coordinates and button kind survive', () {
      final cue = buildToolVisualCue(
        toolName: 'input_mouse_click',
        arguments: const {
          'x': 640,
          'y': 400,
          'button': 'right',
          'selector': '#secret-login-button',
          'text': 'hunter2',
          'token': 'sk-live-abcdef',
          'url': 'https://example.com/private?q=leak',
        },
        sequence: 7,
      );
      expect(cue, isNotNull);
      expect(cue!.action, ToolVisualAction.click);
      expect(cue.rawX, 640);
      expect(cue.rawY, 400);
      expect(cue.button, ToolVisualButton.right);
      expect(cue.sequence, 7);

      final encoded = jsonEncode({
        'tool': cue.toolName,
        'action': cue.action.name,
        'x': cue.rawX,
        'y': cue.rawY,
        'button': cue.button.name,
        'sequence': cue.sequence,
        'toString': cue.toString(),
      });
      for (final secret in const [
        'secret-login-button',
        'hunter2',
        'sk-live-abcdef',
        'example.com',
        'leak',
      ]) {
        expect(encoded.contains(secret), isFalse, reason: secret);
      }
    });

    test('browser tools never read coordinates or button from args', () {
      final cue = buildToolVisualCue(
        toolName: 'browser_click',
        arguments: const {
          'selector': '#go',
          'x': 900,
          'y': 500,
          'button': 'right',
          'frame': 'main',
        },
        sequence: 2,
      );
      expect(cue, isNotNull);
      expect(cue!.action, ToolVisualAction.click);
      // Browser clicks address elements, not pixels: the numbers in the
      // argument map must not be mistaken for a pointer destination.
      expect(cue.rawX, isNull);
      expect(cue.rawY, isNull);
      expect(cue.hasRawTarget, isFalse);
      expect(cue.button, ToolVisualButton.right);
    });

    test('non-click tools report no button even when args carry one', () {
      final cue = buildToolVisualCue(
        toolName: 'input_mouse_move',
        arguments: const {'x': 1, 'y': 2, 'button': 'right'},
        sequence: 1,
      );
      expect(cue!.button, ToolVisualButton.none);
    });

    test('coordinates are clamped and junk becomes absent', () {
      final huge = buildToolVisualCue(
        toolName: 'input_mouse_move',
        arguments: const {'x': 99999999, 'y': -99999999},
        sequence: 1,
      );
      expect(huge!.rawX, kMaxCueCoordinate);
      expect(huge.rawY, -kMaxCueCoordinate);

      for (final junk in const <Object?>[
        null,
        'not-a-number',
        double.nan,
        double.infinity,
        double.negativeInfinity,
        <String, Object?>{'nested': 1},
      ]) {
        final cue = buildToolVisualCue(
          toolName: 'input_mouse_move',
          arguments: {'x': junk, 'y': junk},
          sequence: 1,
        );
        expect(cue!.rawX, isNull, reason: '$junk');
        expect(cue.rawY, isNull, reason: '$junk');
        expect(cue.hasRawTarget, isFalse, reason: '$junk');
      }
    });

    test('input_mouse_scroll captures optional bounded coordinates', () {
      final cue = buildToolVisualCue(
        toolName: 'input_mouse_scroll',
        arguments: const {'x': 720, 'y': 480, 'amount': 3},
        sequence: 4,
      )!;
      expect(cue.action, ToolVisualAction.scroll);
      expect(cue.rawX, 720);
      expect(cue.rawY, 480);
      expect(cue.onScreen, isTrue);
      expect(cue.onScreenPoint, const CueScreenPoint(x: 720, y: 480));

      final noCoords = buildToolVisualCue(
        toolName: 'input_mouse_scroll',
        arguments: const {'amount': 3},
        sequence: 5,
      )!;
      expect(noCoords.rawX, isNull);
      expect(noCoords.onScreen, isFalse);
      expect(noCoords.onScreenPoint, isNull);
    });

    test('a lone coordinate does not produce an on-screen point', () {
      final cue = buildToolVisualCue(
        toolName: 'input_mouse_move',
        arguments: const {'x': 100},
        sequence: 1,
      )!;
      expect(cue.rawX, 100);
      expect(cue.rawY, isNull);
      expect(cue.onScreen, isFalse);
      expect(cue.onScreenPoint, isNull);
    });

    test('numeric strings are accepted, other button names are unknown', () {
      final cue = buildToolVisualCue(
        toolName: 'input_mouse_click',
        arguments: const {'x': '128', 'y': ' 64 ', 'button': 'sideways'},
        sequence: 1,
      );
      expect(cue!.rawX, 128);
      expect(cue.rawY, 64);
      expect(cue.button, ToolVisualButton.none);
    });
  });

  group('normalizeRawAxis', () {
    test('missing and non-finite input lands on the centre', () {
      expect(normalizeRawAxis(null), 0.0);
      expect(normalizeRawAxis(double.nan), 0.0);
      expect(normalizeRawAxis(double.infinity), 0.0);
      expect(normalizeRawAxis(double.negativeInfinity), 0.0);
    });

    test('is monotonic, signed and bounded', () {
      expect(normalizeRawAxis(0), 0.0);
      expect(normalizeRawAxis(640), greaterThan(0.0));
      expect(normalizeRawAxis(-640), lessThan(0.0));
      expect(normalizeRawAxis(1280), greaterThan(normalizeRawAxis(640)));
      expect(
        normalizeRawAxis(3840),
        greaterThan(normalizeRawAxis(1920)),
      );
      expect(normalizeRawAxis(1e9), lessThanOrEqualTo(1.0));
      expect(normalizeRawAxis(-1e9), greaterThanOrEqualTo(-1.0));
      expect(normalizeRawAxis(1e9), greaterThan(0.99));
      // Mirror symmetry.
      expect(normalizeRawAxis(-640), -normalizeRawAxis(640));
    });
  });

  group('screen point extraction', () {
    test('reads screen_x/screen_y, screenX/screenY and nested screen', () {
      expect(
        extractCueScreenPoint(const {'screen_x': 640, 'screen_y': 420}),
        const CueScreenPoint(x: 640, y: 420),
      );
      expect(
        extractCueScreenPoint(const {'screenX': '100', 'screenY': 200.4}),
        const CueScreenPoint(x: 100, y: 200),
      );
      expect(
        extractCueScreenPoint(const {
          'screen': {'x': 12, 'y': 34},
        }),
        const CueScreenPoint(x: 12, y: 34),
      );
      // Wrapper shapes used by tool results.
      expect(
        extractCueScreenPoint(const {
          'ok': true,
          'result': {'screen_x': 1, 'screen_y': 2},
        }),
        const CueScreenPoint(x: 1, y: 2),
      );
      expect(
        extractCueScreenPoint(
          jsonEncode({
            'ok': true,
            'result': {'screen_x': 5, 'screen_y': 6},
          }),
        ),
        const CueScreenPoint(x: 5, y: 6),
      );
    });

    test('clamps out-of-range values and ignores junk', () {
      expect(
        extractCueScreenPoint(const {'screen_x': 99999999, 'screen_y': -99999}),
        const CueScreenPoint(x: kMaxCueCoordinate, y: -kMaxCueCoordinate),
      );
      for (final junk in const <Object?>[
        null,
        'not json',
        '{}',
        42,
        <String, Object?>{'x': 1, 'y': 2},
        <String, Object?>{'screen_x': double.nan, 'screen_y': 1},
        <String, Object?>{'screen': 'no'},
      ]) {
        expect(extractCueScreenPoint(junk), isNull, reason: '$junk');
      }
    });

    test('landing cue carries only the bounded point and action', () {
      final cue = buildLandingCue(
        toolName: 'browser_click',
        point: const CueScreenPoint(x: 50000, y: -60000),
        sequence: 9,
      )!;
      expect(cue.action, ToolVisualAction.click);
      expect(cue.rawX, kMaxCueCoordinate);
      expect(cue.rawY, -kMaxCueCoordinate);
      expect(cue.onScreen, isTrue);
      expect(cue.onScreenPoint, const CueScreenPoint(
        x: kMaxCueCoordinate,
        y: -kMaxCueCoordinate,
      ));
      expect(
        buildLandingCue(toolName: 'browser_click', point: null, sequence: 1),
        isNull,
      );
      expect(
        buildLandingCue(
          toolName: 'fs_read_file',
          point: const CueScreenPoint(x: 1, y: 2),
          sequence: 1,
        ),
        isNull,
      );
    });
  });

  group('cue targets', () {
    test('explicit coordinates drive the target inside the framed box', () {
      final cue = buildToolVisualCue(
        toolName: 'input_mouse_move',
        arguments: const {'x': 640, 'y': -320},
        sequence: 1,
      )!;
      final target = cueTargetFor(cue);
      expect(target.x, greaterThan(0.0));
      expect(target.y, lessThan(0.0));
      expect(target.x.abs(), lessThanOrEqualTo(kCueTargetExtent));
      expect(target.y.abs(), lessThanOrEqualTo(kCueTargetExtent));
    });

    test('coordinates never leave the safe travel box', () {
      for (final x in const [-10000, -1, 0, 1, 10000]) {
        for (final y in const [-10000, 0, 10000]) {
          final cue = ToolVisualCue(
            toolName: 'input_mouse_move',
            action: ToolVisualAction.move,
            sequence: 1,
            rawX: x,
            rawY: y,
          );
          final target = cueTargetFor(cue);
          expect(target.x.abs(), lessThanOrEqualTo(kCueTargetExtent + 1e-9));
          expect(target.y.abs(), lessThanOrEqualTo(kCueTargetExtent + 1e-9));
        }
      }
    });

    test('no-coordinate cues land deterministically inside the box', () {
      for (final tool in const ['browser_click', 'browser_scroll',
        'browser_type_text', 'browser_press_key']) {
        final cue = buildToolVisualCue(
          toolName: tool,
          arguments: const {},
          sequence: 4,
        )!;
        final target = cueTargetFor(cue);
        expect(target.x.abs(), lessThanOrEqualTo(kCueTargetExtent + 1e-9));
        expect(target.y.abs(), lessThanOrEqualTo(kCueTargetExtent + 1e-9));
        // Repeatable: same cue, same slot.
        expect(cueTargetFor(cue).x, target.x);
        expect(cueTargetFor(cue).y, target.y);
      }
    });

    test('successive browser clicks step to different slots', () {
      final first = cueTargetFor(
        buildToolVisualCue(toolName: 'browser_click', arguments: const {}, sequence: 1)!,
      );
      final second = cueTargetFor(
        buildToolVisualCue(toolName: 'browser_click', arguments: const {}, sequence: 2)!,
      );
      final distance =
          (first.x - second.x).abs() + (first.y - second.y).abs();
      expect(distance, greaterThan(0.05));
    });

    test('navigate cues aim at the edge of the travel box', () {
      final cue = buildToolVisualCue(
        toolName: 'browser_navigate',
        arguments: const {'url': 'https://example.com'},
        sequence: 1,
      )!;
      final target = cueTargetFor(cue);
      final radius = math.sqrt(target.x * target.x + target.y * target.y);
      expect(radius, greaterThan(kCueTargetExtent * 0.5));
      expect(radius, lessThanOrEqualTo(kCueTargetExtent + 1e-9));
    });

    test('cue identity ignores the sequence but keeps the gesture', () {
      final a = buildToolVisualCue(
        toolName: 'browser_click',
        arguments: const {},
        sequence: 1,
      )!;
      final b = buildToolVisualCue(
        toolName: 'browser_click',
        arguments: const {},
        sequence: 2,
      )!;
      final c = buildToolVisualCue(
        toolName: 'browser_scroll',
        arguments: const {},
        sequence: 2,
      )!;
      expect(a.identity, b.identity);
      expect(a.identity, isNot(c.identity));
    });
  });
}
