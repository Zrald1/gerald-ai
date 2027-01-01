import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:gerald_overlay/agent/tool_approval_coordinator.dart';
import 'package:gerald_overlay/agent/tool_models.dart';
import 'package:gerald_overlay/voice/assemblyai_stt_client.dart';
import 'package:gerald_overlay/voice/assemblyai_tts_client.dart';
import 'package:gerald_overlay/voice/audio_playback_service.dart';
import 'package:gerald_overlay/voice/meta_model_client.dart';
import 'package:gerald_overlay/voice/microphone_capture_service.dart';
import 'package:gerald_overlay/voice/pcm_chunker.dart';
import 'package:gerald_overlay/voice/stt_client.dart';
import 'package:gerald_overlay/voice/voice_conversation_controller.dart';
import 'package:gerald_overlay/voice/voice_settings.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:record/record.dart' show InputDevice;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Gerald system prompt browser guidance', () {
    test('tells the model browser tools drive the current browser', () {
      const prompt = kGeraldBaseSystemPrompt;
      expect(prompt, contains('current, default browser'));
      expect(prompt, contains('installed Gerald extension'));
      expect(prompt, contains('does not create a separate browser profile'));
      expect(prompt, contains('waits briefly'));
      expect(prompt, contains('seconds'));
      expect(prompt, contains('current_browser_not_paired'));
      expect(prompt, contains('one-time manual extension install'));
      expect(prompt, contains('auto_pair.reason'));
      expect(prompt, contains('browser_status'));
      expect(prompt, contains('browser_pair'));
      expect(prompt, contains('default search provider'));
      expect(prompt.toLowerCase(), contains('never ask the user'));
      // The one-time setup helper is described instead of dead-ending.
      expect(prompt, contains('Browser Setup helper'));
      expect(prompt, contains('opens automatically'));
      expect(prompt, contains('chrome://extensions'));
      expect(prompt, contains('copies the extension folder path'));
      expect(prompt, contains('opens the token file'));
      expect(prompt, contains('does not allow silent extension installation'));
      expect(prompt, contains('Load unpacked'));
      expect(prompt, contains('Save and connect once'));
      expect(prompt, contains('browser_setup'));
      expect(prompt, contains('never reveal or read the token'));
      // Gerald never claims to always start its own managed profile.
      expect(prompt.contains('Gerald\'s managed browser profile'), isFalse);
      expect(prompt.contains('automatically starts and pairs'), isFalse);
      // The old dead end that told the model to stop on connected:false is gone.
      expect(prompt.contains('say so and stop'), isFalse);
      // No pairing secret is ever described or requested.
      final lower = prompt.toLowerCase();
      expect(lower.contains('connected:false'), isFalse);
      expect(
        RegExp(r'[A-Za-z0-9_\-]{32,}').hasMatch(prompt),
        isFalse,
      );
    });
  });

  group('Gerald system prompt self-extension directive', () {
    test('tells the model to write a script instead of declining', () {
      const prompt = kGeraldBaseSystemPrompt;
      // The tool list is a starting point, never a limit.
      expect(prompt, contains('Self-extension'));
      expect(prompt, contains('never a limit'));
      expect(prompt, contains('write the tool yourself'));
      // The concrete mechanism: a Python script, run, verified, iterated.
      expect(prompt, contains('Python script'));
      expect(prompt, contains('tools/user_generated/'));
      expect(prompt, contains('README'));
      expect(prompt, contains('composing a script'));
      // Honesty: never fabricate an execution result.
      expect(prompt, contains('never report an execution result you did not observe'));
    });

    test('the directive is also in the built prompt with a digest', () {
      final built = buildGeraldSystemPrompt(contextDigest: 'a prior note');
      expect(built, contains('Self-extension'));
      expect(built, contains('tools/user_generated/'));
      // And the untrusted-context framing is untouched.
      expect(built, contains('GERALD_CONTEXT'));
    });
  });

  group('VoiceSettings', () {
    test('uses Muse Ember 1.1 as the default Meta model', () {
      const settings = VoiceSettings();
      expect(settings.metaModel, 'muse-ember-1.1');
      expect(settings.assemblyVoiceId, 'aai-montgomery');
      expect(settings.reasoningEffort, 'minimal');
      expect(settings.isConfigured, isFalse);
    });

    test('is configured only when both API keys are present', () {
      const incomplete = VoiceSettings(assemblyAiApiKey: 'assembly');
      const complete = VoiceSettings(
        assemblyAiApiKey: 'assembly',
        metaApiKey: 'meta',
      );
      expect(incomplete.isConfigured, isFalse);
      expect(complete.isConfigured, isTrue);
    });
  });

  group('VoiceConversationController always-allow propagation', () {
    VoiceConversationController controllerWith(
      MemoryVoiceSettingsStore store,
      ToolApprovalCoordinator coordinator,
    ) {
      return VoiceConversationController(
        settingsStore: store,
        approvalCoordinator: coordinator,
        sttClient: _FakeSttClient(),
        metaClient: _FakeMetaClient(),
        ttsClient: _FakeTtsClient(),
        microphone: _FakeMicrophone(),
        playback: _FakePlayback(),
      );
    }

    ToolApprovalRequest highRiskRequest() {
      return ToolApprovalRequest.forCall(
        call: AgentToolCall(
          id: 'call_shell',
          name: 'shell_run_command',
          argumentsJson: '{}',
          arguments: const <String, Object?>{},
        ),
      );
    }

    test('initialize pushes the persisted setting to the coordinator', () async {
      final coordinator = ToolApprovalCoordinator();
      addTearDown(coordinator.dispose);
      final controller = controllerWith(
        MemoryVoiceSettingsStore(const VoiceSettings(alwaysAllowTools: true)),
        coordinator,
      );
      expect(coordinator.alwaysAllow, isFalse);

      await controller.initialize();

      expect(coordinator.alwaysAllow, isTrue);
      expect(await coordinator.requestApproval(highRiskRequest()), isTrue);
      expect(coordinator.activeRequest, isNull);
    });

    test('updateSettings applies the toggle immediately', () async {
      final coordinator = ToolApprovalCoordinator();
      addTearDown(coordinator.dispose);
      final store = MemoryVoiceSettingsStore(
        const VoiceSettings(assemblyAiApiKey: 'a', metaApiKey: 'm'),
      );
      final controller = controllerWith(store, coordinator);
      await controller.initialize();
      expect(coordinator.alwaysAllow, isFalse);

      await controller.updateSettings(
        controller.settings.copyWith(alwaysAllowTools: true),
      );
      expect(coordinator.alwaysAllow, isTrue);
      expect(store.settings.alwaysAllowTools, isTrue);

      await controller.updateSettings(
        controller.settings.copyWith(alwaysAllowTools: false),
      );
      expect(coordinator.alwaysAllow, isFalse);
      // Prompting is back: the request stays on the card until answered.
      final pending = coordinator.requestApproval(highRiskRequest());
      expect(coordinator.activeRequest, isNotNull);
      coordinator.deny();
      expect(await pending, isFalse);
    });
  });

  group('PcmChunker', () {
    test('reassembles arbitrary input into fixed 50 ms frames', () {
      final chunker = PcmChunker();
      final first = chunker.add(Uint8List(1000));
      expect(first, isEmpty);

      final second = chunker.add(Uint8List(700));
      expect(second, hasLength(1));
      expect(second.single, hasLength(1600));

      final tail = chunker.flush();
      expect(tail, isNotNull);
      expect(tail, hasLength(100));
    });

    test('splits large input into multiple frames in order', () {
      final chunker = PcmChunker();
      final input = Uint8List.fromList(
        List<int>.generate(4000, (index) => index % 251),
      );
      final frames = chunker.add(input);
      expect(frames, hasLength(2));
      expect(frames[0], hasLength(1600));
      expect(frames[1], hasLength(1600));
      expect(frames[0].first, input.first);
      expect(frames[1].first, input[1600]);
      expect(chunker.flush(), hasLength(800));
    });
  });

  group('AssemblyAI STT parser', () {
    test('parses a final Turn transcript', () {
      final event = AssemblyAiSttClient.parseMessage(
        jsonEncode({
          'type': 'Turn',
          'turn_is_formatted': true,
          'end_of_turn': true,
          'transcript': 'Hello Gerald.',
        }),
      );
      expect(event, isNotNull);
      expect(event!.isTurn, isTrue);
      expect(event.endOfTurn, isTrue);
      expect(event.transcript, 'Hello Gerald.');
    });

    test('parses errors and ignores malformed messages', () {
      final error = AssemblyAiSttClient.parseMessage(
        jsonEncode({'type': 'Error', 'error': 'bad audio'}),
      );
      expect(error!.isError, isTrue);
      expect(error.error, 'bad audio');
      expect(AssemblyAiSttClient.parseMessage('not json'), isNull);
      expect(AssemblyAiSttClient.parseMessage(42), isNull);
    });
  });

  group('AssemblyAiTtsClient request body matrix', () {
    Future<Map<String, dynamic>> bodyFor({
      String? voiceId,
      String? language,
    }) async {
      Map<String, dynamic>? seen;
      final mock = MockClient((request) async {
        seen = jsonDecode(request.body) as Map<String, dynamic>;
        return http.Response.bytes(Uint8List(64), 200);
      });
      final client = AssemblyAiTtsClient(httpClient: mock);
      await client.synthesizeWav(
        apiKey: 'test-key',
        text: '  Hello.  ',
        voiceId: voiceId,
        language: language,
      );
      return seen!;
    }

    test('manual/fixed path sends voice_id and no language', () async {
      final body = await bodyFor(voiceId: 'aai-montgomery');
      expect(body['text'], 'Hello.');
      expect(body['voice_id'], 'aai-montgomery');
      expect(body.containsKey('language'), isFalse);
      expect(body['container'], 'wav');
      expect(body['stream'], false);
      // Byte-for-byte compatible key set with the pre-auto-mode contract.
      expect(body.keys.toSet(), {'text', 'voice_id', 'container', 'stream'});
    });

    test('auto non-English path sends language and omits voice_id', () async {
      final body = await bodyFor(language: 'Japanese');
      expect(body['language'], 'Japanese');
      expect(body.containsKey('voice_id'), isFalse);
      expect(body.keys.toSet(), {'text', 'language', 'container', 'stream'});
    });

    test('blank values are left out of the body', () async {
      final body = await bodyFor(voiceId: '  ', language: '');
      expect(body.containsKey('voice_id'), isFalse);
      expect(body.containsKey('language'), isFalse);
    });

    test('explicit empty language keeps the plain voice body', () async {
      final body = await bodyFor(voiceId: 'custom', language: null);
      expect(body['voice_id'], 'custom');
      expect(body.containsKey('language'), isFalse);
    });
  });

  group('VoiceConversationController TTS voice resolution', () {
    Future<_ResolvedTtsResult> runReply(
      String reply, {
      String voiceMode = VoiceSettings.defaultAssemblyVoiceMode,
    }) async {
      final tts = _FakeTtsClient();
      final stt = _FakeSttClient();
      final meta = _FakeMetaClient(reply: reply);
      final controller = VoiceConversationController(
        settingsStore: MemoryVoiceSettingsStore(
          VoiceSettings(
            assemblyAiApiKey: 'a',
            metaApiKey: 'm',
            assemblyVoiceId: 'aai-montgomery',
            assemblyVoiceMode: voiceMode,
          ),
        ),
        sttClient: stt,
        metaClient: meta,
        ttsClient: tts,
        microphone: _FakeMicrophone(),
        playback: _FakePlayback(),
      );
      await controller.startListening();
      stt.emit('Tell me something.');
      final send = controller.stopListeningAndSend();
      await Future<void>.delayed(const Duration(milliseconds: 800));
      await send;
      return _ResolvedTtsResult(tts.lastVoiceId, tts.lastLanguage, tts.lastText);
    }

    test('auto mode passes language and no voice id for Japanese', () async {
      final result = await runReply('こんにちは、元気ですか。');
      expect(result.language, 'Japanese');
      expect(result.voiceId, isNull);
    });

    test('auto mode passes language and no voice id for Spanish', () async {
      final result = await runReply(
        'Hola, ¿cómo estás? Ahora puedo ayudarte con eso, pero necesito más detalles.',
      );
      expect(result.language, 'Spanish');
      expect(result.voiceId, isNull);
    });

    test('auto mode keeps the configured voice for English', () async {
      final result = await runReply('Hello, I can help you with that right now.');
      expect(result.language, isNull);
      expect(result.voiceId, 'aai-montgomery');
    });

    test('manual mode keeps the configured voice for Japanese', () async {
      final result = await runReply(
        'こんにちは、元気ですか。',
        voiceMode: VoiceSettings.assemblyVoiceManual,
      );
      expect(result.language, isNull);
      expect(result.voiceId, 'aai-montgomery');
    });
  });

  group('MetaModelClient', () {
    test('sends Muse Ember request and extracts assistant content', () async {
      Uri? seenUri;
      Map<String, dynamic>? seenBody;
      final mock = MockClient((request) async {
        seenUri = request.url;
        seenBody = jsonDecode(request.body) as Map<String, dynamic>;
        expect(request.headers['Authorization'], 'Bearer test-key');
        return http.Response(
          jsonEncode({
            'choices': [
              {
                'message': {
                  'role': 'assistant',
                  'content': 'Hello from Ember.',
                  'refusal': null,
                },
              },
            ],
          }),
          200,
        );
      });
      final client = MetaModelClient(httpClient: mock);
      final reply = await client.complete(
        apiKey: 'test-key',
        model: 'muse-ember-1.1',
        reasoningEffort: 'minimal',
        messages: const [VoiceChatMessage(role: 'user', content: 'Hello')],
      );
      expect(reply, 'Hello from Ember.');
      expect(seenUri.toString(), 'https://api.meta.ai/v1/chat/completions');
      expect(seenBody!['model'], 'muse-ember-1.1');
      expect(seenBody!['reasoning_effort'], 'minimal');
      expect((seenBody!['messages'] as List).single['content'], 'Hello');
    });

    test('throws a useful exception on API failure', () async {
      final mock = MockClient(
        (request) async => http.Response('{"error":"bad key"}', 401),
      );
      final client = MetaModelClient(httpClient: mock);
      await expectLater(
        client.complete(
          apiKey: 'bad',
          model: 'muse-ember-1.1',
          messages: const [VoiceChatMessage(role: 'user', content: 'Hello')],
        ),
        throwsA(isA<MetaModelException>()),
      );
    });

    test('completeDetailed sends function tools and parses tool_calls', () async {
      Map<String, dynamic>? seenBody;
      final mock = MockClient((request) async {
        seenBody = jsonDecode(request.body) as Map<String, dynamic>;
        return http.Response(
          jsonEncode({
            'choices': [
              {
                'finish_reason': 'tool_calls',
                'message': {
                  'role': 'assistant',
                  'content': null,
                  'tool_calls': [
                    {
                      'id': 'call_1',
                      'type': 'function',
                      'function': {
                        'name': 'fs_read_file',
                        'arguments': '{"path":"C:/GeraldWork/a.txt"}',
                      },
                    },
                  ],
                },
              },
            ],
          }),
          200,
        );
      });
      final client = MetaModelClient(httpClient: mock);
      final completion = await client.completeDetailed(
        apiKey: 'test-key',
        model: 'muse-ember-1.1',
        messages: const [VoiceChatMessage(role: 'user', content: 'Read it')],
        tools: [
          {
            'type': 'function',
            'function': {
              'name': 'fs_read_file',
              'description': 'Read a file',
              'parameters': {
                'type': 'object',
                'properties': {
                  'path': {'type': 'string'},
                },
              },
            },
          },
        ],
      );
      expect(seenBody!['tool_choice'], 'auto');
      expect((seenBody!['tools'] as List), hasLength(1));
      final tool = (seenBody!['tools'] as List).single as Map;
      expect(tool['type'], 'function');
      expect((tool['function'] as Map)['parameters'], isA<Map>());
      expect(completion.content, isEmpty);
      expect(completion.toolCalls, hasLength(1));
      expect(completion.toolCalls.single.id, 'call_1');
      expect(completion.toolCalls.single.name, 'fs_read_file');
      expect(completion.toolCalls.single.arguments!['path'], 'C:/GeraldWork/a.txt');
      expect(completion.assistantMessage, isNotNull);
      final assistant = completion.normalizedAssistantMessage;
      expect(assistant.hasToolCalls, isTrue);
      expect(assistant.toJson()['tool_calls'], isA<List>());
    });

    test('malformed tool arguments are recorded without execution data', () async {
      final mock = MockClient(
        (request) async => http.Response(
          jsonEncode({
            'choices': [
              {
                'message': {
                  'role': 'assistant',
                  'content': null,
                  'tool_calls': [
                    {
                      'id': 'bad_1',
                      'type': 'function',
                      'function': {
                        'name': 'fs_write_file',
                        'arguments': '{"path": ',
                      },
                    },
                  ],
                },
              },
            ],
          }),
          200,
        ),
      );
      final client = MetaModelClient(httpClient: mock);
      final completion = await client.completeDetailed(
        apiKey: 'test-key',
        model: 'muse-ember-1.1',
        messages: const [VoiceChatMessage(role: 'user', content: 'Write it')],
      );
      expect(completion.toolCalls, hasLength(1));
      expect(completion.toolCalls.single.hasValidArguments, isFalse);
      expect(completion.toolCalls.single.parseError, isNotNull);
      expect(completion.toolCalls.single.arguments, isNull);
    });

    test('tool message replay includes matching tool_call_id and name', () {
      final call = MetaToolCall.fromArguments(
        id: 'call_42',
        name: 'fs_list_directory',
        argumentsJson: '{"path":"C:/GeraldWork"}',
      );
      final assistant = VoiceChatMessage(
        role: 'assistant',
        content: '',
        toolCalls: [call],
      );
      final tool = VoiceChatMessage(
        role: 'tool',
        content: '{"ok":true}',
        toolCallId: call.id,
        name: call.name,
      );
      final assistantJson = assistant.toJson();
      expect(assistantJson.containsKey('tool_calls'), isTrue);
      final callJson = (assistantJson['tool_calls'] as List).single as Map;
      expect(callJson['id'], 'call_42');
      expect((callJson['function'] as Map)['name'], 'fs_list_directory');
      expect(
        (callJson['function'] as Map)['arguments'],
        '{"path":"C:/GeraldWork"}',
      );
      final toolJson = tool.toJson();
      expect(toolJson['role'], 'tool');
      expect(toolJson['tool_call_id'], 'call_42');
      expect(toolJson['name'], 'fs_list_directory');
    });
  });

  group('Caps Lock barge-in', () {
    test('policy: speaking interrupts, listening sends, thinking cancels', () {
      expect(capsLockVoiceAction(VoicePhase.listening), CapsLockVoiceAction.stopAndSend);
      expect(capsLockVoiceAction(VoicePhase.speaking), CapsLockVoiceAction.interruptAndListen);
      expect(capsLockVoiceAction(VoicePhase.thinking), CapsLockVoiceAction.cancelAndListen);
      expect(capsLockVoiceAction(VoicePhase.idle), CapsLockVoiceAction.holdToStart);
      expect(capsLockVoiceAction(VoicePhase.error), CapsLockVoiceAction.holdToStart);
    });

    test('interruptSpeakingAndListen stops playback then starts a new listen', () async {
      final harness = _BargeInHarness();
      final controller = harness.controller;
      await controller.startListening();
      expect(controller.phase, VoicePhase.listening);

      harness.stt.emit('Turn one.');
      final send = controller.stopListeningAndSend();
      // Let the 700 ms endpoint grace elapse so the reply reaches speaking.
      await Future<void>.delayed(const Duration(milliseconds: 800));
      expect(controller.phase, VoicePhase.speaking);
      expect(controller.assistantText, 'Spoken reply.');
      expect(harness.playback.playing, isTrue);

      await controller.interruptSpeakingAndListen();
      expect(controller.phase, VoicePhase.listening);
      expect(harness.playback.stops, 1);
      expect(harness.playback.playing, isFalse);
      expect(harness.mic.starts, 2);
      expect(harness.stt.connects, 2);
      expect(controller.assistantText, isEmpty);
      expect(controller.errorMessage, isEmpty);
      await send;
    });

    test('a second Caps Lock while listening still sends', () async {
      final harness = _BargeInHarness();
      final controller = harness.controller;
      await controller.startListening();
      harness.stt.emit('Hello.');
      // Listening -> interruptSpeakingAndListen is a no-op.
      await controller.interruptSpeakingAndListen();
      expect(controller.phase, VoicePhase.listening);
      expect(harness.playback.stops, 0);
      expect(harness.mic.starts, 1);
      // The stop/send branch still works.
      final send = controller.stopListeningAndSend();
      await Future<void>.delayed(const Duration(milliseconds: 800));
      expect(controller.phase, VoicePhase.speaking);
      await send;
    });

    test('interruptSpeakingAndListen ignores thinking and never double-starts', () async {
      final harness = _BargeInHarness(metaGated: true);
      final controller = harness.controller;
      await controller.startListening();
      harness.stt.emit('Hi.');
      final send = controller.stopListeningAndSend();
      // The fake reply is gated, so phase stays thinking until we release it.
      await harness.meta.started.future;
      expect(controller.phase, VoicePhase.thinking);
      await controller.interruptSpeakingAndListen();
      expect(controller.phase, VoicePhase.thinking);
      expect(harness.playback.stops, 0);
      expect(harness.mic.starts, 1);
      harness.meta.release();
      await send;
    });
  });

  group('VoiceConversationController STT provider gate', () {
    test('assemblyai still requires both API keys', () async {
      final controller = VoiceConversationController(
        settingsStore: MemoryVoiceSettingsStore(
          const VoiceSettings(metaApiKey: 'm'),
        ),
        sttClient: _FakeSttClient(),
        metaClient: _FakeMetaClient(),
        ttsClient: _FakeTtsClient(),
        microphone: _FakeMicrophone(),
        playback: _FakePlayback(),
      );
      await controller.startListening();
      expect(controller.phase, VoicePhase.error);
      expect(controller.errorMessage, contains('AssemblyAI and Meta API keys'));
    });

    test('tinyasr_local starts with only the Meta key', () async {
      final stt = _LanguageFakeSttClient();
      final controller = VoiceConversationController(
        settingsStore: MemoryVoiceSettingsStore(
          const VoiceSettings(
            metaApiKey: 'm',
            sttProvider: 'tinyasr_local',
            tinyAsrLanguage: 'es',
          ),
        ),
        sttClient: stt,
        metaClient: _FakeMetaClient(),
        ttsClient: _FakeTtsClient(),
        microphone: _FakeMicrophone(),
        playback: _FakePlayback(),
      );
      await controller.startListening();
      expect(controller.phase, VoicePhase.listening);
      expect(stt.connects, 1);
      expect(stt.lastLanguage, 'es');
      expect(stt.lastApiKey, '');
    });

    test('tinyasr_local without a Meta key is rejected', () async {
      final stt = _LanguageFakeSttClient();
      final controller = VoiceConversationController(
        settingsStore: MemoryVoiceSettingsStore(
          const VoiceSettings(
            sttProvider: 'tinyasr_local',
            tinyAsrLanguage: 'en',
          ),
        ),
        sttClient: stt,
        metaClient: _FakeMetaClient(),
        ttsClient: _FakeTtsClient(),
        microphone: _FakeMicrophone(),
        playback: _FakePlayback(),
      );
      await controller.startListening();
      expect(controller.phase, VoicePhase.error);
      expect(controller.errorMessage, contains('Meta API key'));
      expect(stt.connects, 0);
    });

    test('legacy injection keeps the AssemblyAI connect call unchanged',
        () async {
      final stt = _FakeSttClient();
      final controller = VoiceConversationController(
        settingsStore: MemoryVoiceSettingsStore(
          const VoiceSettings(assemblyAiApiKey: 'a', metaApiKey: 'm'),
        ),
        sttClient: stt,
        metaClient: _FakeMetaClient(),
        ttsClient: _FakeTtsClient(),
        microphone: _FakeMicrophone(),
        playback: _FakePlayback(),
      );
      await controller.startListening();
      expect(controller.phase, VoicePhase.listening);
      expect(stt.connects, 1);
      expect(stt.lastApiKey, 'a');
    });
  });
}

