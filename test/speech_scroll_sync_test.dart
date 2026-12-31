// Speech-scroll sync: playback progress plumbing.
//
// Covers the two layers below the overlay widget:
//  * `VoicePlaybackService` exposes `positions` / `durations` (test seam; the
//    real delegation is `AudioPlayer.onPositionChanged` /
//    `AudioPlayer.onDurationChanged`, which need a platform channel).
//  * `VoiceConversationController` surfaces `speechPosition` / `speechDuration`
//    / `speechProgress` while `speaking`, drops events outside `speaking`
//    (superseded generations), and resets on completion / cancel.
import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:gerald_overlay/voice/assemblyai_stt_client.dart';
import 'package:gerald_overlay/voice/assemblyai_tts_client.dart';
import 'package:gerald_overlay/voice/audio_playback_service.dart';
import 'package:gerald_overlay/voice/meta_model_client.dart';
import 'package:gerald_overlay/voice/microphone_capture_service.dart';
import 'package:gerald_overlay/voice/voice_conversation_controller.dart';
import 'package:gerald_overlay/voice/voice_settings.dart';
import 'package:record/record.dart' show InputDevice;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('VoicePlaybackService progress streams', () {
    test('exposes the injected position and duration streams', () async {
      // A real `AudioPlayer` cannot exist under `flutter test`: its constructor
      // calls into `xyz.luan/audioplayers.global` and throws
      // MissingPluginException. That is also why the service takes the two
      // progress streams as a seam and creates its player LAZILY — this test
      // injects the streams and never touches a player at all.
      final positions = StreamController<Duration>.broadcast();
      final durations = StreamController<Duration>.broadcast();
      // `StreamController.stream` mints a FRESH `_BroadcastStream` on every
      // access, so the instance handed to the service must be captured once
      // before it can be compared by identity.
      final positionStream = positions.stream;
      final durationStream = durations.stream;
      final service = VoicePlaybackService(
        positions: positionStream,
        durations: durationStream,
      );
      addTearDown(service.dispose);
      addTearDown(() async {
        if (!positions.isClosed) await positions.close();
        if (!durations.isClosed) await durations.close();
      });

      expect(service.positions, same(positionStream));
      expect(service.durations, same(durationStream));

      // Live streams: every event is forwarded in order, and both streams
      // complete when the source closes. Awaited inside the test body so no
      // async work outlives the test (an unawaited expectation is what made
      // the earlier version report "failed after it had already completed").
      final seenPositions = expectLater(
        service.positions,
        emitsInOrder(<Object>[
          const Duration(milliseconds: 250),
          const Duration(milliseconds: 500),
          emitsDone,
        ]),
      );
      final seenDurations = expectLater(
        service.durations,
        emitsInOrder(<Object>[const Duration(seconds: 4), emitsDone]),
      );

      positions.add(const Duration(milliseconds: 250));
      positions.add(const Duration(milliseconds: 500));
      durations.add(const Duration(seconds: 4));
      await positions.close();
      await durations.close();

      await Future.wait(<Future<void>>[seenPositions, seenDurations]);
    });

    test('a service with no player never constructs one before use', () async {
      // Regression guard: the constructor and `stop()` of an unused service
      // must not boot a real AudioPlayer (the MissingPluginException leak).
      final service = VoicePlaybackService();
      addTearDown(service.dispose);
      await service.stop();
    });
  });

  group('VoiceConversationController speech progress', () {
    test('position and duration events surface while speaking', () async {
      final harness = _Harness();
      addTearDown(harness.dispose);

      await harness.startSpeaking();
      expect(harness.controller.phase, VoicePhase.speaking);
      expect(harness.controller.speechPosition, Duration.zero);
      expect(harness.controller.speechDuration, Duration.zero);
      // Unknown duration never divides by zero.
      expect(harness.controller.speechProgress, 0);

      var notifications = 0;
      harness.controller.addListener(() => notifications++);

      harness.playback.emitDuration(const Duration(seconds: 10));
      await Future<void>.delayed(Duration.zero);
      expect(harness.controller.speechDuration, const Duration(seconds: 10));
      expect(harness.controller.speechProgress, 0);
      expect(notifications, 1);

      harness.playback.emitPosition(const Duration(seconds: 5));
      await Future<void>.delayed(Duration.zero);
      expect(harness.controller.speechPosition, const Duration(seconds: 5));
      expect(harness.controller.speechProgress, closeTo(0.5, 1e-9));
      expect(notifications, 2);

      // A duplicate tick must not notify (cheap guard).
      harness.playback.emitPosition(const Duration(seconds: 5));
      await Future<void>.delayed(Duration.zero);
      expect(notifications, 2);

      // A position past the end is clamped to the duration.
      harness.playback.emitPosition(const Duration(seconds: 12));
      await Future<void>.delayed(Duration.zero);
      expect(harness.controller.speechPosition, const Duration(seconds: 10));
      expect(harness.controller.speechProgress, 1.0);
    });

    test('events outside speaking are dropped (superseded turn)', () async {
      final harness = _Harness();
      addTearDown(harness.dispose);

      // Nothing playing at all: an idle controller ignores progress events.
      harness.playback.emitDuration(const Duration(seconds: 10));
      harness.playback.emitPosition(const Duration(seconds: 4));
      await Future<void>.delayed(Duration.zero);
      expect(harness.controller.speechDuration, Duration.zero);
      expect(harness.controller.speechPosition, Duration.zero);
      expect(harness.controller.speechProgress, 0);

      await harness.startSpeaking();
      harness.playback.emitDuration(const Duration(seconds: 10));
      harness.playback.emitPosition(const Duration(seconds: 5));
      await Future<void>.delayed(Duration.zero);
      expect(harness.controller.speechProgress, closeTo(0.5, 1e-9));

      // Cancel bumps `_playbackGeneration` and leaves `speaking`: the progress
      // resets and any late tick from the abandoned playback is dropped.
      await harness.controller.cancel();
      expect(harness.controller.speechPosition, Duration.zero);
      expect(harness.controller.speechDuration, Duration.zero);
      expect(harness.controller.speechProgress, 0);

      harness.playback.emitPosition(const Duration(seconds: 9));
      harness.playback.emitDuration(const Duration(seconds: 12));
      await Future<void>.delayed(Duration.zero);
      expect(harness.controller.speechPosition, Duration.zero);
      expect(harness.controller.speechDuration, Duration.zero);
    });

    test('completion resets progress and returns to idle', () async {
      final harness = _Harness();
      addTearDown(harness.dispose);

      await harness.startSpeaking();
      harness.playback.emitDuration(const Duration(seconds: 10));
      harness.playback.emitPosition(const Duration(seconds: 6));
      await Future<void>.delayed(Duration.zero);
      expect(harness.controller.speechProgress, closeTo(0.6, 1e-9));

      harness.playback.complete();
      await Future<void>.delayed(Duration.zero);
      expect(harness.controller.phase, VoicePhase.idle);
      expect(harness.controller.speechPosition, Duration.zero);
      expect(harness.controller.speechDuration, Duration.zero);
      expect(harness.controller.speechProgress, 0);

      // Late ticks after completion must not resurface.
      harness.playback.emitPosition(const Duration(seconds: 8));
      await Future<void>.delayed(Duration.zero);
      expect(harness.controller.speechPosition, Duration.zero);
    });

    test('a new reply starts from zero progress', () async {
      final harness = _Harness();
      addTearDown(harness.dispose);

      await harness.startSpeaking();
      harness.playback.emitDuration(const Duration(seconds: 10));
      harness.playback.emitPosition(const Duration(seconds: 10));
      await Future<void>.delayed(Duration.zero);
      expect(harness.controller.speechProgress, 1.0);

      // Barge-in: TTS is cut off and a fresh listening turn starts.
      await harness.controller.interruptSpeakingAndListen();
      expect(harness.controller.speechPosition, Duration.zero);
      expect(harness.controller.speechDuration, Duration.zero);
      expect(harness.controller.speechProgress, 0);
    });
  });
}

