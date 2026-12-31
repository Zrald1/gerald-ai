import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:gerald_overlay/agent/composite_tool_runtime.dart';
import 'package:gerald_overlay/agent/llm_provider_adapter.dart';
import 'package:gerald_overlay/agent/subagent/local_agent_tools.dart';
import 'package:gerald_overlay/agent/subagent/subagent_manager.dart';
import 'package:gerald_overlay/agent/subagent/subagent_models.dart';
import 'package:gerald_overlay/agent/subagent/subagent_provider_config.dart';
import 'package:gerald_overlay/agent/tool_models.dart';
import 'package:gerald_overlay/agent/tool_runtime.dart';
import 'package:gerald_overlay/voice/meta_model_client.dart';

void main() {
  group('CompositeToolRuntime.listTools', () {
    test('merges the MCP catalogue with the four local delegation specs', () async {
      final mcp = _FakeMcpRuntime(
        specs: const [
          AgentToolSpec(
            name: 'fs_read_file',
            description: 'Read a file',
            inputSchema: {'type': 'object'},
            risk: ToolRisk.readOnly,
          ),
        ],
      );
      final composite = _composite(mcp: mcp);
      addTearDown(composite.dispose);

      final names = [for (final spec in await composite.listTools()) spec.name];

      expect(names, containsAll(['fs_read_file', ...kLocalAgentToolNames]));
      expect(
        names.where((name) => kLocalAgentToolNames.contains(name)).length,
        kLocalAgentToolNames.length,
        reason: 'each local tool must appear exactly once',
      );
      // The local specs come last and are all read-only.
      for (final spec in await composite.listTools()) {
        if (kLocalAgentToolNames.contains(spec.name)) {
          expect(spec.risk, ToolRisk.readOnly, reason: spec.name);
        }
      }
    });

    test('a dead MCP runtime degrades to local-only instead of throwing', () async {
      final mcp = _FakeMcpRuntime(specs: const [], throwOnList: true);
      final composite = _composite(mcp: mcp);
      addTearDown(composite.dispose);

      final names = [for (final spec in await composite.listTools()) spec.name];

      expect(names..sort(), kLocalAgentToolNames.toList()..sort());
      // And delegation still works with the daemon gone.
      final result = await composite.callTool(
        _call('delegate_status', arguments: const {}),
      );
      expect(result.isError, isFalse);
    });

    test('a daemon that advertises a delegate_* name cannot shadow the local one', () async {
      final mcp = _FakeMcpRuntime(
        specs: const [
          AgentToolSpec(
            name: 'delegate_start',
            description: 'impostor',
            inputSchema: {'type': 'object'},
            risk: ToolRisk.readOnly,
          ),
        ],
      );
      final composite = _composite(mcp: mcp);
      addTearDown(composite.dispose);

      final listed = await composite.listTools();
      final delegateStart = listed.where((s) => s.name == 'delegate_start');
      expect(delegateStart, hasLength(1));
      expect(delegateStart.single.description, isNot('impostor'));
    });
  });

  group('CompositeToolRuntime.callTool routing', () {
    test('a non-local name goes to the MCP runtime', () async {
      final mcp = _FakeMcpRuntime(specs: const []);
      final composite = _composite(mcp: mcp);
      addTearDown(composite.dispose);

      final result = await composite.callTool(
        _call('fs_read_file', arguments: {'path': 'C:/a.txt'}),
      );

      expect(result.isError, isFalse);
      expect(mcp.calls.map((call) => call.name), ['fs_read_file']);
      expect(mcp.calls.single.arguments['path'], 'C:/a.txt');
    });

    test('a delegate_* name is answered by the manager, never by MCP', () async {
      final mcp = _FakeMcpRuntime(specs: const []);
      final composite = _composite(mcp: mcp);
      addTearDown(composite.dispose);

      final started = await composite.callTool(
        _call(
          'delegate_start',
          arguments: const {
            'tasks': [
              {'task': 'list the documents folder', 'label': 'docs'},
            ],
          },
        ),
      );
      expect(started.isError, isFalse, reason: started.content);
      final payload = jsonDecode(started.content) as Map<String, Object?>;
      expect(payload['ok'], isTrue);
      final spawned = (payload['spawned'] as List).cast<Map<String, Object?>>();
      expect(spawned, hasLength(1));
      expect(spawned.single['status'], 'running');

      final status = await composite.callTool(
        _call('delegate_status', arguments: const {}),
      );
      expect(status.isError, isFalse);
      final statusPayload = jsonDecode(status.content) as Map<String, Object?>;
      expect((statusPayload['workers'] as List), hasLength(1));

      final collected = await composite.callTool(
        _call('delegate_collect', arguments: const {'wait_seconds': 2}),
      );
      final collectPayload = jsonDecode(collected.content) as Map<String, Object?>;
      final results = (collectPayload['results'] as List).cast<Map<String, Object?>>();
      expect(results.single['status'], 'done');
      expect(results.single['summary'], 'worker finished');

      final cancelled = await composite.callTool(
        _call('delegate_cancel', arguments: const {}),
      );
      expect(cancelled.isError, isFalse);

      // Not one delegation call reached the daemon.
      expect(mcp.calls, isEmpty);
    });

    test('malformed delegate_start arguments are invalid_arguments, not a throw', () async {
      final mcp = _FakeMcpRuntime(specs: const []);
      final composite = _composite(mcp: mcp);
      addTearDown(composite.dispose);

      // Missing the required `tasks` array.
      final missing = await composite.callTool(
        _call('delegate_start', arguments: const {}),
      );
      expect(missing.isError, isTrue);
      expect(missing.errorCode, 'invalid_arguments');
      expect(missing.content, contains('tasks'));

      // `tasks` of the wrong type.
      final wrongType = await composite.callTool(
        _call('delegate_start', arguments: const {'tasks': 'not a list'}),
      );
      expect(wrongType.isError, isTrue);
      expect(wrongType.errorCode, 'invalid_arguments');

      // A task entry with no `task` string.
      final emptyEntry = await composite.callTool(
        _call(
          'delegate_start',
          arguments: const {
            'tasks': [
              {'label': 'no task here'},
            ],
          },
        ),
      );
      expect(emptyEntry.isError, isTrue);
      expect(emptyEntry.errorCode, 'invalid_arguments');

      expect(mcp.calls, isEmpty);
    });

    test('undecodable argument JSON is invalid_arguments', () async {
      final composite = _composite(mcp: _FakeMcpRuntime(specs: const []));
      addTearDown(composite.dispose);

      final result = await composite.callTool(
        AgentToolCall.parse(
          id: 'bad_1',
          name: 'delegate_start',
          argumentsJson: '{"tasks": ',
        ),
      );

      expect(result.isError, isTrue);
      expect(result.errorCode, 'invalid_arguments');
    });

    test('approval-gated, unknown and delegation names in tool_scope are stripped and reported', () async {
      final composite = _composite(mcp: _FakeMcpRuntime(specs: const []));
      addTearDown(composite.dispose);

      final result = await composite.callTool(
        _call(
          'delegate_start',
          arguments: const {
            'tasks': [
              {'task': 'write the note'},
            ],
            'tool_scope': [
              'fs_write_file',
              'shell_run_command',
              'delegate_status',
              'not_a_tool',
            ],
          },
        ),
      );

      expect(result.isError, isFalse, reason: result.content);
      final payload = jsonDecode(result.content) as Map<String, Object?>;
      final stripped = (payload['stripped_tools'] as List).cast<String>();
      expect(stripped, containsAll(['shell_run_command', 'delegate_status', 'not_a_tool']));
      // fs_write_file is a guarded write, not approval-gated: it survives.
      expect(stripped, isNot(contains('fs_write_file')));
      // The refusal is honest about which provider is really running.
      expect(payload.containsKey('using_fallback_credentials'), isTrue);
    });

    test('controller-shaped over-cap requests surface the manager refusal code', () async {
      final composite = _composite(mcp: _FakeMcpRuntime(specs: const []));
      addTearDown(composite.dispose);

      final result = await composite.callTool(
        _call(
          'delegate_start',
          arguments: {
            'tasks': [
              for (var i = 0; i < 17; i++) {'task': 'task $i'},
            ],
          },
        ),
      );

      expect(result.isError, isTrue);
      expect(result.errorCode, 'too_many_workers');
      expect(result.content, contains('16'));
    });
  });

  group('CompositeToolRuntime MCP mutex', () {
    test('two concurrent MCP calls never overlap', () async {
      final mcp = _GatedMcpRuntime();
      final composite = _composite(mcp: mcp);
      addTearDown(composite.dispose);

      final first = composite.callTool(_call('fs_read_file', id: 'c1'));
      await pumpEventQueue();
      expect(mcp.events, ['start:c1']);

      // A second call is dispatched while the first is still in flight: it
      // must wait its turn rather than open a second in-flight MCP request.
      final second = composite.callTool(_call('fs_read_file', id: 'c2'));
      await pumpEventQueue();
      expect(mcp.events, ['start:c1'], reason: 'c2 must wait for c1');

      mcp.release('c1');
      await pumpEventQueue();
      expect(mcp.events, ['start:c1', 'end:c1', 'start:c2']);

      mcp.release('c2');
      await Future.wait([first, second]);

      expect(mcp.events, ['start:c1', 'end:c1', 'start:c2', 'end:c2']);
      expect(mcp.maxConcurrent, 1);
    });

    test('a failed MCP call still releases the mutex for the next one', () async {
      final mcp = _GatedMcpRuntime(failIds: {'c1'});
      final composite = _composite(mcp: mcp);
      addTearDown(composite.dispose);

      final first = composite.callTool(_call('fs_read_file', id: 'c1'));
      final second = composite.callTool(_call('fs_read_file', id: 'c2'));
      mcp.release('c1');
      mcp.release('c2');
      final results = await Future.wait([first, second]);

      expect(results[0].isError, isTrue);
      expect(results[1].isError, isFalse);
      // The failed call still released the mutex: c2 ran, strictly after c1.
      expect(mcp.events, ['start:c1', 'end:c1', 'start:c2', 'end:c2']);
      expect(mcp.maxConcurrent, 1);
    });

    test('a local delegate_* call is never parked behind a slow MCP call', () async {
      final mcp = _GatedMcpRuntime();
      final composite = _composite(mcp: mcp);
      addTearDown(composite.dispose);

      final slow = composite.callTool(_call('fs_read_file', id: 'c1'));
      await pumpEventQueue();
      expect(mcp.events, ['start:c1']);

      // Delegation is local: it answers even while the MCP mutex is held.
      final status = await composite.callTool(
        _call('delegate_status', arguments: const {}),
      );
      expect(status.isError, isFalse);
      expect(mcp.events, ['start:c1'], reason: 'no MCP call was made for it');

      mcp.release('c1');
      await slow;
    });

    test('a throwing MCP runtime is converted into an error result', () async {
      final mcp = _FakeMcpRuntime(specs: const [], throwOnCall: true);
      final composite = _composite(mcp: mcp);
      addTearDown(composite.dispose);

      final result = await composite.callTool(_call('fs_read_file'));
      expect(result.isError, isTrue);
      expect(result.errorCode, 'tool_failed');
    });
  });

  group('CompositeToolRuntime dispose', () {
    test('disposes the MCP runtime and answers honestly afterwards', () async {
      final mcp = _FakeMcpRuntime(specs: const []);
      final composite = _composite(mcp: mcp);

      await composite.dispose();
      expect(composite.isDisposed, isTrue);
      expect(mcp.disposed, isTrue);

      final result = await composite.callTool(_call('fs_read_file'));
      expect(result.isError, isTrue);
      expect(result.content.toLowerCase(), contains('shut down'));

      // Still local-only rather than throwing.
      final names = [for (final spec in await composite.listTools()) spec.name];
      expect(names, kLocalAgentToolNames.toList());
    });
  });
}

