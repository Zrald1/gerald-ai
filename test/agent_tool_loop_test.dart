import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:gerald_overlay/agent/agent_tool_loop.dart';
import 'package:gerald_overlay/agent/llm_provider_adapter.dart';
import 'package:gerald_overlay/agent/tool_approval_coordinator.dart';
import 'package:gerald_overlay/agent/tool_models.dart';
import 'package:gerald_overlay/agent/tool_runtime.dart';
import 'package:gerald_overlay/agent/tool_visual_cue.dart';
import 'package:gerald_overlay/voice/meta_model_client.dart';

void main() {
  group('AgentToolLoop', () {
    test('plain provider response returns text without tool calls', () async {
      final runtime = _FakeToolRuntime(tools: [_readTool]);
      final provider = _ScriptedProvider([
        const ProviderTurnResult(
          content: 'Hello there.',
          toolCalls: [],
          assistantMessage: VoiceChatMessage(
            role: 'assistant',
            content: 'Hello there.',
          ),
        ),
      ]);
      final approvals = _FakeApprovalCoordinator();
      final loop = AgentToolLoop(
        runtime: runtime,
        provider: provider,
        approvalCoordinator: approvals,
      );
      final result = await loop.run(
        apiKey: 'test-key',
        model: 'muse-ember-1.1',
        reasoningEffort: 'minimal',
        messages: const [
          VoiceChatMessage(role: 'system', content: 'system'),
          VoiceChatMessage(role: 'user', content: 'Hi'),
        ],
      );
      expect(result.text, 'Hello there.');
      expect(result.toolRounds, 0);
      expect(runtime.calls, isEmpty);
      expect(approvals.requests, isEmpty);
      expect(provider.requests, hasLength(1));
    });

    test('one read-only tool round executes and replays assistant+tool', () async {
      final runtime = _FakeToolRuntime(tools: [_readTool]);
      final call = _toolCall(
        id: 'call_read',
        name: 'fs_read_file',
        args: {'path': 'C:/GeraldWork/a.txt'},
      );
      final provider = _ScriptedProvider([
        _toolTurn(call),
        const ProviderTurnResult(
          content: 'The file says hello.',
          toolCalls: [],
          assistantMessage: VoiceChatMessage(
            role: 'assistant',
            content: 'The file says hello.',
          ),
        ),
      ]);
      final approvals = _FakeApprovalCoordinator();
      final loop = AgentToolLoop(
        runtime: runtime,
        provider: provider,
        approvalCoordinator: approvals,
      );
      final result = await loop.run(
        apiKey: 'test-key',
        model: 'muse-ember-1.1',
        reasoningEffort: 'minimal',
        messages: const [VoiceChatMessage(role: 'user', content: 'Read a.txt')],
      );
      expect(result.text, 'The file says hello.');
      expect(result.toolRounds, 1);
      expect(runtime.calls, hasLength(1));
      expect(runtime.calls.single.name, 'fs_read_file');
      expect(approvals.requests, isEmpty);

      final secondRequest = provider.requests[1];
      expect(secondRequest, hasLength(3));
      expect(secondRequest[1].role, 'assistant');
      expect(secondRequest[1].toolCalls.single.id, 'call_read');
      expect(secondRequest[2].role, 'tool');
      expect(secondRequest[2].toolCallId, 'call_read');
      expect(secondRequest[2].content, 'file contents');
    });

    test('malformed JSON arguments never reach runtime or approval', () async {
      final runtime = _FakeToolRuntime(tools: [_highRiskTool]);
      final badCall = MetaToolCall.fromArguments(
        id: 'bad_1',
        name: 'shell_run_command',
        argumentsJson: '{"command": ',
      );
      final provider = _ScriptedProvider([
        _toolTurn(badCall),
        const ProviderTurnResult(
          content: 'The command arguments were malformed.',
          toolCalls: [],
          assistantMessage: VoiceChatMessage(
            role: 'assistant',
            content: 'The command arguments were malformed.',
          ),
        ),
      ]);
      final approvals = _FakeApprovalCoordinator();
      final loop = AgentToolLoop(
        runtime: runtime,
        provider: provider,
        approvalCoordinator: approvals,
      );
      final result = await loop.run(
        apiKey: 'test-key',
        model: 'muse-ember-1.1',
        reasoningEffort: 'minimal',
        messages: const [VoiceChatMessage(role: 'user', content: 'Run it')],
      );
      expect(result.text, 'The command arguments were malformed.');
      expect(runtime.calls, isEmpty);
      expect(approvals.requests, isEmpty);
      final secondRequest = provider.requests[1];
      expect(secondRequest.last.role, 'tool');
      expect(secondRequest.last.toolCallId, 'bad_1');
      expect(secondRequest.last.content.toLowerCase(), contains('malformed'));
    });

    test('high-risk tool approval denial is reported to the model', () async {
      final runtime = _FakeToolRuntime(tools: [_highRiskTool]);
      final call = _toolCall(
        id: 'call_shell',
        name: 'shell_run_command',
        args: {'command': 'echo hello'},
      );
      final provider = _ScriptedProvider([
        _toolTurn(call),
        const ProviderTurnResult(
          content: 'Okay, I will not run it.',
          toolCalls: [],
          assistantMessage: VoiceChatMessage(
            role: 'assistant',
            content: 'Okay, I will not run it.',
          ),
        ),
      ]);
      final approvals = _FakeApprovalCoordinator(answer: false);
      final loop = AgentToolLoop(
        runtime: runtime,
        provider: provider,
        approvalCoordinator: approvals,
      );
      final result = await loop.run(
        apiKey: 'test-key',
        model: 'muse-ember-1.1',
        reasoningEffort: 'minimal',
        messages: const [VoiceChatMessage(role: 'user', content: 'Run echo')],
      );
      expect(result.text, 'Okay, I will not run it.');
      expect(result.toolRounds, 1);
      expect(approvals.requests, hasLength(1));
      expect(approvals.requests.single.call.name, 'shell_run_command');
      expect(runtime.calls, isEmpty);
      final secondRequest = provider.requests[1];
      expect(secondRequest.last.role, 'tool');
      expect(secondRequest.last.toolCallId, 'call_shell');
      expect(secondRequest.last.content, contains('Denied by user'));
    });

    test('defaults to unbounded rounds while explicit caps still apply', () {
      final loop = AgentToolLoop(
        runtime: _FakeToolRuntime(tools: [_readTool]),
        provider: _ScriptedProvider(<Object>[]),
        approvalCoordinator: _FakeApprovalCoordinator(),
      );
      // No hard cap by default: long multi-step work must not be cut off.
      expect(loop.maxToolRounds, isNull);

      final capped = AgentToolLoop(
        runtime: _FakeToolRuntime(tools: [_readTool]),
        provider: _ScriptedProvider(<Object>[]),
        approvalCoordinator: _FakeApprovalCoordinator(),
        maxToolRounds: 4,
      );
      expect(capped.maxToolRounds, 4);

      // A non-positive cap is treated as "no cap" too.
      final zero = AgentToolLoop(
        runtime: _FakeToolRuntime(tools: [_readTool]),
        provider: _ScriptedProvider(<Object>[]),
        approvalCoordinator: _FakeApprovalCoordinator(),
        maxToolRounds: 0,
      );
      expect(zero.maxToolRounds, 0);
      loop.dispose();
      capped.dispose();
      zero.dispose();
    });

    test('round cap stops repeated tool calls', () async {
      final runtime = _FakeToolRuntime(tools: [_readTool]);
      final call = _toolCall(
        id: 'loop_call',
        name: 'fs_read_file',
        args: {'path': 'C:/GeraldWork/a.txt'},
      );
      final provider = _AlwaysToolProvider(call);
      final approvals = _FakeApprovalCoordinator();
      final loop = AgentToolLoop(
        runtime: runtime,
        provider: provider,
        approvalCoordinator: approvals,
        maxToolRounds: 3,
      );
      final result = await loop.run(
        apiKey: 'test-key',
        model: 'muse-ember-1.1',
        reasoningEffort: 'minimal',
        messages: const [VoiceChatMessage(role: 'user', content: 'Loop')],
      );
      expect(result.truncatedByRoundLimit, isTrue);
      expect(result.toolRounds, 3);
      expect(runtime.calls, hasLength(3));
      expect(provider.requests, 4);
      expect(result.text.toLowerCase(), contains('stopped'));
    });

    test('provider timeout is retried once without re-running tools', () async {
      final runtime = _FakeToolRuntime(tools: [_readTool]);
      final call = _toolCall(
        id: 'call_read',
        name: 'fs_read_file',
        args: {'path': 'C:/GeraldWork/a.txt'},
      );
      final provider = _ScriptedProvider([
        _toolTurn(call),
        _ThrowingResponse(
          const MetaModelException(
            'Meta Model API timed out after 90s.',
            retryable: true,
            timedOut: true,
          ),
        ),
        const ProviderTurnResult(
          content: 'The file says hello.',
          toolCalls: [],
          assistantMessage: VoiceChatMessage(
            role: 'assistant',
            content: 'The file says hello.',
          ),
        ),
      ]);
      final sleeps = <Duration>[];
      final loop = AgentToolLoop(
        runtime: runtime,
        provider: provider,
        approvalCoordinator: _FakeApprovalCoordinator(),
        sleep: (duration) async => sleeps.add(duration),
      );
      final result = await loop.run(
        apiKey: 'test-key',
        model: 'muse-ember-1.1',
        reasoningEffort: 'minimal',
        messages: const [VoiceChatMessage(role: 'user', content: 'Read a.txt')],
      );
      expect(result.text, 'The file says hello.');
      expect(result.timedOut, isFalse);
      expect(result.toolRounds, 1);
      // The tool ran exactly once, even though the provider turn was retried.
      expect(runtime.calls, hasLength(1));
      expect(provider.requests, hasLength(3));
      expect(sleeps, hasLength(1));
      expect(sleeps.single, const Duration(seconds: 1));
      // The retry re-sent the exact same transcript (assistant + tool result).
      expect(provider.requests[1], hasLength(3));
      expect(provider.requests[2], hasLength(3));
      expect(provider.requests[2][2].role, 'tool');
      expect(provider.requests[2][2].content, 'file contents');
      expect(result.toolTrace, hasLength(1));
      expect(result.toolTrace.single.name, 'fs_read_file');
      expect(result.toolTrace.single.ok, isTrue);
      expect(result.toolTrace.single.errorCode, isNull);
    });

    test('repeated provider timeout returns an honest timedOut result',
        () async {
      final runtime = _FakeToolRuntime(tools: [_readTool]);
      final call = _toolCall(
        id: 'call_read',
        name: 'fs_read_file',
        args: {'path': 'C:/GeraldWork/a.txt'},
      );
      final provider = _ScriptedProvider([
        _toolTurn(call),
        _ThrowingResponse(
          const MetaModelException(
            'Meta Model API timed out after 90s.',
            retryable: true,
            timedOut: true,
          ),
        ),
        _ThrowingResponse(
          const MetaModelException(
            'Meta Model API timed out after 90s.',
            retryable: true,
            timedOut: true,
          ),
        ),
      ]);
      final loop = AgentToolLoop(
        runtime: runtime,
        provider: provider,
        approvalCoordinator: _FakeApprovalCoordinator(),
        sleep: (_) async {},
      );
      final result = await loop.run(
        apiKey: 'test-key',
        model: 'muse-ember-1.1',
        reasoningEffort: 'minimal',
        messages: const [VoiceChatMessage(role: 'user', content: 'Read a.txt')],
      );
      expect(result.timedOut, isTrue);
      expect(result.toolRounds, 1);
      expect(result.text.toLowerCase(), contains('tool step completed'));
      expect(result.text.toLowerCase(), contains('timed out'));
      // Tools still ran exactly once across both failed provider attempts.
      expect(runtime.calls, hasLength(1));
      expect(result.toolTrace.single.name, 'fs_read_file');
    });

    test('non-retryable provider error is not retried and still throws',
        () async {
      final runtime = _FakeToolRuntime(tools: [_readTool]);
      final provider = _ScriptedProvider([
        _ThrowingResponse(
          const MetaModelException(
            'Meta Model API failed (401): bad key',
            retryable: false,
            statusCode: 401,
          ),
        ),
      ]);
      var sleeps = 0;
      final loop = AgentToolLoop(
        runtime: runtime,
        provider: provider,
        approvalCoordinator: _FakeApprovalCoordinator(),
        sleep: (_) async => sleeps++,
      );
      await expectLater(
        loop.run(
          apiKey: 'bad',
          model: 'muse-ember-1.1',
          reasoningEffort: 'minimal',
          messages: const [VoiceChatMessage(role: 'user', content: 'Hi')],
        ),
        throwsA(isA<MetaModelException>()),
      );
      expect(provider.requests, hasLength(1));
      expect(sleeps, 0);
    });

    test('cancellation during the retry delay wins over the retry', () async {
      final runtime = _FakeToolRuntime(tools: [_readTool]);
      late AgentToolLoop loop;
      final provider = _ScriptedProvider([
        _ThrowingResponse(TimeoutException('provider timed out')),
        const ProviderTurnResult(
          content: 'Should never be reached.',
          toolCalls: [],
          assistantMessage: VoiceChatMessage(
            role: 'assistant',
            content: 'Should never be reached.',
          ),
        ),
      ]);
      loop = AgentToolLoop(
        runtime: runtime,
        provider: provider,
        approvalCoordinator: _FakeApprovalCoordinator(),
        sleep: (_) async {
          loop.cancel();
        },
      );
      final result = await loop.run(
        apiKey: 'test-key',
        model: 'muse-ember-1.1',
        reasoningEffort: 'minimal',
        messages: const [VoiceChatMessage(role: 'user', content: 'Hi')],
      );
      expect(result.text, isEmpty);
      expect(result.timedOut, isFalse);
      expect(provider.requests, hasLength(1));
    });

    test('timeout without tools still produces an honest timedOut result',
        () async {
      final runtime = _FakeToolRuntime(tools: [_readTool]);
      final provider = _ScriptedProvider([
        _ThrowingResponse(TimeoutException('provider timed out')),
        _ThrowingResponse(TimeoutException('provider timed out')),
      ]);
      final loop = AgentToolLoop(
        runtime: runtime,
        provider: provider,
        approvalCoordinator: _FakeApprovalCoordinator(),
        sleep: (_) async {},
      );
      final result = await loop.run(
        apiKey: 'test-key',
        model: 'muse-ember-1.1',
        reasoningEffort: 'minimal',
        messages: const [VoiceChatMessage(role: 'user', content: 'Hi')],
      );
      expect(result.timedOut, isTrue);
      expect(result.toolRounds, 0);
      expect(result.text.toLowerCase(), contains('timed out'));
      expect(provider.requests, hasLength(2));
      expect(runtime.calls, isEmpty);
    });

    test('denied high-risk tool records a content-free trace with code',
        () async {
      final runtime = _FakeToolRuntime(tools: [_highRiskTool]);
      final call = _toolCall(
        id: 'call_shell',
        name: 'shell_run_command',
        args: {'command': 'echo secret-value'},
      );
      final provider = _ScriptedProvider([
        _toolTurn(call),
        const ProviderTurnResult(
          content: 'Okay, I will not run it.',
          toolCalls: [],
          assistantMessage: VoiceChatMessage(
            role: 'assistant',
            content: 'Okay, I will not run it.',
          ),
        ),
      ]);
      final loop = AgentToolLoop(
        runtime: runtime,
        provider: provider,
        approvalCoordinator: _FakeApprovalCoordinator(answer: false),
        sleep: (_) async {},
      );
      final result = await loop.run(
        apiKey: 'test-key',
        model: 'muse-ember-1.1',
        reasoningEffort: 'minimal',
        messages: const [VoiceChatMessage(role: 'user', content: 'Run echo')],
      );
      expect(result.toolTrace, hasLength(1));
      expect(result.toolTrace.single.name, 'shell_run_command');
      expect(result.toolTrace.single.ok, isFalse);
      expect(result.toolTrace.single.errorCode, 'denied');
      // No argument text or tool output leaks into the trace.
      final encoded = jsonEncode(toolTraceToJson(result.toolTrace));
      expect(encoded.contains('secret-value'), isFalse);
    });

    test('default retry configuration is 2 attempts with a 1s delay', () {
      final loop = AgentToolLoop(
        runtime: _FakeToolRuntime(tools: [_readTool]),
        provider: _ScriptedProvider(const []),
        approvalCoordinator: _FakeApprovalCoordinator(),
      );
      expect(loop.providerMaxAttempts, 2);
      expect(loop.providerRetryDelay, const Duration(seconds: 1));
      loop.dispose();
    });
  });

  group('tool visual cue', () {
    test('starts empty and stays empty for read-only tools', () async {
      final runtime = _FakeToolRuntime(tools: [_readTool]);
      final call = _toolCall(
        id: 'call_read',
        name: 'fs_read_file',
        args: {'path': 'C:/GeraldWork/a.txt'},
      );
      final loop = AgentToolLoop(
        runtime: runtime,
        provider: _ScriptedProvider([
          _toolTurn(call),
          const ProviderTurnResult(
            content: 'done',
            toolCalls: [],
            assistantMessage: VoiceChatMessage(role: 'assistant', content: 'done'),
          ),
        ]),
        approvalCoordinator: _FakeApprovalCoordinator(),
      );
      expect(loop.toolVisualCueNotifier.value, isNull);
      final seen = <ToolVisualCue?>[];
      loop.toolVisualCueNotifier.addListener(() {
        seen.add(loop.toolVisualCueNotifier.value);
      });

      await loop.run(
        apiKey: 'test-key',
        model: 'muse-ember-1.1',
        reasoningEffort: 'minimal',
        messages: const [VoiceChatMessage(role: 'user', content: 'Read it')],
      );
      // A file read moves no pointer, so the cursor never appears at all.
      expect(seen, isEmpty);
      expect(loop.toolVisualCueNotifier.value, isNull);
      loop.dispose();
    });

    test('emits right before the call and clears right after it', () async {
      late AgentToolLoop loop;
      final observedDuringCall = <ToolVisualCue?>[];
      final runtime = _FakeToolRuntime(
        tools: [_pointerTool],
        onCall: (call) => observedDuringCall.add(loop.toolVisualCueNotifier.value),
      );
      final call = _toolCall(
        id: 'call_move',
        name: 'input_mouse_move',
        args: {'x': 640, 'y': 400},
      );
      loop = AgentToolLoop(
        runtime: runtime,
        provider: _ScriptedProvider([
          _toolTurn(call),
          const ProviderTurnResult(
            content: 'moved',
            toolCalls: [],
            assistantMessage: VoiceChatMessage(role: 'assistant', content: 'moved'),
          ),
        ]),
        approvalCoordinator: _FakeApprovalCoordinator(),
      );
      final seen = <ToolVisualCue?>[];
      loop.toolVisualCueNotifier.addListener(() {
        seen.add(loop.toolVisualCueNotifier.value);
      });

      await loop.run(
        apiKey: 'test-key',
        model: 'muse-ember-1.1',
        reasoningEffort: 'minimal',
        messages: const [VoiceChatMessage(role: 'user', content: 'Move it')],
      );

      // Exactly one emit and one clear, both around the real runtime call.
      expect(seen, hasLength(2));
      expect(seen.first, isNotNull);
      expect(seen.last, isNull);
      expect(seen.first!.toolName, 'input_mouse_move');
      expect(seen.first!.action, ToolVisualAction.move);
      expect(seen.first!.rawX, 640);
      expect(seen.first!.rawY, 400);
      expect(seen.first!.sequence, 1);

      // The cue was already set when the runtime actually ran, and is cleared
      // by the time run() returns.
      expect(observedDuringCall, hasLength(1));
      expect(observedDuringCall.single, isNotNull);
      expect(observedDuringCall.single!.toolName, 'input_mouse_move');
      expect(loop.toolVisualCueNotifier.value, isNull);
      loop.dispose();
    });

    test('does not emit while waiting for approval', () async {
      final coordinator = _GatedApprovalCoordinator();
      final runtime = _FakeToolRuntime(tools: [_pointerHighRiskTool]);
      late AgentToolLoop loop;
      final call = _toolCall(
        id: 'call_click',
        name: 'input_mouse_click',
        args: {'x': 10, 'y': 20, 'button': 'left'},
      );
      loop = AgentToolLoop(
        runtime: runtime,
        provider: _ScriptedProvider([
          _toolTurn(call),
          const ProviderTurnResult(
            content: 'ok',
            toolCalls: [],
            assistantMessage: VoiceChatMessage(role: 'assistant', content: 'ok'),
          ),
        ]),
        approvalCoordinator: coordinator,
      );

      final runFuture = loop.run(
        apiKey: 'test-key',
        model: 'muse-ember-1.1',
        reasoningEffort: 'minimal',
        messages: const [VoiceChatMessage(role: 'user', content: 'Click it')],
      );
      await coordinator.started.future;
      // Blocked on the approval card: the pointer must not pretend to work.
      expect(loop.toolVisualCueNotifier.value, isNull);
      expect(runtime.calls, isEmpty);

      coordinator.grant();
      await runFuture;
      expect(runtime.calls, hasLength(1));
      expect(loop.toolVisualCueNotifier.value, isNull);
      loop.dispose();
    });

    test('denied approval never emits a cue', () async {
      final runtime = _FakeToolRuntime(tools: [_pointerHighRiskTool]);
      final call = _toolCall(
        id: 'call_click',
        name: 'input_mouse_click',
        args: {'x': 10, 'y': 20},
      );
      final loop = AgentToolLoop(
        runtime: runtime,
        provider: _ScriptedProvider([
          _toolTurn(call),
          const ProviderTurnResult(
            content: 'ok',
            toolCalls: [],
            assistantMessage: VoiceChatMessage(role: 'assistant', content: 'ok'),
          ),
        ]),
        approvalCoordinator: _FakeApprovalCoordinator(answer: false),
      );
      final seen = <ToolVisualCue?>[];
      loop.toolVisualCueNotifier.addListener(() {
        seen.add(loop.toolVisualCueNotifier.value);
      });

      await loop.run(
        apiKey: 'test-key',
        model: 'muse-ember-1.1',
        reasoningEffort: 'minimal',
        messages: const [VoiceChatMessage(role: 'user', content: 'Click it')],
      );
      expect(seen, isEmpty);
      expect(runtime.calls, isEmpty);
      loop.dispose();
    });

    test('invalid arguments never emit a cue', () async {
      final runtime = _FakeToolRuntime(tools: [_pointerTool]);
      final badCall = MetaToolCall.fromArguments(
        id: 'bad_click',
        name: 'input_mouse_move',
        argumentsJson: '{"x": ',
      );
      final loop = AgentToolLoop(
        runtime: runtime,
        provider: _ScriptedProvider([
          _toolTurn(badCall),
          const ProviderTurnResult(
            content: 'malformed',
            toolCalls: [],
            assistantMessage: VoiceChatMessage(
              role: 'assistant',
              content: 'malformed',
            ),
          ),
        ]),
        approvalCoordinator: _FakeApprovalCoordinator(),
      );
      final seen = <ToolVisualCue?>[];
      loop.toolVisualCueNotifier.addListener(() {
        seen.add(loop.toolVisualCueNotifier.value);
      });

      await loop.run(
        apiKey: 'test-key',
        model: 'muse-ember-1.1',
        reasoningEffort: 'minimal',
        messages: const [VoiceChatMessage(role: 'user', content: 'Move it')],
      );
      expect(seen, isEmpty);
      expect(runtime.calls, isEmpty);
      loop.dispose();
    });

    test('clears the cue when the runtime call throws', () async {
      final runtime = _FakeToolRuntime(
        tools: [_pointerTool],
        error: StateError('runtime exploded'),
      );
      final call = _toolCall(
        id: 'call_move',
        name: 'input_mouse_move',
        args: {'x': 100, 'y': 100},
      );
      final loop = AgentToolLoop(
        runtime: runtime,
        provider: _ScriptedProvider([
          _toolTurn(call),
          const ProviderTurnResult(
            content: 'it failed',
            toolCalls: [],
            assistantMessage: VoiceChatMessage(
              role: 'assistant',
              content: 'it failed',
            ),
          ),
        ]),
        approvalCoordinator: _FakeApprovalCoordinator(),
      );

      await loop.run(
        apiKey: 'test-key',
        model: 'muse-ember-1.1',
        reasoningEffort: 'minimal',
        messages: const [VoiceChatMessage(role: 'user', content: 'Move it')],
      );
      expect(loop.toolVisualCueNotifier.value, isNull);
      loop.dispose();
    });

    test('cancel clears an in-flight cue', () async {
      final runtime = _GatedToolRuntime(tools: [_pointerTool]);
      final call = _toolCall(
        id: 'call_move',
        name: 'input_mouse_move',
        args: {'x': 300, 'y': 300},
      );
      final loop = AgentToolLoop(
        runtime: runtime,
        provider: _ScriptedProvider([
          _toolTurn(call),
          const ProviderTurnResult(
            content: 'never',
            toolCalls: [],
            assistantMessage: VoiceChatMessage(
              role: 'assistant',
              content: 'never',
            ),
          ),
        ]),
        approvalCoordinator: _FakeApprovalCoordinator(),
      );

      final runFuture = loop.run(
        apiKey: 'test-key',
        model: 'muse-ember-1.1',
        reasoningEffort: 'minimal',
        messages: const [VoiceChatMessage(role: 'user', content: 'Move it')],
      );
      await runtime.started.future;
      expect(loop.toolVisualCueNotifier.value, isNotNull);

      loop.cancel();
      expect(loop.toolVisualCueNotifier.value, isNull);

      runtime.release();
      await runFuture;
      expect(loop.toolVisualCueNotifier.value, isNull);
      loop.dispose();
    });

    test('sequences increase across consecutive pointer calls', () async {
      final runtime = _FakeToolRuntime(tools: [_pointerTool]);
      final first = _toolCall(
        id: 'call_1',
        name: 'input_mouse_move',
        args: {'x': 1, 'y': 2},
      );
      final second = _toolCall(
        id: 'call_2',
        name: 'input_mouse_move',
        args: {'x': 3, 'y': 4},
      );
      final loop = AgentToolLoop(
        runtime: runtime,
        provider: _ScriptedProvider([
          _toolTurn(first),
          _multiToolTurn([first, second]),
          const ProviderTurnResult(
            content: 'done',
            toolCalls: [],
            assistantMessage: VoiceChatMessage(role: 'assistant', content: 'done'),
          ),
        ]),
        approvalCoordinator: _FakeApprovalCoordinator(),
      );

      final sequences = <int>[];
      loop.toolVisualCueNotifier.addListener(() {
        final value = loop.toolVisualCueNotifier.value;
        if (value != null) sequences.add(value.sequence);
      });

      await loop.run(
        apiKey: 'test-key',
        model: 'muse-ember-1.1',
        reasoningEffort: 'minimal',
        messages: const [VoiceChatMessage(role: 'user', content: 'Move twice')],
      );
      expect(sequences, [1, 2, 3]);
      expect(sequences, orderedEquals([...sequences]..sort()));
      loop.dispose();
    });

    test('browser tools carry no coordinates into the cue', () async {
      late AgentToolLoop loop;
      final observed = <ToolVisualCue?>[];
      final runtime = _FakeToolRuntime(
        tools: [_browserClickTool],
        onCall: (call) => observed.add(loop.toolVisualCueNotifier.value),
      );
      final call = _toolCall(
        id: 'call_click',
        name: 'browser_click',
        args: {'selector': '#submit-order', 'secret': 'token=abc123'},
      );
      loop = AgentToolLoop(
        runtime: runtime,
        provider: _ScriptedProvider([
          _toolTurn(call),
          const ProviderTurnResult(
            content: 'clicked',
            toolCalls: [],
            assistantMessage: VoiceChatMessage(
              role: 'assistant',
              content: 'clicked',
            ),
          ),
        ]),
        approvalCoordinator: _FakeApprovalCoordinator(),
      );

      final encoded = <String>[];
      loop.toolVisualCueNotifier.addListener(() {
        final value = loop.toolVisualCueNotifier.value;
        if (value != null) encoded.add(value.toString());
      });

      await loop.run(
        apiKey: 'test-key',
        model: 'muse-ember-1.1',
        reasoningEffort: 'minimal',
        messages: const [VoiceChatMessage(role: 'user', content: 'Click it')],
      );

      expect(observed, hasLength(1));
      expect(observed.single!.action, ToolVisualAction.click);
      expect(observed.single!.rawX, isNull);
      expect(observed.single!.rawY, isNull);
      for (final text in encoded) {
        expect(text.contains('submit-order'), isFalse);
        expect(text.contains('abc123'), isFalse);
      }
      loop.dispose();
    });

    test('browser landing cue uses only the bounded screen point', () async {
      late AgentToolLoop loop;
      final runtime = _FakeToolRuntime(
        tools: [_browserClickTool],
        content:
            '{"ok": true, "result": {"tab_id": 4, "screen_x": 812, '
            '"screen_y": 502, "selector": "#secret-login", '
            '"url": "https://example.com/private"}}',
      );
      final call = _toolCall(
        id: 'call_click',
        name: 'browser_click',
        args: {'selector': '#secret-login'},
      );
      loop = AgentToolLoop(
        runtime: runtime,
        provider: _ScriptedProvider([
          _toolTurn(call),
          const ProviderTurnResult(
            content: 'clicked',
            toolCalls: [],
            assistantMessage: VoiceChatMessage(
              role: 'assistant',
              content: 'clicked',
            ),
          ),
        ]),
        approvalCoordinator: _FakeApprovalCoordinator(),
      );

      final seen = <ToolVisualCue?>[];
      loop.toolVisualCueNotifier.addListener(() {
        seen.add(loop.toolVisualCueNotifier.value);
      });

      await loop.run(
        apiKey: 'test-key',
        model: 'muse-ember-1.1',
        reasoningEffort: 'minimal',
        messages: const [VoiceChatMessage(role: 'user', content: 'Click it')],
      );

      // Pre-call cue (selector addressed, no coordinates), then clear, then
      // the post-call landing cue at the reported bounded screen point.
      expect(seen.length, greaterThanOrEqualTo(3));
      expect(seen.first, isNotNull);
      expect(seen.first!.rawX, isNull);
      expect(seen.first!.onScreen, isFalse);

      final landing = seen.where((c) => c != null && c.onScreen).single;
      expect(landing!.rawX, 812);
      expect(landing.rawY, 502);
      expect(landing.action, ToolVisualAction.click);
      // Nothing from the result other than the two bounded integers leaks.
      expect(landing.toString().contains('secret-login'), isFalse);
      expect(landing.toString().contains('example.com'), isFalse);

      // The landing cue clears on its own timer.
      await Future<void>.delayed(
        AgentToolLoop.landingCueDuration + const Duration(milliseconds: 60),
      );
      expect(loop.toolVisualCueNotifier.value, isNull);
      loop.dispose();
    });

    test('errored browser calls never emit a landing cue', () async {
      final runtime = _FakeToolRuntime(
        tools: [_browserClickTool],
        error: StateError('browser exploded'),
      );
      final call = _toolCall(
        id: 'call_click',
        name: 'browser_click',
        args: {'selector': '#submit'},
      );
      final loop = AgentToolLoop(
        runtime: runtime,
        provider: _ScriptedProvider([
          _toolTurn(call),
          const ProviderTurnResult(
            content: 'failed',
            toolCalls: [],
            assistantMessage: VoiceChatMessage(
              role: 'assistant',
              content: 'failed',
            ),
          ),
        ]),
        approvalCoordinator: _FakeApprovalCoordinator(),
      );
      final landingCues = <ToolVisualCue>[];
      loop.toolVisualCueNotifier.addListener(() {
        final value = loop.toolVisualCueNotifier.value;
        if (value != null && value.onScreen) landingCues.add(value);
      });
      await loop.run(
        apiKey: 'test-key',
        model: 'muse-ember-1.1',
        reasoningEffort: 'minimal',
        messages: const [VoiceChatMessage(role: 'user', content: 'Click it')],
      );
      expect(landingCues, isEmpty);
      loop.dispose();
    });

    test('non-pointer tools ignore screen coordinates in their results',
        () async {
      final runtime = _FakeToolRuntime(
        tools: [_readTool],
        content: '{"ok": true, "result": {"screen_x": 10, "screen_y": 20}}',
      );
      final call = _toolCall(
        id: 'call_read',
        name: 'fs_read_file',
        args: {'path': 'C:/GeraldWork/a.txt'},
      );
      final loop = AgentToolLoop(
        runtime: runtime,
        provider: _ScriptedProvider([
          _toolTurn(call),
          const ProviderTurnResult(
            content: 'done',
            toolCalls: [],
            assistantMessage: VoiceChatMessage(role: 'assistant', content: 'done'),
          ),
        ]),
        approvalCoordinator: _FakeApprovalCoordinator(),
      );
      final seen = <ToolVisualCue?>[];
      loop.toolVisualCueNotifier.addListener(() {
        seen.add(loop.toolVisualCueNotifier.value);
      });
      await loop.run(
        apiKey: 'test-key',
        model: 'muse-ember-1.1',
        reasoningEffort: 'minimal',
        messages: const [VoiceChatMessage(role: 'user', content: 'Read it')],
      );
      expect(seen, isEmpty);
      loop.dispose();
    });
  });
}

