import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:gerald_overlay/agent/agent_tool_loop.dart';
import 'package:gerald_overlay/agent/llm_provider_adapter.dart';
import 'package:gerald_overlay/agent/tool_approval_coordinator.dart';
import 'package:gerald_overlay/agent/tool_models.dart';
import 'package:gerald_overlay/agent/tool_runtime.dart';
import 'package:gerald_overlay/voice/meta_model_client.dart';

void main() {
  group('toolforge surface refresh', () {
    test('a created tool is callable later in the same run', () async {
      final runtime = _ToolforgeRuntime(
        initialTools: [_toolforgeCreateTool],
        toolAddedByCreate: _echoTool,
      );
      final provider = _ScriptedProvider([
        _toolTurn(_call('call_create', 'toolforge_create')),
        // The model uses the tool it just made, by name, in the same run.
        _toolTurn(_call('call_echo', 'echo_dynamic')),
        _assistantTurn('the dynamic tool said hi'),
      ]);
      final loop = AgentToolLoop(
        runtime: runtime,
        provider: provider,
        approvalCoordinator: _AllowAllApprovals(),
      );
      final result = await loop.run(
        apiKey: 'test-key',
        model: 'muse-ember-1.1',
        reasoningEffort: 'minimal',
        messages: const [VoiceChatMessage(role: 'user', content: 'Make a tool')],
      );

      expect(result.text, 'the dynamic tool said hi');
      expect(result.toolRounds, 2);
      // listTools was re-read after the successful create.
      expect(runtime.listCalls, 2);
      expect(runtime.called, ['toolforge_create', 'echo_dynamic']);
      expect(result.toolTrace.every((entry) => entry.ok), isTrue);
      // The third request advertises the freshly created tool.
      expect(
        provider.requests[2].any((m) => m.role == 'tool'),
        isTrue,
      );
      expect(
        provider.toolNamesByRequest[2],
        contains('echo_dynamic'),
      );
      loop.dispose();
    });

    test('a refused create (ok:false) does not refresh the tool list',
        () async {
      final runtime = _ToolforgeRuntime(
        initialTools: [_toolforgeCreateTool],
        toolAddedByCreate: _echoTool,
        createResult: '{"ok": false, "error": {"code": "invalid_name"}}',
      );
      final provider = _ScriptedProvider([
        _toolTurn(_call('call_create', 'toolforge_create')),
        _assistantTurn('the tool was refused'),
      ]);
      final loop = AgentToolLoop(
        runtime: runtime,
        provider: provider,
        approvalCoordinator: _AllowAllApprovals(),
      );
      final result = await loop.run(
        apiKey: 'test-key',
        model: 'muse-ember-1.1',
        reasoningEffort: 'minimal',
        messages: const [VoiceChatMessage(role: 'user', content: 'Make a tool')],
      );
      expect(result.text, 'the tool was refused');
      expect(runtime.listCalls, 1, reason: 'only the initial listTools call');
      loop.dispose();
    });

    test('a failed re-list is non-fatal', () async {
      final runtime = _ToolforgeRuntime(
        initialTools: [_toolforgeCreateTool],
        toolAddedByCreate: _echoTool,
        throwOnRelist: true,
      );
      final provider = _ScriptedProvider([
        _toolTurn(_call('call_create', 'toolforge_create')),
        _assistantTurn('created, but the refresh failed'),
      ]);
      final loop = AgentToolLoop(
        runtime: runtime,
        provider: provider,
        approvalCoordinator: _AllowAllApprovals(),
      );
      final result = await loop.run(
        apiKey: 'test-key',
        model: 'muse-ember-1.1',
        reasoningEffort: 'minimal',
        messages: const [VoiceChatMessage(role: 'user', content: 'Make a tool')],
      );
      expect(result.text, 'created, but the refresh failed');
      expect(result.toolRounds, 1);
      loop.dispose();
    });

    test('a successful remove also refreshes the tool list', () async {
      final runtime = _ToolforgeRuntime(
        initialTools: [_toolforgeCreateTool, _toolforgeRemoveTool],
        toolAddedByCreate: null,
      );
      final provider = _ScriptedProvider([
        _toolTurn(_call('call_remove', 'toolforge_remove')),
        _assistantTurn('removed'),
      ]);
      final loop = AgentToolLoop(
        runtime: runtime,
        provider: provider,
        approvalCoordinator: _AllowAllApprovals(),
      );
      await loop.run(
        apiKey: 'test-key',
        model: 'muse-ember-1.1',
        reasoningEffort: 'minimal',
        messages: const [VoiceChatMessage(role: 'user', content: 'Remove it')],
      );
      expect(runtime.listCalls, 2);
      loop.dispose();
    });

    test('toolforge tools are approval gated', () async {
      final runtime = _ToolforgeRuntime(
        initialTools: [_toolforgeCreateTool],
        toolAddedByCreate: _echoTool,
      );
      final approvals = _AllowAllApprovals();
      final loop = AgentToolLoop(
        runtime: runtime,
        provider: _ScriptedProvider([
          _toolTurn(_call('call_create', 'toolforge_create')),
          _assistantTurn('done'),
        ]),
        approvalCoordinator: approvals,
      );
      await loop.run(
        apiKey: 'test-key',
        model: 'muse-ember-1.1',
        reasoningEffort: 'minimal',
        messages: const [VoiceChatMessage(role: 'user', content: 'Make a tool')],
      );
      expect(approvals.requests, hasLength(1));
      expect(approvals.requests.single.call.name, 'toolforge_create');
      loop.dispose();
    });
  });
}

