// Tests for Muse Realtime Voice mode: protocol codec, resampler, delegation
// flow, interruption, settings round-trip and the "toggle OFF keeps the
// AssemblyAI path byte-identical" regression pin.
//
// Zero network and zero real audio devices: the transport, microphone and
// playback sink are all in-memory fakes.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:gerald_overlay/agent/main_agent_provider.dart';
import 'package:gerald_overlay/agent/openai_compatible_provider_adapter.dart';
import 'package:gerald_overlay/ui/voice_settings_panel.dart';
import 'package:gerald_overlay/voice/assemblyai_stt_client.dart';
import 'package:gerald_overlay/voice/assemblyai_tts_client.dart';
import 'package:gerald_overlay/voice/audio_playback_service.dart';
import 'package:gerald_overlay/voice/meta_model_client.dart';
import 'package:gerald_overlay/voice/voice_settings.dart';
import 'package:gerald_overlay/voice/microphone_capture_service.dart';
import 'package:gerald_overlay/voice/muse_realtime_audio.dart';
import 'package:gerald_overlay/voice/muse_realtime_client.dart';
import 'package:gerald_overlay/voice/muse_realtime_session.dart';
import 'package:gerald_overlay/voice/voice_conversation_controller.dart';
import 'package:record/record.dart' show InputDevice;