class _FakeToolRuntime implements AgentToolRuntime {
  _FakeToolRuntime({
    required this.tools,
    this.onCall,
    this.error,
    this.content,
  });

  final List<AgentToolSpec> tools;
  final void Function(AgentToolCall call)? onCall;

  /// When set, every call throws this after [onCall] has run.
  final Object? error;

  /// Optional override for the result content every successful call returns.
  final String? content;
  final List<AgentToolCall> calls = [];

  @override
  Future<List<AgentToolSpec>> listTools() async => tools;

  @override
  Future<AgentToolResult> callTool(AgentToolCall call) async {
    calls.add(call);
    onCall?.call(call);
    final failure = error;
    if (failure != null) throw failure;
    return AgentToolResult(
      callId: call.id,
      content:
          content ??
          (call.name == 'fs_read_file' ? 'file contents' : 'tool result'),
      isError: false,
    );
  }

  @override
  Future<void> dispose() async {}
}

/// Tool runtime that parks inside `callTool` until the test releases it, so
/// cancellation and mid-flight cue state can be observed deterministically.
class _GatedToolRuntime implements AgentToolRuntime {
  _GatedToolRuntime({required this.tools});

  final List<AgentToolSpec> tools;
  final List<AgentToolCall> calls = [];
  final Completer<void> started = Completer<void>();
  final Completer<void> _gate = Completer<void>();

