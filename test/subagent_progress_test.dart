import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:gerald_overlay/agent/llm_provider_adapter.dart';
import 'package:gerald_overlay/agent/subagent/subagent.dart';
import 'package:gerald_overlay/agent/subagent/subagent_models.dart';
import 'package:gerald_overlay/agent/subagent/subagent_tool_runtime.dart';
import 'package:gerald_overlay/voice/meta_model_client.dart';

/// A secret-shaped string assembled at runtime so no real-looking credential
/// is ever committed to the test source.
final String _fakeSecret = 'sk' '-${'a' * 24}';

void main() {
  group('worker progress milestones', () {
    test('emits started, note, step and done in order', () async {
      final runtime = _FakeRuntime();
      final provider = _ScriptedProvider([
        _toolTurn('call_note', kReportProgressToolName, {
          'note': 'opening the folder',
        }),
        _toolTurn('call_read', 'fs_read_file', {'path': 'C:/GeraldWork/a.txt'}),
        _finalText('found the note'),
      ]);
      final events = <SubAgentProgressEvent>[];
      final worker = _worker(provider: provider, runtime: runtime, events: events);

      final result = await worker.run();

      expect(result.status, SubAgentStatus.done);
      expect(result.summary, 'found the note');
      expect(
        events.map((event) => event.kind).toList(),
        [
          SubAgentProgressKind.started,
          SubAgentProgressKind.note,
          SubAgentProgressKind.step,
          SubAgentProgressKind.done,
        ],
      );
      // Every event belongs to this worker.
      expect(events.every((event) => event.id == 'sa_1'), isTrue);
      expect(events[1].note, 'opening the folder');
      expect(events[2].toolName, 'fs_read_file');
    });

    test('a failed provider turn emits failed with an error note', () async {
      final provider = _ScriptedProvider([
        _ThrowingTurn(
          const MetaModelException('provider exploded', retryable: false),
        ),
      ]);
      final events = <SubAgentProgressEvent>[];
      final worker = _worker(
        provider: provider,
        runtime: _FakeRuntime(),
        events: events,
      );

      final result = await worker.run();

      expect(result.status, SubAgentStatus.failed);
      expect(events.map((event) => event.kind).last, SubAgentProgressKind.failed);
    });

    test('a worker hitting its step cap ends done but reports the truncation', () async {
      final provider = _ScriptedProvider([
        for (var i = 0; i < 6; i++)
          _toolTurn('call_$i', 'fs_read_file', {'path': 'C:/a$i.txt'}),
      ]);
      final events = <SubAgentProgressEvent>[];
      final worker = _worker(
        provider: provider,
        runtime: _FakeRuntime(),
        events: events,
        maxSteps: 2,
      );

      final result = await worker.run();

      expect(result.status, SubAgentStatus.done);
      expect(result.truncatedByRoundLimit, isTrue);
      expect(result.steps, 2);
    });
  });

  group('report_progress notes are clamped and sanitized', () {
    test('an over-long note is clamped to the published bound', () async {
      final provider = _ScriptedProvider([
        _toolTurn('call_note', kReportProgressToolName, {'note': 'x' * 400}),
        _finalText('done'),
      ]);
      final events = <SubAgentProgressEvent>[];
      final worker = _worker(
        provider: provider,
        runtime: _FakeRuntime(),
        events: events,
      );

      await worker.run();

      final note = events
          .firstWhere((event) => event.kind == SubAgentProgressKind.note)
          .note;
      expect(note, isNotNull);
      // truncateForPreview keeps at most maxLength characters and appends one
      // ellipsis, so the hard bound is 140 + 1.
      expect(note!.length, lessThanOrEqualTo(kReportProgressMaxChars + 1));
    });

    test('a note containing a secret is redacted before it becomes an event', () async {
      final provider = _ScriptedProvider([
        _toolTurn('call_note', kReportProgressToolName, {
          'note': 'using Authorization: Bearer $_fakeSecret now',
        }),
        _finalText('done'),
      ]);
      final events = <SubAgentProgressEvent>[];
      final worker = _worker(
        provider: provider,
        runtime: _FakeRuntime(),
        events: events,
      );

      await worker.run();

      final note = events
          .firstWhere((event) => event.kind == SubAgentProgressKind.note)
          .note!;
      expect(note.contains(_fakeSecret), isFalse);
      expect(note, contains('[redacted]'));
    });

    test('a blank note produces no note event', () async {
      final provider = _ScriptedProvider([
        _toolTurn('call_note', kReportProgressToolName, {'note': '   '}),
        _finalText('done'),
      ]);
      final events = <SubAgentProgressEvent>[];
      final worker = _worker(
        provider: provider,
        runtime: _FakeRuntime(),
        events: events,
      );

      await worker.run();

      expect(events.where((event) => event.kind == SubAgentProgressKind.note), isEmpty);
    });
  });

  group('events never carry arguments, results or secrets', () {
    test('a step event carries only the tool name', () async {
      final provider = _ScriptedProvider([
        _toolTurn('call_read', 'fs_read_file', {
          'path': 'C:/Users/zrald/private/page.txt',
        }),
        _finalText('done'),
      ]);
      final events = <SubAgentProgressEvent>[];
      final worker = _worker(
        provider: provider,
        runtime: _FakeRuntime(),
        events: events,
      );

      await worker.run();

      final step = events.firstWhere(
        (event) => event.kind == SubAgentProgressKind.step,
      );
      expect(step.toolName, 'fs_read_file');
      expect(step.note, isNull);
      final serialized = jsonEncode(step.toJson());
      expect(serialized.contains('private'), isFalse);
      expect(serialized.contains('page.txt'), isFalse);
      expect(serialized.contains('tool result body'), isFalse);
    });

    test('no event leaks the api key or a tool result body', () async {
      final provider = _ScriptedProvider([
        _toolTurn('call_read', 'fs_read_file', {'path': 'C:/GeraldWork/notes.txt'}),
        _finalText('done'),
      ]);
      final events = <SubAgentProgressEvent>[];
      final worker = _worker(
        provider: provider,
        runtime: _FakeRuntime(),
        events: events,
        apiKey: _fakeSecret,
      );

      await worker.run();

      final blob = events.map((e) => jsonEncode(e.toJson())).join('\n');
      expect(blob.contains(_fakeSecret), isFalse);
      expect(blob.contains('tool result body'), isFalse);
      expect(blob.contains('notes.txt'), isFalse);
      for (final event in events) {
        // The public event shape carries no arguments/results fields at all.
        expect(event.toJson().containsKey('arguments'), isFalse);
        expect(event.toJson().containsKey('content'), isFalse);
        expect(event.toJson().containsKey('summary'), isFalse);
      }
    });
  });

  group('worker cancel and timeout', () {
    test('a blocked provider turn can be cancelled honestly', () async {
      final gate = Completer<ProviderTurnResult>();
      final provider = _BlockingProvider(gate.future);
      final events = <SubAgentProgressEvent>[];
      final worker = _worker(
        provider: provider,
        runtime: _FakeRuntime(),
        events: events,
        timeout: const Duration(minutes: 1),
      );

      final run = worker.run();
      await pumpEventQueue();
      worker.cancel();
      final result = await run;

      expect(result.status, SubAgentStatus.cancelled);
      expect(events.last.kind, SubAgentProgressKind.cancelled);
      // Release the blocked provider so the test zone stays clean.
      if (!gate.isCompleted) gate.complete(_finalText('too late'));
      await pumpEventQueue();
    });

    test('cancel before the first step reports cancelled, never a summary', () async {
      final worker = _worker(
        provider: _ScriptedProvider([_finalText('never used')]),
        runtime: _FakeRuntime(),
        events: <SubAgentProgressEvent>[],
      );
      worker.cancel();
      final result = await worker.run();
      expect(result.status, SubAgentStatus.cancelled);
      expect(result.summary, isEmpty);
    });
  });
}

