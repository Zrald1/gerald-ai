import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:gerald_overlay/agent/agent_tool_loop.dart';
import 'package:gerald_overlay/agent/llm_provider_adapter.dart';
import 'package:gerald_overlay/agent/tool_approval_coordinator.dart';
import 'package:gerald_overlay/agent/tool_models.dart';
import 'package:gerald_overlay/agent/tool_runtime.dart';
import 'package:gerald_overlay/voice/meta_model_client.dart';

void main() {
  group('image injection into provider messages', () {
    test('a tool result with 3 images becomes one user image message',
        () async {
      final runtime = _FakeImageRuntime(
        tools: [_viewImagesTool],
        imagesByCall: {'call_view': _images(3, 'photo')},
      );
      final provider = _ScriptedProvider([
        _toolTurn(_toolCall('call_view', 'view_images')),
        _assistantTurn('I see three photos.'),
      ]);
      final loop = AgentToolLoop(
        runtime: runtime,
        provider: provider,
        approvalCoordinator: _FakeApprovalCoordinator(),
      );
      final result = await loop.run(
        apiKey: 'test-key',
        model: 'muse-spark-1.3',
        reasoningEffort: 'minimal',
        messages: const [VoiceChatMessage(role: 'user', content: 'Look')],
      );

      expect(result.text, 'I see three photos.');
      expect(result.toolRounds, 1);
      expect(provider.requests, hasLength(2));

      // Request 2 carries: user prompt, assistant tool call, tool result,
      // then ONE synthetic user message with the images.
      final second = provider.requests[1];
      expect(second, hasLength(4));
      expect(second[2].role, 'tool');
      expect(second[2].content, 'viewed 3 images');

      final imageMessage = second.last;
      expect(imageMessage.role, 'user');
      final parts = imageMessage.contentParts;
      expect(parts, isNotNull);
      // A text part naming the tool, then one image_url part per image.
      expect(parts!.first['type'], 'text');
      expect('${parts.first['text']}', contains('view_images'));
      expect('${parts.first['text']}', contains('3 image'));
      final imageParts = parts
          .where((part) => part['type'] == 'image_url')
          .toList();
      expect(imageParts, hasLength(3));
      for (var index = 0; index < imageParts.length; index++) {
        final url = (imageParts[index]['image_url'] as Map)['url'];
        expect(url, 'data:image/png;base64,${_base64For(index)}');
      }

      // The serialized request body carries the parts list as `content`.
      final json = imageMessage.toJson();
      expect(json['role'], 'user');
      expect(json['content'], isA<List<Object?>>());
      expect(
        (json['content'] as List).length,
        4,
        reason: 'one text part plus three image parts',
      );
      loop.dispose();
    });

    test('19 images drain as 8 + 8 + 3 across turns with no new tool calls',
        () async {
      final runtime = _FakeImageRuntime(
        tools: [_viewImagesTool],
        imagesByCall: {'call_all': _images(19, 'frame')},
      );
      final provider = _ScriptedProvider([
        _toolTurn(_toolCall('call_all', 'view_images')),
        // The model answers immediately after the first batch; the queued
        // remainder must still be delivered before the run can finish.
        _assistantTurn('premature'),
        _assistantTurn('still premature'),
        _assistantTurn('all 19 seen'),
      ]);
      final loop = AgentToolLoop(
        runtime: runtime,
        provider: provider,
        approvalCoordinator: _FakeApprovalCoordinator(),
      );
      final result = await loop.run(
        apiKey: 'test-key',
        model: 'muse-spark-1.3',
        reasoningEffort: 'minimal',
        messages: const [VoiceChatMessage(role: 'user', content: 'Look')],
      );

      expect(result.text, 'all 19 seen');
      // One tool round only: the extra turns came from draining the queue,
      // not from new tool calls.
      expect(result.toolRounds, 1);
      expect(runtime.calls, hasLength(1));
      expect(provider.requests, hasLength(4));

      // Each provider request grows the transcript, so the batch it carries is
      // always the LAST message.
      final counts = <int>[];
      final delivered = <String>[];
      for (final request in provider.requests.skip(1)) {
        final imageMessage = request.last;
        expect(imageMessage.role, 'user');
        final parts = imageMessage.contentParts!;
        expect(parts.first['type'], 'text');
        expect('${parts.first['text']}', contains('19 image'));
        final imageParts = parts
            .where((p) => p['type'] == 'image_url')
            .toList();
        counts.add(imageParts.length);
        for (final part in imageParts) {
          delivered.add('${(part['image_url'] as Map)['url']}');
        }
      }
      expect(counts, [8, 8, 3]);
      expect(AgentToolLoop.kMaxImagesPerProviderMessage, 8);

      // Every one of the 19 images was delivered exactly once, in order.
      expect(delivered, hasLength(19));
      expect(delivered.toSet(), hasLength(19));
      expect(delivered.first, 'data:image/png;base64,${_base64For(0)}');
      expect(delivered.last, 'data:image/png;base64,${_base64For(18)}');
      loop.dispose();
    });

    test('images from two tool calls in one round batch together', () async {
      final runtime = _FakeImageRuntime(
        tools: [_viewImagesTool],
        imagesByCall: {
          'call_a': _images(2, 'a'),
          'call_b': _images(2, 'b'),
        },
      );
      final provider = _ScriptedProvider([
        _multiToolTurn([
          _toolCall('call_a', 'view_images'),
          _toolCall('call_b', 'view_images'),
        ]),
        _assistantTurn('done'),
      ]);
      final loop = AgentToolLoop(
        runtime: runtime,
        provider: provider,
        approvalCoordinator: _FakeApprovalCoordinator(),
      );
      await loop.run(
        apiKey: 'test-key',
        model: 'muse-spark-1.3',
        reasoningEffort: 'minimal',
        messages: const [VoiceChatMessage(role: 'user', content: 'Look')],
      );

      final second = provider.requests[1];
      // Both tool results, then a single user message with all four images.
      expect(second[2].role, 'tool');
      expect(second[3].role, 'tool');
      final imageMessages =
          second.where((m) => m.contentParts != null).toList();
      expect(imageMessages, hasLength(1));
      expect(second.last, same(imageMessages.single));
      final parts = imageMessages.single.contentParts!;
      expect(parts.where((p) => p['type'] == 'image_url').length, 4);
      loop.dispose();
    });

    test('a result with no images injects no synthetic message', () async {
      final runtime = _FakeImageRuntime(
        tools: [_viewImagesTool],
        imagesByCall: const {},
      );
      final provider = _ScriptedProvider([
        _toolTurn(_toolCall('call_none', 'view_images')),
        _assistantTurn('nothing to see'),
      ]);
      final loop = AgentToolLoop(
        runtime: runtime,
        provider: provider,
        approvalCoordinator: _FakeApprovalCoordinator(),
      );
      await loop.run(
        apiKey: 'test-key',
        model: 'muse-spark-1.3',
        reasoningEffort: 'minimal',
        messages: const [VoiceChatMessage(role: 'user', content: 'Look')],
      );
      final second = provider.requests[1];
      expect(second.where((m) => m.contentParts != null), isEmpty);
      expect(second.every((m) => m.contentParts == null), isTrue);
      loop.dispose();
    });
  });

  group('unbounded tool rounds', () {
    test('survives more than 1000 scripted tool rounds', () async {
      final runtime = _CountingRuntime(tools: [_noopTool]);
      final provider = _ManyRoundsProvider(1100);
      final loop = AgentToolLoop(
        runtime: runtime,
        provider: provider,
        approvalCoordinator: _FakeApprovalCoordinator(),
      );
      final result = await loop.run(
        apiKey: 'test-key',
        model: 'muse-ember-1.1',
        reasoningEffort: 'minimal',
        messages: const [VoiceChatMessage(role: 'user', content: 'Go')],
      );
      expect(result.toolRounds, 1100);
      expect(result.truncatedByRoundLimit, isFalse);
      expect(result.text, 'finished after 1100 rounds');
      expect(loop.maxToolRounds, isNull);
      // The heartbeat is observable during a long run.
      expect(AgentToolLoop.toolRoundHeartbeat, 50);
      loop.dispose();
    });
  });
}

