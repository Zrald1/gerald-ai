import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:gerald_overlay/agent/anthropic_provider_adapter.dart';
import 'package:gerald_overlay/agent/llm_provider_adapter.dart';
import 'package:gerald_overlay/agent/openai_compatible_provider_adapter.dart';
import 'package:gerald_overlay/agent/tool_models.dart';
import 'package:gerald_overlay/voice/meta_model_client.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

const _readTool = AgentToolSpec(
  name: 'fs_read_file',
  description: 'Read a file',
  inputSchema: {
    'type': 'object',
    'properties': {
      'path': {'type': 'string'},
    },
    'required': ['path'],
  },
  risk: ToolRisk.readOnly,
);

http.Response _json(Map<String, Object?> body, {int status = 200}) =>
    http.Response(
      jsonEncode(body),
      status,
      headers: const {'content-type': 'application/json'},
    );

void main() {
  group('OpenAiCompatibleProviderAdapter', () {
    test('posts to {baseUrl}/chat/completions with Bearer auth', () async {
      late http.Request seen;
      final adapter = OpenAiCompatibleProviderAdapter(
        baseUrl: 'https://api.openai.com/v1///',
        httpClient: MockClient((request) async {
          seen = request;
          return _json({
            'choices': [
              {
                'message': {'role': 'assistant', 'content': 'Hi there.'},
                'finish_reason': 'stop',
              },
            ],
          });
        }),
      );
      // Trailing slashes are normalized so no `//chat/completions` is built.
      expect(adapter.baseUrl, 'https://api.openai.com/v1');
      final result = await adapter.completeTurn(
        apiKey: 'sk-test-key',
        model: 'gpt-6.2-sol',
        reasoningEffort: 'minimal',
        messages: const [
          VoiceChatMessage(role: 'system', content: 'be terse'),
          VoiceChatMessage(role: 'user', content: 'hello'),
        ],
        tools: const [_readTool],
      );
      expect(
        seen.url.toString(),
        'https://api.openai.com/v1/chat/completions',
      );
      expect(seen.headers['Authorization'], 'Bearer sk-test-key');
      expect(seen.headers['Content-Type'], contains('application/json'));
      expect(result.content, 'Hi there.');
      expect(result.toolCalls, isEmpty);
    });

    test('sends system prompt as a message, tools as function.parameters', () async {
      late Map<String, Object?> body;
      final adapter = OpenAiCompatibleProviderAdapter(
        baseUrl: 'https://api.openai.com/v1',
        httpClient: MockClient((request) async {
          body = jsonDecode(request.body) as Map<String, Object?>;
          return _json({
            'choices': [
              {
                'message': {'role': 'assistant', 'content': 'ok'},
              },
            ],
          });
        }),
      );
      await adapter.completeTurn(
        apiKey: 'k',
        model: 'gpt-6.2-sol',
        reasoningEffort: 'minimal',
        messages: const [
          VoiceChatMessage(role: 'system', content: 'system prompt'),
          VoiceChatMessage(role: 'user', content: 'hi'),
        ],
        tools: const [_readTool],
      );
      expect(body['model'], 'gpt-6.2-sol');
      final messages = body['messages']! as List;
      expect((messages.first as Map)['role'], 'system');
      expect((messages.first as Map)['content'], 'system prompt');
      final tools = body['tools']! as List;
      final function = (tools.single as Map)['function']! as Map;
      expect(function['name'], 'fs_read_file');
      expect((function['parameters']! as Map)['required'], ['path']);
      expect(body['tool_choice'], 'auto');
      // reasoning_effort is opt-in: unknown compatible servers reject it.
      expect(body.containsKey('reasoning_effort'), isFalse);
    });

    test('parses tool_calls with JSON-STRING arguments', () async {
      final adapter = OpenAiCompatibleProviderAdapter(
        baseUrl: 'https://api.openai.com/v1',
        httpClient: MockClient((request) async {
          return _json({
            'choices': [
              {
                'message': {
                  'role': 'assistant',
                  'content': null,
                  'tool_calls': [
                    {
                      'id': 'call_abc',
                      'type': 'function',
                      'function': {
                        'name': 'fs_read_file',
                        'arguments': '{"path":"C:/a.txt"}',
                      },
                    },
                  ],
                },
                'finish_reason': 'tool_calls',
              },
            ],
          });
        }),
      );
      final result = await adapter.completeTurn(
        apiKey: 'k',
        model: 'gpt-6.2-sol',
        reasoningEffort: 'minimal',
        messages: const [VoiceChatMessage(role: 'user', content: 'read it')],
        tools: const [_readTool],
      );
      expect(result.toolCalls, hasLength(1));
      final call = result.toolCalls.single;
      expect(call.id, 'call_abc');
      expect(call.name, 'fs_read_file');
      expect(call.arguments, {'path': 'C:/a.txt'});
      expect(call.hasValidArguments, isTrue);
      expect(result.assistantMessage.role, 'assistant');
      expect(result.assistantMessage.toolCalls.single.id, 'call_abc');
    });

    test('malformed argument JSON becomes a parseError, not a throw', () async {
      final adapter = OpenAiCompatibleProviderAdapter(
        baseUrl: 'https://api.openai.com/v1',
        httpClient: MockClient((request) async {
          return _json({
            'choices': [
              {
                'message': {
                  'role': 'assistant',
                  'tool_calls': [
                    {
                      'id': 'call_bad',
                      'function': {'name': 'fs_read_file', 'arguments': '{'},
                    },
                  ],
                },
              },
            ],
          });
        }),
      );
      final result = await adapter.completeTurn(
        apiKey: 'k',
        model: 'm',
        reasoningEffort: 'minimal',
        messages: const [VoiceChatMessage(role: 'user', content: 'x')],
        tools: const [_readTool],
      );
      expect(result.toolCalls.single.hasValidArguments, isFalse);
      expect(result.toolCalls.single.parseError, isNotNull);
    });

    test('replays tool results as role:"tool" with tool_call_id', () async {
      late Map<String, Object?> body;
      final adapter = OpenAiCompatibleProviderAdapter(
        baseUrl: 'https://api.openai.com/v1',
        httpClient: MockClient((request) async {
          body = jsonDecode(request.body) as Map<String, Object?>;
          return _json({
            'choices': [
              {
                'message': {'role': 'assistant', 'content': 'done'},
              },
            ],
          });
        }),
      );
      final call = MetaToolCall.fromArguments(
        id: 'call_1',
        name: 'fs_read_file',
        argumentsJson: '{"path":"C:/a.txt"}',
      );
      await adapter.completeTurn(
        apiKey: 'k',
        model: 'm',
        reasoningEffort: 'minimal',
        messages: [
          const VoiceChatMessage(role: 'user', content: 'read a.txt'),
          VoiceChatMessage(role: 'assistant', content: '', toolCalls: [call]),
          const VoiceChatMessage(
            role: 'tool',
            content: 'file body',
            toolCallId: 'call_1',
            name: 'fs_read_file',
          ),
        ],
        tools: const [_readTool],
      );
      final messages = body['messages']! as List;
      final assistant = messages[1] as Map;
      expect((assistant['tool_calls']! as List).single, isA<Map>());
      final toolMessage = messages[2] as Map;
      expect(toolMessage['role'], 'tool');
      expect(toolMessage['tool_call_id'], 'call_1');
      expect(toolMessage['content'], 'file body');
    });

    test('http failures raise ProviderTurnException with retry semantics', () async {
      final adapter = OpenAiCompatibleProviderAdapter(
        baseUrl: 'https://api.openai.com/v1',
        httpClient: MockClient(
          (request) async => http.Response('rate limited', 429),
        ),
      );
      await expectLater(
        adapter.completeTurn(
          apiKey: 'k',
          model: 'm',
          reasoningEffort: 'minimal',
          messages: const [VoiceChatMessage(role: 'user', content: 'x')],
          tools: const [],
        ),
        throwsA(
          isA<ProviderTurnException>()
              .having((e) => e.statusCode, 'statusCode', 429)
              .having((e) => e.retryable, 'retryable', isTrue),
        ),
      );
    });

    test('reasoning_effort is sent only when the endpoint accepts it', () {
      final adapter = OpenAiCompatibleProviderAdapter(
        baseUrl: 'https://api.openai.com/v1',
        sendReasoningEffort: true,
        maxCompletionTokens: 2048,
      );
      final body = adapter.buildRequestBody(
        model: 'm',
        reasoningEffort: ' low ',
        messages: const [VoiceChatMessage(role: 'user', content: 'x')],
        tools: const [],
      );
      expect(body['reasoning_effort'], 'low');
      expect(body['max_completion_tokens'], 2048);
      expect(body.containsKey('tools'), isFalse);
      expect(body.containsKey('tool_choice'), isFalse);
    });
  });

  group('AnthropicProviderAdapter', () {
    test('posts to /v1/messages with x-api-key + anthropic-version', () async {
      late http.Request seen;
      late Map<String, Object?> body;
      final adapter = AnthropicProviderAdapter(
        baseUrl: 'https://api.anthropic.com/',
        httpClient: MockClient((request) async {
          seen = request;
          body = jsonDecode(request.body) as Map<String, Object?>;
          return _json({
            'content': [
              {'type': 'text', 'text': 'Hello.'},
            ],
            'stop_reason': 'end_turn',
          });
        }),
      );
      expect(adapter.messagesUri.toString(), 'https://api.anthropic.com/v1/messages');
      final result = await adapter.completeTurn(
        apiKey: 'sk-ant-key',
        model: 'claude-sonnet-5-6',
        reasoningEffort: 'minimal',
        messages: const [
          VoiceChatMessage(role: 'system', content: 'be terse'),
          VoiceChatMessage(role: 'user', content: 'hello'),
        ],
        tools: const [_readTool],
      );
      expect(seen.url.toString(), 'https://api.anthropic.com/v1/messages');
      expect(seen.headers['x-api-key'], 'sk-ant-key');
      expect(seen.headers['anthropic-version'], '2023-06-01');
      expect(seen.headers.containsKey('Authorization'), isFalse);
      // Required field, always present and positive.
      expect(body['max_tokens'], AnthropicProviderAdapter.defaultMaxTokens);
      expect(body['system'], 'be terse');
      // The system prompt is NOT a message in this wire format.
      final messages = body['messages']! as List;
      expect(messages, hasLength(1));
      expect((messages.single as Map)['role'], 'user');
      expect(result.content, 'Hello.');
    });

    test('a base URL already ending in /v1 is not doubled', () {
      final adapter = AnthropicProviderAdapter(
        baseUrl: 'https://api.anthropic.com/v1',
      );
      expect(adapter.messagesUri.toString(), 'https://api.anthropic.com/v1/messages');
    });

    test('tools are sent with input_schema, not function.parameters', () {
      final adapter = AnthropicProviderAdapter(baseUrl: 'https://api.anthropic.com');
      final body = adapter.buildRequestBody(
        model: 'claude-sonnet-5-6',
        messages: const [VoiceChatMessage(role: 'user', content: 'x')],
        tools: const [_readTool],
      );
      final tool = (body['tools']! as List).single as Map;
      expect(tool['name'], 'fs_read_file');
      expect(tool['input_schema'], _readTool.inputSchema);
      expect(tool.containsKey('function'), isFalse);
      expect(body['tool_choice'], {'type': 'auto'});
    });

    test('parses tool_use blocks whose input is already an object', () async {
      final adapter = AnthropicProviderAdapter(
        baseUrl: 'https://api.anthropic.com',
        httpClient: MockClient(
          (request) async => _json({
            'content': [
              {'type': 'text', 'text': 'Let me look.'},
              {
                'type': 'tool_use',
                'id': 'toolu_1',
                'name': 'fs_read_file',
                'input': {'path': 'C:/a.txt'},
              },
            ],
            'stop_reason': 'tool_use',
          }),
        ),
      );
      final result = await adapter.completeTurn(
        apiKey: 'k',
        model: 'claude-sonnet-5-6',
        reasoningEffort: '',
        messages: const [VoiceChatMessage(role: 'user', content: 'read')],
        tools: const [_readTool],
      );
      expect(result.content, 'Let me look.');
      final call = result.toolCalls.single;
      expect(call.id, 'toolu_1');
      expect(call.name, 'fs_read_file');
      // Object input is NOT double-parsed: the neutral argument map decodes.
      expect(call.arguments, {'path': 'C:/a.txt'});
      expect(call.hasValidArguments, isTrue);
      expect(result.assistantMessage.toolCalls.single.id, 'toolu_1');
    });

    test('replays tool results as user tool_result blocks and keeps alternation', () {
      final adapter = AnthropicProviderAdapter(baseUrl: 'https://api.anthropic.com');
      final call = MetaToolCall.fromArguments(
        id: 'toolu_1',
        name: 'fs_read_file',
        argumentsJson: '{"path":"C:/a.txt"}',
      );
      final body = adapter.buildRequestBody(
        model: 'claude-sonnet-5-6',
        messages: [
          const VoiceChatMessage(role: 'system', content: 'sys'),
          const VoiceChatMessage(role: 'user', content: 'read a.txt'),
          VoiceChatMessage(role: 'assistant', content: '', toolCalls: [call]),
          const VoiceChatMessage(
            role: 'tool',
            content: 'file body',
            toolCallId: 'toolu_1',
            name: 'fs_read_file',
          ),
        ],
        tools: const [_readTool],
      );
      expect(body['system'], 'sys');
      final messages = body['messages']! as List;
      expect(messages, hasLength(3));
      expect((messages[0] as Map)['role'], 'user');
      expect((messages[1] as Map)['role'], 'assistant');
      // The assistant turn carries the tool_use block with an OBJECT input.
      final assistantBlocks = (messages[1] as Map)['content']! as List;
      final toolUse = assistantBlocks
          .cast<Map>()
          .firstWhere((b) => b['type'] == 'tool_use');
      expect(toolUse['id'], 'toolu_1');
      expect(toolUse['input'], {'path': 'C:/a.txt'});
      // The tool result is a USER message with a tool_result block.
      final userMessage = messages[2] as Map;
      expect(userMessage['role'], 'user');
      final resultBlock = (userMessage['content']! as List).single as Map;
      expect(resultBlock['type'], 'tool_result');
      expect(resultBlock['tool_use_id'], 'toolu_1');
      expect(resultBlock['content'], 'file body');
      // No 'tool' role error message ever reaches the wire.
      for (final message in messages) {
        expect((message as Map)['role'], isNot('tool'));
      }
    });

    test('consecutive same-role turns are merged and parallel results grouped', () {
      final adapter = AnthropicProviderAdapter(baseUrl: 'https://api.anthropic.com');
      final body = adapter.buildRequestBody(
        model: 'claude-sonnet-5-6',
        messages: [
          const VoiceChatMessage(role: 'user', content: 'first'),
          const VoiceChatMessage(role: 'user', content: 'second'),
          VoiceChatMessage(
            role: 'assistant',
            content: '',
            toolCalls: [
              MetaToolCall.fromArguments(
                id: 'a',
                name: 'fs_read_file',
                argumentsJson: '{"path":"1"}',
              ),
              MetaToolCall.fromArguments(
                id: 'b',
                name: 'fs_read_file',
                argumentsJson: '{"path":"2"}',
              ),
            ],
          ),
          const VoiceChatMessage(role: 'tool', content: 'r1', toolCallId: 'a'),
          const VoiceChatMessage(role: 'tool', content: 'r2', toolCallId: 'b'),
        ],
        tools: const [_readTool],
      );
      final messages = body['messages']! as List;
      expect(messages, hasLength(3));
      // Merged user turn keeps both texts.
      expect(((messages[0] as Map)['content']! as List), hasLength(2));
      // Both assistant tool_use blocks live in one assistant turn.
      expect(((messages[1] as Map)['content']! as List), hasLength(2));
      // Both tool results share ONE user message, in order.
      final results = (messages[2] as Map)['content']! as List;
      expect(results, hasLength(2));
      expect((results[0] as Map)['tool_use_id'], 'a');
      expect((results[1] as Map)['tool_use_id'], 'b');
    });

    test('translateMessages hoists multiple system messages into one block', () {
      final translated = AnthropicProviderAdapter.translateMessages(const [
        VoiceChatMessage(role: 'system', content: 'one'),
        VoiceChatMessage(role: 'system', content: 'two'),
        VoiceChatMessage(role: 'user', content: 'hi'),
      ]);
      expect(translated.system, 'one\n\ntwo');
      expect(translated.messages, hasLength(1));
    });

    test('data-URL image parts become base64 image blocks', () {
      final translated = AnthropicProviderAdapter.translateMessages(const [
        VoiceChatMessage(
          role: 'user',
          content: 'see image',
          contentParts: [
            {'type': 'text', 'text': 'see image'},
            {
              'type': 'image_url',
              'image_url': {'url': 'data:image/png;base64,AAAA'},
            },
          ],
        ),
      ]);
      final blocks = translated.messages.single['content']! as List;
      expect(blocks, hasLength(2));
      expect((blocks.first as Map)['type'], 'text');
      final image = blocks.last as Map;
      expect(image['type'], 'image');
      expect(image['source'], {
        'type': 'base64',
        'media_type': 'image/png',
        'data': 'AAAA',
      });
    });

    test('tool_choice maps OpenAI wording onto Anthropic objects', () {
      expect(AnthropicProviderAdapter.encodeToolChoice('auto'), {'type': 'auto'});
      expect(AnthropicProviderAdapter.encodeToolChoice('required'), {'type': 'any'});
      expect(AnthropicProviderAdapter.encodeToolChoice(null), {'type': 'auto'});
    });

    test('empty content and no tool calls is an honest error', () async {
      final adapter = AnthropicProviderAdapter(
        baseUrl: 'https://api.anthropic.com',
        maxTokens: 1024,
        httpClient: MockClient(
          (request) async => _json({'content': <Object?>[]}),
        ),
      );
      await expectLater(
        adapter.completeTurn(
          apiKey: 'k',
          model: 'claude-sonnet-5-6',
          reasoningEffort: '',
          messages: const [VoiceChatMessage(role: 'user', content: 'x')],
          tools: const [],
        ),
        throwsA(isA<ProviderTurnException>()),
      );
    });

    test('error bodies never echo the key from the request header', () async {
      final adapter = AnthropicProviderAdapter(
        baseUrl: 'https://api.anthropic.com',
        httpClient: MockClient(
          (request) async => http.Response('{"error":"invalid x-api-key"}', 401),
        ),
      );
      ProviderTurnException? caught;
      try {
        await adapter.completeTurn(
          apiKey: 'sk-ant-secret-value',
          model: 'claude-sonnet-5-6',
          reasoningEffort: '',
          messages: const [VoiceChatMessage(role: 'user', content: 'x')],
          tools: const [],
        );
      } on ProviderTurnException catch (error) {
        caught = error;
      }
      expect(caught, isNotNull);
      expect(caught!.message.contains('sk-ant-secret-value'), isFalse);
      expect(caught.statusCode, 401);
      expect(caught.retryable, isFalse);
    });
  });
}
