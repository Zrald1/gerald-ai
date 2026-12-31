// Live integration smoke test: real `McpToolRuntime` -> real Python MCP daemon
// (`tools/gerald_mcp_server.py`) over stdio.
//
// This is OPT-IN. Normal `flutter test` runs stay offline and fast; every test
// here is skipped unless the environment variable below is `1`:
//
//   PowerShell:  $env:GERALD_RUN_MCP_DART_SMOKE = '1'; flutter test test/mcp_live_integration_test.dart
//   bash:        GERALD_RUN_MCP_DART_SMOKE=1 flutter test test/mcp_live_integration_test.dart
//
// It requires the Python environment described in `tools/README.md` (`mcp`
// importable by the interpreter) and, optionally, `GERALD_PYTHON` to point at
// that interpreter.
//
// No production code is modified by this file.

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:gerald_overlay/agent/mcp_tool_runtime.dart';
import 'package:gerald_overlay/agent/tool_models.dart';

/// Opt-in gate. Everything is skipped unless explicitly requested.
const String kLiveSmokeEnvVar = 'GERALD_RUN_MCP_DART_SMOKE';

final bool _smokeEnabled = Platform.environment[kLiveSmokeEnvVar] == '1';

final String? _skipReason = _smokeEnabled
    ? null
    : 'Live MCP smoke disabled; set $kLiveSmokeEnvVar=1 to run '
          '(needs Python with the `mcp` package, see tools/README.md).';

/// Windows Python startup imports `mcp`/pydantic, which can take seconds.
const Duration _requestTimeout = Duration(seconds: 90);
const Duration _connectTimeout = Duration(seconds: 60);

/// Generous wall-clock cap so the live suite never hangs forever.
const Timeout _testTimeout = Timeout(Duration(minutes: 4));

/// Parses the JSON envelope the daemon returns as the tool's text content.
Map<String, Object?> _envelope(AgentToolResult result) {
  final Object? decoded;
  try {
    decoded = jsonDecode(result.content);
  } on FormatException catch (error) {
    fail('Tool result was not a JSON envelope (${error.message}): '
        '${result.content}');
  }
  if (decoded is! Map) {
    fail('Expected a JSON object envelope, got: ${result.content}');
  }
  return {for (final entry in decoded.entries) '${entry.key}': entry.value};
}

AgentToolCall _call(String id, String name, Map<String, Object?> arguments) {
  return AgentToolCall.parse(
    id: id,
    name: name,
    argumentsJson: jsonEncode(arguments),
  );
}