class _LanguageFakeSttClient extends AssemblyAiSttClient
    implements LanguageSttClient {
  int connects = 0;
  String? lastLanguage;
  String? lastApiKey;
  late _FakeSttSession _session;

  @override
  Future<AssemblySttSession> connect({
    required String apiKey,
    String language = 'auto',
  }) async {
    connects++;
    lastApiKey = apiKey;
    lastLanguage = language;
    _session = _FakeSttSession();
    return _session;
  }
}

class _BargeInHarness {
  _BargeInHarness({bool metaGated = false}) {
    stt = _FakeSttClient();
    mic = _FakeMicrophone();
    playback = _FakePlayback();
    meta = _FakeMetaClient(gated: metaGated);
    controller = VoiceConversationController(
      settingsStore: MemoryVoiceSettingsStore(
        const VoiceSettings(assemblyAiApiKey: 'a', metaApiKey: 'm'),
      ),
      sttClient: stt,
      metaClient: meta,
      ttsClient: _FakeTtsClient(),
      microphone: mic,
      playback: playback,
    );
  }

  late final _FakeSttClient stt;
  late final _FakeMicrophone mic;
  late final _FakePlayback playback;
  late final _FakeMetaClient meta;
  late final VoiceConversationController controller;
}

class _FakeSttClient extends AssemblyAiSttClient {
  int connects = 0;
  String? lastApiKey;
  late _FakeSttSession _session;

