// Wake-word integration tests for `VoiceConversationController`.
//
// Everything native is faked here: a scripted `WakeWordService`, an in-memory
// STT session, a gated Meta client, a no-op TTS client, a fake playback
// service and a fake microphone. No ONNX Runtime binding, microphone or network
// call is touched.
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';
import 'package:gerald_overlay/voice/assemblyai_stt_client.dart';
import 'package:gerald_overlay/voice/assemblyai_tts_client.dart';
import 'package:gerald_overlay/voice/audio_playback_service.dart';
import 'package:gerald_overlay/voice/meta_model_client.dart';
import 'package:gerald_overlay/voice/microphone_capture_service.dart';
import 'package:gerald_overlay/voice/voice_conversation_controller.dart';
import 'package:gerald_overlay/voice/voice_settings.dart';
import 'package:gerald_overlay/voice/wake_listener_failure.dart';
import 'package:gerald_overlay/voice/wake_word_service.dart';
import 'package:record/record.dart' show InputDevice;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('VoiceConversationController wake-word wiring', () {
    test('a default controller in tests never creates a real wake service', () {
      // `FLUTTER_TEST=true` is set by the Flutter test harness, so the
      // production default is suppressed and no ONNX Runtime binding loads.
      final controller = VoiceConversationController(
        settingsStore: MemoryVoiceSettingsStore(
          const VoiceSettings(assemblyAiApiKey: 'a', metaApiKey: 'm'),
        ),
        sttClient: _FakeSttClient(),
        metaClient: _FakeMetaClient(),
        ttsClient: _FakeTtsClient(),
        microphone: _FakeMicrophone(),
        playback: _FakePlayback(),
      );
      addTearDown(controller.dispose);
      expect(controller.wakeWordService, isNull);
      expect(controller.isWakeListenerRunning, isFalse);
      expect(controller.wakeListenerState, isNull);
    });

    test('initialize starts an injected listener when enabled and idle', () async {
      final harness = _Harness();
      addTearDown(harness.dispose);
      await harness.controller.initialize();
      await pumpEventQueue();
      expect(harness.wake.starts, 1);
      expect(harness.wake.isRunning, isTrue);
    });

    test('a disabled wake word never starts the listener', () async {
      final harness = _Harness(
        settings: const VoiceSettings(
          assemblyAiApiKey: 'a',
          metaApiKey: 'm',
          wakeWordEnabled: false,
        ),
      );
      addTearDown(harness.dispose);
      await harness.controller.initialize();
      await pumpEventQueue();
      expect(harness.wake.starts, 0);
      expect(harness.controller.isWakeListenerRunning, isFalse);
    });

    test('configured threshold reaches the service before start', () async {
      final harness = _Harness(
        settings: const VoiceSettings(
          assemblyAiApiKey: 'a',
          metaApiKey: 'm',
          wakeThreshold: 0.62,
        ),
      );
      addTearDown(harness.dispose);
      await harness.controller.initialize();
      await pumpEventQueue();
      expect(harness.wake.configs.last.threshold, closeTo(0.62, 1e-9));
      expect(harness.wake.configAtStart, closeTo(0.62, 1e-9));
      // The default persisted phrase maps to the `gerald` ONNX head.
      expect(harness.wake.configs.last.modelId, 'gerald');
    });

    test('detection in idle starts listening and stops the wake mic', () async {
      final harness = _Harness();
      addTearDown(harness.dispose);
      await harness.controller.initialize();
      await pumpEventQueue();
      expect(harness.wake.isRunning, isTrue);

      harness.wake.emit('gerald');
      await pumpEventQueue();

      expect(harness.controller.phase, VoicePhase.listening);
      expect(harness.stt.connects, 1);
      expect(harness.mic.starts, 1);
      // Exclusive capture: the wake listener was released first.
      expect(harness.wake.isRunning, isFalse);
      expect(harness.wake.stops, 1);
    });

    test('duplicate detections cannot double-start a turn', () async {
      final harness = _Harness();
      addTearDown(harness.dispose);
      await harness.controller.initialize();
      await pumpEventQueue();

      harness.wake.emit('gerald');
      harness.wake.emit('gerald');
      harness.wake.emit('hey_gerald');
      await pumpEventQueue();

      expect(harness.controller.phase, VoicePhase.listening);
      expect(harness.stt.connects, 1);
      expect(harness.mic.starts, 1);
    });

    test('a failing wake handler does not suppress later detections',
        () async {
      final harness = _Harness();
      addTearDown(harness.dispose);
      final logs = <String>[];
      final previousDebugPrint = debugPrint;
      debugPrint = (String? message, {int? wrapWidth}) {
        if (message != null) logs.add(message);
      };
      addTearDown(() => debugPrint = previousDebugPrint);

      await harness.controller.initialize();
      await pumpEventQueue();
      expect(harness.wake.isRunning, isTrue);

      // The first detection throws inside `_onWakeDetection` (releasing the
      // wake microphone fails), so listening never starts for it.
      harness.wake.stopFailure = StateError('mic release blew up');
      harness.wake.emit('gerald');
      await pumpEventQueue();
      // Idle is preserved (the caller never threw into `_setError`).
      expect(harness.controller.phase, VoicePhase.idle);
      expect(harness.mic.starts, 0);
      expect(
        logs.any((line) => line.contains('wake word handling failed')),
        isTrue,
        reason: 'the failure must be logged, not swallowed silently: $logs',
      );
      // A later detection must still start listening: the serialized chain is
      // not poisoned by the failed future and the handling slot was released.
      harness.wake.stopFailure = null;
      harness.wake.emit('gerald');
      await pumpEventQueue();
      expect(harness.controller.phase, VoicePhase.listening);
      expect(harness.controller.errorMessage, isEmpty);
      expect(harness.stt.connects, 1);
      expect(harness.mic.starts, 1);
      expect(harness.wake.isRunning, isFalse);
    });

    test('detection while listening is ignored', () async {
      final harness = _Harness();
      addTearDown(harness.dispose);
      await harness.controller.initialize();
      await pumpEventQueue();
      harness.wake.emit('gerald');
      await pumpEventQueue();
      expect(harness.controller.phase, VoicePhase.listening);

      // Even if something fires while the STT mic is open, nothing happens.
      harness.wake.emit('gerald');
      await pumpEventQueue();
      expect(harness.controller.phase, VoicePhase.listening);
      expect(harness.stt.connects, 1);
      expect(harness.mic.starts, 1);
    });

    test('detection while thinking is ignored', () async {
      final harness = _Harness(metaGated: true);
      addTearDown(harness.dispose);
      await harness.controller.initialize();
      await pumpEventQueue();
      harness.wake.emit('gerald');
      await pumpEventQueue();
      expect(harness.controller.phase, VoicePhase.listening);

      harness.stt.emit('Hello.');
      final send = harness.controller.stopListeningAndSend();
      await harness.meta.started.future;
      expect(harness.controller.phase, VoicePhase.thinking);
      expect(harness.wake.isRunning, isFalse);

      harness.wake.emit('gerald');
      await pumpEventQueue();
      expect(harness.controller.phase, VoicePhase.thinking);
      expect(harness.mic.starts, 1);
      expect(harness.stt.connects, 1);

      harness.meta.release();
      await send;
    });

    test('detection during speaking is dropped (self-wake exclusion)',
        () async {
      final harness = _Harness(metaGated: true);
      addTearDown(harness.dispose);
      await harness.controller.initialize();
      await pumpEventQueue();

      // Drive one full turn into `speaking`.
      harness.wake.emit('gerald');
      await pumpEventQueue();
      harness.stt.emit('Hello.');
      final send = harness.controller.stopListeningAndSend();
      await harness.meta.started.future;
      harness.meta.release();
      await Future<void>.delayed(const Duration(milliseconds: 800));
      expect(harness.controller.phase, VoicePhase.speaking);
      expect(harness.playback.playing, isTrue);
      // Gerald's own TTS output is the wake word's acoustic input: the wake
      // listener must be OFF for the whole `speaking` phase.
      await pumpEventQueue();
      expect(harness.wake.isRunning, isFalse);
      final startsInSpeaking = harness.wake.starts;
      final stopsInSpeaking = harness.playback.stops;

      // The reply itself says "Gerald": the leaked detection must not cut the
      // reply off and must not start a recording turn.
      harness.wake.emit('gerald');
      harness.wake.emit('hey_gerald');
      await pumpEventQueue();

      expect(harness.controller.phase, VoicePhase.speaking);
      expect(harness.playback.playing, isTrue);
      expect(harness.playback.stops, stopsInSpeaking);
      expect(harness.controller.assistantText, 'Spoken reply.');
      expect(harness.wake.starts, startsInSpeaking);
      expect(harness.mic.starts, 1);
      expect(harness.stt.connects, 1);
      await send;
    });
  });

  group('VoiceConversationController wake listener lifecycle', () {
    test('listener stops through listening/thinking/speaking, resumes after '
        'the post-speech cooldown', () async {
      final harness = _Harness();
      addTearDown(harness.dispose);
      await harness.controller.initialize();
      await pumpEventQueue();
      expect(harness.wake.isRunning, isTrue);

      await harness.controller.startListening();
      expect(harness.controller.phase, VoicePhase.listening);
      expect(harness.wake.isRunning, isFalse);

      harness.stt.emit('What time is it?');
      final send = harness.controller.stopListeningAndSend();
      await Future<void>.delayed(const Duration(milliseconds: 800));
      expect(harness.controller.phase, VoicePhase.speaking);
      // Suspended while speaking: Gerald's own TTS is the wake word's input.
      await pumpEventQueue();
      expect(harness.wake.isRunning, isFalse);

      // Playback completes -> idle, but the room echo tail keeps the listener
      // off for the cooldown first.
      harness.playback.complete();
      await pumpEventQueue();
      expect(harness.controller.phase, VoicePhase.idle);
      expect(harness.wake.isRunning, isFalse);

      await Future<void>.delayed(
        kWakeRearmAfterSpeechMs + const Duration(milliseconds: 300),
      );
      await pumpEventQueue();
      expect(
        harness.wake.isRunning,
        isTrue,
        reason: 'the listener re-arms after the post-speech cooldown',
      );
      await send;
    });

    test('Caps Lock start (plain startListening) releases the wake mic first',
        () async {
      final harness = _Harness();
      addTearDown(harness.dispose);
      await harness.controller.initialize();
      await pumpEventQueue();
      expect(harness.wake.isRunning, isTrue);

      await harness.controller.startListening();
      expect(harness.controller.phase, VoicePhase.listening);
      expect(harness.wake.isRunning, isFalse);
      expect(harness.mic.starts, 1);
      // The wake listener's stop happened before the STT mic opened.
      expect(harness.wake.stops, greaterThanOrEqualTo(1));
    });

    test('disabling stops immediately; enabling restarts when phase permits',
        () async {
      final harness = _Harness();
      addTearDown(harness.dispose);
      await harness.controller.initialize();
      await pumpEventQueue();
      expect(harness.wake.isRunning, isTrue);

      await harness.controller.updateSettings(
        harness.controller.settings.copyWith(wakeWordEnabled: false),
      );
      await pumpEventQueue();
      expect(harness.wake.isRunning, isFalse);
      final startsAfterDisable = harness.wake.starts;

      await harness.controller.updateSettings(
        harness.controller.settings.copyWith(wakeWordEnabled: true),
      );
      await pumpEventQueue();
      expect(harness.wake.isRunning, isTrue);
      expect(harness.wake.starts, startsAfterDisable + 1);
    });

    test('enabling while listening does not steal the STT microphone', () async {
      final harness = _Harness(
        settings: const VoiceSettings(
          assemblyAiApiKey: 'a',
          metaApiKey: 'm',
          wakeWordEnabled: false,
        ),
      );
      addTearDown(harness.dispose);
      await harness.controller.initialize();
      await pumpEventQueue();

      await harness.controller.startListening();
      expect(harness.controller.phase, VoicePhase.listening);
      expect(harness.wake.starts, 0);

      await harness.controller.updateSettings(
        harness.controller.settings.copyWith(wakeWordEnabled: true),
      );
      await pumpEventQueue();
      // Listening owns the microphone: still no wake start.
      expect(harness.wake.starts, 0);
      expect(harness.wake.isRunning, isFalse);

      await harness.controller.cancel();
      await pumpEventQueue();
      expect(harness.controller.phase, VoicePhase.idle);
      expect(harness.wake.isRunning, isTrue);
    });

    test('threshold change reconfigures and applies on the next start', () async {
      final harness = _Harness();
      addTearDown(harness.dispose);
      await harness.controller.initialize();
      await pumpEventQueue();

      await harness.controller.updateSettings(
        harness.controller.settings.copyWith(wakeThreshold: 0.71),
      );
      await pumpEventQueue();
      expect(harness.wake.configs.last.threshold, closeTo(0.71, 1e-9));

      // Restart through a listening turn: the next start uses the new value.
      await harness.controller.startListening();
      await harness.controller.cancel();
      await pumpEventQueue();
      expect(harness.wake.configAtStart, closeTo(0.71, 1e-9));
    });

    test('switching the wake phrase pushes the matching model id', () async {
      final harness = _Harness();
      addTearDown(harness.dispose);
      await harness.controller.initialize();
      await pumpEventQueue();
      expect(harness.wake.configs.last.modelId, 'gerald');

      await harness.controller.updateSettings(
        harness.controller.settings.copyWith(wakeWord: 'hey_gerald'),
      );
      await pumpEventQueue();
      expect(harness.wake.configs.last.modelId, 'hey_gerald');

      // A restart (through a listening turn) starts with the new head.
      await harness.controller.startListening();
      await harness.controller.cancel();
      await pumpEventQueue();
      expect(harness.wake.modelIdAtStart, 'hey_gerald');

      // A hand-edited / legacy phrase still lands on a bundled model id.
      await harness.controller.updateSettings(
        harness.controller.settings.copyWith(wakeWord: 'Hey Gerald'),
      );
      await pumpEventQueue();
      expect(harness.wake.configs.last.modelId, 'hey_gerald');

      await harness.controller.updateSettings(
        harness.controller.settings.copyWith(wakeWord: 'Gerald'),
      );
      await pumpEventQueue();
      expect(harness.wake.configs.last.modelId, 'gerald');
    });

    test('cancel re-arms the listener once idle', () async {
      final harness = _Harness();
      addTearDown(harness.dispose);
      await harness.controller.initialize();
      await pumpEventQueue();
      await harness.controller.startListening();
      expect(harness.wake.isRunning, isFalse);

      await harness.controller.cancel();
      await pumpEventQueue();
      expect(harness.controller.phase, VoicePhase.idle);
      expect(harness.wake.isRunning, isTrue);
    });

    test('dispose releases the wake service and its subscription', () async {
      final harness = _Harness();
      await harness.controller.initialize();
      await pumpEventQueue();
      expect(harness.wake.isRunning, isTrue);

      harness.controller.dispose();
      await pumpEventQueue();
      expect(harness.wake.disposes, 1);
    });
  });

  group('VoiceConversationController proceed word', () {
    test('a transcript ending in proceed sends the cleaned text', () async {
      final harness = _Harness();
      addTearDown(harness.dispose);
      await harness.controller.initialize();
      await pumpEventQueue();
      await harness.controller.startListening();

      harness.stt.emit('What is the weather in Paris proceed');
      await Future<void>.delayed(const Duration(milliseconds: 800));
      await pumpEventQueue();

      expect(harness.meta.userMessages, contains('What is the weather in Paris'));
      expect(
        harness.meta.userMessages.any((m) => m.toLowerCase().contains('proceed')),
        isFalse,
      );
      expect(harness.controller.phase, VoicePhase.speaking);
    });

    test('repeated trailing proceed words are stripped', () async {
      final harness = _Harness();
      addTearDown(harness.dispose);
      await harness.controller.initialize();
      await pumpEventQueue();
      await harness.controller.startListening();

      harness.stt.emit('Book the flight proceed proceed');
      await Future<void>.delayed(const Duration(milliseconds: 800));
      await pumpEventQueue();

      expect(harness.meta.userMessages, contains('Book the flight'));
    });

    test('proceed in the middle of a sentence does not trigger', () async {
      final harness = _Harness();
      addTearDown(harness.dispose);
      await harness.controller.initialize();
      await pumpEventQueue();
      await harness.controller.startListening();

      harness.stt.emit('proceed to the next step please');
      await pumpEventQueue();
      // Still listening: no send happened.
      expect(harness.controller.phase, VoicePhase.listening);
      expect(harness.meta.userMessages, isEmpty);

      // A later trailing proceed still works and strips only that trailing word.
      harness.stt.emit('and then confirm proceed');
      await Future<void>.delayed(const Duration(milliseconds: 800));
      await pumpEventQueue();
      expect(
        harness.meta.userMessages.single,
        'proceed to the next step please and then confirm',
      );
    });

    test('proceed alone stops capture without sending a bogus turn', () async {
      final harness = _Harness();
      addTearDown(harness.dispose);
      await harness.controller.initialize();
      await pumpEventQueue();
      await harness.controller.startListening();

      harness.stt.emit('Proceed.');
      await Future<void>.delayed(const Duration(milliseconds: 800));
      await pumpEventQueue();

      expect(harness.meta.userMessages, isEmpty);
      expect(harness.controller.phase, VoicePhase.idle);
      expect(harness.controller.errorMessage, isEmpty);
      // Wake listener re-armed after the silent turn.
      expect(harness.wake.isRunning, isTrue);
    });

    test('a leading wake word is stripped from the sent transcript', () async {
      final harness = _Harness();
      addTearDown(harness.dispose);
      await harness.controller.initialize();
      await pumpEventQueue();
      await harness.controller.startListening();

      // The trailing `proceed` is the send trigger; a bare final transcript
      // with no trigger word is never auto-sent (only a trailing proceed word
      // or Caps Lock ends a turn), so the wake-word prefix has to be observed
      // on a turn that actually sends.
      harness.stt.emit('Gerald what time is it proceed');
      await Future<void>.delayed(const Duration(milliseconds: 800));
      await pumpEventQueue();

      expect(harness.meta.userMessages, contains('what time is it'));
    });

    test('a leading wake word is stripped on the Caps Lock send path', () async {
      final harness = _Harness();
      addTearDown(harness.dispose);
      await harness.controller.initialize();
      await pumpEventQueue();
      await harness.controller.startListening();

      harness.stt.emit('Gerald what time is it');
      await pumpEventQueue();
      // Caps Lock path: explicit send with the final transcript.
      final send = harness.controller.stopListeningAndSend();
      await Future<void>.delayed(const Duration(milliseconds: 800));
      await pumpEventQueue();
      await send;

      expect(harness.meta.userMessages, contains('what time is it'));
    });

    test('a partial ending in proceed triggers the send too', () async {
      final harness = _Harness();
      addTearDown(harness.dispose);
      await harness.controller.initialize();
      await pumpEventQueue();
      await harness.controller.startListening();

      harness.stt.emitPartial('Turn on the lights');
      harness.stt.emitPartial('Turn on the lights proceed');
      await Future<void>.delayed(const Duration(milliseconds: 800));
      await pumpEventQueue();

      expect(harness.meta.userMessages, contains('Turn on the lights'));
      expect(harness.controller.phase, VoicePhase.speaking);
    });
  });

  group('app.dart approval coordinator wiring', () {
    test('GeraldCompanionShell passes its coordinator to the controller', () {
      // `GeraldCompanionShell` mounts the 3D viewport/GPU engine, so the shell
      // cannot be pumped in a headless test (see test/widget_test.dart). This
      // construction-level guard reads the wiring source instead: without this
      // argument `_applyApprovalSetting()` can never reach the shell's real
      // coordinator.
      final source = File('lib/app.dart').readAsStringSync();
      final construction = RegExp(
        r'VoiceConversationController\([^;]*?\)',
        dotAll: true,
      ).allMatches(source).map((m) => m.group(0)!).toList();
      expect(construction, hasLength(1));
      expect(
        construction.single,
        contains('approvalCoordinator: _approvalCoordinator'),
      );
    });
  });
}

