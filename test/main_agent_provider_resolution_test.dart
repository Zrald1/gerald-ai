import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gerald_overlay/agent/agent_tool_loop.dart';
import 'package:gerald_overlay/agent/anthropic_provider_adapter.dart';
import 'package:gerald_overlay/agent/llm_provider_adapter.dart';
import 'package:gerald_overlay/agent/main_agent_provider.dart';
import 'package:gerald_overlay/agent/openai_compatible_provider_adapter.dart';
import 'package:gerald_overlay/agent/tool_approval_coordinator.dart';
import 'package:gerald_overlay/agent/tool_models.dart';
import 'package:gerald_overlay/agent/tool_runtime.dart';
import 'package:gerald_overlay/voice/meta_model_client.dart';
import 'package:gerald_overlay/voice/voice_settings.dart';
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
  },
  risk: ToolRisk.readOnly,
);

http.Response _json(Map<String, Object?> body) => http.Response(
  jsonEncode(body),
  200,
  headers: const {'content-type': 'application/json'},
);

/// Records the adapter kind the factory was asked for (no network at all).
class _RecordingFactory {
  final List<MainProviderKind> kinds = [];
  final List<String> baseUrls = [];

  LlmProviderAdapter call(
    MainProviderKind kind, {
    required String baseUrl,
    required int anthropicMaxTokens,
  }) {
    kinds.add(kind);
    baseUrls.add(baseUrl);
    return _StubAdapter('${kind.name}@$baseUrl');
  }
}

class _StubAdapter implements LlmProviderAdapter {
  _StubAdapter(this.label);

  final String label;
  int calls = 0;
  String? lastApiKey;
  String? lastModel;

  @override
  Future<ProviderTurnResult> completeTurn({
    required String apiKey,
    required String model,
    required String reasoningEffort,
    required List<VoiceChatMessage> messages,
    required List<AgentToolSpec> tools,
  }) async {
    calls += 1;
    lastApiKey = apiKey;
    lastModel = model;
    return ProviderTurnResult(
      content: 'ok from $label',
      toolCalls: const [],
      assistantMessage: VoiceChatMessage(
        role: 'assistant',
        content: 'ok from $label',
      ),
    );
  }
}