/// Fake runtime handing back [NormalizedImage]s per scripted call id.
class _FakeImageRuntime implements AgentToolRuntime {
  _FakeImageRuntime({required this.tools, required this.imagesByCall});

  final List<AgentToolSpec> tools;
  final Map<String, List<NormalizedImage>> imagesByCall;
  final List<AgentToolCall> calls = [];

  @override
  Future<List<AgentToolSpec>> listTools() async => tools;

  @override
  Future<AgentToolResult> callTool(AgentToolCall call) async {
    calls.add(call);
    final images = imagesByCall[call.id] ?? const <NormalizedImage>[];
    return AgentToolResult(
      callId: call.id,
      content: images.isEmpty
          ? 'nothing to view'
          : 'viewed ${images.length} images',
      isError: false,
      images: images,
    );
  }

  @override
  Future<void> dispose() async {}
}

/// Fake runtime that counts calls and never returns images.
class _CountingRuntime implements AgentToolRuntime {
  _CountingRuntime({required this.tools});

  final List<AgentToolSpec> tools;
  int callCount = 0;

  @override
  Future<List<AgentToolSpec>> listTools() async => tools;

  @override
  Future<AgentToolResult> callTool(AgentToolCall call) async {
    callCount += 1;
    return AgentToolResult(
      callId: call.id,
      content: 'ok ${callCount}',
      isError: false,
    );
  }