// ---------------------------------------------------------------- helpers

SubAgent _worker({
  required LlmProviderAdapter provider,
  required AgentToolRuntime runtime,
  required List<SubAgentProgressEvent> events,
  int maxSteps = SubAgentConfig.defaultMaxSteps,
  Duration timeout = const Duration(seconds: 30),
  String apiKey = 'test-key',
}) {
  return SubAgent(
    id: 'sa_1',
    task: const SubAgentTask(task: 'inspect the Documents folder', label: 'docs'),
    config: SubAgentConfig(
      baseUrl: 'https://api.aimlapi.com/v1',
      apiKey: apiKey,
      model: 'deepseek-chat',
      maxSteps: maxSteps,
      timeout: timeout,
    ),
    runtime: ScopedSubAgentRuntime(base: runtime),
    provider: provider,
    onProgress: events.add,
  );
}

ProviderTurnResult _finalText(String text) => ProviderTurnResult(
  content: text,
  toolCalls: const [],
  assistantMessage: VoiceChatMessage(role: 'assistant', content: text),
);

ProviderTurnResult _toolTurn(
  String id,
  String name,
  Map<String, Object?> arguments,
) {
  final call = MetaToolCall.fromArguments(
    id: id,
    name: name,
    argumentsJson: jsonEncode(arguments),
  );
  return ProviderTurnResult(
    content: '',
    toolCalls: [call],
    assistantMessage: VoiceChatMessage(
      role: 'assistant',
      content: '',
      toolCalls: [call],
    ),
  );
}

class _ThrowingTurn {
  const _ThrowingTurn(this.error);
  final Object error;
}

class _ScriptedProvider implements LlmProviderAdapter {
  _ScriptedProvider(this.turns);

  final List<Object> turns;
  final List<List<VoiceChatMessage>> requests = [];

  @override
  Future<ProviderTurnResult> completeTurn({
    required String apiKey,
    required String model,
    required String reasoningEffort,
    required List<VoiceChatMessage> messages,
    required List<AgentToolSpec> tools,
  }) async {
    requests.add(List<VoiceChatMessage>.from(messages));
    final index = requests.length - 1;
    final entry = index < turns.length ? turns[index] : turns.last;
    if (entry is _ThrowingTurn) throw entry.error;
    return entry as ProviderTurnResult;
  }
}

class _BlockingProvider implements LlmProviderAdapter {
  _BlockingProvider(this.response);

  final Future<ProviderTurnResult> response;

  @override
  Future<ProviderTurnResult> completeTurn({
    required String apiKey,
    required String model,
    required String reasoningEffort,
    required List<VoiceChatMessage> messages,
    required List<AgentToolSpec> tools,
  }) => response;
}

class _FakeRuntime implements AgentToolRuntime {
  final List<String> calls = [];

  @override
  Future<List<AgentToolSpec>> listTools() async => const [
    AgentToolSpec(
      name: 'fs_read_file',
      description: 'Read a text file',
      inputSchema: {'type': 'object'},
      risk: ToolRisk.readOnly,
    ),
  ];

  @override
  Future<AgentToolResult> callTool(AgentToolCall call) async {
    calls.add(call.name);
    return AgentToolResult.success(
      callId: call.id,
      content: 'tool result body for ${call.name}',
    );
  }

  @override
  Future<void> dispose() async {}
}