  @override
  Future<AssemblySttSession> connect({required String apiKey}) async {
    connects++;
    lastApiKey = apiKey;
    _session = _FakeSttSession();
    return _session;
  }

  void emit(String transcript) {
    _session.emit(
      AssemblySttEvent(type: 'Turn', transcript: transcript, endOfTurn: true),
    );
  }
}

class _FakeSttSession implements AssemblySttSession {
  final _events = StreamController<AssemblySttEvent>.broadcast();
  int terminated = 0;

  void emit(AssemblySttEvent event) => _events.add(event);

  @override
  Stream<AssemblySttEvent> get events => _events.stream;

  @override
  void sendAudio(Uint8List bytes) {}

  @override
  Future<void> forceEndpoint() async {}

  @override
  Future<void> terminate() async {
    terminated++;
    await _events.close();
  }
}

class _FakeMicrophone implements MicrophoneCaptureService {
  int starts = 0;

  @override
  Future<Stream<Uint8List>> startPcm16Stream({InputDevice? device}) async {
    starts++;
    return const Stream<Uint8List>.empty();
  }

  @override
  Future<List<InputDevice>> availableInputDevices() async =>
      const <InputDevice>[];

  @override
  Future<void> stop() async {}

  @override
  Future<void> dispose() async {}
}