void main() {
  group('live MCP tool daemon (Dart runtime -> Python stdio)', () {
    late Directory root;
    late McpToolRuntime runtime;

    // Guards keep normal `flutter test` completely side-effect free: per-test
    // `skip` still runs group lifecycle callbacks, so nothing may be created
    // unless the smoke is explicitly enabled.
    setUpAll(() {
      if (!_smokeEnabled) return;
      root = Directory.systemTemp.createTempSync('gerald_dart_mcp_smoke_');
      runtime = McpToolRuntime(
        allowedRoots: [root.path],
        // Never write an audit log into the developer's real LOCALAPPDATA.
        extraEnvironment: const {'GERALD_AUDIT_DISABLE': '1'},
        requestTimeout: _requestTimeout,
        connectTimeout: _connectTimeout,
      );
    });

    tearDownAll(() async {
      if (!_smokeEnabled) return;
      await runtime.dispose();
      try {
        if (root.existsSync()) root.deleteSync(recursive: true);
      } catch (_) {
        // Best-effort cleanup of the temp root.
      }
    });

    test('finds the development-layout daemon script', () {
      final script = findGeraldMcpServerScript();
      expect(
        script,
        isNotNull,
        reason:
            'tools/gerald_mcp_server.py not found from '
            '${Directory.current.path}; run this test from gerald_overlay/',
      );
      expect(script!.replaceAll('\\', '/'), endsWith('tools/gerald_mcp_server.py'));
    }, skip: _skipReason, timeout: _testTimeout);

    test('listTools returns the real Python tool specs', () async {
      final specs = await runtime.listTools();
      expect(
        specs,
        isNotEmpty,
        reason: 'daemon did not start: ${runtime.lastError ?? 'no detail'}',
      );

      final byName = {for (final spec in specs) spec.name: spec};
      expect(byName.containsKey('fs_write_file'), isTrue);
      expect(byName.containsKey('fs_read_file'), isTrue);

      // The canonical surface the merged plan freezes.
      expect(specs.length, greaterThanOrEqualTo(30));

      // Risk tiers come from Gerald's catalogue, not from the server.
      expect(byName['fs_read_file']!.risk, ToolRisk.readOnly);
      expect(byName['fs_write_file']!.risk, ToolRisk.guardedWrite);
      expect(byName['fs_delete_path']!.risk, ToolRisk.highRisk);

      // Schema was normalized into a provider-neutral object schema.
      final writeSchema = byName['fs_write_file']!.inputSchema;
      expect(writeSchema['type'], 'object');
      expect(byName['fs_write_file']!.argumentNames, contains('path'));

      // A second call is served from the cache and stays identical.
      final again = await runtime.listTools();
      expect(again.length, specs.length);
    }, skip: _skipReason, timeout: _testTimeout);

    test('fs_write_file writes real bytes inside the allowed root', () async {
      final target = '${root.path}/notes.txt';
      const text = 'hello from dart live smoke';

      final result = await runtime.callTool(
        _call('fs_write_file', 'fs_write_file', {
          'path': target,
          'content': text,
        }),
      );
      expect(
        result.isError,
        isFalse,
        reason: 'write failed: ${result.content}',
      );
      expect(result.callId, 'fs_write_file');

      final envelope = _envelope(result);
      expect(envelope['ok'], isTrue, reason: result.content);
      expect(envelope['bytes_written'], text.length);

      // The assertion that matters: real bytes on disk.
      final file = File(target);
      expect(file.existsSync(), isTrue);
      expect(file.readAsStringSync(), text);
    }, skip: _skipReason, timeout: _testTimeout);

    test('fs_read_file reads back the exact text', () async {
      final target = '${root.path}/notes.txt';
      const text = 'hello from dart live smoke';

      // Self-sufficient: seed the file if this test runs on its own.
      if (!File(target).existsSync()) {
        await runtime.callTool(
          _call('seed', 'fs_write_file', {
            'path': target,
            'content': text,
          }),
        );
      }

      final result = await runtime.callTool(
        _call('fs_read_file', 'fs_read_file', {'path': target}),
      );
      expect(result.isError, isFalse, reason: result.content);

      final envelope = _envelope(result);
      expect(envelope['ok'], isTrue, reason: result.content);
      expect(envelope['text'], text);
      expect(envelope['truncated'], isFalse);
    }, skip: _skipReason, timeout: _testTimeout);

    test('refuses to overwrite without overwrite=true', () async {
      final target = '${root.path}/notes.txt';
      if (!File(target).existsSync()) {
        await runtime.callTool(
          _call('seed', 'fs_write_file', {
            'path': target,
            'content': 'hello from dart live smoke',
          }),
        );
      }

      final result = await runtime.callTool(
        _call('fs_write_file', 'fs_write_file', {
          'path': target,
          'content': 'clobbered',
        }),
      );
      // The daemon reports the refusal as an `ok: false` envelope; the Dart
      // runtime must surface that as a real error, not a successful result.
      expect(
        result.isError,
        isTrue,
        reason: 'a refused overwrite must not look like success: '
            '${result.content}',
      );
      expect(result.content, contains('file_exists'));
      // The full envelope is still preserved for the model to read.
      expect(_envelope(result)['ok'], isFalse);
      // The refusal must not have damaged the existing file.
      expect(
        File(target).readAsStringSync(),
        'hello from dart live smoke',
      );
    }, skip: _skipReason, timeout: _testTimeout);

    test('the temp allowed root really exists on disk', () {
      expect(root.existsSync(), isTrue);
    }, skip: _skipReason, timeout: _testTimeout);

    test('a write outside the allowed root is rejected and creates nothing',
        () async {
      // A *sibling* of the allowed root: guaranteed outside confinement yet
      // not a protected system location, so the daemon's own policy (not a
      // deny-list) is what rejects it.
      final outside = '${root.parent.path}/gerald_dart_outside_probe.txt';
      final outsideFile = File(outside);
      if (outsideFile.existsSync()) outsideFile.deleteSync();

      final result = await runtime.callTool(
        _call('fs_write_file', 'fs_write_file', {
          'path': outside,
          'content': 'should never be written',
        }),
      );

      expect(
        result.isError,
        isTrue,
        reason: 'expected a confinement error, got: ${result.content}',
      );
      expect(result.content, contains('path_not_allowed'));
      expect(
        outsideFile.existsSync(),
        isFalse,
        reason: 'the daemon wrote outside its allowed root',
      );
    }, skip: _skipReason, timeout: _testTimeout);

    test('dispose shuts the runtime down and later calls fail closed', () async {
      // A second, short-lived runtime so the shared one stays usable for the
      // tests above regardless of ordering.
      final disposable = McpToolRuntime(
        allowedRoots: [root.path],
        extraEnvironment: const {'GERALD_AUDIT_DISABLE': '1'},
        requestTimeout: _requestTimeout,
        connectTimeout: _connectTimeout,
      );
      final specs = await disposable.listTools();
      expect(
        specs,
        isNotEmpty,
        reason: 'daemon did not start: ${disposable.lastError ?? 'no detail'}',
      );
      expect(disposable.cachedSpecs, isNotEmpty);

      await disposable.dispose();
      // Observable teardown: disposed flag set, cache cleared, calls fail
      // closed instead of reaching a dead child, and dispose is idempotent.
      expect(disposable.isDisposed, isTrue);
      expect(disposable.cachedSpecs, isEmpty);

      final afterDispose = await disposable.callTool(
        _call('after', 'fs_read_file', {'path': '${root.path}/notes.txt'}),
      );
      expect(afterDispose.isError, isTrue);
      expect(afterDispose.content, contains('shut down'));

      expect(await disposable.listTools(), isEmpty);
      await disposable.dispose(); // second dispose must not throw
    }, skip: _skipReason, timeout: _testTimeout);
  });
}