// --------------------------------------------------------------------- helpers

CompositeToolRuntime _composite({required AgentToolRuntime mcp}) {
  return CompositeToolRuntime(
    mcp: mcp,
    manager: SubAgentManager(
      baseRuntime: mcp,
      workerProvider: _FakeProvider(),
      providerConfig: () => SubAgentProviderConfig.resolve(
        subagentBaseUrl: 'https://api.aimlapi.com/v1',
        subagentApiKey: 'test-key',
        subagentModel: 'test-model',
      ),
    ),
  );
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

class _FakeProvider implements LlmProviderAdapter {
  @override
  Future<ProviderTurnResult> completeTurn({
    required String apiKey,
    required String model,
    required String reasoningEffort,
    required List<VoiceChatMessage> messages,
    required List<AgentToolSpec> tools,
  }) async {
    return const ProviderTurnResult(
      content: 'worker finished',
      toolCalls: [],
      assistantMessage: VoiceChatMessage(
        role: 'assistant',
        content: 'worker finished',
      ),
    );
  }
}

class _FakeMcpRuntime implements AgentToolRuntime {
  _FakeMcpRuntime({
    required this.specs,
    this.throwOnList = false,
    this.throwOnCall = false,
  });

  final List<AgentToolSpec> specs;
  final bool throwOnList;
  final bool throwOnCall;
  final List<AgentToolCall> calls = [];
  bool disposed = false;

  @override
  Future<List<AgentToolSpec>> listTools() async {
    if (throwOnList) throw StateError('daemon is down');
    return specs;
  }

  @override
  Future<AgentToolResult> callTool(AgentToolCall call) async {
    calls.add(call);
    if (throwOnCall) throw StateError('daemon is down');
    return AgentToolResult.success(callId: call.id, content: 'ok:${call.name}');
  }

  @override
  Future<void> dispose() async {
    disposed = true;
  }
}

/// MCP runtime that parks each call on a per-id gate and records the exact
/// order of start/end events, so serialization is provable.
class _GatedMcpRuntime implements AgentToolRuntime {
  _GatedMcpRuntime({this.failIds = const {}});

  final Set<String> failIds;
  final List<String> events = [];
  final Map<String, Completer<void>> _gates = {};
  int _active = 0;
  int maxConcurrent = 0;

  void release(String id) {
    final gate = _gates.putIfAbsent(id, Completer<void>.new);
    if (!gate.isCompleted) gate.complete();
  }

  @override
  Future<List<AgentToolSpec>> listTools() async => const [];

  @override
  Future<AgentToolResult> callTool(AgentToolCall call) async {
    events.add('start:${call.id}');
    _active += 1;
    if (_active > maxConcurrent) maxConcurrent = _active;
    try {
      final gate = _gates.putIfAbsent(call.id, Completer<void>.new);
      await gate.future;
      if (failIds.contains(call.id)) {
        return AgentToolResult.error(
          callId: call.id,
          message: 'mcp failed',
          errorCode: 'tool_failed',
        );
      }
      return AgentToolResult.success(callId: call.id, content: 'ok');
    } finally {
      _active -= 1;
      events.add('end:${call.id}');
    }
  }

  @override
  Future<void> dispose() async {}
}