class _Harness {
  _Harness() {
    stt = _FakeSttClient();
    playback = _FakePlayback();
    controller = VoiceConversationController(
      settingsStore: MemoryVoiceSettingsStore(
        const VoiceSettings(assemblyAiApiKey: 'a', metaApiKey: 'm'),
      ),
      sttClient: stt,
      metaClient: _FakeMetaClient(),
      ttsClient: _FakeTtsClient(),
      microphone: _FakeMic(),
      playback: playback,
    );
  }

  late final _FakeSttClient stt;
  late final _FakePlayback playback;
  late final VoiceConversationController controller;

  Future<void> startSpeaking() async {
    await controller.startListening();
    stt.emit('Tell me something.');
    final send = controller.stopListeningAndSend();
    // The real send path has a 700 ms endpoint grace before the model reply.
    await Future<void>.delayed(const Duration(milliseconds: 800));
    await send;
  }

  void dispose() {
    controller.dispose();
  }
}

class _FakeSttClient extends AssemblyAiSttClient {
  late _FakeSttSession _session;

  @override
  Future<AssemblySttSession> connect({required String apiKey}) async {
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

  void emit(AssemblySttEvent event) {
    if (!_events.isClosed) _events.add(event);
  }

  @override
  Stream<AssemblySttEvent> get events => _events.stream;

  @override
  void sendAudio(Uint8List bytes) {}

  @override
  Future<void> forceEndpoint() async {}

  @override
  Future<void> terminate() async {
    if (!_events.isClosed) await _events.close();
  }
}

class _FakeMic implements MicrophoneCaptureService {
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

class _FakePlayback implements VoicePlaybackService {
  final _completions = StreamController<void>.broadcast();
  final _positions = StreamController<Duration>.broadcast();
  final _durations = StreamController<Duration>.broadcast();

  void emitPosition(Duration position) {
    if (!_positions.isClosed) _positions.add(position);
  }

  void emitDuration(Duration duration) {
    if (!_durations.isClosed) _durations.add(duration);
  }

  void complete() {
    if (!_completions.isClosed) _completions.add(null);
  }

  @override
  Stream<void> get completions => _completions.stream;

  @override
  Stream<Duration> get positions => _positions.stream;

  @override
  Stream<Duration> get durations => _durations.stream;

  @override
  Future<void> playWav(Uint8List bytes) async {}

  @override
  Future<void> stop() async {}

  @override
  Future<void> dispose() async {
    if (!_completions.isClosed) await _completions.close();
    if (!_positions.isClosed) await _positions.close();
    if (!_durations.isClosed) await _durations.close();
  }
}

class _FakeTtsClient extends AssemblyAiTtsClient {
  @override
  Future<Uint8List> synthesizeWav({
    required String apiKey,
    required String text,
    String? voiceId,
    String? language,
  }) async {
    return Uint8List(44);
  }
}

class _FakeMetaClient extends MetaModelClient {
  @override
  Future<String> complete({
    required String apiKey,
    required String model,
    required List<VoiceChatMessage> messages,
    String reasoningEffort = 'minimal',
  }) async {
    return 'Spoken reply.';
  }
}