/// Runtime whose tool list grows after a successful `toolforge_create`.
class _ToolforgeRuntime implements AgentToolRuntime {
  _ToolforgeRuntime({
    required this.initialTools,
    required this.toolAddedByCreate,
    this.createResult = '{"ok": true, "name": "echo_dynamic"}',
    this.throwOnRelist = false,
  });

  final List<AgentToolSpec> initialTools;
  final AgentToolSpec? toolAddedByCreate;
  final String createResult;
  final bool throwOnRelist;

  final List<String> called = [];
  int listCalls = 0;
  bool _created = false;

  @override
  Future<List<AgentToolSpec>> listTools() async {
    listCalls += 1;
    if (listCalls > 1 && throwOnRelist) {
      throw StateError('daemon went away');
    }
    if (_created && toolAddedByCreate != null) {
      return [...initialTools, toolAddedByCreate!];
    }
    return initialTools;
  }

  @override
  Future<AgentToolResult> callTool(AgentToolCall call) async {
    called.add(call.name);
    if (call.name == 'toolforge_create') {
      if (createResult.contains('"ok": true')) _created = true;
      return AgentToolResult(
        callId: call.id,
        content: createResult,
        isError: false,
      );
    }
    if (call.name == 'toolforge_remove') {
      return AgentToolResult(
        callId: call.id,
        content: '{"ok": true, "removed": "echo_dynamic"}',
        isError: false,
      );
    }
    return AgentToolResult(
      callId: call.id,
      content: '{"ok": true, "echo": "hi"}',
      isError: false,
    );
  }

  @override
  Future<void> dispose() async {}
}

class _AllowAllApprovals extends ToolApprovalCoordinator {
  final List<ToolApprovalRequest> requests = [];

  @override
  Future<bool> requestApproval(ToolApprovalRequest request) async {
    requests.add(request);
    return true;
  }
}

class _ScriptedProvider implements LlmProviderAdapter {
  _ScriptedProvider(this.responses);

  final List<ProviderTurnResult> responses;
  final List<List<VoiceChatMessage>> requests = [];
  final List<List<String>> toolNamesByRequest = [];

  @override
  Future<ProviderTurnResult> completeTurn({
    required String apiKey,
    required String model,
    required String reasoningEffort,
    required List<VoiceChatMessage> messages,
    required List<AgentToolSpec> tools,
  }) async {
    requests.add(List<VoiceChatMessage>.from(messages));
    toolNamesByRequest.add([for (final tool in tools) tool.name]);
    final index = requests.length - 1;
    if (index >= responses.length) return responses.last;
    return responses[index];
  }
}

MetaToolCall _call(String id, String name) => MetaToolCall.fromArguments(
  id: id,
  name: name,
  argumentsJson: jsonEncode({'name': 'echo_dynamic'}),
);

ProviderTurnResult _toolTurn(MetaToolCall call) => ProviderTurnResult(
  content: '',
  toolCalls: [call],
  assistantMessage: VoiceChatMessage(
    role: 'assistant',
    content: '',
    toolCalls: [call],
  ),
);

ProviderTurnResult _assistantTurn(String text) => ProviderTurnResult(
  content: text,
  toolCalls: const [],
  assistantMessage: VoiceChatMessage(role: 'assistant', content: text),
);

const _toolforgeCreateTool = AgentToolSpec(
  name: 'toolforge_create',
  description: 'Create a dynamic Gerald tool',
  inputSchema: {
    'type': 'object',
    'properties': {
      'name': {'type': 'string'},
    },
  },
  risk: ToolRisk.highRisk,
);

const _toolforgeRemoveTool = AgentToolSpec(
  name: 'toolforge_remove',
  description: 'Remove a dynamic Gerald tool',
  inputSchema: {
    'type': 'object',
    'properties': {
      'name': {'type': 'string'},
    },
  },
  risk: ToolRisk.highRisk,
);

const _echoTool = AgentToolSpec(
  name: 'echo_dynamic',
  description: 'Echo back input',
  inputSchema: {'type': 'object'},
  risk: ToolRisk.highRisk,
);