class _Harness {
  _Harness({VoiceSettings? settings, bool metaGated = false}) {
    wake = _FakeWakeWordService();
    stt = _FakeSttClient();
    mic = _FakeMicrophone();
    playback = _FakePlayback();
    meta = _FakeMetaClient(gated: metaGated);
    controller = VoiceConversationController(
      settingsStore: MemoryVoiceSettingsStore(
        settings ??
            const VoiceSettings(assemblyAiApiKey: 'a', metaApiKey: 'm'),
      ),
      sttClient: stt,
      metaClient: meta,
      ttsClient: _FakeTtsClient(),
      microphone: mic,
      playback: playback,
      wakeWordService: wake,
    );
  }

  late final _FakeWakeWordService wake;
  late final _FakeSttClient stt;
  late final _FakeMicrophone mic;
  late final _FakePlayback playback;
  late final _FakeMetaClient meta;
  late final VoiceConversationController controller;

  Future<void> dispose() async {
    controller.dispose();
    await pumpEventQueue();
  }
}

class _FakeWakeWordService implements WakeWordService {
  final _detections = StreamController<String>.broadcast();
  final List<WakeWordConfig> configs = [];
  double? configAtStart;
  String? modelIdAtStart;
  int starts = 0;
  int stops = 0;
  int disposes = 0;
  bool _running = false;
  WakeListenerState _state = WakeListenerState.off;