  @override
  Future<void> dispose() async {}
}

class _FakeApprovalCoordinator extends ToolApprovalCoordinator {
  final List<ToolApprovalRequest> requests = [];

  @override
  Future<bool> requestApproval(ToolApprovalRequest request) async {
    requests.add(request);
    return true;
  }
}

/// Plays a fixed number of tool-calling turns, then answers.
class _ManyRoundsProvider implements LlmProviderAdapter {
  _ManyRoundsProvider(this.rounds);

  final int rounds;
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
    if (requests <= rounds) {
      final call = MetaToolCall.fromArguments(
        id: 'call_$requests',
        name: 'noop_tool',
        argumentsJson: '{}',
      );
      return _toolTurn(call);
    }
    return _assistantTurn('finished after $rounds rounds');
  }
}

class _ScriptedProvider implements LlmProviderAdapter {
  _ScriptedProvider(this.responses);

  final List<ProviderTurnResult> responses;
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
    if (index >= responses.length) return responses.last;
    return responses[index];
  }
}

NormalizedImage _image(int index, String prefix) => NormalizedImage(
  mimeType: 'image/png',
  data: _base64For(index),
  label: '$prefix $index',
);

List<NormalizedImage> _images(int count, String prefix) =>
    [for (var index = 0; index < count; index++) _image(index, prefix)];

/// Distinct, decodable looking base64 body per index (never real image bytes).
String _base64For(int index) => base64Encode(utf8.encode('image-$index'));

MetaToolCall _toolCall(String id, String name) =>
    MetaToolCall.fromArguments(id: id, name: name, argumentsJson: '{}');

ProviderTurnResult _toolTurn(MetaToolCall call) => _multiToolTurn([call]);

ProviderTurnResult _multiToolTurn(List<MetaToolCall> calls) => ProviderTurnResult(
  content: '',
  toolCalls: calls,
  assistantMessage: VoiceChatMessage(
    role: 'assistant',
    content: '',
    toolCalls: calls,
  ),
);

ProviderTurnResult _assistantTurn(String text) => ProviderTurnResult(
  content: text,
  toolCalls: const [],
  assistantMessage: VoiceChatMessage(role: 'assistant', content: text),
);

const _viewImagesTool = AgentToolSpec(
  name: 'view_images',
  description: 'Read a page of images',
  inputSchema: {'type': 'object'},
  risk: ToolRisk.readOnly,
);

const _noopTool = AgentToolSpec(
  name: 'noop_tool',
  description: 'Does nothing',
  inputSchema: {'type': 'object'},
  risk: ToolRisk.readOnly,
);
