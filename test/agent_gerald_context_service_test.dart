import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:gerald_overlay/agent/gerald_context_service.dart';
import 'package:gerald_overlay/agent/tool_models.dart';

String _read(String path) => File(path).readAsStringSync();

void main() {
  late Directory tempRoot;

  setUp(() async {
    tempRoot = await Directory.systemTemp.createTemp('gerald-context-test-');
  });

  tearDown(() async {
    if (tempRoot.existsSync()) {
      await tempRoot.delete(recursive: true);
    }
  });

  GeraldContextService serviceWith({
    DateTime Function()? clock,
    bool enabled = true,
    String? root,
  }) {
    return GeraldContextService(
      rootDirectory: root ?? tempRoot.path,
      clock: clock ?? () => DateTime(2026, 3, 14, 9, 26, 53),
      environment: const {'USERPROFILE': r'C:\Users\Zrald'},
      enabled: enabled,
    );
  }

  group('root resolution and lazy layout', () {
    test('uses the injected root override first', () {
      final service = serviceWith(root: tempRoot.path);
      expect(service.rootDirectory, tempRoot.path.replaceAll('\\', '/'));
      expect(
        service.dailyFilePath(DateTime(2026, 3, 14)),
        '${service.rootDirectory}/2026-03-14.md',
      );
      expect(
        service.currentFilePath,
        '${service.rootDirectory}/${GeraldContextService.kCurrentFileName}',
      );
    });

    test('honours GERALD_CONTEXT_DIR, then Documents/Gerald Context', () {
      final fromEnv = GeraldContextService(
        environment: const {'GERALD_CONTEXT_DIR': r'D:\gerald\ctx'},
        clock: () => DateTime(2026, 3, 14),
      );
      expect(fromEnv.rootDirectory, 'D:/gerald/ctx');

      final fromHome = GeraldContextService(
        environment: const {'USERPROFILE': r'C:\Users\Zrald'},
        clock: () => DateTime(2026, 3, 14),
      );
      expect(fromHome.rootDirectory, 'C:/Users/Zrald/Documents/Gerald Context');
    });

    test('returns null paths when no home/Documents folder is known', () {
      final service = GeraldContextService(
        environment: const {},
        clock: () => DateTime(2026, 3, 14),
      );
      expect(service.rootDirectory, isNull);
      expect(service.dailyFilePath(), isNull);
      expect(service.currentFilePath, isNull);
    });

    test('creates nothing until recordTurn actually writes', () async {
      final root = '${tempRoot.path}/nested/Gerald Context';
      final service = serviceWith(root: root);
      // Path inspection alone must never touch the filesystem.
      expect(service.rootDirectory, isNotNull);
      expect(service.dailyFilePath(), isNotNull);
      expect(service.currentFilePath, isNotNull);
      expect(Directory(root).existsSync(), isFalse);
      expect(await service.promptContext(), isEmpty);
      expect(Directory(root).existsSync(), isFalse);
    });
  });

  group('recordTurn', () {
    test('creates folder, dated daily file and CURRENT.md with timestamps',
        () async {
      final root = '${tempRoot.path}/Gerald Context';
      final service = serviceWith(root: root);
      await service.recordTurn(
        userText: 'Open my notes folder',
        assistantText: 'Opened it.',
        toolTrace: const [
          ToolTraceEntry(name: 'fs_list_directory', ok: true),
        ],
      );
      final dir = Directory(root);
      expect(dir.existsSync(), isTrue);
      final daily = File('$root/2026-03-14.md');
      expect(daily.existsSync(), isTrue);
      final current = File('$root/${GeraldContextService.kCurrentFileName}');
      expect(current.existsSync(), isTrue);

      final log = _read(daily.path);
      expect(log, contains('## 09:26:53'));
      expect(log, contains('- User: Open my notes folder'));
      expect(log, contains('- Gerald: Opened it.'));
      expect(log, contains('- Tools: fs_list_directory:ok'));
      expect(log, contains('- Outcome: ok'));

      final digest = _read(current.path);
      expect(digest, contains('Updated: 2026-03-14T09:26:53.000'));
      expect(digest, contains('- Request: Open my notes folder'));
      expect(digest, contains('- Reply: Opened it.'));
      expect(digest, contains('- Outcome: completed'));
    });

    test('appends without clobbering earlier entries', () async {
      final root = '${tempRoot.path}/ctx';
      var now = DateTime(2026, 3, 14, 9, 0, 0);
      final service = serviceWith(root: root, clock: () => now);
      await service.recordTurn(userText: 'first', assistantText: 'one');
      now = DateTime(2026, 3, 14, 9, 5, 0);
      await service.recordTurn(
        userText: 'second',
        assistantText: 'two',
        hadError: true,
      );
      final log = _read('$root/2026-03-14.md');
      expect(log, contains('## 09:00:00'));
      expect(log, contains('## 09:05:00'));
      expect(log.indexOf('first'), lessThan(log.indexOf('second')));
      expect(log, contains('- Outcome: ok'));
      expect(log, contains('- Outcome: error'));
      // The digest is replaced, not appended, so it stays the latest turn.
      final digest = _read('$root/${GeraldContextService.kCurrentFileName}');
      expect(digest, contains('second'));
      expect(digest.contains('first'), isFalse);
    });

    test('date rollover creates a new daily file', () async {
      final root = '${tempRoot.path}/ctx';
      var now = DateTime(2026, 3, 14, 23, 59, 0);
      final service = serviceWith(root: root, clock: () => now);
      await service.recordTurn(userText: 'day one', assistantText: 'a');
      now = DateTime(2026, 3, 15, 0, 1, 0);
      await service.recordTurn(userText: 'day two', assistantText: 'b');
      expect(File('$root/2026-03-14.md').existsSync(), isTrue);
      expect(File('$root/2026-03-15.md').existsSync(), isTrue);
      expect(_read('$root/2026-03-14.md'), contains('day one'));
      expect(_read('$root/2026-03-15.md'), contains('day two'));
      expect(_read('$root/2026-03-14.md').contains('day two'), isFalse);
    });

    test('redacts secrets from stored text', () async {
      const payload =
          'QUJDREVGR0hJSktMTU5PUFFSU1RVVldYWVowMTIzNDU2Nzg5QUJDREVGR0g';
      final root = '${tempRoot.path}/ctx';
      final service = serviceWith(root: root);
      await service.recordTurn(
        userText: 'use sk-abcdefghijklmnop and password=hunter2 please',
        assistantText: 'Authorization: Bearer abc123def456 blob $payload',
        toolTrace: const [
          ToolTraceEntry(
            name: 'shell_run_command',
            ok: false,
            errorCode: 'denied',
          ),
        ],
      );
      final log = _read('$root/2026-03-14.md');
      final digest = _read('$root/${GeraldContextService.kCurrentFileName}');
      for (final text in [log, digest]) {
        expect(text.contains('sk-abcdefghijklmnop'), isFalse);
        expect(text.contains('hunter2'), isFalse);
        expect(text.contains('abc123def456'), isFalse);
        expect(text.contains(payload), isFalse);
        expect(text, contains('shell_run_command:error (denied)'));
      }
    });

    test('tool trace is capped to the last entries and stays content-free',
        () async {
      final root = '${tempRoot.path}/ctx';
      final service = serviceWith(root: root);
      final trace = [
        for (var i = 0; i < 20; i++)
          ToolTraceEntry(name: 'fs_read_file_$i', ok: i.isEven),
      ];
      await service.recordTurn(
        userText: 'trace',
        assistantText: 'done',
        toolTrace: trace,
        timedOut: true,
      );
      final log = _read('$root/2026-03-14.md');
      final toolsLine = log
          .split('\n')
          .firstWhere((line) => line.startsWith('- Tools: '));
      final rendered = toolsLine.substring('- Tools: '.length);
      expect(
        rendered.split(', '),
        hasLength(GeraldContextService.kMaxToolTraceEntries),
      );
      expect(rendered.contains('fs_read_file_0:'), isFalse);
      expect(rendered, contains('fs_read_file_19:error'));
      expect(log, contains('- Outcome: timed out'));
    });

    test('enabled=false makes recordTurn a silent no-op', () async {
      final root = '${tempRoot.path}/ctx';
      final service = serviceWith(root: root, enabled: false);
      await service.recordTurn(userText: 'hi', assistantText: 'hello');
      expect(Directory(root).existsSync(), isFalse);
      expect(await service.promptContext(), isEmpty);
    });
  });

  group('promptContext', () {
    test('is empty before any turn, then returns the bounded digest', () async {
      final root = '${tempRoot.path}/ctx';
      final service = serviceWith(root: root);
      expect(await service.promptContext(), isEmpty);
      await service.recordTurn(
        userText: 'summarize yesterday',
        assistantText: 'You wrote three notes.',
      );
      final context = await service.promptContext();
      expect(context, contains('# Current digest'));
      expect(context, contains('summarize yesterday'));
      expect(context, contains('You wrote three notes.'));
      expect(context.length, lessThanOrEqualTo(
        GeraldContextService.kMaxPromptContextChars + '…[truncated]'.length,
      ));
    });

    test('truncates long digests to maxChars and honours maxChars argument',
        () async {
      final root = '${tempRoot.path}/ctx';
      final service = serviceWith(root: root);
      Directory(root).createSync(recursive: true);
      File('$root/${GeraldContextService.kCurrentFileName}')
          .writeAsStringSync('# Gerald context digest\n${'x' * 5000}');
      final context = await service.promptContext(maxChars: 200);
      expect(context.length, lessThanOrEqualTo(200 + '…[truncated]'.length));
      expect(context, endsWith('…[truncated]'));
    });

    test('falls back to the daily log and strips base64 data URLs', () async {
      final root = '${tempRoot.path}/ctx';
      final service = serviceWith(root: root);
      Directory(root).createSync(recursive: true);
      File('$root/2026-03-14.md').writeAsStringSync(
        '## 09:00:00\n- User: screenshot please\n'
        '- Gerald: data:image/png;base64,AAAA${'B' * 40} done\n',
      );
      final context = await service.promptContext();
      expect(context, contains('# Latest daily log'));
      expect(context, contains('screenshot please'));
      expect(context.contains('base64,'), isFalse);
    });

    test('write and read failures are swallowed', () async {
      // A plain file where the context folder should be -> mkdir fails.
      final blocker = File('${tempRoot.path}/blocker');
      blocker.writeAsStringSync('not a directory');
      final blocked = serviceWith(root: blocker.path);
      await expectLater(
        blocked.recordTurn(userText: 'hi', assistantText: 'hello'),
        completes,
      );
      expect(await blocked.promptContext(), isEmpty);

      // Unreadable digest bytes -> readAsString throws inside promptContext.
      final root = '${tempRoot.path}/bad-bytes';
      Directory(root).createSync(recursive: true);
      File('$root/${GeraldContextService.kCurrentFileName}')
          .writeAsBytesSync(const [0xFF, 0xFE, 0xFD, 0xFC, 0x80, 0x81]);
      final corrupted = serviceWith(root: root);
      final context = await corrupted.promptContext();
      expect(context, isEmpty);
    });
  });

  group('pure helpers', () {
    test('dayStamp/timeStamp pad to fixed widths', () {
      final stamp = DateTime(2026, 1, 5, 7, 8, 9);
      expect(GeraldContextService.dayStamp(stamp), '2026-01-05');
      expect(GeraldContextService.timeStamp(stamp), '07:08:09');
    });

    test('formatToolTrace renders only name/status/code', () {
      expect(GeraldContextService.formatToolTrace(const []), isEmpty);
      final rendered = GeraldContextService.formatToolTrace(const [
        ToolTraceEntry(name: 'fs_read_file', ok: true),
        ToolTraceEntry(name: 'browser_click', ok: false, errorCode: 'denied'),
      ]);
      expect(rendered, 'fs_read_file:ok, browser_click:error (denied)');
    });

    test('sanitizeContextText collapses whitespace and bounds length', () {
      expect(
        GeraldContextService.sanitizeContextText('   ', maxChars: 10),
        isEmpty,
      );
      final cleaned = GeraldContextService.sanitizeContextText(
        'line one\n\n  line two  with sk-abcdefghijklmnop',
        maxChars: 200,
      );
      expect(cleaned, contains('line one line two with'));
      expect(cleaned.contains('sk-abcdefghijklmnop'), isFalse);
      final bounded = GeraldContextService.sanitizeContextText(
        'y' * 100,
        maxChars: 20,
      );
      expect(bounded, endsWith('…[truncated]'));
      expect(bounded.length, lessThanOrEqualTo(20 + '…[truncated]'.length));
    });

    test('describeContextLayout reports the dated file layout', () {
      final layout = describeContextLayout(
        root: 'C:/Users/Zrald/Documents/Gerald Context',
        timestamp: DateTime(2026, 3, 14),
      );
      expect(
        layout['daily'],
        'C:/Users/Zrald/Documents/Gerald Context/2026-03-14.md',
      );
      expect(
        layout['current'],
        'C:/Users/Zrald/Documents/Gerald Context/CURRENT.md',
      );
      expect(layout['stamp'], '2026-03-14');
    });

    test('toolTraceLine is a stable JSON shape', () {
      final line = toolTraceLine(const [
        ToolTraceEntry(name: 'fs_read_file', ok: true),
        ToolTraceEntry(name: 'browser_click', ok: false, errorCode: 'denied'),
      ]);
      expect(
        line,
        '[{"name":"fs_read_file","ok":true},'
        '{"name":"browser_click","ok":false,"errorCode":"denied"}]',
      );
    });
  });
}
