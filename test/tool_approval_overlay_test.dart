// Gerald overlay — approval card widget tests.
//
// The card is pure UI over `ToolApprovalCoordinator`, so it can be pumped
// without a GPU scene, a Win32 window or a live Python MCP server. Each test
// renders it inside the real 360x420 overlay footprint (here a slightly
// narrower test surface) and asserts both the visible content and that the
// Allow/Deny buttons actually resolve the pending request.
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:gerald_overlay/agent/tool_approval_coordinator.dart';
import 'package:gerald_overlay/agent/tool_models.dart';
import 'package:gerald_overlay/ui/tool_approval_overlay.dart';

ToolApprovalRequest _request({
  String id = 'call_1',
  String name = 'shell_run_command',
  ToolRisk risk = ToolRisk.highRisk,
  String summary = 'Run a terminal command',
  String argumentsPreview = '{"command":"echo hello","cwd":"C:/Users/me/GeraldWork"}',
}) {
  return ToolApprovalRequest(
    call: AgentToolCall(
      id: id,
      name: name,
      argumentsJson: '{}',
      arguments: const <String, Object?>{},
    ),
    risk: risk,
    summary: summary,
    argumentsPreview: argumentsPreview,
  );
}

/// Pumps the card inside the real 360x420 overlay footprint, positioned the
/// same way `app.dart` mounts it (`left/right: 12, bottom: 8`).
Future<void> _pumpOverlay(
  WidgetTester tester,
  ToolApprovalCoordinator coordinator,
) async {
  await tester.pumpWidget(
    MaterialApp(
      debugShowCheckedModeBanner: false,
      home: ColoredBox(
        color: const Color(0x00000000),
        child: Center(
          child: SizedBox(
            width: 360,
            height: 420,
            child: Stack(
              children: [
                Positioned(
                  left: 12,
                  right: 12,
                  bottom: 8,
                  child: ToolApprovalOverlay(coordinator: coordinator),
                ),
              ],
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pump();
}

void main() {
  group('ToolApprovalOverlay', () {
    testWidgets('renders nothing when no approval is pending', (
      WidgetTester tester,
    ) async {
      final coordinator = ToolApprovalCoordinator();
      addTearDown(coordinator.dispose);

      await _pumpOverlay(tester, coordinator);

      expect(find.byType(FilledButton), findsNothing);
      expect(find.text('Allow once'), findsNothing);
      expect(find.text('Deny'), findsNothing);
    });

    testWidgets('shows tool name, risk badge, summary and redacted args', (
      WidgetTester tester,
    ) async {
      final coordinator = ToolApprovalCoordinator();
      addTearDown(coordinator.dispose);

      await _pumpOverlay(tester, coordinator);
      final pending = coordinator.requestApproval(
        _request(
          argumentsPreview:
              '{"command":"del temp.txt","api_key":"sk-super-secret-value"}',
        ),
      );

      await tester.pump();

      expect(find.text('shell_run_command'), findsOneWidget);
      expect(find.text('HIGH RISK'), findsOneWidget);
      expect(find.text('Run a terminal command'), findsOneWidget);
      expect(find.text('Allow once'), findsOneWidget);
      expect(find.text('Deny'), findsOneWidget);
      // Argument preview is painted, but the secret value never is.
      expect(find.textContaining('del temp.txt'), findsOneWidget);
      expect(find.textContaining('sk-super-secret-value'), findsNothing);

      coordinator.deny();
      await expectLater(pending, completion(isFalse));
    });

    testWidgets('Allow once resolves the pending request as approved', (
      WidgetTester tester,
    ) async {
      final coordinator = ToolApprovalCoordinator();
      addTearDown(coordinator.dispose);

      await _pumpOverlay(tester, coordinator);
      final pending = coordinator.requestApproval(_request());
      await tester.pump();

      await tester.tap(find.text('Allow once'));
      await tester.pump();

      await expectLater(pending, completion(isTrue));
      expect(coordinator.activeRequest, isNull);
      // The card disappears once the request is resolved.
      await tester.pump();
      expect(find.text('Allow once'), findsNothing);
    });

    testWidgets('Deny resolves the pending request as denied', (
      WidgetTester tester,
    ) async {
      final coordinator = ToolApprovalCoordinator();
      addTearDown(coordinator.dispose);

      await _pumpOverlay(tester, coordinator);
      final pending = coordinator.requestApproval(
        _request(name: 'fs_delete_path', summary: 'Delete a file'),
      );
      await tester.pump();

      await tester.tap(find.text('Deny'));
      await tester.pump();

      await expectLater(pending, completion(isFalse));
      expect(coordinator.activeRequest, isNull);
    });

    testWidgets('no ancestor IgnorePointer blocks the buttons', (
      WidgetTester tester,
    ) async {
      final coordinator = ToolApprovalCoordinator();
      addTearDown(coordinator.dispose);

      await _pumpOverlay(tester, coordinator);
      final pending = coordinator.requestApproval(_request());
      await tester.pump();

      // `MaterialApp`/route internals legitimately contribute
      // `IgnorePointer(ignoring: false)` ancestors, which do not block input.
      // The real requirement is that nothing above the buttons is ignoring
      // pointers, i.e. the card is genuinely clickable inside the overlay.
      List<IgnorePointer> blockingAncestors(Finder of) {
        return tester
            .widgetList<IgnorePointer>(
              find.ancestor(of: of, matching: find.byType(IgnorePointer)),
            )
            .where((widget) => widget.ignoring)
            .toList(growable: false);
      }

      expect(blockingAncestors(find.text('Allow once')), isEmpty);
      expect(blockingAncestors(find.text('Deny')), isEmpty);

      // And prove hittability through real taps on both targets.
      await tester.tap(find.text('Deny'));
      await tester.pump();
      await expectLater(pending, completion(isFalse));

      final second = coordinator.requestApproval(_request(id: 'call_2'));
      await tester.pump();
      await tester.tap(find.text('Allow once'));
      await tester.pump();
      await expectLater(second, completion(isTrue));
    });

    testWidgets('fits the 360x420 overlay without overflowing', (
      WidgetTester tester,
    ) async {
      final coordinator = ToolApprovalCoordinator();
      addTearDown(coordinator.dispose);

      await _pumpOverlay(tester, coordinator);
      final pending = coordinator.requestApproval(
        _request(
          name: 'input_type_text',
          summary: 'Type text into the focused window',
          argumentsPreview: '{"text":"${'x' * 400}"}',
        ),
      );
      await tester.pump();

      expect(tester.takeException(), isNull);
      expect(find.text('Allow once'), findsOneWidget);

      coordinator.deny();
      await expectLater(pending, completion(isFalse));
    });
  });
}