  /// When set, every `stop()` throws it (simulates a wake-handling failure).
  Object? stopFailure;

  void emit(String label) {
    if (!_detections.isClosed) _detections.add(label);
  }

  @override
  Stream<String> get detections => _detections.stream;

  @override
  bool get isRunning => _running && _state == WakeListenerState.listening;

  @override
  WakeListenerState get state => _state;

  @override
  String get lastError => '';

  @override
  WakeListenerFailure? get lastFailure => null;

  @override
  Future<void> start({InputDevice? device}) async {
    starts++;
    configAtStart = configs.isEmpty ? null : configs.last.threshold;
    modelIdAtStart = configs.isEmpty ? null : configs.last.modelId;
    _running = true;
    _state = WakeListenerState.listening;
  }

  @override
  Future<void> stop() async {
    stops++;
    final failure = stopFailure;
    if (failure != null) throw failure;
    _running = false;
    _state = WakeListenerState.off;
  }

  @override
  Future<void> dispose() async {
    disposes++;
    _running = false;
    _state = WakeListenerState.off;
    if (!_detections.isClosed) await _detections.close();
  }

  @override
  void updateConfig(WakeWordConfig config) {
    configs.add(config.normalized());
  }

  @override
  Future<List<InputDevice>> availableInputDevices() async =>
      const <InputDevice>[];

