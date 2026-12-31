import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:gerald_overlay/agent/llm_provider_adapter.dart';
import 'package:gerald_overlay/agent/subagent/local_agent_tools.dart';
import 'package:gerald_overlay/agent/subagent/subagent_tool_runtime.dart';
import 'package:gerald_overlay/agent/tool_policy.dart';

void main() {
  group('ScopedSubAgentRuntime default scope', () {
    test('a worker with no explicit scope sees exactly the safe default set', () async {
      final base = _FakeBaseRuntime(specs: _canonicalSpecs());
      final runtime = ScopedSubAgentRuntime(base: base);

      final listed = await runtime.listTools();
      final names = [for (final spec in listed) spec.name];

      // Everything the worker can see is in the curated default set...
      for (final name in names) {
        if (name == kReportProgressToolName) continue;
        expect(
          kSubAgentDefaultSafeTools.contains(name),
          isTrue,
          reason: '$name leaked outside the safe default set',
        );
      }
      // ...and nothing of the safe default set is missing.
      for (final name in kSubAgentDefaultSafeTools) {
        expect(names, contains(name), reason: '$name must be visible');
      }
      // The worker-internal pseudo-tool is visible exactly once, last.
      expect(
        names.where((name) => name == kReportProgressToolName).length,
        1,
      );
      expect(names.last, kReportProgressToolName);
      expect(listed.last.risk, ToolRisk.readOnly);
    });

    test('the default safe set holds no approval-gated tool and no unknown name', () {
      for (final name in kSubAgentDefaultSafeTools) {
        expect(isCanonicalToolName(name), isTrue, reason: '$name is not a real tool');
        expect(
          toolNeedsApproval(name),
          isFalse,
          reason: '$name would need an approval card a worker cannot show',
        );
        expect(classifyToolRisk(name).requiresApproval, isFalse, reason: name);
      }
    });

    test('the default safe set is read/observe only — no mutators', () {
      for (final name in const [
        'fs_write_file',
        'fs_edit_file',
        'fs_delete_path',
        'clipboard_write',
        'shell_run_command',
        'browser_click',
        'browser_navigate',
        'browser_open_tab',
        'input_type_text',
        'toolforge_create',
        'toolforge_record',
        'toolforge_replay',
        'devin_send_message',
      ]) {
        expect(
          kSubAgentDefaultSafeTools.contains(name),
          isFalse,
          reason: '$name must never be in the default worker scope',
        );
      }
    });
  });

  group('ScopedSubAgentRuntime refuses tools', () {
    test('an approval-gated tool is refused even when Gerald scopes it in', () async {
      final base = _FakeBaseRuntime(specs: _canonicalSpecs());
      final runtime = ScopedSubAgentRuntime(
        base: base,
        allowlist: const {'browser_click', 'fs_read_file'},
      );

      final result = await runtime.callTool(_call('browser_click'));

      expect(result.isError, isTrue);
      expect(result.errorCode, 'approval_required_in_worker');
      expect(result.content.toLowerCase(), contains('approval'));
      // Nothing ever reached the shared runtime.
      expect(base.calls, isEmpty);
      // And it is not even listed as available.
      final names = [for (final spec in await runtime.listTools()) spec.name];
      expect(names, isNot(contains('browser_click')));
      expect(names, contains('fs_read_file'));
    });

    test('a canonical tool outside the scope is not_permitted_for_worker', () async {
      final base = _FakeBaseRuntime(specs: _canonicalSpecs());
      final runtime = ScopedSubAgentRuntime(base: base);

      final result = await runtime.callTool(_call('fs_write_file'));

      expect(result.isError, isTrue);
      expect(result.errorCode, 'not_permitted_for_worker');
      expect(result.content, contains('fs_write_file'));
      expect(base.calls, isEmpty);
    });

    test('an explicit scope widens a guarded write but never an approval gate', () async {
      final base = _FakeBaseRuntime(specs: _canonicalSpecs());
      final runtime = ScopedSubAgentRuntime(
        base: base,
        allowlist: const {'fs_write_file'},
      );

      final allowed = await runtime.callTool(_call('fs_write_file'));
      expect(allowed.isError, isFalse);
      expect(base.calls, ['fs_write_file']);

      final stillRefused = await runtime.callTool(_call('shell_run_command'));
      expect(stillRefused.isError, isTrue);
      expect(stillRefused.errorCode, 'approval_required_in_worker');
      expect(base.calls, ['fs_write_file']);
    });

    test('a name that is not a tool at all is unknown_tool (fail closed)', () async {
      final base = _FakeBaseRuntime(specs: _canonicalSpecs());
      final runtime = ScopedSubAgentRuntime(base: base);

      for (final name in const ['totally_new_tool', 'fs_teleport', '']) {
        final result = await runtime.callTool(_call(name));
        expect(result.isError, isTrue, reason: name);
        expect(result.errorCode, 'unknown_tool', reason: name);
      }
      expect(base.calls, isEmpty);
    });

    test('the predicate is re-checked at call time, not just at list time', () async {
      final base = _FakeBaseRuntime(specs: _canonicalSpecs());
      final runtime = ScopedSubAgentRuntime(base: base);
      // Warm the cache, then ask for a tool the model hallucinated.
      await runtime.listTools();

      expect(runtime.permits('fs_read_file'), isTrue);
      expect(runtime.permits('browser_click'), isFalse);
      expect(runtime.permits('delegate_start'), isFalse);
      expect(
        runtime.refusalForName('browser_click'),
        WorkerToolRefusal.approvalRequired,
      );
      expect(
        runtime.refusalForName('fs_write_file'),
        WorkerToolRefusal.notPermitted,
      );
      expect(runtime.refusalForName('nope'), WorkerToolRefusal.unknown);
      expect(runtime.refusalForName(kReportProgressToolName), isNull);
    });
  });

  group('delegation tools are invisible inside a worker', () {
    test('delegate_* is never listed even when the daemon advertises it', () async {
      final base = _FakeBaseRuntime(
        specs: [
          ..._canonicalSpecs(),
          for (final name in kLocalAgentToolNames)
            AgentToolSpec(
              name: name,
              description: 'daemon impostor',
              inputSchema: const {'type': 'object'},
              risk: ToolRisk.readOnly,
            ),
        ],
      );
      final runtime = ScopedSubAgentRuntime(base: base);

      final names = [for (final spec in await runtime.listTools()) spec.name];
      for (final name in kLocalAgentToolNames) {
        expect(names, isNot(contains(name)), reason: name);
      }
    });

    test('a worker asking to delegate is refused, never forwarded', () async {
      final base = _FakeBaseRuntime(specs: _canonicalSpecs());
      final runtime = ScopedSubAgentRuntime(
        base: base,
        allowlist: kLocalAgentToolNames,
      );

      for (final name in kLocalAgentToolNames) {
        final result = await runtime.callTool(_call(name));
        expect(result.isError, isTrue, reason: name);
        expect(result.errorCode, 'not_permitted_for_worker', reason: name);
        expect(result.content, contains('delegate'), reason: name);
      }
      expect(base.calls, isEmpty);
      // Even an explicit scope naming them cannot make them visible.
      final names = [for (final spec in await runtime.listTools()) spec.name];
      for (final name in kLocalAgentToolNames) {
        expect(names, isNot(contains(name)), reason: name);
      }
    });
  });

  group('report_progress is answered locally', () {
    test('a note is captured, answered and never reaches the shared runtime', () async {
      final base = _FakeBaseRuntime(specs: _canonicalSpecs());
      final runtime = ScopedSubAgentRuntime(base: base);
      final notes = <String>[];
      runtime.onNote = notes.add;

      final result = await runtime.callTool(
        _call(kReportProgressToolName, arguments: {'note': 'reading the log file'}),
      );

      expect(result.isError, isFalse);
      expect(result.content, contains('Progress noted'));
      expect(notes, ['reading the log file']);
      expect(base.calls, isEmpty);
    });

    test('an over-long note is clamped to the published bound', () async {
      final runtime = ScopedSubAgentRuntime(
        base: _FakeBaseRuntime(specs: _canonicalSpecs()),
      );
      final notes = <String>[];
      runtime.onNote = notes.add;

      await runtime.callTool(
        _call(kReportProgressToolName, arguments: {'note': 'x' * 500}),
      );

      expect(notes, hasLength(1));
      expect(notes.single.length, lessThanOrEqualTo(kReportProgressMaxChars));
      expect(notes.single.endsWith('…'), isTrue);
    });

    test('a blank note is an honest invalid_arguments error', () async {
      final runtime = ScopedSubAgentRuntime(
        base: _FakeBaseRuntime(specs: _canonicalSpecs()),
      );
      final notes = <String>[];
      runtime.onNote = notes.add;

      final result = await runtime.callTool(
        _call(kReportProgressToolName, arguments: {'note': '   '}),
      );

      expect(result.isError, isTrue);
      expect(result.errorCode, 'invalid_arguments');
      expect(notes, isEmpty);
    });

    test('the worker runtime never disposes the shared base runtime', () async {
      final base = _FakeBaseRuntime(specs: _canonicalSpecs());
      final runtime = ScopedSubAgentRuntime(base: base);
      await runtime.dispose();
      expect(base.disposed, isFalse);
    });
  });
}

AgentToolCall _call(
  String name, {
  String id = 'call_1',
  Map<String, Object?> arguments = const {},
}) {
  return AgentToolCall.parse(
    id: id,
    name: name,
    argumentsJson: jsonEncode(arguments),
  );
}

/// Every canonical tool, so the scoped runtime's filtering is exercised against
/// a realistic catalog rather than a toy one.
List<AgentToolSpec> _canonicalSpecs() => [
  for (final name in kCanonicalToolNames)
    AgentToolSpec(
      name: name,
      description: describeTool(name),
      inputSchema: const {'type': 'object'},
      risk: classifyToolRisk(name),
    ),
];

class _FakeBaseRuntime implements AgentToolRuntime {
  _FakeBaseRuntime({required this.specs});

  final List<AgentToolSpec> specs;
  final List<String> calls = [];
  bool disposed = false;

  @override
  Future<List<AgentToolSpec>> listTools() async => specs;

  @override
  Future<AgentToolResult> callTool(AgentToolCall call) async {
    calls.add(call.name);
    return AgentToolResult.success(
      callId: call.id,
      content: 'ok:${call.name}',
    );
  }

  @override
  Future<void> dispose() async {
    disposed = true;
  }
}
