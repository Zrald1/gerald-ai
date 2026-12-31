import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:gerald_overlay/agent/llm_provider_adapter.dart';
import 'package:gerald_overlay/agent/subagent/subagent_manager.dart';
import 'package:gerald_overlay/agent/subagent/subagent_models.dart';
import 'package:gerald_overlay/agent/subagent/subagent_provider_config.dart';
import 'package:gerald_overlay/agent/tool_runtime.dart';
import 'package:gerald_overlay/voice/meta_model_client.dart';

void main() {
  group('SubAgentManager.start', () {
    test('N tasks spawn N workers with distinct ids; no fixed limit', () async {
      for (final count in const [1, 2, 5]) {
        final provider = _FakeProvider((_, _) async => _finalText('done'));
        final manager = _manager(provider: provider);
        addTearDown(manager.dispose);

        final tasks = [
          for (var i = 0; i < count; i++)
            SubAgentTask(task: 'task $i', label: 'w$i'),
        ];
        final entries = await manager.start(tasks: tasks);

        expect(entries, hasLength(count));
        expect(
          entries.map((entry) => entry.id).toSet().length,
          count,
          reason: 'worker ids must be unique',
        );
        for (final entry in entries) {
          expect(entry.id, startsWith('sa_'));
        }

        final results = await manager.collect(wait: const Duration(seconds: 2));
        expect(results, hasLength(count));
        for (final result in results) {
          expect(result.status, SubAgentStatus.done, reason: result.id);
        }
      }
    });

    test('more tasks than maxParallel queue the excess (semaphore)', () async {
      final gate = _Gate();
      final provider = _FakeProvider((_, _) async {
        await gate.future;
        return _finalText('done');
      });
      final manager = _manager(provider: provider);
      addTearDown(() {
        gate.open();
        manager.dispose();
      });

      final entries = await manager.start(
        tasks: const [
          SubAgentTask(task: 'first'),
          SubAgentTask(task: 'second'),
          SubAgentTask(task: 'third'),
        ],
        maxParallel: 1,
      );

      // The first worker runs; the rest wait for a slot.
      expect(entries[0].status, SubAgentStatus.running);
      expect(entries[1].status, SubAgentStatus.queued);
      expect(entries[2].status, SubAgentStatus.queued);
      expect(manager.runningCount, 1);
      expect(manager.queuedCount, 2);
      expect(manager.status()['sa_1']!.status, SubAgentStatus.running);
      expect(manager.status()['sa_2']!.status, SubAgentStatus.queued);

      gate.open();
      final results = await manager.collect(wait: const Duration(seconds: 2));
      expect(results.map((r) => r.status), everyElement(SubAgentStatus.done));
      // The mutex/semaphore held: only one provider turn was ever in flight.
      expect(provider.maxActive, 1);
    });

    test('maxParallel lets that many run at once', () async {
      final gate = _Gate();
      final provider = _FakeProvider((_, _) async {
        await gate.future;
        return _finalText('done');
      });
      final manager = _manager(provider: provider);
      addTearDown(() {
        gate.open();
        manager.dispose();
      });

      await manager.start(
        tasks: const [
          SubAgentTask(task: 'a'),
          SubAgentTask(task: 'b'),
          SubAgentTask(task: 'c'),
        ],
        maxParallel: 2,
      );
      await pumpEventQueue();
      expect(manager.runningCount, 2);
      expect(manager.queuedCount, 1);

      gate.open();
      await manager.collect(wait: const Duration(seconds: 2));
      expect(provider.maxActive, 2);
    });

    test('more than hardMaxWorkers tasks is refused, naming the cap', () async {
      final manager = _manager(
        provider: _FakeProvider((_, _) async => _finalText('done')),
      );
      addTearDown(manager.dispose);

      final tasks = [
        for (var i = 0; i < 17; i++) SubAgentTask(task: 'task $i'),
      ];
      await expectLater(
        manager.start(tasks: tasks),
        throwsA(
          isA<SubAgentException>()
              .having((error) => error.code, 'code', 'too_many_workers')
              .having((error) => error.message, 'message', contains('16')),
        ),
      );
      // Nothing was silently truncated or spawned.
      expect(manager.ids, isEmpty);
    });

    test('an empty task list is refused honestly', () async {
      final manager = _manager(
        provider: _FakeProvider((_, _) async => _finalText('done')),
      );
      addTearDown(manager.dispose);

      await expectLater(
        manager.start(tasks: const []),
        throwsA(
          isA<SubAgentException>().having(
            (error) => error.code,
            'code',
            'subagent_no_tasks',
          ),
        ),
      );
    });

    test('too many live workers is refused, naming the cap', () async {
      final gate = _Gate();
      final provider = _FakeProvider((_, _) async {
        await gate.future;
        return _finalText('done');
      });
      final manager = _manager(provider: provider, maxLiveWorkers: 2);
      addTearDown(() {
        gate.open();
        manager.dispose();
      });

      await manager.start(
        tasks: const [SubAgentTask(task: 'a'), SubAgentTask(task: 'b')],
      );
      await expectLater(
        manager.start(tasks: const [SubAgentTask(task: 'c')]),
        throwsA(
          isA<SubAgentException>()
              .having((error) => error.code, 'code', 'too_many_live_workers')
              .having((error) => error.message, 'message', contains('2')),
        ),
      );
    });

    test('an unusable provider config is refused, not silently skipped', () async {
      final manager = _manager(
        provider: _FakeProvider((_, _) async => _finalText('done')),
        config: SubAgentProviderConfig.resolve(),
      );
      addTearDown(manager.dispose);

      await expectLater(
        manager.start(tasks: const [SubAgentTask(task: 'a')]),
        throwsA(
          isA<SubAgentException>().having(
            (error) => error.code,
            'code',
            'subagent_provider_not_configured',
          ),
        ),
      );
    });

    test('start after dispose reports the manager is gone', () async {
      final manager = _manager(
        provider: _FakeProvider((_, _) async => _finalText('done')),
      );
      manager.dispose();

      await expectLater(
        manager.start(tasks: const [SubAgentTask(task: 'a')]),
        throwsA(
          isA<SubAgentException>().having(
            (error) => error.code,
            'code',
            'manager_disposed',
          ),
        ),
      );
    });
  });

  group('SubAgentManager.status', () {
    test('reports status, steps and tool names only — never results', () async {
      final gate = _Gate();
      final provider = _FakeProvider((_, messages) async {
        final lastRole = messages.last.role;
        if (lastRole == 'tool') return _finalText('the file says hello');
        return _toolTurn('call_1', 'fs_read_file', {'path': 'C:/a.txt'});
      });
      final manager = _manager(provider: provider);
      addTearDown(() {
        gate.open();
        manager.dispose();
      });

      await manager.start(tasks: const [SubAgentTask(task: 'read a.txt')]);
      await pumpEventQueue();
      await manager.collect(wait: const Duration(seconds: 2));

      final snapshot = manager.status()['sa_1']!;
      expect(snapshot.status, SubAgentStatus.done);
      expect(snapshot.steps, 1);
      expect(snapshot.toolNames, ['fs_read_file']);
      expect(snapshot.label, '');
      expect(snapshot.elapsedMs, greaterThanOrEqualTo(0));
      // A snapshot carries no summary field at all.
      expect(snapshot.toJson().containsKey('summary'), isFalse);
    });

    test('a snapshot while running reports running with no fabricated summary', () async {
      final gate = _Gate();
      final provider = _FakeProvider((_, _) async {
        await gate.future;
        return _finalText('done');
      });
      final manager = _manager(provider: provider);
      addTearDown(() {
        gate.open();
        manager.dispose();
      });

      await manager.start(tasks: const [SubAgentTask(task: 'wait')]);
      await pumpEventQueue();

      final snapshot = manager.status(ids: ['sa_1'])['sa_1']!;
      expect(snapshot.status, SubAgentStatus.running);
      expect(snapshot.steps, 0);
      expect(snapshot.toolNames, isEmpty);
    });

    test('an unknown id is reported as failed with unknown_worker', () async {
      final manager = _manager(
        provider: _FakeProvider((_, _) async => _finalText('done')),
      );
      addTearDown(manager.dispose);

      final snapshot = manager.status(ids: ['sa_99'])['sa_99']!;
      expect(snapshot.status, SubAgentStatus.failed);

      final results = await manager.collect(ids: const ['sa_99']);
      expect(results, hasLength(1));
      expect(results.single.status, SubAgentStatus.failed);
      expect(results.single.errorCode, 'unknown_worker');
      expect(results.single.summary, isEmpty);
    });
  });

  group('SubAgentManager.collect', () {
    test('wait returns finished results with their bounded summaries', () async {
      final provider = _FakeProvider((_, _) async => _finalText('found 3 files'));
      final manager = _manager(provider: provider);
      addTearDown(manager.dispose);

      await manager.start(tasks: const [SubAgentTask(task: 'look')]);
      final results = await manager.collect(wait: const Duration(seconds: 2));

      expect(results, hasLength(1));
      expect(results.single.id, 'sa_1');
      expect(results.single.status, SubAgentStatus.done);
      expect(results.single.summary, 'found 3 files');
      expect(results.single.steps, 0);
    });

    test('a still-running worker comes back running with an empty summary', () async {
      final gate = _Gate();
      final provider = _FakeProvider((_, _) async {
        await gate.future;
        return _finalText('late');
      });
      final manager = _manager(provider: provider);
      addTearDown(() {
        gate.open();
        manager.dispose();
      });

      await manager.start(tasks: const [SubAgentTask(task: 'slow')]);
      await pumpEventQueue();

      // No wait: the immediate snapshot must not invent a result.
      final immediate = await manager.collect();
      expect(immediate, hasLength(1));
      expect(immediate.single.status, SubAgentStatus.running);
      expect(immediate.single.summary, isEmpty);

      gate.open();
      final later = await manager.collect(
        ids: const ['sa_1'],
        wait: const Duration(seconds: 2),
      );
      expect(later.single.status, SubAgentStatus.done);
      expect(later.single.summary, 'late');
    });

    test('clearCompleted forgets a finished worker for the next collect', () async {
      final provider = _FakeProvider((_, _) async => _finalText('done'));
      final manager = _manager(provider: provider);
      addTearDown(manager.dispose);

      await manager.start(tasks: const [SubAgentTask(task: 'a')]);
      final first = await manager.collect(wait: const Duration(seconds: 2));
      expect(first, hasLength(1));

      // Already collected: a bare collect reports nothing new.
      expect(await manager.collect(), isEmpty);
      // Collecting by explicit id still answers with the stored result.
      final byId = await manager.collect(ids: const ['sa_1']);
      expect(byId, hasLength(1));
      expect(byId.single.status, SubAgentStatus.done);
    });

    test('clearCompleted: false keeps the result available', () async {
      final provider = _FakeProvider((_, _) async => _finalText('kept'));
      final manager = _manager(provider: provider);
      addTearDown(manager.dispose);

      await manager.start(tasks: const [SubAgentTask(task: 'a')]);
      final first = await manager.collect(
        wait: const Duration(seconds: 2),
        clearCompleted: false,
      );
      expect(first.single.summary, 'kept');

      final second = await manager.collect();
      expect(second, hasLength(1));
      expect(second.single.summary, 'kept');
    });
  });

  group('SubAgentManager.cancel', () {
    test('cancelling a running worker ends it cancelled, never fabricating', () async {
      final gate = _Gate();
      final provider = _FakeProvider((_, _) async {
        await gate.future;
        return _finalText('too late');
      });
      final manager = _manager(provider: provider);
      addTearDown(() {
        gate.open();
        manager.dispose();
      });

      await manager.start(tasks: const [SubAgentTask(task: 'slow')]);
      await pumpEventQueue();

      manager.cancel(ids: const ['sa_1']);
      final results = await manager.collect(
        ids: const ['sa_1'],
        wait: const Duration(seconds: 2),
      );
      expect(results.single.status, SubAgentStatus.cancelled);
      expect(results.single.errorCode, 'cancelled');
      expect(results.single.summary, isEmpty);
      expect(manager.status()['sa_1']!.status, SubAgentStatus.cancelled);
    });

    test('cancelling queued workers means they never run', () async {
      final gate = _Gate();
      final provider = _FakeProvider((_, _) async {
        await gate.future;
        return _finalText('done');
      });
      final manager = _manager(provider: provider);
      addTearDown(() {
        gate.open();
        manager.dispose();
      });

      await manager.start(
        tasks: const [
          SubAgentTask(task: 'running'),
          SubAgentTask(task: 'queued one'),
          SubAgentTask(task: 'queued two'),
        ],
        maxParallel: 1,
      );

      manager.cancel(ids: const ['sa_2', 'sa_3']);
      expect(manager.status()['sa_2']!.status, SubAgentStatus.cancelled);
      expect(manager.status()['sa_3']!.status, SubAgentStatus.cancelled);
      expect(manager.queuedCount, 0);
      expect(manager.status()['sa_1']!.status, SubAgentStatus.running);

      gate.open();
      final results = await manager.collect(wait: const Duration(seconds: 2));
      final byId = {for (final result in results) result.id: result};
      expect(byId['sa_1']!.status, SubAgentStatus.done);
      expect(byId['sa_2']!.status, SubAgentStatus.cancelled);
      expect(byId['sa_3']!.status, SubAgentStatus.cancelled);
      // Only the worker that won the run slot ever reached the provider.
      expect(provider.requests, hasLength(1));
    });

    test('cancel with no ids cancels every live worker', () async {
      final gate = _Gate();
      final provider = _FakeProvider((_, _) async {
        await gate.future;
        return _finalText('done');
      });
      final manager = _manager(provider: provider);
      addTearDown(() {
        gate.open();
        manager.dispose();
      });

      await manager.start(
        tasks: const [SubAgentTask(task: 'a'), SubAgentTask(task: 'b')],
        maxParallel: 2,
      );
      await pumpEventQueue();

      // Bare `cancel()` is the `delegate_cancel` no-ids shape: it cancels every
      // live worker, queued ones included.
      manager.cancel();
      // The slots are terminal immediately; the parallel-slot counter is
      // released as each worker future settles on the next turn.
      expect(manager.status()['sa_1']!.status, SubAgentStatus.cancelled);
      expect(manager.status()['sa_2']!.status, SubAgentStatus.cancelled);
      await pumpEventQueue();
      expect(manager.runningCount, 0);
      expect(manager.queuedCount, 0);

      final results = await manager.collect(wait: const Duration(seconds: 1));
      expect(results.map((r) => r.status), everyElement(SubAgentStatus.cancelled));
    });

    test('cancelling a name this manager never issued is a no-op', () async {
      final gate = _Gate();
      final provider = _FakeProvider((_, _) async {
        await gate.future;
        return _finalText('done');
      });
      final manager = _manager(provider: provider);
      addTearDown(() {
        gate.open();
        manager.dispose();
      });

      await manager.start(tasks: const [SubAgentTask(task: 'a')]);
      await pumpEventQueue();

      manager.cancel(ids: const ['sa_404']);
      expect(manager.status()['sa_1']!.status, SubAgentStatus.running);
      expect(manager.status(ids: const ['sa_404'])['sa_404']!.status,
          SubAgentStatus.failed);

      gate.open();
      final results = await manager.collect(wait: const Duration(seconds: 2));
      expect(results.single.status, SubAgentStatus.done);
    });

    test('dispose cancels every live worker and clears the buffer', () async {
      final gate = _Gate();
      final provider = _FakeProvider((_, _) async {
        await gate.future;
        return _finalText('done');
      });
      final manager = _manager(provider: provider);
      addTearDown(gate.open);

      await manager.start(tasks: const [SubAgentTask(task: 'a')]);
      await pumpEventQueue();

      manager.dispose();
      expect(manager.isDisposed, isTrue);
      expect(manager.drainEvents(), isEmpty);
    });
  });

  group('batch isolation', () {
    test('one worker failing never sinks its sibling', () async {
      final provider = _FakeProvider((_, messages) async {
        final text = messages.last.content;
        if (text.contains('EXPLODE')) {
          throw const MetaModelException('provider said no', retryable: false);
        }
        return _finalText('sibling ok');
      });
      final manager = _manager(provider: provider);
      addTearDown(manager.dispose);

      await manager.start(
        tasks: const [
          SubAgentTask(task: 'EXPLODE'),
          SubAgentTask(task: 'be fine'),
        ],
        maxParallel: 2,
      );
      final results = await manager.collect(wait: const Duration(seconds: 2));
      final byId = {for (final result in results) result.id: result};

      expect(byId['sa_1']!.status, SubAgentStatus.failed);
      expect(byId['sa_1']!.errorCode, 'provider_error');
      expect(byId['sa_1']!.summary, isEmpty);
      expect(byId['sa_2']!.status, SubAgentStatus.done);
      expect(byId['sa_2']!.summary, 'sibling ok');
    });

    test('a tool step is counted and traced, content-free', () async {
      final runtime = _FakeBaseRuntime(
        specs: const [
          AgentToolSpec(
            name: 'fs_read_file',
            description: 'Read a file',
            inputSchema: {'type': 'object'},
            risk: ToolRisk.readOnly,
          ),
        ],
      );
      final provider = _FakeProvider((_, messages) async {
        if (messages.last.role == 'tool') return _finalText('read it');
        return _toolTurn('call_r', 'fs_read_file', {'path': 'C:/secret.txt'});
      });
      final manager = _manager(provider: provider, baseRuntime: runtime);
      addTearDown(manager.dispose);

      await manager.start(tasks: const [SubAgentTask(task: 'read the file')]);
      final results = await manager.collect(wait: const Duration(seconds: 2));

      expect(results.single.status, SubAgentStatus.done);
      expect(results.single.steps, 1);
      expect(results.single.toolTrace.single.name, 'fs_read_file');
      expect(results.single.toolTrace.single.ok, isTrue);
      // The path never appears in the trace or the snapshot.
      expect(results.single.toJson().toString().contains('secret.txt'), isFalse);
      expect(runtime.calls.single.name, 'fs_read_file');
    });
  });

  group('progress event ring', () {
    test('the buffer is bounded and drops the oldest events', () async {
      final provider = _FakeProvider((_, _) async => _finalText('done'));
      final manager = _manager(provider: provider, maxEvents: 4);
      addTearDown(manager.dispose);

      await manager.start(
        tasks: const [
          SubAgentTask(task: 'a'),
          SubAgentTask(task: 'b'),
          SubAgentTask(task: 'c'),
        ],
        maxParallel: 1,
      );
      await manager.collect(wait: const Duration(seconds: 2));

      // Six events were emitted (started + done per worker); only the newest
      // four survive.
      final events = manager.drainEvents();
      expect(events, hasLength(4));
      expect(events.first.id, 'sa_2');
      expect(events.first.kind, SubAgentProgressKind.started);
      expect(events.last.id, 'sa_3');
      expect(events.last.kind, SubAgentProgressKind.done);
    });

    test('drainEvents returns oldest-first and then empties', () async {
      final provider = _FakeProvider((_, _) async => _finalText('done'));
      final manager = _manager(provider: provider);
      addTearDown(manager.dispose);

      await manager.start(tasks: const [SubAgentTask(task: 'a')]);
      await manager.collect(wait: const Duration(seconds: 2));

      final drained = manager.drainEvents();
      expect(drained.map((event) => event.kind), [
        SubAgentProgressKind.started,
        SubAgentProgressKind.done,
      ]);
      expect(drained.first.id, 'sa_1');
      expect(manager.drainEvents(), isEmpty);
    });
  });
}

