// Caps Lock cancel-and-listen policy tests.
//
// The pure policy matrix and the busy override are exercised directly; the
// controller-level behaviour (a `cancel()` during `thinking` really stops the
// running turn and returns to idle, and `hasActiveTurn` stays true while work
// is in flight) is driven through a fake STT/meta stack. The shell itself
// cannot be pumped headlessly (it mounts the 3D viewport), so the `app.dart`
// wiring is asserted from source, like the approval-coordinator guard in
// `test/wake_word_controller_test.dart`.
import 'dart:async';
import 'dart:io';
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

  group('capsLockVoiceAction matrix', () {
    test('maps every phase', () {
      expect(
        capsLockVoiceAction(VoicePhase.listening),
        CapsLockVoiceAction.stopAndSend,
      );
      expect(
        capsLockVoiceAction(VoicePhase.speaking),
        CapsLockVoiceAction.interruptAndListen,
      );
      expect(
        capsLockVoiceAction(VoicePhase.thinking),
        CapsLockVoiceAction.cancelAndListen,
      );
      expect(
        capsLockVoiceAction(VoicePhase.idle),
        CapsLockVoiceAction.holdToStart,
      );
      expect(
        capsLockVoiceAction(VoicePhase.error),
        CapsLockVoiceAction.holdToStart,
      );
    });
  });

  group('resolveCapsLockAction', () {
    test('a live turn overrides idle/error/thinking to cancelAndListen', () {
      for (final phase in <VoicePhase>[
        VoicePhase.idle,
        VoicePhase.error,
        VoicePhase.thinking,
      ]) {
        expect(
          resolveCapsLockAction(phase, hasActiveTurn: true),
          CapsLockVoiceAction.cancelAndListen,
          reason: 'phase $phase with a live turn',
        );
      }
    });

    test('listening keeps stopAndSend even with a live turn', () {
      expect(
        resolveCapsLockAction(VoicePhase.listening, hasActiveTurn: true),
        CapsLockVoiceAction.stopAndSend,
      );
    });

    test('speaking keeps interruptAndListen (barge-in is stronger)', () {
      expect(
        resolveCapsLockAction(VoicePhase.speaking, hasActiveTurn: true),
        CapsLockVoiceAction.interruptAndListen,
      );
      expect(
        resolveCapsLockAction(VoicePhase.speaking, hasActiveTurn: false),
        CapsLockVoiceAction.interruptAndListen,
      );
    });

    test('no live turn falls back to the phase policy', () {
      for (final phase in VoicePhase.values) {
        expect(
          resolveCapsLockAction(phase, hasActiveTurn: false),
          capsLockVoiceAction(phase),
          reason: 'phase $phase without a live turn',
        );
      }
    });
  });

  group('capsLockVoiceAction and resolveCapsLockAction parity', () {
    test('idle and error never cancel without a live turn', () {
      expect(
        resolveCapsLockAction(VoicePhase.idle, hasActiveTurn: false),
        CapsLockVoiceAction.holdToStart,
      );
      expect(
        resolveCapsLockAction(VoicePhase.error, hasActiveTurn: false),
        CapsLockVoiceAction.holdToStart,
      );
    });
  });

  group('controller cancel during a live turn', () {
    test('hasActiveTurn is true while thinking and false when idle', () async {
      final harness = _Harness(metaGated: true);
      addTearDown(harness.dispose);
      await harness.controller.initialize();
      await pumpEventQueue();
      expect(harness.controller.hasActiveTurn, isFalse);

      await harness.controller.startListening();
      harness.stt.emit('Hello.');
      final send = harness.controller.stopListeningAndSend();
      await harness.meta.started.future;
      expect(harness.controller.phase, VoicePhase.thinking);
      expect(harness.controller.hasActiveTurn, isTrue);

      await harness.controller.cancel();
      await pumpEventQueue();
      expect(harness.controller.phase, VoicePhase.idle);
      expect(harness.controller.hasActiveTurn, isFalse);
      // The superseded turn must not resurrect the reply.
      harness.meta.release();
      await send;
      expect(harness.controller.phase, VoicePhase.idle);
      expect(harness.controller.assistantText, isEmpty);
    });

    test('cancel then startListening is the long-press sequence', () async {
      final harness = _Harness(metaGated: true);
      addTearDown(harness.dispose);
      await harness.controller.initialize();
      await pumpEventQueue();

      await harness.controller.startListening();
      harness.stt.emit('First task.');
      final send = harness.controller.stopListeningAndSend();
      await harness.meta.started.future;
      expect(harness.controller.phase, VoicePhase.thinking);
      expect(harness.controller.hasActiveTurn, isTrue);
      expect(harness.mic.starts, 1);

      // Long press: cancel, then (still held) a fresh capture for the new task.
      await harness.controller.cancel();
      expect(harness.controller.hasActiveTurn, isFalse);
      await harness.controller.startListening();
      expect(harness.controller.phase, VoicePhase.listening);
      expect(harness.mic.starts, 2);
      expect(harness.stt.connects, 2);

      harness.meta.release();
      await send;
    });

    test('cancel alone (short press) leaves no listening turn running', () async {
      final harness = _Harness(metaGated: true);
      addTearDown(harness.dispose);
      await harness.controller.initialize();
      await pumpEventQueue();

      await harness.controller.startListening();
      harness.stt.emit('First task.');
      final send = harness.controller.stopListeningAndSend();
      await harness.meta.started.future;
      expect(harness.controller.phase, VoicePhase.thinking);

      await harness.controller.cancel();
      await pumpEventQueue();
      expect(harness.controller.phase, VoicePhase.idle);
      expect(harness.controller.hasActiveTurn, isFalse);
      expect(harness.mic.starts, 1, reason: 'no new capture on a short press');

      harness.meta.release();
      await send;
    });
  });

  group('app.dart Caps Lock wiring', () {
    test('hotkey handler resolves through resolveCapsLockAction', () {
      final source = File('lib/app.dart').readAsStringSync();
      expect(
        source,
        contains('resolveCapsLockAction(\n      _voiceController.phase,'),
      );
      expect(source, contains('hasActiveTurn: _voiceController.hasActiveTurn'));
      expect(source, contains('case CapsLockVoiceAction.cancelAndListen:'));
      // The cancel fires on the press, the hold timer only arms listening.
      expect(source, contains('_armCapsLockCancelAndListen()'));
      expect(source, contains('_voiceController.cancel()'));
    });

    test('hold threshold stays aligned with the native runner constant', () {
      final app = File('lib/app.dart').readAsStringSync();
      expect(app, contains('static const int _capsLockHoldThresholdMs = 500'));
      final runner = File(
        'windows/runner/flutter_window.cpp',
      ).readAsStringSync();
      expect(runner, contains('500'));
    });
  });
}

class _Harness {
  _Harness({this.metaGated = false}) {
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

  final bool metaGated;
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
    await _events.close();
  }
}

class _FakePlayback implements VoicePlaybackService {
  final _completions = StreamController<void>.broadcast();
  bool playing = false;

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
    return 'Spoken reply.';
  }
}