  void release() {
    if (!_gate.isCompleted) _gate.complete();
  }

  @override
  Future<List<AgentToolSpec>> listTools() async => tools;

  @override
  Future<AgentToolResult> callTool(AgentToolCall call) async {
    calls.add(call);
    if (!started.isCompleted) started.complete();
    await _gate.future;
    return AgentToolResult(
      callId: call.id,
      content: 'tool result',
      isError: false,
    );
  }

  @override
  Future<void> dispose() async {}
}

class _FakeApprovalCoordinator extends ToolApprovalCoordinator {
  _FakeApprovalCoordinator({this.answer = true});

  final bool answer;
  final List<ToolApprovalRequest> requests = [];

  @override
  Future<bool> requestApproval(ToolApprovalRequest request) async {
    requests.add(request);
    return answer;
  }
}

/// Approval coordinator whose answer is supplied by the test after it has
/// inspected in-flight state.
class _GatedApprovalCoordinator extends ToolApprovalCoordinator {
  final Completer<void> started = Completer<void>();
  final Completer<bool> _decision = Completer<bool>();
  final List<ToolApprovalRequest> requests = [];

  /// Answers the pending approval from the test side (distinct name from the
  /// coordinator's own [ToolApprovalCoordinator.approve]).
  void grant() {
    if (!_decision.isCompleted) _decision.complete(true);
  }