// --------------------------------------------------------------------- helpers

SubAgentManager _manager({
  required _FakeProvider provider,
  AgentToolRuntime? baseRuntime,
  SubAgentProviderConfig? config,
  int maxConcurrentWorkers = 4,
  int hardMaxWorkers = 16,
  int maxLiveWorkers = 24,
  int maxEvents = 200,
}) {
  return SubAgentManager(
    baseRuntime: baseRuntime ?? _FakeBaseRuntime(),
    workerProvider: provider,
    providerConfig:
        () =>
            config ??
            SubAgentProviderConfig.resolve(
              subagentBaseUrl: 'https://api.aimlapi.com/v1',
              subagentApiKey: 'test-key',
              subagentModel: 'test-model',
            ),
    maxConcurrentWorkers: maxConcurrentWorkers,
    hardMaxWorkers: hardMaxWorkers,
    maxLiveWorkers: maxLiveWorkers,
    maxEvents: maxEvents,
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

/// A gate the test opens to release every parked provider turn at once.
class _Gate {
  final Completer<void> _completer = Completer<void>();

  Future<void> get future => _completer.future;

  void open() {
    if (!_completer.isCompleted) _completer.complete();
  }
}

typedef _TurnHandler =
    Future<ProviderTurnResult> Function(
      int index,
      List<VoiceChatMessage> messages,
    );

/// Records every request and the peak number of concurrent turns, so the
/// semaphore and the batch-isolation rules can be asserted directly.
class _FakeProvider implements LlmProviderAdapter {
  _FakeProvider(this.handler);

  final _TurnHandler handler;
  final List<List<VoiceChatMessage>> requests = [];
  int _calls = 0;
  int _active = 0;
  int maxActive = 0;

  @override
  Future<ProviderTurnResult> completeTurn({
    required String apiKey,
    required String model,
    required String reasoningEffort,
    required List<VoiceChatMessage> messages,
    required List<AgentToolSpec> tools,
  }) async {
    final index = _calls++;
    requests.add(List<VoiceChatMessage>.from(messages));
    _active += 1;
    if (_active > maxActive) maxActive = _active;
    try {
      return await handler(index, messages);
    } finally {
      _active -= 1;
    }
  }
}

class _FakeBaseRuntime implements AgentToolRuntime {
  _FakeBaseRuntime({this.specs = _defaultSpecs});

  final List<AgentToolSpec> specs;
  final List<AgentToolCall> calls = [];

  @override
  Future<List<AgentToolSpec>> listTools() async => specs;

  @override
  Future<AgentToolResult> callTool(AgentToolCall call) async {
    calls.add(call);
    return AgentToolResult.success(
      callId: call.id,
      content: 'contents of ${call.arguments['path'] ?? call.name}',
    );
  }

  @override
  Future<void> dispose() async {}
}

/// The read tools the fake workers are allowed to reach.
const List<AgentToolSpec> _defaultSpecs = [
  AgentToolSpec(
    name: 'fs_read_file',
    description: 'Read a file',
    inputSchema: {'type': 'object'},
    risk: ToolRisk.readOnly,
  ),
  AgentToolSpec(
    name: 'fs_list_directory',
    description: 'List a folder',
    inputSchema: {'type': 'object'},
    risk: ToolRisk.readOnly,
  ),
];