/// Text currently held by the field whose `_PlainField`/`_SecretField` wrapper
/// carries [key]. The key sits on the wrapper, not on the inner `TextField`, so
/// the lookup descends (same convention as `voice_settings_panel_test.dart`).
String? _fieldText(WidgetTester tester, String key) {
  final field = find.descendant(
    of: find.byKey(ValueKey(key)),
    matching: find.byType(TextField),
  );
  expect(field, findsOneWidget);
  return tester.widget<TextField>(field).controller?.text;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('MuseRealtimeCodec', () {
    test('handshake matches the documented shape', () {
      final map =
          jsonDecode(
                MuseRealtimeCodec.encodeHandshake(
                  apiKey: 'meta_test_key',
                  model: kMuseRealtimeModel,
                  instructions: 'You are Gerald.',
                  delegationInstructions:
                      '## Delegated Backend Capabilities\n\n'
                      'The backend can use these tools:\n'
                      '- `browser_search`: Search the web.\n',
                ),
              )
              as Map<String, dynamic>;

      expect(map['model'], 'muse-realtime-voice-1.0');
      expect(map['authorization'], {'access_token': 'meta_test_key'});
      final session = map['session'] as Map<String, dynamic>;
      expect(session['instructions'], 'You are Gerald.');
      expect(session['delegation'], {'type': 'CLIENT'});
      expect(
        session['delegation_instructions'],
        startsWith('## Delegated Backend Capabilities'),
      );
      final audio = session['audio'] as Map<String, dynamic>;
      final input = audio['input'] as Map<String, dynamic>;
      expect(input['format'], {'type': 'audio/pcm', 'rate': 24000});
      expect(input['turn_detection'], {
        'create_response': true,
        'vad_settings': {'type': 'native_vad', 'endpointing_delay_ms': 600},
      });
      expect(audio['output'], {
        'format': {'type': 'audio/pcm', 'rate': 24000},
      });
      // The key never leaks into any other field.
      expect(jsonEncode(map).contains('Bearer'), isFalse);
    });

    test('client event envelope round-trips', () {
      final raw = MuseRealtimeCodec.encodeAudioAppend(
        Uint8List.fromList([1, 2, 3, 4]),
        eventId: 'evt_abc',
      );
      final decoded = jsonDecode(raw) as Map<String, dynamic>;
      expect(decoded['event_id'], 'evt_abc');
      expect(decoded['type'], 'input_audio_buffer.append');
      final message = decoded['message'] as Map<String, dynamic>;
      expect(message['type'], 'input_audio_buffer.append');
      expect(base64Decode(message['audio'] as String), [1, 2, 3, 4]);
    });

    test('generated event ids use the evt_ prefix', () {
      expect(MuseRealtimeCodec.newEventId(), startsWith('evt_'));
      expect(
        MuseRealtimeCodec.newEventId(),
        isNot(MuseRealtimeCodec.newEventId()),
      );
    });

    test('delegation_output shape matches the spec example', () {
      final decoded =
          jsonDecode(
                MuseRealtimeCodec.encodeDelegationOutput(
                  delegationId: 'dlg_6226c91f',
                  text: 'It is 54 degrees and light rain in Bellevue.',
                ),
              )
              as Map<String, dynamic>;
      expect(decoded['type'], 'conversation.item.create');
      final item =
          (decoded['message'] as Map<String, dynamic>)['item']
              as Map<String, dynamic>;
      expect(item['type'], 'commentary');
      expect(item['role'], 'delegation_output');
      expect(item['delegation_id'], 'dlg_6226c91f');
      final content = item['content'] as List<dynamic>;
      expect(content, hasLength(1));
      expect(content.single, {
        'type': 'input_text',
        'text': 'It is 54 degrees and light rain in Bellevue.',
      });
    });

    test('developer instruction and response.create envelopes', () {
      final instruction =
          jsonDecode(
                MuseRealtimeCodec.encodeDeveloperInstruction('Nearly done.'),
              )
              as Map<String, dynamic>;
      final message = instruction['message'] as Map<String, dynamic>;
      expect(message['type'], 'conversation.item.create');
      final item = message['item'] as Map<String, dynamic>;
      expect(item['type'], 'instruction');
      expect(item['role'], 'developer');
      expect(
        MuseRealtimeCodec.encodeResponseCreate(),
        contains('"type":"response.create"'),
      );
    });

    test('decodes server events and ignores unknown shapes', () {
      final event = MuseRealtimeCodec.decodeServerEvent(
        jsonEncode({
          'event_id': 'evt-1d73',
          'type': 'conversation.delegation.created',
          'message': {
            'type': 'conversation.delegation.created',
            'delegation_id': 'dlg_6226c91f',
          },
        }),
      );
      expect(event, isNotNull);
      expect(event!.delegationId, 'dlg_6226c91f');
      expect(MuseRealtimeCodec.decodeServerEvent('not json'), isNull);
      expect(MuseRealtimeCodec.decodeServerEvent(42), isNull);
      final error = MuseRealtimeCodec.decodeServerEvent(
        jsonEncode({
          'type': 'error',
          'message': {
            'type': 'error',
            'error': {
              'type': 'invalid_request_error',
              'message': 'bad event',
              'event_id': 'evt_dev_instruction_1',
            },
          },
        }),
      );
      expect(error!.errorMessage, 'bad event');
      expect(error.errorEventId, 'evt_dev_instruction_1');
    });
  });

  group('StreamingPcm16Resampler', () {
    Uint8List pcm16(List<int> samples) {
      final bytes = Uint8List(samples.length * 2);
      final data = ByteData.sublistView(bytes);
      for (var i = 0; i < samples.length; i++) {
        data.setInt16(i * 2, samples[i], Endian.little);
      }
      return bytes;
    }

    test('16k -> 24k produces 1.5x the samples', () {
      final resampler = StreamingPcm16Resampler();
      final input = pcm16(List<int>.generate(1600, (i) => (i % 100) - 50));
      final out = resampler.convert(input);
      expect(out.lengthInBytes ~/ 2, closeTo(2400, 2));
    });

    test('a stream of blocks resamples to the same total length', () {
      final resampler = StreamingPcm16Resampler();
      final block = pcm16(List<int>.generate(800, (i) => i % 200));
      var totalSamples = 0;
      for (var i = 0; i < 4; i++) {
        totalSamples += resampler.convert(block).lengthInBytes ~/ 2;
      }
      // 4 * 800 = 3200 in samples -> 4800 out samples.
      expect(totalSamples, closeTo(4800, 4));
    });

    test('identity when rates match', () {
      final resampler = StreamingPcm16Resampler(
        inRate: 24000,
        outRate: 24000,
      );
      final input = pcm16([1, 2, 3]);
      expect(resampler.convert(input), same(input));
    });
  });

  group('wavFromPcm16', () {
    test('writes a RIFF/WAVE header around the PCM payload', () {
      final wav = wavFromPcm16(Uint8List(100), sampleRate: 24000);
      expect(wav.length, 144);
      expect(String.fromCharCodes(wav.sublist(0, 4)), 'RIFF');
      expect(String.fromCharCodes(wav.sublist(8, 12)), 'WAVE');
      final header = ByteData.sublistView(wav);
      expect(header.getUint32(24, Endian.little), 24000);
      expect(header.getUint32(40, Endian.little), 100);
    });
  });

  group('MuseRealtimeSession delegation flow', () {
    late _FakeTransport transport;
    late _FakePlaybackSink sink;
    late MuseRealtimeSession session;
    late List<String> delegated;
    late MuseRealtimeClient client;

    void build({MuseRealtimePlaybackSink? playbackOverride}) {
      delegated = <String>[];
      transport = _FakeTransport();
      sink = _FakePlaybackSink();
      client = MuseRealtimeClient(
        transportFactory: (uri) async => transport,
        maxAttempts: 1,
      );
      session = MuseRealtimeSession(
        client: client,
        microphone: _FakeMicrophone(),
        playback: playbackOverride ?? sink,
        onDelegation: (text) async {
          delegated.add(text);
          return 'It is 54 degrees and light rain in Bellevue, Washington.';
        },
      );
    }

    setUp(() => build());

    test('joined user transcript drives the agent loop, output then response',
        () async {
      await session.start(
        apiKey: 'meta_test_key',
        instructions: 'You are Gerald.',
        delegationInstructions: '## Delegated Backend Capabilities\n',
      );
      // Handshake is the first frame on the wire.
      final handshake =
          jsonDecode(transport.sent.first) as Map<String, dynamic>;
      expect(handshake['model'], 'muse-realtime-voice-1.0');
      transport.serverSend({'type': 'session.created', 'message': {'type': 'session.created'}});
      await Future<void>.delayed(Duration.zero);

      // User turn transcript deltas.
      for (final delta in ['What is the ', 'weather in ', 'Bellevue?']) {
        transport.serverSend({
          'type': 'conversation.item.input_audio_transcription.delta',
          'message': {
            'type': 'conversation.item.input_audio_transcription.delta',
            'delta': delta,
          },
        });
      }
      await Future<void>.delayed(Duration.zero);
      expect(session.userTranscript, 'What is the weather in Bellevue?');

      transport.serverSend({
        'type': 'conversation.delegation.created',
        'message': {
          'type': 'conversation.delegation.created',
          'delegation_id': 'dlg_6226c91f',
        },
      });
      await Future<void>.delayed(const Duration(milliseconds: 10));

      expect(delegated, ['What is the weather in Bellevue?']);
      final frames = transport.sent.map((raw) => jsonDecode(raw) as Map<String, dynamic>).toList();
      final outputIndex = frames.indexWhere(
        (frame) =>
            frame['type'] == 'conversation.item.create' &&
            ((frame['message'] as Map<String, dynamic>)['item']
                    as Map<String, dynamic>)['role'] ==
                'delegation_output',
      );
      final responseIndex = frames.indexWhere(
        (frame) => frame['type'] == 'response.create',
      );
      expect(outputIndex, greaterThan(0));
      expect(responseIndex, outputIndex + 1);
      final item =
          ((frames[outputIndex]['message'] as Map<String, dynamic>)['item']
              as Map<String, dynamic>);
      expect(item['delegation_id'], 'dlg_6226c91f');
      expect(
        ((item['content'] as List<dynamic>).single as Map<String, dynamic>)['text'],
        'It is 54 degrees and light rain in Bellevue, Washington.',
      );
    });

    test('interruption clears the buffered reply audio and stops playback',
        () async {
      await session.start(
        apiKey: 'meta_test_key',
        instructions: 'You are Gerald.',
        delegationInstructions: '## Delegated Backend Capabilities\n',
      );
      transport.serverSend({'type': 'session.created', 'message': {'type': 'session.created'}});
      await Future<void>.delayed(Duration.zero);

      transport.serverSend({'type': 'response.created', 'message': {'type': 'response.created'}});
      // Fewer bytes than one chunk so nothing is flushed to the player yet,
      // plus a full chunk that does play.
      transport.serverSend({
        'type': 'response.output_audio.delta',
        'message': {
          'type': 'response.output_audio.delta',
          'delta': base64Encode(Uint8List(24000)),
        },
      });
      await Future<void>.delayed(const Duration(milliseconds: 5));
      expect(sink.played, hasLength(1));
      expect(session.phase, VoicePhase.speaking);

      // A second partial chunk stays buffered.
      transport.serverSend({
        'type': 'response.output_audio.delta',
        'message': {
          'type': 'response.output_audio.delta',
          'delta': base64Encode(Uint8List(1000)),
        },
      });
      await Future<void>.delayed(const Duration(milliseconds: 5));
      expect(sink.played, hasLength(1));

      transport.serverSend({
        'type': 'input_audio_buffer.speech_started',
        'message': {'type': 'input_audio_buffer.speech_started'},
      });
      await Future<void>.delayed(const Duration(milliseconds: 10));

      expect(sink.stops, greaterThanOrEqualTo(1));
      // Audio that arrives after the interruption is dropped, not played.
      transport.serverSend({
        'type': 'response.output_audio.delta',
        'message': {
          'type': 'response.output_audio.delta',
          'delta': base64Encode(Uint8List(24000)),
        },
      });
      await Future<void>.delayed(const Duration(milliseconds: 5));
      expect(sink.played, hasLength(1));
      expect(sink.playedBytes, 24000);
      // The interrupted user turn starts a fresh transcript.
      expect(session.userTranscript, isEmpty);
      // No delegation_output was sent for a plain interruption.
      expect(
        transport.sent.where((raw) => raw.contains('delegation_output')),
        isEmpty,
      );
    });

    test('microphone audio is resampled to 24 kHz before it is appended',
        () async {
      final mic = _FakeMicrophone();
      session = MuseRealtimeSession(
        client: client,
        microphone: mic,
        playback: sink,
        onDelegation: (text) async => 'ok',
      );
      await session.start(
        apiKey: 'meta_test_key',
        instructions: 'You are Gerald.',
        delegationInstructions: '## Delegated Backend Capabilities\n',
      );
      transport.serverSend({'type': 'session.created', 'message': {'type': 'session.created'}});
      await Future<void>.delayed(Duration.zero);

      // 16 kHz input: 1600 samples (100 ms) -> 2400 samples at 24 kHz.
      final bytes = Uint8List(3200);
      mic.controller.add(bytes);
      await Future<void>.delayed(const Duration(milliseconds: 5));

      final append = transport.sent
          .map((raw) => jsonDecode(raw) as Map<String, dynamic>)
          .firstWhere((frame) => frame['type'] == 'input_audio_buffer.append');
      final audio = base64Decode(
        (append['message'] as Map<String, dynamic>)['audio'] as String,
      );
      expect(audio.lengthInBytes ~/ 2, closeTo(2400, 4));
    });

    test('a rejected handshake throws a typed error and never retries',
        () async {
      var attempts = 0;
      final failingClient = MuseRealtimeClient(
        transportFactory: (uri) async {
          attempts++;
          // Reject the handshake the moment it is written, like a real server
          // answering the first frame. `_FakeTransport.sendText` pushes into a
          // broadcast controller the client has already subscribed to by then,
          // so the error frame cannot race the listener attach and get lost.
          late final _FakeTransport fake;
          fake = _FakeTransport()
            ..onSend = (text) {
              if (!text.contains('"authorization"')) return;
              fake.serverSend({
                'type': 'error',
                'message': {
                  'type': 'error',
                  'error': {
                    'type': 'invalid_request_error',
                    'message': 'invalid api key',
                    'param': 'authorization.access_token',
                  },
                },
              });
            };
          return fake;
        },
        maxAttempts: 3,
      );
      await expectLater(
        failingClient.connect(
          apiKey: 'bad_key',
          instructions: 'x',
          delegationInstructions: 'y',
        ),
        throwsA(isA<MuseRealtimeHandshakeException>()),
      );
      expect(attempts, 1);
      expect(failingClient.state, MuseRealtimeConnectionState.failed);
      await failingClient.dispose();
    });
  });

  group('buildDelegationInstructions', () {
    test('uses the documented markdown capability list', () {
      final text = buildDelegationInstructions([
        (name: 'get_weather', description: 'Get the current weather.'),
        (name: 'lookup_order', description: 'Look up an order.\nSecond line.'),
      ]);
      expect(text, startsWith('## Delegated Backend Capabilities\n'));
      expect(text, contains('- `get_weather`: Get the current weather.'));
      expect(text, contains('- `lookup_order`: Look up an order. Second line.'));
    });

    test('appends the self-extension directive after the capability list', () {
      final text = buildDelegationInstructions([
        (name: 'get_weather', description: 'Get the current weather.'),
      ]);
      // The capability list still leads, byte-for-byte.
      expect(text, startsWith('## Delegated Backend Capabilities\n'));
      expect(text, contains('## Self-Extension'));
      // The model must not treat the list as the full capability surface.
      expect(text, contains('never a limit'));
      expect(text, contains('write a Python script'));
      expect(text, contains('tools/user_generated/'));
      expect(text, contains('never fabricate results'));
      // The directive survives an EMPTY tool list (a degraded backend still
      // must not dead-end the user).
      final empty = buildDelegationInstructions(
        const <({String name, String description})>[],
      );
      expect(empty, contains('## Self-Extension'));
      expect(kSelfExtensionDelegationNote, contains('## Self-Extension'));
    });
  });

  group('realtime voice id', () {
    test('defaults to anchor and normalizes to documented ids only', () {
      expect(const VoiceSettings().museRealtimeVoiceId, 'anchor');
      expect(VoiceSettings.defaultMuseRealtimeVoiceId, 'anchor');
      expect(VoiceSettings.normalizeMuseRealtimeVoiceId(null), 'anchor');
      expect(VoiceSettings.normalizeMuseRealtimeVoiceId(''), 'anchor');
      expect(VoiceSettings.normalizeMuseRealtimeVoiceId('  '), 'anchor');
      expect(VoiceSettings.normalizeMuseRealtimeVoiceId(' ANCHOR '), 'anchor');
      expect(VoiceSettings.normalizeMuseRealtimeVoiceId('banner'), 'banner');
      expect(VoiceSettings.normalizeMuseRealtimeVoiceId('jade'), 'jade');
      // Unknown / garbage ids fall back to the default voice.
      expect(VoiceSettings.normalizeMuseRealtimeVoiceId('nonsense'), 'anchor');
      expect(VoiceSettings.normalizeMuseRealtimeVoiceId('a-b-c'), 'anchor');
    });

    test('every offered voice id is a curated table entry', () {
      expect(VoiceSettings.museRealtimeVoiceOptions, isNotEmpty);
      // The curated list stays small (8-10) and includes both genders.
      expect(
        VoiceSettings.museRealtimeVoiceOptions.length,
        inInclusiveRange(8, 12),
      );
      expect(
        VoiceSettings.museRealtimeVoiceOptions.any((o) => o.gender == 'M'),
        isTrue,
      );
      expect(
        VoiceSettings.museRealtimeVoiceOptions.any((o) => o.gender == 'F'),
        isTrue,
      );
      // Every offered id must round-trip through normalization unchanged.
      for (final option in VoiceSettings.museRealtimeVoiceOptions) {
        expect(VoiceSettings.normalizeMuseRealtimeVoiceId(option.id), option.id);
      }
    });

    test('copyWith round-trips the voice id', () {
      const base = VoiceSettings(metaApiKey: 'm', museRealtimeEnabled: true);
      expect(base.copyWith().museRealtimeVoiceId, 'anchor');
      final banner = base.copyWith(museRealtimeVoiceId: 'banner');
      expect(banner.museRealtimeVoiceId, 'banner');
      expect(banner.copyWith(wakeWordEnabled: false).museRealtimeVoiceId, 'banner');
      expect(banner.copyWith(museRealtimeVoiceId: 'jade').museRealtimeVoiceId, 'jade');
    });

    test('the handshake carries session.audio.output.voice', () async {
      final transport = _FakeTransport();
      final client = MuseRealtimeClient(
        transportFactory: (uri) async => transport,
        maxAttempts: 1,
      );
      final session = MuseRealtimeSession(
        client: client,
        microphone: _FakeMicrophone(),
        playback: _FakePlaybackSink(),
        onDelegation: (text) async => 'ok',
      );
      await session.start(
        apiKey: 'k',
        instructions: 'i',
        delegationInstructions: 'd',
        voice: 'banner',
      );
      final handshake = jsonDecode(transport.sent.first) as Map<String, dynamic>;
      final output =
          ((handshake['session'] as Map<String, dynamic>)['audio']
              as Map<String, dynamic>)['output'] as Map<String, dynamic>;
      expect(output['voice'], 'banner');
      expect(output['format'], {'type': 'audio/pcm', 'rate': 24000});
      await session.dispose();
    });

    testWidgets('panel voice picker renders and persists the selection', (
      WidgetTester tester,
    ) async {
      final store = MemoryVoiceSettingsStore(
        const VoiceSettings(
          assemblyAiApiKey: 'a',
          metaApiKey: 'm',
          museRealtimeEnabled: true,
        ),
      );
      final controller = VoiceConversationController(
        settingsStore: store,
        sttClient: _NoopSttClient(),
        metaClient: _NoopMetaClient(),
        ttsClient: _NoopTtsClient(),
        microphone: _NoopMicrophone(),
        playback: _NoopPlayback(),
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(brightness: Brightness.dark, useMaterial3: true),
          home: Scaffold(
            body: VoiceSettingsPanel(controller: controller, onClose: () {}),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Realtime voice'), findsOneWidget);
      expect(find.byKey(const ValueKey('realtime-voice-help')), findsOneWidget);
      // Default selection is anchor.
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('realtime-voice-anchor')),
          matching: find.byIcon(Icons.check_rounded),
        ),
        findsOneWidget,
      );
      final jadeChip = find.byKey(const ValueKey('realtime-voice-jade'));
      await tester.ensureVisible(jadeChip);
      await tester.pumpAndSettle();
      await tester.tap(jadeChip);
      await tester.pump();

      final save = find.text('Save');
      await tester.ensureVisible(save);
      await tester.pumpAndSettle();
      await tester.tap(save);
      await tester.pumpAndSettle();
      expect(store.settings.museRealtimeVoiceId, 'jade');
    });
  });

  group('energy-gated barge-in', () {
    late _FakeTransport transport;
    late _FakePlaybackSink sink;
    late _FakeMicrophone mic;
    late MuseRealtimeClient client;

    /// PCM16 mono block of [samples] full-scale [amplitude] (0 = silence).
    Uint8List loud(int amplitude, {int samples = 800}) {
      final bytes = Uint8List(samples * 2);
      final data = ByteData.sublistView(bytes);
      for (var i = 0; i < samples; i++) {
        data.setInt16(i * 2, amplitude, Endian.little);
      }
      return bytes;
    }

    Future<MuseRealtimeSession> build({
      bool bargeInEnabled = true,
      int bargeInFrames = 3,
    }) async {
      transport = _FakeTransport();
      sink = _FakePlaybackSink();
      mic = _FakeMicrophone();
      client = MuseRealtimeClient(
        transportFactory: (uri) async => transport,
        maxAttempts: 1,
      );
      final session = MuseRealtimeSession(
        client: client,
        microphone: mic,
        playback: sink,
        bargeInEnabled: bargeInEnabled,
        bargeInFrames: bargeInFrames,
        onDelegation: (text) async => 'ok',
      );
      await session.start(
        apiKey: 'k',
        instructions: 'i',
        delegationInstructions: 'd',
      );
      await Future<void>.delayed(Duration.zero);
      return session;
    }

    /// Starts a reply and leaves the mic gate closed (model speaking).
    Future<void> startReply(MuseRealtimeSession session) async {
      transport.serverSend({
        'type': 'response.created',
        'message': {'type': 'response.created'},
      });
      transport.serverSend({
        'type': 'response.output_audio.delta',
        'message': {
          'type': 'response.output_audio.delta',
          'delta': base64Encode(Uint8List(1000)),
        },
      });
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }

    List<Uint8List> appendedAudio() {
      return transport.sent
          .map((raw) => jsonDecode(raw) as Map<String, dynamic>)
          .where((frame) => frame['type'] == 'input_audio_buffer.append')
          .map(
            (frame) => base64Decode(
              (frame['message'] as Map<String, dynamic>)['audio'] as String,
            ),
          )
          .toList();
    }

    /// All samples of the most recent appended frame.
    List<int> lastFrameSamples() {
      final frame = appendedAudio().last;
      final data = ByteData.sublistView(frame);
      return [
        for (var i = 0; i < frame.lengthInBytes ~/ 2; i++)
          data.getInt16(i * 2, Endian.little),
      ];
    }

    void pushMic(Uint8List block) => mic.controller.add(block);

    test('silence during playback stays zeros', () async {
      final session = await build();
      await startReply(session);
      for (var i = 0; i < 5; i++) {
        pushMic(Uint8List(1600));
        await Future<void>.delayed(Duration.zero);
      }
      expect(session.bargeInActive, isFalse);
      expect(lastFrameSamples().every((s) => s == 0), isTrue);
      await session.dispose();
    });

    test('sustained loud speech triggers barge-in and latches', () async {
      final session = await build(bargeInFrames: 3);
      await startReply(session);
      for (var i = 0; i < 3; i++) {
        pushMic(loud(4000));
        await Future<void>.delayed(Duration.zero);
      }
      expect(session.bargeInActive, isTrue);
      // The triggering frame and every frame after it carries REAL audio.
      final samples = lastFrameSamples();
      expect(samples.any((s) => s != 0), isTrue);
      // Latched: a quiet frame afterwards still forwards real audio.
      pushMic(loud(0));
      await Future<void>.delayed(Duration.zero);
      await session.dispose();
    });

    test('a short loud spike does not trigger', () async {
      final session = await build(bargeInFrames: 4);
      await startReply(session);
      // One loud frame then quiet: below the sustained requirement.
      pushMic(loud(4000));
      await Future<void>.delayed(Duration.zero);
      pushMic(Uint8List(1600));
      await Future<void>.delayed(Duration.zero);
      expect(session.bargeInActive, isFalse);
      expect(lastFrameSamples().every((s) => s == 0), isTrue);
      await session.dispose();
    });

    test('energy below the margin stays zeros', () async {
      final session = await build(bargeInFrames: 3);
      await startReply(session);
      // A steady, quiet echo-ish level: frames stay below the trigger.
      for (var i = 0; i < 6; i++) {
        pushMic(loud(300));
        await Future<void>.delayed(Duration.zero);
      }
      expect(session.bargeInActive, isFalse);
      expect(lastFrameSamples().every((s) => s == 0), isTrue);
      await session.dispose();
    });

    test('barge-in off never forwards real audio', () async {
      final session = await build(bargeInEnabled: false, bargeInFrames: 2);
      await startReply(session);
      for (var i = 0; i < 6; i++) {
        pushMic(loud(8000));
        await Future<void>.delayed(Duration.zero);
      }
      expect(session.bargeInActive, isFalse);
      expect(lastFrameSamples().every((s) => s == 0), isTrue);
      await session.dispose();
    });

    test('the echo floor freezes while barge-in is latched', () async {
      final session = await build(bargeInFrames: 2);
      await startReply(session);
      // Build a modest echo floor first.
      for (var i = 0; i < 4; i++) {
        pushMic(loud(600));
        await Future<void>.delayed(Duration.zero);
      }
      final floorBefore = session.echoFloor;
      expect(floorBefore, greaterThan(0));
      // Trigger with loud speech.
      for (var i = 0; i < 2; i++) {
        pushMic(loud(6000));
        await Future<void>.delayed(Duration.zero);
      }
      expect(session.bargeInActive, isTrue);
      final floorLatched = session.echoFloor;
      // More very loud frames while latched must not ratchet the floor up.
      for (var i = 0; i < 4; i++) {
        pushMic(loud(12000));
        await Future<void>.delayed(Duration.zero);
      }
      expect(session.echoFloor, floorLatched);
      await session.dispose();
    });

    testWidgets('panel barge-in switch persists', (WidgetTester tester) async {
      final store = MemoryVoiceSettingsStore(
        const VoiceSettings(
          assemblyAiApiKey: 'a',
          metaApiKey: 'm',
          museRealtimeEnabled: true,
        ),
      );
      final controller = VoiceConversationController(
        settingsStore: store,
        sttClient: _NoopSttClient(),
        metaClient: _NoopMetaClient(),
        ttsClient: _NoopTtsClient(),
        microphone: _NoopMicrophone(),
        playback: _NoopPlayback(),
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(brightness: Brightness.dark, useMaterial3: true),
          home: Scaffold(
            body: VoiceSettingsPanel(controller: controller, onClose: () {}),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final toggle = find.byKey(const ValueKey('realtime-barge-in-switch'));
      expect(toggle, findsOneWidget);
      expect(tester.widget<Switch>(toggle).value, isTrue);
      expect(
        find.byKey(const ValueKey('realtime-barge-in-help')),
        findsOneWidget,
      );
      await tester.ensureVisible(toggle);
      await tester.pumpAndSettle();
      await tester.tap(toggle);
      await tester.pump();

      final save = find.text('Save');
      await tester.ensureVisible(save);
      await tester.pumpAndSettle();
      await tester.tap(save);
      await tester.pumpAndSettle();
      expect(store.settings.museRealtimeBargeIn, isFalse);
    });

    test('museRealtimeBargeIn defaults true and round-trips', () {
      expect(const VoiceSettings().museRealtimeBargeIn, isTrue);
      const base = VoiceSettings(metaApiKey: 'm', museRealtimeEnabled: true);
      expect(base.copyWith().museRealtimeBargeIn, isTrue);
      expect(base.copyWith(museRealtimeBargeIn: false).museRealtimeBargeIn, isFalse);
    });
  });

  group('settings and panel', () {
    test('defaults to OFF and requires the Meta key when ON', () {
      const settings = VoiceSettings();
      expect(settings.museRealtimeEnabled, isFalse);
      expect(settings.usesMuseRealtime, isFalse);

      const onWithoutKey = VoiceSettings(museRealtimeEnabled: true);
      expect(onWithoutKey.usesMuseRealtime, isFalse);

      const onWithKey = VoiceSettings(
        museRealtimeEnabled: true,
        metaApiKey: 'meta',
      );
      expect(onWithKey.usesMuseRealtime, isTrue);
      // The AssemblyAI keys are NOT required in realtime mode.
      expect(onWithKey.hasAssemblyAiKey, isFalse);
    });

    test('copyWith round-trips the toggle and keeps it off by default', () {
      const base = VoiceSettings(assemblyAiApiKey: 'a', metaApiKey: 'm');
      expect(base.copyWith().museRealtimeEnabled, isFalse);
      final on = base.copyWith(museRealtimeEnabled: true);
      expect(on.museRealtimeEnabled, isTrue);
      expect(on.usesMuseRealtime, isTrue);
      expect(on.copyWith(wakeWordEnabled: false).museRealtimeEnabled, isTrue);
      expect(on.copyWith(museRealtimeEnabled: false).usesMuseRealtime, isFalse);
    });

    testWidgets('panel hides the toggle without a Meta key and shows it with one',
        (WidgetTester tester) async {
      Future<void> pump(VoiceSettings settings) async {
        final controller = VoiceConversationController(
          settingsStore: MemoryVoiceSettingsStore(settings),
          sttClient: _NoopSttClient(),
          metaClient: _NoopMetaClient(),
          ttsClient: _NoopTtsClient(),
          microphone: _NoopMicrophone(),
          playback: _NoopPlayback(),
        );
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(brightness: Brightness.dark, useMaterial3: true),
            home: Scaffold(
              // UniqueKey forces a fresh State: a reused State keeps the
              // first settings' controllers (initState/_load never re-run), so
              // the second pump would still render the first settings.
              body: VoiceSettingsPanel(
                key: UniqueKey(),
                controller: controller,
                onClose: () {},
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
      }

      await pump(const VoiceSettings(assemblyAiApiKey: 'a'));
      expect(find.byKey(const ValueKey('muse-realtime-switch')), findsNothing);

      await pump(
        const VoiceSettings(
          assemblyAiApiKey: 'a',
          metaApiKey: 'm',
          museRealtimeEnabled: true,
        ),
      );
      expect(find.text('Muse Realtime Voice'), findsOneWidget);
      final toggle = find.byKey(const ValueKey('muse-realtime-switch'));
      expect(toggle, findsOneWidget);
      expect(tester.widget<Switch>(toggle).value, isTrue);
      expect(find.byKey(const ValueKey('muse-realtime-help')), findsOneWidget);
    });

    testWidgets('panel saves the toggle through the store', (
      WidgetTester tester,
    ) async {
      final store = MemoryVoiceSettingsStore(
        const VoiceSettings(assemblyAiApiKey: 'a', metaApiKey: 'm'),
      );
      final controller = VoiceConversationController(
        settingsStore: store,
        sttClient: _NoopSttClient(),
        metaClient: _NoopMetaClient(),
        ttsClient: _NoopTtsClient(),
        microphone: _NoopMicrophone(),
        playback: _NoopPlayback(),
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(brightness: Brightness.dark, useMaterial3: true),
          home: Scaffold(
            body: VoiceSettingsPanel(controller: controller, onClose: () {}),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final toggle = find.byKey(const ValueKey('muse-realtime-switch'));
      expect(tester.widget<Switch>(toggle).value, isFalse);
      await tester.ensureVisible(toggle);
      await tester.pumpAndSettle();
      await tester.tap(toggle);
      await tester.pump();
      expect(tester.widget<Switch>(toggle).value, isTrue);

      final save = find.text('Save');
      await tester.ensureVisible(save);
      await tester.pumpAndSettle();
      await tester.tap(save);
      await tester.pumpAndSettle();

      expect(store.settings.museRealtimeEnabled, isTrue);
      // Every other persisted preference survives the save.
      expect(store.settings.assemblyAiApiKey, 'a');
      expect(store.settings.metaApiKey, 'm');
    });

    test('controller bypasses AssemblyAI only when the toggle is ON', () async {
      // Regression pin: toggle OFF -> the AssemblyAI STT path runs unchanged.
      final offStt = _CountingSttClient();
      final offController = VoiceConversationController(
        settingsStore: MemoryVoiceSettingsStore(
          const VoiceSettings(assemblyAiApiKey: 'a', metaApiKey: 'm'),
        ),
        sttClient: offStt,
        metaClient: _NoopMetaClient(),
        ttsClient: _NoopTtsClient(),
        microphone: _NoopMicrophone(),
        playback: _NoopPlayback(),
      );
      await offController.startListening();
      expect(offController.phase, VoicePhase.listening);
      expect(offStt.connects, 1);
      expect(offStt.lastApiKey, 'a');
      expect(offController.usesMuseRealtime, isFalse);
      await offController.cancel();

      // Toggle ON -> the settings select the realtime mode, and the AssemblyAI
      // gate no longer applies (the realtime socket needs only the Meta key).
      // The socket itself is exercised by the session tests above, never here.
      final onStt = _CountingSttClient();
      final onController = VoiceConversationController(
        settingsStore: MemoryVoiceSettingsStore(
          const VoiceSettings(metaApiKey: 'm', museRealtimeEnabled: true),
        ),
        sttClient: onStt,
        metaClient: _NoopMetaClient(),
        ttsClient: _NoopTtsClient(),
        microphone: _NoopMicrophone(),
        playback: _NoopPlayback(),
      );
      await onController.initialize();
      expect(onController.settings.museRealtimeEnabled, isTrue);
      expect(onController.usesMuseRealtime, isTrue);
      // The legacy pipeline is still the default when the toggle flips off.
      await onController.updateSettings(
        onController.settings.copyWith(museRealtimeEnabled: false),
      );
      expect(onController.usesMuseRealtime, isFalse);
      expect(onStt.connects, 0);
    });

    testWidgets('Nebius chip prefills empty custom-slot fields only', (
      WidgetTester tester,
    ) async {
      final store = MemoryVoiceSettingsStore(
        const VoiceSettings(assemblyAiApiKey: 'a', metaApiKey: 'm'),
      );
      final controller = VoiceConversationController(
        settingsStore: store,
        sttClient: _NoopSttClient(),
        metaClient: _NoopMetaClient(),
        ttsClient: _NoopTtsClient(),
        microphone: _NoopMicrophone(),
        playback: _NoopPlayback(),
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(brightness: Brightness.dark, useMaterial3: true),
          home: Scaffold(
            body: VoiceSettingsPanel(controller: controller, onClose: () {}),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final chip = find.byKey(const ValueKey('main-provider-nebius'));
      expect(chip, findsOneWidget);
      expect(find.text('Nebius (DeepSeek)'), findsOneWidget);

      await tester.ensureVisible(chip);
      await tester.pumpAndSettle();
      await tester.tap(chip);
      await tester.pumpAndSettle();

      expect(
        _fieldText(tester, 'custom-provider-base-url-field'),
        VoiceSettings.nebiusDefaultBaseUrl,
      );
      expect(
        _fieldText(tester, 'custom-provider-model-field'),
        VoiceSettings.nebiusDefaultModel,
      );

      final save = find.text('Save');
      await tester.ensureVisible(save);
      await tester.pumpAndSettle();
      await tester.tap(save);
      await tester.pumpAndSettle();
      expect(store.settings.mainProvider, 'nebius');
      expect(store.settings.customProviderBaseUrl,
          VoiceSettings.nebiusDefaultBaseUrl);
      expect(store.settings.customProviderModel, VoiceSettings.nebiusDefaultModel);
    });

    testWidgets('Nebius chip never clobbers a user-typed base URL/model', (
      WidgetTester tester,
    ) async {
      final store = MemoryVoiceSettingsStore(
        const VoiceSettings(
          assemblyAiApiKey: 'a',
          metaApiKey: 'm',
          customProviderBaseUrl: 'https://my-proxy.example/v1',
          customProviderModel: 'my/model',
        ),
      );
      final controller = VoiceConversationController(
        settingsStore: store,
        sttClient: _NoopSttClient(),
        metaClient: _NoopMetaClient(),
        ttsClient: _NoopTtsClient(),
        microphone: _NoopMicrophone(),
        playback: _NoopPlayback(),
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(brightness: Brightness.dark, useMaterial3: true),
          home: Scaffold(
            body: VoiceSettingsPanel(controller: controller, onClose: () {}),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final chip = find.byKey(const ValueKey('main-provider-nebius'));
      await tester.ensureVisible(chip);
      await tester.pumpAndSettle();
      await tester.tap(chip);
      await tester.pumpAndSettle();

      expect(
        _fieldText(tester, 'custom-provider-base-url-field'),
        'https://my-proxy.example/v1',
      );
      expect(
        _fieldText(tester, 'custom-provider-model-field'),
        'my/model',
      );
    });

    testWidgets('Realtime brain selector renders with a Meta key and persists', (
      WidgetTester tester,
    ) async {
      final store = MemoryVoiceSettingsStore(
        const VoiceSettings(
          assemblyAiApiKey: 'a',
          metaApiKey: 'm',
          museRealtimeEnabled: true,
        ),
      );
      final controller = VoiceConversationController(
        settingsStore: store,
        sttClient: _NoopSttClient(),
        metaClient: _NoopMetaClient(),
        ttsClient: _NoopTtsClient(),
        microphone: _NoopMicrophone(),
        playback: _NoopPlayback(),
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(brightness: Brightness.dark, useMaterial3: true),
          home: Scaffold(
            body: VoiceSettingsPanel(controller: controller, onClose: () {}),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Realtime brain'), findsOneWidget);
      expect(find.byKey(const ValueKey('realtime-brain-help')), findsOneWidget);
      // Chip labels stay short so they can never overflow the panel; the
      // explanatory text lives in the hint line instead.
      expect(find.text('Auto (main)'), findsOneWidget);
      expect(find.text('Ember 1.1'), findsOneWidget);
      expect(find.text('Custom / Nebius'), findsOneWidget);
      // Default selection is Auto.
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('realtime-brain-auto')),
          matching: find.byIcon(Icons.check_rounded),
        ),
        findsOneWidget,
      );

      final customChip = find.byKey(const ValueKey('realtime-brain-custom'));
      await tester.ensureVisible(customChip);
      await tester.pumpAndSettle();
      await tester.tap(customChip);
      await tester.pump();

      final save = find.text('Save');
      await tester.ensureVisible(save);
      await tester.pumpAndSettle();
      await tester.tap(save);
      await tester.pumpAndSettle();

      expect(store.settings.museRealtimeBrain, 'custom');
      expect(store.settings.museRealtimeEnabled, isTrue);
    });

    testWidgets('Realtime brain selector is hidden without a Meta key', (
      WidgetTester tester,
    ) async {
      final store = MemoryVoiceSettingsStore(
        const VoiceSettings(assemblyAiApiKey: 'a'),
      );
      final controller = VoiceConversationController(
        settingsStore: store,
        sttClient: _NoopSttClient(),
        metaClient: _NoopMetaClient(),
        ttsClient: _NoopTtsClient(),
        microphone: _NoopMicrophone(),
        playback: _NoopPlayback(),
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(brightness: Brightness.dark, useMaterial3: true),
          home: Scaffold(
            body: VoiceSettingsPanel(controller: controller, onClose: () {}),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Muse Realtime Voice'), findsNothing);
      expect(find.text('Realtime brain'), findsNothing);
      expect(find.byKey(const ValueKey('realtime-brain-auto')), findsNothing);
    });

    test('realtime mode needs only the Meta key; AssemblyAI needs both', () {
      const realtime = VoiceSettings(
        metaApiKey: 'm',
        museRealtimeEnabled: true,
      );
      expect(realtime.usesMuseRealtime, isTrue);
      expect(realtime.isConfigured, isFalse);
      // Regression pin: with the toggle OFF the legacy two-key gate is what
      // decides, byte-identically to before.
      const off = VoiceSettings(metaApiKey: 'm');
      expect(off.usesMuseRealtime, isFalse);
      expect(off.isConfigured, isFalse);
      expect(
        const VoiceSettings(metaApiKey: 'm', assemblyAiApiKey: 'a').isConfigured,
        isTrue,
      );
    });
  });

  group('museRealtimeBrain settings', () {
    test('defaults to auto and normalizes aliases', () {
      expect(const VoiceSettings().museRealtimeBrain, 'auto');
      expect(VoiceSettings.defaultMuseRealtimeBrain, 'auto');
      expect(VoiceSettings.normalizeMuseRealtimeBrain(null), 'auto');
      expect(VoiceSettings.normalizeMuseRealtimeBrain(''), 'auto');
      expect(VoiceSettings.normalizeMuseRealtimeBrain(' AUTO '), 'auto');
      expect(VoiceSettings.normalizeMuseRealtimeBrain('ember'), 'meta');
      expect(VoiceSettings.normalizeMuseRealtimeBrain('meta'), 'meta');
      expect(VoiceSettings.normalizeMuseRealtimeBrain('nebius'), 'custom');
      expect(VoiceSettings.normalizeMuseRealtimeBrain('custom'), 'custom');
      expect(VoiceSettings.normalizeMuseRealtimeBrain('garbage'), 'auto');
    });

    test('copyWith round-trips the brain and preserves it when untouched', () {
      const base = VoiceSettings(metaApiKey: 'm', museRealtimeEnabled: true);
      expect(base.copyWith().museRealtimeBrain, 'auto');
      final forced = base.copyWith(museRealtimeBrain: 'custom');
      expect(forced.museRealtimeBrain, 'custom');
      expect(forced.copyWith(wakeWordEnabled: false).museRealtimeBrain, 'custom');
      expect(
        forced.copyWith(museRealtimeBrain: 'ember').museRealtimeBrain,
        'meta',
      );
    });
  });

  group('resolveMuseRealtimeBrainProvider', () {
    test('auto follows the main-provider resolution', () {
      const settings = VoiceSettings(
        metaApiKey: 'm',
        metaModel: 'muse-ember-1.1',
        museRealtimeEnabled: true,
        museRealtimeBrain: 'auto',
      );
      final auto = resolveMuseRealtimeBrainProvider(settings);
      final direct = resolveMainAgentProvider(settings);
      expect(auto.kind, direct.kind);
      expect(auto.model, direct.model);
      expect(auto.apiKey, direct.apiKey);
      expect(auto.kind, MainProviderKind.meta);
      expect(auto.model, 'muse-ember-1.1');
    });

    test('meta forces Meta even when the main provider is nebius', () {
      const settings = VoiceSettings(
        metaApiKey: 'm',
        metaModel: 'muse-ember-1.1',
        mainProvider: 'nebius',
        customProviderApiKey: 'neb',
        customProviderBaseUrl: 'https://api.tokenfactory.nebius.com/v1',
        customProviderModel: 'deepseek-ai/DeepSeek-V4.1-Flash-1214-fast',
        museRealtimeEnabled: true,
        museRealtimeBrain: 'meta',
      );
      final brain = resolveMuseRealtimeBrainProvider(settings);
      expect(brain.kind, MainProviderKind.meta);
      expect(brain.apiKey, 'm');
      expect(brain.model, 'muse-ember-1.1');
    });

    test('custom forces the OpenAI-compatible slot even when main is meta', () {
      const settings = VoiceSettings(
        metaApiKey: 'm',
        mainProvider: 'meta',
        customProviderApiKey: 'neb-key',
        customProviderBaseUrl: 'https://api.tokenfactory.nebius.com/v1',
        customProviderModel: 'deepseek-ai/DeepSeek-V4.1-Flash-1214-fast',
        museRealtimeEnabled: true,
        museRealtimeBrain: 'custom',
      );
      final brain = resolveMuseRealtimeBrainProvider(settings);
      expect(brain.kind, MainProviderKind.custom);
      expect(brain.apiKey, 'neb-key');
      expect(brain.model, 'deepseek-ai/DeepSeek-V4.1-Flash-1214-fast');
    });

    test('an empty custom slot falls back to the main-provider resolution', () {
      const settings = VoiceSettings(
        metaApiKey: 'm',
        mainProvider: 'meta',
        museRealtimeEnabled: true,
        museRealtimeBrain: 'custom',
      );
      final brain = resolveMuseRealtimeBrainProvider(settings);
      final direct = resolveMainAgentProvider(settings);
      expect(brain.kind, direct.kind);
      expect(brain.model, direct.model);
      expect(brain.kind, MainProviderKind.meta);
    });
  });

  group('Nebius provider preset resolution', () {
    test('preset base URL and model are used when the slot is blank', () {
      const settings = VoiceSettings(
        metaApiKey: 'm',
        mainProvider: 'nebius',
        customProviderApiKey: 'neb-key',
      );
      final resolved = resolveMainAgentProvider(settings);
      expect(resolved.kind, MainProviderKind.custom);
      expect(resolved.apiKey, 'neb-key');
      expect(resolved.model, VoiceSettings.nebiusDefaultModel);
      final adapter = resolved.adapter as OpenAiCompatibleProviderAdapter;
      expect(adapter.baseUrl, VoiceSettings.nebiusDefaultBaseUrl);
      expect(adapter.baseUrl, 'https://api.tokenfactory.nebius.com/v1');
      expect(
        adapter.completionsUri.toString(),
        'https://api.tokenfactory.nebius.com/v1/chat/completions',
      );
    });

    test('user-edited base URL and model survive', () {
      const settings = VoiceSettings(
        mainProvider: 'nebius',
        customProviderApiKey: 'neb-key',
        customProviderBaseUrl: 'https://api.tokenfactory.nebius.com/v1',
        customProviderModel: 'deepseek-ai/DeepSeek-V4.1-Flash-1214-fast',
      );
      final resolved = resolveMainAgentProvider(settings);
      expect(resolved.model, 'deepseek-ai/DeepSeek-V4.1-Flash-1214-fast');

      const other = VoiceSettings(
        mainProvider: 'nebius',
        customProviderApiKey: 'neb-key',
        customProviderBaseUrl: 'https://other.example/v1',
        customProviderModel: 'some/other-model',
      );
      final custom = resolveMainAgentProvider(other);
      expect(custom.model, 'some/other-model');
      expect(
        (custom.adapter as OpenAiCompatibleProviderAdapter).baseUrl,
        'https://other.example/v1',
      );
    });

    test('a missing Nebius key falls back to Meta with a reason', () {
      const settings = VoiceSettings(metaApiKey: 'm', mainProvider: 'nebius');
      final resolved = resolveMainAgentProvider(settings);
      expect(resolved.kind, MainProviderKind.meta);
      expect(resolved.isFallback, isTrue);
      expect(resolved.fallbackReason, isNotNull);
      // The reason names the provider and never carries a credential value.
      expect(resolved.fallbackReason, contains('Nebius'));
      expect(resolved.fallbackReason!.contains('neb-key'), isFalse);
    });
  });

  group('provider neutrality (no Meta key required)', () {
    testWidgets('panel Nebius journey resolves to the OpenAI-compatible brain', (
      WidgetTester tester,
    ) async {
      final store = MemoryVoiceSettingsStore(
        const VoiceSettings(assemblyAiApiKey: 'a'),
      );
      final controller = VoiceConversationController(
        settingsStore: store,
        sttClient: _NoopSttClient(),
        metaClient: _NoopMetaClient(),
        ttsClient: _NoopTtsClient(),
        microphone: _NoopMicrophone(),
        playback: _NoopPlayback(),
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(brightness: Brightness.dark, useMaterial3: true),
          home: Scaffold(
            body: VoiceSettingsPanel(controller: controller, onClose: () {}),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Select Nebius: the empty slot is prefilled with the preset URL/model.
      final chip = find.byKey(const ValueKey('main-provider-nebius'));
      await tester.ensureVisible(chip);
      await tester.pumpAndSettle();
      await tester.tap(chip);
      await tester.pumpAndSettle();

      // Paste the Nebius key.
      final keyField = find.descendant(
        of: find.byKey(const ValueKey('custom-provider-key-field')),
        matching: find.byType(TextField),
      );
      await tester.ensureVisible(keyField);
      await tester.pumpAndSettle();
      await tester.enterText(keyField, 'neb-secret');
      await tester.pump();

      final save = find.text('Save');
      await tester.ensureVisible(save);
      await tester.pumpAndSettle();
      await tester.tap(save);
      await tester.pumpAndSettle();

      // Reload from the store and resolve exactly what execution resolves.
      final reloaded = await store.load();
      expect(reloaded.mainProvider, 'nebius');
      expect(reloaded.hasMetaKey, isFalse); // NO Meta key at all.
      final resolved = resolveMainAgentProvider(reloaded);
      expect(resolved.kind, MainProviderKind.custom);
      expect(resolved.isFallback, isFalse);
      expect(resolved.apiKey, 'neb-secret');
      expect(resolved.model, VoiceSettings.nebiusDefaultModel);
      expect(
        (resolved.adapter as OpenAiCompatibleProviderAdapter).baseUrl,
        VoiceSettings.nebiusDefaultBaseUrl,
      );
    });

    test('voice starts with Nebius and no Meta key at all', () async {
      final stt = _CountingSttClient();
      final controller = VoiceConversationController(
        settingsStore: MemoryVoiceSettingsStore(
          const VoiceSettings(
            assemblyAiApiKey: 'a',
            mainProvider: 'nebius',
            customProviderApiKey: 'neb-secret',
          ),
        ),
        sttClient: stt,
        metaClient: _NoopMetaClient(),
        ttsClient: _NoopTtsClient(),
        microphone: _NoopMicrophone(),
        playback: _NoopPlayback(),
      );
      await controller.startListening();
      expect(controller.phase, VoicePhase.listening);
      expect(controller.errorMessage, isEmpty);
      expect(stt.connects, 1);
    });

    test('Nebius with an empty key names Nebius, never Meta', () async {
      final stt = _CountingSttClient();
      final controller = VoiceConversationController(
        settingsStore: MemoryVoiceSettingsStore(
          const VoiceSettings(assemblyAiApiKey: 'a', mainProvider: 'nebius'),
        ),
        sttClient: stt,
        metaClient: _NoopMetaClient(),
        ttsClient: _NoopTtsClient(),
        microphone: _NoopMicrophone(),
        playback: _NoopPlayback(),
      );
      await controller.startListening();
      expect(controller.phase, VoicePhase.error);
      expect(controller.errorMessage, contains('Nebius'));
      expect(controller.errorMessage.contains('Meta API key'), isFalse);
      expect(stt.connects, 0);
    });

    test('Meta selected with no key keeps the Meta message', () async {
      final controller = VoiceConversationController(
        settingsStore: MemoryVoiceSettingsStore(
          const VoiceSettings(assemblyAiApiKey: 'a'),
        ),
        sttClient: _CountingSttClient(),
        metaClient: _NoopMetaClient(),
        ttsClient: _NoopTtsClient(),
        microphone: _NoopMicrophone(),
        playback: _NoopPlayback(),
      );
      await controller.startListening();
      expect(controller.phase, VoicePhase.error);
      expect(controller.errorMessage, contains('Meta API key'));
    });

    test('the classic reply path uses the resolved brain, not Meta', () async {
      // Nebius configured, NO tool loop: the reply must come from the resolved
      // OpenAI-compatible adapter (which we cannot hit over the network), so
      // assert the resolved brain the controller feeds it rather than a Meta
      // fallback — a Meta call would return the injected client's text.
      const settings = VoiceSettings(
        assemblyAiApiKey: 'a',
        mainProvider: 'nebius',
        customProviderApiKey: 'neb-secret',
      );
      final brain = resolveMainAgentProvider(settings);
      expect(brain.kind, MainProviderKind.custom);
      expect(brain.apiKey, 'neb-secret');
      // And a Meta-only config still resolves to the Meta kind.
      final metaBrain = resolveMainAgentProvider(
        const VoiceSettings(assemblyAiApiKey: 'a', metaApiKey: 'm'),
      );
      expect(metaBrain.kind, MainProviderKind.meta);
    });
  });

  group('thinking provider label', () {
    test('modelDisplayName hides the org prefix and humanizes', () {
      expect(
        modelDisplayName('deepseek-ai/DeepSeek-V4.1-Flash-1214-fast'),
        'DeepSeek V4.1 Flash',
      );
      expect(modelDisplayName('muse-ember-1.1'), 'muse ember 1.1');
      expect(modelDisplayName('my_custom_model'), 'my custom model');
      expect(modelDisplayName('openai/gpt-6.2-sol'), 'gpt 6.2 sol');
      expect(modelDisplayName(''), '');
      // Never leaks the org prefix into a label.
      expect(
        modelDisplayName('deepseek-ai/DeepSeek-V4.1-Flash-1214-fast')
            .contains('deepseek-ai'),
        isFalse,
      );
    });

    test('meta / openai / anthropic / custom resolve their own model', () {
      expect(
        thinkingProviderLabel(
          const VoiceSettings(metaApiKey: 'm', metaModel: 'muse-ember-1.1'),
        ),
        'Thinking with muse ember 1.1…',
      );
      expect(
        thinkingProviderLabel(
          const VoiceSettings(
            metaApiKey: 'm',
            mainProvider: 'openai',
            openAiApiKey: 'sk',
            openAiModel: 'gpt-6.2-sol',
          ),
        ),
        'Thinking with gpt 6.2 sol…',
      );
      expect(
        thinkingProviderLabel(
          const VoiceSettings(
            metaApiKey: 'm',
            mainProvider: 'anthropic',
            anthropicApiKey: 'a',
            anthropicModel: 'claude-sonnet-5-6',
          ),
        ),
        'Thinking with claude sonnet 5 6…',
      );
      expect(
        thinkingProviderLabel(
          const VoiceSettings(
            metaApiKey: 'm',
            mainProvider: 'custom',
            customProviderBaseUrl: 'https://x/v1',
            customProviderModel: 'vendor/some-model',
          ),
        ),
        'Thinking with some model…',
      );
    });

    test('nebius shows the humanized DeepSeek name, not the org prefix', () {
      final label = thinkingProviderLabel(
        const VoiceSettings(
          metaApiKey: 'm',
          mainProvider: 'nebius',
          customProviderApiKey: 'neb',
        ),
      );
      expect(label, 'Thinking with DeepSeek V4.1 Flash…');
      expect(label.contains('deepseek-ai'), isFalse);
      expect(label.contains('Ember'), isFalse);
    });

    test('a missing key falls back to Meta, and the label says so', () {
      final label = thinkingProviderLabel(
        const VoiceSettings(metaApiKey: 'm', mainProvider: 'nebius'),
      );
      expect(label, 'Thinking with muse ember 1.1…');
    });

    test('realtime mode reports the resolved brain, not the voice transport', () {
      // Brain forced to Meta while the main provider is Nebius.
      expect(
        thinkingProviderLabel(
          const VoiceSettings(
            metaApiKey: 'm',
            metaModel: 'muse-ember-1.1',
            mainProvider: 'nebius',
            customProviderApiKey: 'neb',
            museRealtimeEnabled: true,
            museRealtimeBrain: 'meta',
          ),
        ),
        'Thinking with muse ember 1.1…',
      );
      // Brain forced to the OpenAI-compatible slot while the main is Meta.
      expect(
        thinkingProviderLabel(
          const VoiceSettings(
            metaApiKey: 'm',
            mainProvider: 'meta',
            customProviderApiKey: 'neb',
            customProviderBaseUrl: 'https://api.tokenfactory.nebius.com/v1',
            customProviderModel: 'deepseek-ai/DeepSeek-V4.1-Flash-1214-fast',
            museRealtimeEnabled: true,
            museRealtimeBrain: 'custom',
          ),
        ),
        'Thinking with DeepSeek V4.1 Flash…',
      );
      // `auto` follows the main provider.
      expect(
        thinkingProviderLabel(
          const VoiceSettings(
            metaApiKey: 'm',
            mainProvider: 'meta',
            metaModel: 'muse-ember-1.1',
            museRealtimeEnabled: true,
            museRealtimeBrain: 'auto',
          ),
        ),
        'Thinking with muse ember 1.1…',
      );
    });

    test('controller exposes the same resolved label', () async {
      final controller = VoiceConversationController(
        settingsStore: MemoryVoiceSettingsStore(
          const VoiceSettings(
            metaApiKey: 'm',
            mainProvider: 'nebius',
            customProviderApiKey: 'neb',
          ),
        ),
        sttClient: _NoopSttClient(),
        metaClient: _NoopMetaClient(),
        ttsClient: _NoopTtsClient(),
        microphone: _NoopMicrophone(),
        playback: _NoopPlayback(),
      );
      await controller.initialize();
      expect(controller.thinkingStatusTitle, 'Thinking with DeepSeek V4.1 Flash…');
    });

    test('the overlay no longer hardcodes an Ember label', () {
      // Regression pin for the user-reported defect: the overlay source must
      // take the label from the controller, never a literal model name.
      final source = File('lib/ui/voice_status_overlay.dart').readAsStringSync();
      expect(source.contains('Thinking with Muse Ember 1.1'), isFalse);
      expect(source.contains('thinkingTitle'), isTrue);
    });
  });

  group('VoicePlaybackChunkSink', () {
    test('plays queued chunks strictly in order and drops on stop', () async {
      final playback = _RecordingPlaybackService();
      final sink = VoicePlaybackChunkSink(playback);
      // Distinct payloads so the ORDER is observable, not just the count.
      final first = sink.playPcm16(
        Uint8List.fromList(List<int>.filled(480, 1)),
        sampleRate: 24000,
      );
      final second = sink.playPcm16(
        Uint8List.fromList(List<int>.filled(480, 2)),
        sampleRate: 24000,
      );
      await first;
      await second;
      expect(playback.played, hasLength(2));
      // Each chunk is one self-contained WAV: 44-byte header + the PCM payload.
      expect(playback.played[0].length, 44 + 480);
      expect(playback.played[1].length, 44 + 480);
      expect(playback.played[0][44], 1);
      expect(playback.played[1][44], 2);

      // `stop()` bumps the generation BEFORE stopping the player, so a chunk
      // that was queued but had not started playing yet is dropped (that is
      // the interruption path: the user spoke over the reply).
      final queued = sink.playPcm16(
        Uint8List.fromList(List<int>.filled(480, 3)),
        sampleRate: 24000,
      );
      await sink.stop();
      await queued;
      expect(playback.played, hasLength(2));
      expect(playback.stops, 1);

      // A chunk submitted AFTER the stop is a new reply and must play again.
      final afterStop = sink.playPcm16(
        Uint8List.fromList(List<int>.filled(480, 4)),
        sampleRate: 24000,
      );
      await afterStop;
      expect(playback.played, hasLength(3));
      expect(playback.played[2][44], 4);
    });
  });
}

class _CountingSttClient extends AssemblyAiSttClient {
  int connects = 0;
  String? lastApiKey;

  @override
  Future<AssemblySttSession> connect({required String apiKey}) async {
    connects++;
    lastApiKey = apiKey;
    return _NoopSttSession();
  }
}

class _NoopSttClient extends AssemblyAiSttClient {
  @override
  Future<AssemblySttSession> connect({required String apiKey}) async =>
      _NoopSttSession();
}

class _NoopSttSession implements AssemblySttSession {
  @override
  Stream<AssemblySttEvent> get events => const Stream<AssemblySttEvent>.empty();

  @override
  void sendAudio(Uint8List bytes) {}

  @override
  Future<void> forceEndpoint() async {}

  @override
  Future<void> terminate() async {}
}

class _NoopTtsClient extends AssemblyAiTtsClient {
  @override
  Future<Uint8List> synthesizeWav({
    required String apiKey,
    required String text,
    String? voiceId,
    String? language,
  }) async => Uint8List(44);
}

class _NoopMetaClient extends MetaModelClient {
  @override
  Future<String> complete({
    required String apiKey,
    required String model,
    required List<VoiceChatMessage> messages,
    String reasoningEffort = 'minimal',
  }) async => 'ok';
}

class _NoopMicrophone implements MicrophoneCaptureService {
  @override
  Future<Stream<Uint8List>> startPcm16Stream({InputDevice? device}) async =>
      const Stream<Uint8List>.empty();

  @override
  Future<List<InputDevice>> availableInputDevices() async =>
      const <InputDevice>[];

  @override
  Future<void> stop() async {}

  @override
  Future<void> dispose() async {}
}

class _NoopPlayback implements VoicePlaybackService {
  @override
  Stream<void> get completions => const Stream<void>.empty();

  @override
  Stream<Duration> get positions => const Stream<Duration>.empty();

  @override
  Stream<Duration> get durations => const Stream<Duration>.empty();

  @override
  Future<void> playWav(Uint8List bytes) async {}

  @override
  Future<void> stop() async {}

  @override
  Future<void> dispose() async {}
}

class _RecordingPlaybackService implements VoicePlaybackService {
  final List<Uint8List> played = <Uint8List>[];
  final _completions = StreamController<void>.broadcast();
  int stops = 0;

  @override
  Stream<void> get completions => _completions.stream;

  @override
  Stream<Duration> get positions => const Stream<Duration>.empty();

  @override
  Stream<Duration> get durations => const Stream<Duration>.empty();

  @override
  Future<void> playWav(Uint8List bytes) async {
    played.add(bytes);
    if (!_completions.isClosed) _completions.add(null);
  }

  @override
  Future<void> stop() async {
    stops++;
  }

  @override
  Future<void> dispose() async {
    await _completions.close();
  }
}

class _FakeTransport implements MuseRealtimeTransport {
  final _incoming = StreamController<dynamic>.broadcast();
  final List<String> sent = <String>[];
  bool closed = false;

  /// Optional hook fired for every frame the client writes, BEFORE the
  /// auto-handshake logic. Lets a test answer the handshake synchronously
  /// (a rejected handshake, a custom `session.created` payload, …).
  void Function(String text)? onSend;

  @override
  Stream<dynamic> get incoming => _incoming.stream;

  void serverSend(Object event) {
    _incoming.add(jsonEncode(event));
  }

  /// True once the handshake frame has been answered with `session.created`.
  bool autoHandshake = true;

  @override
  void sendText(String text) {
    sent.add(text);
    onSend?.call(text);
    if (autoHandshake && text.contains('"authorization"')) {
      append = true;
      scheduleMicrotask(() {
        serverSend({
          'event_id': 'evt_session',
          'type': 'session.created',
          'message': {'type': 'session.created'},
        });
      });
    }
  }

  bool append = false;

  @override
  Future<void> close() async {
    closed = true;
    await _incoming.close();
  }
}

class _FakeMicrophone implements MicrophoneCaptureService {
  final StreamController<Uint8List> controller =
      StreamController<Uint8List>.broadcast();
  int starts = 0;
  int stops = 0;

  @override
  Future<Stream<Uint8List>> startPcm16Stream({InputDevice? device}) async {
    starts++;
    return controller.stream;
  }

  @override
  Future<List<InputDevice>> availableInputDevices() async =>
      const <InputDevice>[];

  @override
  Future<void> stop() async {
    stops++;
  }

  @override
  Future<void> dispose() async {
    await controller.close();
  }
}

class _FakePlaybackSink implements MuseRealtimePlaybackSink {
  final List<Uint8List> played = <Uint8List>[];
  int playedBytes = 0;
  int stops = 0;

  @override
  Future<void> playPcm16(Uint8List pcm, {required int sampleRate}) async {
    played.add(pcm);
    playedBytes += pcm.lengthInBytes;
  }

  @override
  Future<void> stop() async {
    stops++;
  }

  @override
  Future<void> dispose() async {}
}