  void reject() {
    if (!_decision.isCompleted) _decision.complete(false);
  }

  @override
  Future<bool> requestApproval(ToolApprovalRequest request) async {
    requests.add(request);
    if (!started.isCompleted) started.complete();
    return _decision.future;
  }
}

class _ThrowingResponse implements ProviderTurnResult {
  const _ThrowingResponse(this.error);

  final Object error;

  @override
  noSuchMethod(Invocation invocation) => throw error;
}

class _ScriptedProvider implements LlmProviderAdapter {
  _ScriptedProvider(this.responses);

  final List<Object> responses;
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
    if (index >= responses.length) {
      final last = responses.last;
      if (last is _ThrowingResponse) throw last.error;
      return last as ProviderTurnResult;
    }
    final entry = responses[index];
    if (entry is _ThrowingResponse) throw entry.error;
    return entry as ProviderTurnResult;
  }
}

class _AlwaysToolProvider implements LlmProviderAdapter {
  _AlwaysToolProvider(this.call);

  final MetaToolCall call;
  int requests = 0;

  @override
  Future<ProviderTurnResult> completeTurn({
    required String apiKey,
    required String model,
    required String reasoningEffort,
    required List<VoiceChatMessage> messages,
    required List<AgentToolSpec> tools,
  }) async {
    requests += 1;
    return _toolTurn(call);
  }
}

