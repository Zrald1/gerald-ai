// Widget tests for the small service-status note shown inside the hidden
// settings panel (`Ctrl+1`).
//
// Kept deliberately narrow (like `test/widget_test.dart`): the real
// `GeraldOverlayApp` mounts the 3D viewport/GPU engine, which cannot be pumped
// in a headless `flutter test` run, so this suite only covers the widget that
// `app.dart` wires into the panel.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gerald_overlay/ui/gerald_service_status_note.dart';

Widget _host(Widget child) {
  return MaterialApp(
    theme: ThemeData(brightness: Brightness.dark, useMaterial3: true),
    home: Scaffold(backgroundColor: Colors.black, body: Center(child: child)),
  );
}

void main() {
  group('GeraldServiceStatusNote', () {
    testWidgets('explains browser pairing and the context folder', (
      WidgetTester tester,
    ) async {
      await tester.pumpWidget(_host(const GeraldServiceStatusNote()));
      await tester.pumpAndSettle();

      expect(
        find.textContaining('Browser bridge'),
        findsOneWidget,
      );
      expect(
        find.textContaining('your current default browser'),
        findsOneWidget,
      );
      expect(
        find.textContaining('One-time manual setup is required'),
        findsOneWidget,
      );
      expect(
        find.textContaining('does not allow silent extension installation'),
        findsOneWidget,
      );
      expect(
        find.textContaining('GERALD_BROWSER_TARGET=managed'),
        findsOneWidget,
      );
      expect(
        find.textContaining('browser_extension/ unpacked'),
        findsOneWidget,
      );
      // The automatic setup helper is named, plus its opt-out switch.
      expect(
        find.textContaining('automatic Browser Setup helper'),
        findsOneWidget,
      );
      expect(find.textContaining('browser_setup'), findsOneWidget);
      expect(find.textContaining('chrome://extensions'), findsOneWidget);
      expect(
        find.textContaining('copies the extension folder path'),
        findsOneWidget,
      );
      expect(find.textContaining('opens the token file'), findsOneWidget);
      expect(
        find.textContaining('GERALD_BROWSER_SETUP_ASSIST=0'),
        findsOneWidget,
      );
      expect(
        find.textContaining('suppress that auto-open'),
        findsOneWidget,
      );
      // The old claim that Gerald always launches its own managed profile is
      // gone.
      expect(find.textContaining('managed browser profile'), findsNothing);
      expect(find.textContaining('GERALD_BROWSER_AUTO_PAIR=0'), findsNothing);
      expect(find.textContaining('Documents\\Gerald Context'), findsOneWidget);
      expect(find.textContaining('CURRENT.md'), findsOneWidget);
      expect(find.textContaining('Daily context memory'), findsOneWidget);
    });

    testWidgets('carries no secret, token value, or page content', (
      WidgetTester tester,
    ) async {
      await tester.pumpWidget(_host(const GeraldServiceStatusNote()));
      await tester.pumpAndSettle();

      // Only the *path* of the token file may be mentioned — never a token
      // value, base64 blob or page snapshot.
      final texts = tester
          .widgetList<Text>(find.byType(Text))
          .map((t) => t.data ?? '')
          .join('\n');
      expect(texts.contains('token'), isTrue);
      expect(RegExp(r'[A-Za-z0-9_\-]{32,}').hasMatch(texts), isFalse);
      expect(texts.contains('base64'), isFalse);
      expect(texts.contains('Authorization'), isFalse);
    });

    testWidgets('is pointer-transparent to taps (no buttons, no hotkeys)', (
      WidgetTester tester,
    ) async {
      var taps = 0;
      await tester.pumpWidget(
        _host(
          GestureDetector(
            onTap: () => taps++,
            child: const GeraldServiceStatusNote(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byType(GeraldServiceStatusNote));
      await tester.pump();

      // No interactive child exists; the tap falls through to the parent.
      expect(find.byType(IconButton), findsNothing);
      expect(find.byType(TextField), findsNothing);
      expect(taps, 1);
    });
  });
}