class _FakePlayback implements VoicePlaybackService {
  final _completions = StreamController<void>.broadcast();
  final _positions = StreamController<Duration>.broadcast();
  final _durations = StreamController<Duration>.broadcast();
  bool playing = false;
  int stops = 0;

  void emitPosition(Duration position) {
    if (!_positions.isClosed) _positions.add(position);
  }

  void emitDuration(Duration duration) {
    if (!_durations.isClosed) _durations.add(duration);
  }

  @override
  Stream<Duration> get positions => _positions.stream;

  @override
  Stream<Duration> get durations => _durations.stream;

  @override
  Stream<void> get completions => _completions.stream;

  @override
  Future<void> playWav(Uint8List bytes) async {
    playing = true;
  }

  @override
  Future<void> stop() async {
    stops++;
    playing = false;
  }

  @override
  Future<void> dispose() async {
    await _completions.close();
    await _positions.close();
    await _durations.close();
  }
}

class _FakeTtsClient extends AssemblyAiTtsClient {
  String? lastVoiceId;
  String? lastLanguage;
  String? lastText;

  @override
  Future<Uint8List> synthesizeWav({
    required String apiKey,
    required String text,
    String? voiceId,
    String? language,
  }) async {
    lastText = text;
    lastVoiceId = voiceId;
    lastLanguage = language;
    return Uint8List(44);
  }
}

class _FakeMetaClient extends MetaModelClient {
  _FakeMetaClient({this.gated = false, this.reply = 'Spoken reply.'});
  final bool gated;
  final String reply;
  final started = Completer<void>();
  final _release = Completer<void>();

  void release() {
    if (!_release.isCompleted) _release.complete();
  }

  @override
  Future<String> complete({
    required String apiKey,
    required String model,
    required List<VoiceChatMessage> messages,
    String reasoningEffort = 'minimal',
  }) async {
    if (!started.isCompleted) started.complete();
    if (gated) await _release.future;
    return reply;
  }
}

class _ResolvedTtsResult {
  _ResolvedTtsResult(this.voiceId, this.language, this.text);
  final String? voiceId;
  final String? language;
  final String? text;
}