void main() {
  group('VoiceSettings main provider', () {
    test('defaults keep Meta and safe per-provider models', () {
      const settings = VoiceSettings();
      expect(settings.mainProvider, 'meta');
      expect(settings.mainProvider, VoiceSettings.defaultMainProvider);
      expect(settings.openAiModel, VoiceSettings.defaultOpenAiModel);
      expect(settings.anthropicModel, VoiceSettings.defaultAnthropicModel);
      expect(
        settings.anthropicMaxTokens,
        VoiceSettings.defaultAnthropicMaxTokens,
      );
      expect(settings.openAiApiKey, '');
      expect(settings.anthropicApiKey, '');
      expect(settings.customProviderBaseUrl, '');
      expect(settings.customProviderModel, '');
      expect(settings.hasOpenAiKey, isFalse);
    });

    test('normalizeMainProvider maps aliases and garbage to Meta', () {
      expect(VoiceSettings.normalizeMainProvider('openai'), 'openai');
      expect(VoiceSettings.normalizeMainProvider(' OpenAI '), 'openai');
      expect(VoiceSettings.normalizeMainProvider('gpt'), 'openai');
      expect(VoiceSettings.normalizeMainProvider('anthropic'), 'anthropic');
      expect(VoiceSettings.normalizeMainProvider('claude'), 'anthropic');
      expect(VoiceSettings.normalizeMainProvider('custom'), 'custom');
      expect(
        VoiceSettings.normalizeMainProvider('openai_compatible'),
        'custom',
      );
      expect(VoiceSettings.normalizeMainProvider('meta'), 'meta');
      expect(VoiceSettings.normalizeMainProvider(null), 'meta');
      expect(VoiceSettings.normalizeMainProvider(''), 'meta');
      expect(VoiceSettings.normalizeMainProvider('nonsense'), 'meta');
    });

    test('anthropic max tokens parse + clamp', () {
      expect(VoiceSettings.parseAnthropicMaxTokens('8192'), 8192);
      expect(VoiceSettings.parseAnthropicMaxTokens(' 4096 '), 4096);
      expect(VoiceSettings.parseAnthropicMaxTokens(null), 4096);
      expect(VoiceSettings.parseAnthropicMaxTokens('lots'), 4096);
      expect(VoiceSettings.parseAnthropicMaxTokens('1'), 256);
      expect(VoiceSettings.parseAnthropicMaxTokens('9999999'), 128000);
    });

    test('copyWith normalizes and preserves the new fields', () {
      const base = VoiceSettings(metaApiKey: 'm');
      final custom = base.copyWith(
        mainProvider: 'Claude',
        anthropicApiKey: 'ant',
        anthropicMaxTokens: 99999999,
        customProviderBaseUrl: 'https://openrouter.ai/api/v1',
        customProviderModel: 'openai/gpt-6.2-sol',
      );
      expect(custom.mainProvider, 'anthropic');
      expect(custom.anthropicApiKey, 'ant');
      expect(custom.anthropicMaxTokens, VoiceSettings.maxAnthropicMaxTokens);
      expect(custom.customProviderBaseUrl, 'https://openrouter.ai/api/v1');
      expect(custom.customProviderModel, 'openai/gpt-6.2-sol');
      expect(custom.metaApiKey, 'm');
      expect(custom.copyWith().mainProvider, 'anthropic');
      expect(base.copyWith(mainProvider: 'garbage').mainProvider, 'meta');
    });

    test('secure store round-trips provider + models under their own keys', () async {
      final raw = <String, String>{};
      FlutterSecureStorageTestShim.install(raw);
      final store = SecureVoiceSettingsStore();

      expect((await store.load()).mainProvider, 'meta');

      await store.save(
        const VoiceSettings(
          mainProvider: 'anthropic',
          anthropicApiKey: 'ant-secret',
          anthropicModel: 'claude-sonnet-5-6',
          anthropicMaxTokens: 2048,
          openAiModel: 'gpt-6.2-sol',
          customProviderBaseUrl: 'https://openrouter.ai/api/v1',
          customProviderModel: 'openai/gpt-6.2-sol',
        ),
      );
      expect(raw['gerald.main.provider'], 'anthropic');
      expect(raw['gerald.anthropic.api_key'], 'ant-secret');
      expect(raw['gerald.anthropic.model'], 'claude-sonnet-5-6');
      expect(raw['gerald.anthropic.max_tokens'], '2048');
      expect(raw['gerald.custom.base_url'], 'https://openrouter.ai/api/v1');
      // Blank secrets are deleted, never stored as empty strings.
      expect(raw.containsKey('gerald.openai.api_key'), isFalse);
      expect(raw.containsKey('gerald.custom.api_key'), isFalse);

      final loaded = await store.load();
      expect(loaded.mainProvider, 'anthropic');
      expect(loaded.anthropicApiKey, 'ant-secret');
      expect(loaded.anthropicMaxTokens, 2048);
      expect(loaded.customProviderBaseUrl, 'https://openrouter.ai/api/v1');
    });

    test('garbage persisted provider/token values fall back to defaults', () async {
      FlutterSecureStorageTestShim.install(<String, String>{
        'gerald.main.provider': 'maybe',
        'gerald.anthropic.max_tokens': 'plenty',
        'gerald.openai.model': '   ',
      });
      final loaded = await SecureVoiceSettingsStore().load();
      expect(loaded.mainProvider, 'meta');
      expect(loaded.anthropicMaxTokens, VoiceSettings.defaultAnthropicMaxTokens);
      expect(loaded.openAiModel, VoiceSettings.defaultOpenAiModel);
    });
  });

  group('resolveMainAgentProvider', () {
    test('each provider id resolves to its adapter, key and model', () {
      final factory = _RecordingFactory();
      final openAi = resolveMainAgentProvider(
        const VoiceSettings(
          mainProvider: 'openai',
          openAiApiKey: 'sk-1',
          openAiModel: 'gpt-6.2-sol',
        ),
        adapterFactory: factory.call,
      );
      expect(openAi.kind, MainProviderKind.openAi);
      expect(openAi.apiKey, 'sk-1');
      expect(openAi.model, 'gpt-6.2-sol');
      expect(openAi.isFallback, isFalse);
      expect(factory.baseUrls.last, openAiBaseUrl);

      final anthropic = resolveMainAgentProvider(
        const VoiceSettings(
          mainProvider: 'anthropic',
          anthropicApiKey: 'ant-1',
          anthropicMaxTokens: 8192,
        ),
        adapterFactory: factory.call,
      );
      expect(anthropic.kind, MainProviderKind.anthropic);
      expect(anthropic.model, VoiceSettings.defaultAnthropicModel);
      expect(factory.baseUrls.last, anthropicBaseUrl);

      final custom = resolveMainAgentProvider(
        const VoiceSettings(
          mainProvider: 'custom',
          customProviderBaseUrl: 'https://openrouter.ai/api/v1',
          customProviderApiKey: 'or-1',
          customProviderModel: 'openai/gpt-6.2-sol',
        ),
        adapterFactory: factory.call,
      );
      expect(custom.kind, MainProviderKind.custom);
      expect(custom.apiKey, 'or-1');
      expect(custom.model, 'openai/gpt-6.2-sol');
      expect(factory.baseUrls.last, 'https://openrouter.ai/api/v1');
    });

    test('blank or incomplete selections fall back to Meta with a reason', () {
      final factory = _RecordingFactory();
      // Default selection.
      final meta = resolveMainAgentProvider(
        const VoiceSettings(metaApiKey: 'meta-key'),
        adapterFactory: factory.call,
      );
      expect(meta.kind, MainProviderKind.meta);
      expect(meta.isFallback, isFalse);
      expect(meta.apiKey, 'meta-key');

      final noOpenAiKey = resolveMainAgentProvider(
        const VoiceSettings(mainProvider: 'openai', metaApiKey: 'meta-key'),
        adapterFactory: factory.call,
      );
      expect(noOpenAiKey.kind, MainProviderKind.meta);
      expect(noOpenAiKey.isFallback, isTrue);
      expect(noOpenAiKey.fallbackReason, contains('OpenAI'));

      final noAnthropicKey = resolveMainAgentProvider(
        const VoiceSettings(mainProvider: 'anthropic'),
        adapterFactory: factory.call,
      );
      expect(noAnthropicKey.kind, MainProviderKind.meta);
      expect(noAnthropicKey.fallbackReason, contains('Anthropic'));

      final noCustomUrl = resolveMainAgentProvider(
        const VoiceSettings(mainProvider: 'custom', customProviderModel: 'm'),
        adapterFactory: factory.call,
      );
      expect(noCustomUrl.kind, MainProviderKind.meta);
      expect(noCustomUrl.fallbackReason, contains('base URL'));

      final noCustomModel = resolveMainAgentProvider(
        const VoiceSettings(
          mainProvider: 'custom',
          customProviderBaseUrl: 'http://localhost:1234/v1',
        ),
        adapterFactory: factory.call,
      );
      expect(noCustomModel.kind, MainProviderKind.meta);
      expect(noCustomModel.fallbackReason, contains('model'));
    });

    test('toString never contains the API key', () {
      final resolved = resolveMainAgentProvider(
        const VoiceSettings(
          mainProvider: 'openai',
          openAiApiKey: 'sk-very-secret',
        ),
        adapterFactory: _RecordingFactory().call,
      );
      expect(resolved.toString().contains('sk-very-secret'), isFalse);
    });
  });

  group('MainAgentProviderRouter', () {
    test('resolves at turn start, caches adapters, logs a fallback once', () async {
      var settings = const VoiceSettings(
        mainProvider: 'openai',
        openAiApiKey: 'sk-1',
      );
      final logs = <String>[];
      final router = MainAgentProviderRouter(
        settings: () => settings,
        adapterFactory: _RecordingFactory().call,
        log: logs.add,
      );
      final first = await router.completeTurn(
        apiKey: 'ignored',
        model: 'ignored',
        reasoningEffort: 'minimal',
        messages: const [VoiceChatMessage(role: 'user', content: 'hi')],
        tools: const [_readTool],
      );
      expect(first.content, contains('openAi'));
      expect(logs, isEmpty);

      // Switching provider mid-session takes effect on the NEXT turn.
      settings = const VoiceSettings(mainProvider: 'anthropic');
      final second = await router.completeTurn(
        apiKey: 'ignored',
        model: 'ignored',
        reasoningEffort: 'minimal',
        messages: const [VoiceChatMessage(role: 'user', content: 'hi')],
        tools: const [_readTool],
      );
      // No Anthropic key: falls back to Meta and logs once.
      expect(second.content, contains('meta'));
      expect(logs, hasLength(1));
      expect(logs.single, contains('fallback'));
      expect(logs.single, isNot(contains('sk-1')));

      await router.completeTurn(
        apiKey: 'ignored',
        model: 'ignored',
        reasoningEffort: 'minimal',
        messages: const [VoiceChatMessage(role: 'user', content: 'hi')],
        tools: const [_readTool],
      );
      expect(logs, hasLength(1));
    });
  });

  group('multi-turn tool loop simulation per provider', () {
    test('OpenAI-compatible: tool call parsed from string args, replay as tool role', () async {
      final requests = <Map<String, Object?>>[];
      var turn = 0;
      final client = MockClient((request) async {
        requests.add(jsonDecode(request.body) as Map<String, Object?>);
        turn += 1;
        if (turn == 1) {
          return _json({
            'choices': [
              {
                'message': {
                  'role': 'assistant',
                  'content': null,
                  'tool_calls': [
                    {
                      'id': 'call_1',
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
        }
        return _json({
          'choices': [
            {
              'message': {'role': 'assistant', 'content': 'The file says hello.'},
              'finish_reason': 'stop',
            },
          ],
        });
      });
      final adapter = OpenAiCompatibleProviderAdapter(
        baseUrl: 'https://api.openai.com/v1',
        httpClient: client,
      );
      final runtime = _FakeRuntime();
      final loop = AgentToolLoop(
        runtime: runtime,
        provider: adapter,
        approvalCoordinator: ToolApprovalCoordinator(),
      );
      final result = await loop.run(
        apiKey: 'sk-test',
        model: 'gpt-6.2-sol',
        reasoningEffort: 'minimal',
        messages: const [
          VoiceChatMessage(role: 'system', content: 'you are gerald'),
          VoiceChatMessage(role: 'user', content: 'read a.txt'),
        ],
      );
      expect(result.text, 'The file says hello.');
      expect(result.toolRounds, 1);
      expect(runtime.calls.single.name, 'fs_read_file');
      expect(runtime.calls.single.arguments, {'path': 'C:/a.txt'});
      // Second request replays: system, user, assistant(tool_calls), tool.
      final replay = requests[1]['messages']! as List;
      expect((replay[0] as Map)['role'], 'system');
      expect((replay.last as Map)['role'], 'tool');
      expect((replay.last as Map)['tool_call_id'], 'call_1');
    });

    test('Anthropic: system hoisted, tool_result as user block, alternation kept', () async {
      final requests = <Map<String, Object?>>[];
      var turn = 0;
      final client = MockClient((request) async {
        requests.add(jsonDecode(request.body) as Map<String, Object?>);
        turn += 1;
        if (turn == 1) {
          return _json({
            'content': [
              {
                'type': 'tool_use',
                'id': 'toolu_9',
                'name': 'fs_read_file',
                'input': {'path': 'C:/a.txt'},
              },
            ],
            'stop_reason': 'tool_use',
          });
        }
        return _json({
          'content': [
            {'type': 'text', 'text': 'The file says hello.'},
          ],
          'stop_reason': 'end_turn',
        });
      });
      final adapter = AnthropicProviderAdapter(
        baseUrl: 'https://api.anthropic.com',
        maxTokens: 4096,
        httpClient: client,
      );
      final runtime = _FakeRuntime();
      final loop = AgentToolLoop(
        runtime: runtime,
        provider: adapter,
        approvalCoordinator: ToolApprovalCoordinator(),
      );
      final result = await loop.run(
        apiKey: 'sk-ant-test',
        model: 'claude-sonnet-5-6',
        reasoningEffort: '',
        messages: const [
          VoiceChatMessage(role: 'system', content: 'you are gerald'),
          VoiceChatMessage(role: 'user', content: 'read a.txt'),
        ],
      );
      expect(result.text, 'The file says hello.');
      expect(runtime.calls.single.arguments, {'path': 'C:/a.txt'});
      // Every request keeps the system prompt in the top-level param.
      for (final body in requests) {
        expect(body['system'], 'you are gerald');
        expect(body['max_tokens'], 4096);
        for (final message in body['messages']! as List) {
          expect((message as Map)['role'], isNot('system'));
          expect((message as Map)['role'], isNot('tool'));
        }
      }
      // The replay alternates user/assistant/user and ends on a tool_result.
      final replay = requests[1]['messages']! as List;
      expect(replay, hasLength(3));
      expect((replay[0] as Map)['role'], 'user');
      expect((replay[1] as Map)['role'], 'assistant');
      expect((replay[2] as Map)['role'], 'user');
      final blocks = (replay[2] as Map)['content']! as List;
      expect((blocks.single as Map)['type'], 'tool_result');
      expect((blocks.single as Map)['tool_use_id'], 'toolu_9');
    });
  });
}

class _FakeRuntime implements AgentToolRuntime {
  final List<AgentToolCall> calls = [];

  @override
  Future<List<AgentToolSpec>> listTools() async => const [_readTool];

  @override
  Future<AgentToolResult> callTool(AgentToolCall call) async {
    calls.add(call);
    return AgentToolResult(
      callId: call.id,
      content: 'file contents: hello',
      isError: false,
    );
  }

  @override
  Future<void> dispose() async {}
}

/// Installs the plugin's in-memory mock so no real secure storage is touched.
/// Mirrors the existing `voice_settings_test.dart` pattern.
abstract final class FlutterSecureStorageTestShim {
  static void install(Map<String, String> raw) {
    FlutterSecureStorage.setMockInitialValues(raw);
  }
}