MetaToolCall _toolCall({
  required String id,
  required String name,
  required Map<String, Object?> args,
}) {
  return MetaToolCall.fromArguments(
    id: id,
    name: name,
    argumentsJson: jsonEncode(args),
  );
}

ProviderTurnResult _toolTurn(MetaToolCall call) => _multiToolTurn([call]);

ProviderTurnResult _multiToolTurn(List<MetaToolCall> calls) {
  return ProviderTurnResult(
    content: '',
    toolCalls: calls,
    assistantMessage: VoiceChatMessage(
      role: 'assistant',
      content: '',
      toolCalls: calls,
    ),
  );
}

const _readTool = AgentToolSpec(
  name: 'fs_read_file',
  description: 'Read a file',
  inputSchema: {'type': 'object'},
  risk: ToolRisk.readOnly,
);

const _highRiskTool = AgentToolSpec(
  name: 'shell_run_command',
  description: 'Run a shell command',
  inputSchema: {'type': 'object'},
  risk: ToolRisk.highRisk,
);

const _pointerTool = AgentToolSpec(
  name: 'input_mouse_move',
  description: 'Move the mouse cursor to (x, y)',
  inputSchema: {
    'type': 'object',
    'properties': {
      'x': {'type': 'number'},
      'y': {'type': 'number'},
    },
  },
  risk: ToolRisk.guardedWrite,
);

const _pointerHighRiskTool = AgentToolSpec(
  name: 'input_mouse_click',
  description: 'Click a mouse button',
  inputSchema: {
    'type': 'object',
    'properties': {
      'x': {'type': 'number'},
      'y': {'type': 'number'},
      'button': {'type': 'string'},
    },
  },
  risk: ToolRisk.highRisk,
);

const _browserClickTool = AgentToolSpec(
  name: 'browser_click',
  description: 'Click an element in the browser',
  inputSchema: {
    'type': 'object',
    'properties': {
      'selector': {'type': 'string'},
    },
  },
  risk: ToolRisk.guardedWrite,
);