  @override
  void rememberInputDevice(InputDevice device) {}

  @override
  void forgetInputDevice() {}

  @override
  InputDevice? resolveRememberedDevice(List<InputDevice> devices) => null;
}

class _FakeSttClient extends AssemblyAiSttClient {
  int connects = 0;
  late _FakeSttSession _session;

  @override
  Future<AssemblySttSession> connect({required String apiKey}) async {
    connects++;
    _session = _FakeSttSession();
    return _session;
  }

  void emit(String transcript) {
    _session.emit(
      AssemblySttEvent(type: 'Turn', transcript: transcript, endOfTurn: true),
    );
  }

  void emitPartial(String transcript) {
    _session.emit(
      AssemblySttEvent(type: 'Turn', transcript: transcript, endOfTurn: false),
    );
  }
}

class _FakeSttSession implements AssemblySttSession {
  final _events = StreamController<AssemblySttEvent>.broadcast();
  int terminated = 0;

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
  bool playing = false;
  int stops = 0;

  void complete() {
    playing = false;
    if (!_completions.isClosed) _completions.add(null);
  }

  @override
  Stream<void> get completions => _completions.stream;

  @override
  Stream<Duration> get positions => const Stream<Duration>.empty();

  @override
  Stream<Duration> get durations => const Stream<Duration>.empty();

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
  _FakeMetaClient({this.gated = false});
  final bool gated;
  final started = Completer<void>();
  final _release = Completer<void>();
  final List<String> userMessages = [];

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
    final user = messages.lastWhere((m) => m.role == 'user');
    userMessages.add(user.content);
    if (!started.isCompleted) started.complete();
    if (gated) await _release.future;
    return 'Spoken reply.';
  }
}
