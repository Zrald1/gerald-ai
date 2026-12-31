// Wake-listener retry / device-fallback tests for `VoiceConversationController`.
//
// Everything native is faked: a scriptable `WakeWordService`, an in-memory STT
// session, a gated Meta client, a no-op TTS client, a fake playback service and
// a fake microphone. Timers are driven by `fake_async`, so the exact backoff
// ladder (1→2→5→10→30→60 s cap) and the 250 ms device step are asserted
// without wall-clock waits.
import 'dart:async';
import 'dart:typed_data';

import 'package:clock/clock.dart' show Clock;
import 'package:fake_async/fake_async.dart';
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

/// Advances fake time in small steps until [predicate] holds or [max] elapses.
///
/// Retry/phase transitions are a chain of microtasks plus one timer, so the
/// exact millisecond an assertion lands on depends on how many microtask hops
/// preceded it. Waiting on the state itself (bounded) instead of a fixed
/// `elapse` keeps the assertions exact without depending on hop count.
void elapseUntil(FakeAsync async, bool Function() predicate, Duration max) {
  const step = Duration(milliseconds: 25);
  var elapsed = Duration.zero;
  while (elapsed < max && !predicate()) {
    async.elapse(step);
    elapsed += step;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('wake listener retry (capture failures)', () {
    test('S2: a capture failure retries after 1s and recovers', () {
      fakeAsync((async) {
        final harness = _Harness(clock: async.getClock(DateTime(2026, 1, 1)));
        addTearDown(harness.dispose);
        harness.wake.failKind = WakeListenerFailureKind.capture;

        unawaited(harness.controller.initialize());
        async.elapse(const Duration(milliseconds: 10));
        expect(harness.wake.starts, 1);
        expect(harness.wake.state, WakeListenerState.failed);
        expect(harness.controller.wakeListenerError, 'microphone busy');
        expect(
          harness.controller.wakeListenerFailure?.kind,
          WakeListenerFailureKind.capture,
        );
        expect(harness.controller.isWakeRetryPending, isTrue);

        // 1 s later the retry fires (still failing).
        async.elapse(const Duration(milliseconds: 1000));
        expect(harness.wake.starts, 2);

        // The device is released by the call: the next attempt (2 s backoff)
        // succeeds and the error state is cleared.
        harness.wake.failKind = null;
        async.elapse(const Duration(milliseconds: 2005));
        expect(harness.wake.starts, 3);
        expect(harness.controller.isWakeListenerRunning, isTrue);
        expect(harness.controller.wakeListenerError, isEmpty);
        expect(harness.controller.wakeListenerFailure, isNull);
        expect(harness.controller.isWakeRetryPending, isFalse);

        // No further attempts once healthy.
        async.elapse(const Duration(minutes: 2));
        expect(harness.wake.starts, 3);
      });
    });

    test('S3: backoff ladder 1→2→5→10→30→60 s and 60 s cap', () {
      fakeAsync((async) {
        final harness = _Harness(clock: async.getClock(DateTime(2026, 1, 1)));
        addTearDown(harness.dispose);
        harness.wake.failKind = WakeListenerFailureKind.capture;

        unawaited(harness.controller.initialize());
        // Cumulative times: 0, 1, 3, 8, 18, 48, 108, 168, 228, 288 s.
        async.elapse(const Duration(seconds: 290));

        final times = harness.wake.startOffsetsMs;
        expect(times.length, 10);
        final deltas = <int>[
          for (var i = 1; i < times.length; i++) times[i] - times[i - 1],
        ];
        expect(
          deltas,
          <int>[1000, 2000, 5000, 10000, 30000, 60000, 60000, 60000, 60000],
        );
      });
    });

    test('S3b: success resets the backoff ladder to 1 s', () {
      fakeAsync((async) {
        final harness = _Harness(clock: async.getClock(DateTime(2026, 1, 1)));
        addTearDown(harness.dispose);
        harness.wake.failKind = WakeListenerFailureKind.capture;

        unawaited(harness.controller.initialize());
        // Fail three times: 0, +1 s, +3 s; the next step would be +5 s.
        async.elapse(const Duration(milliseconds: 3010));
        expect(harness.wake.starts, 3);

        harness.wake.failKind = null;
        async.elapse(const Duration(seconds: 6));
        expect(harness.controller.isWakeListenerRunning, isTrue);
        expect(harness.controller.isWakeRetryPending, isFalse);

        // A new failure episode must restart the ladder at 1 s, not continue
        // at the next (10 s) step the old ladder had reached. Drive a real
        // failure: a dictation turn releases the wake mic and cancel() re-arms
        // it, so the listener start fails again.
        harness.wake.failKind = WakeListenerFailureKind.capture;
        unawaited(harness.controller.startListening());
        elapseUntil(
          async,
          () => harness.controller.phase == VoicePhase.listening,
          const Duration(seconds: 1),
        );
        expect(harness.controller.phase, VoicePhase.listening);
        unawaited(harness.controller.cancel());
        elapseUntil(
          async,
          () => harness.controller.isWakeRetryPending,
          const Duration(milliseconds: 500),
        );
        expect(harness.controller.isWakeRetryPending, isTrue);
        final failedAt = harness.wake.startOffsetsMs.last;
        async.elapse(const Duration(milliseconds: 1000));
        expect(
          harness.wake.startOffsetsMs.last - failedAt,
          1000,
          reason: 'the first retry of a new episode waits 1 s again',
        );
      });
    });

    test('S4: device fallback order — named mics first, system default last',
        () {
      fakeAsync((async) {
        final harness = _Harness(clock: async.getClock(DateTime(2026, 1, 1)));
        addTearDown(harness.dispose);
        harness.wake.devices = const <InputDevice>[
          InputDevice(id: 'd1', label: 'Mic One'),
          InputDevice(id: 'd2', label: 'Mic Two'),
          InputDevice(id: 'd3', label: 'Mic Three'),
        ];
        harness.wake.failKind = WakeListenerFailureKind.capture;

        unawaited(harness.controller.initialize());
        async.elapse(const Duration(milliseconds: 1800));

        // Cold start tried the default at t=0; after the 1 s backoff the first
        // round walked [d1, d2, d3, default] at the fast 250 ms step, with
        // exactly one enumeration for the whole round. The system default is
        // LAST: call apps flip it mid-call, so it is the last resort, never the
        // first pick.
        expect(
          harness.wake.startDeviceIds,
          <String?>[null, 'd1', 'd2', 'd3', null],
        );
        expect(harness.wake.enumerations, 1);
        final times = harness.wake.startOffsetsMs;
        expect(times[1] - times[0], 1000);
        for (var i = 2; i < 5; i++) {
          expect(times[i] - times[i - 1], 250);
        }
      });
    });

    test('S4b: the remembered device is tried first in the next round', () {
      fakeAsync((async) {
        final harness = _Harness(clock: async.getClock(DateTime(2026, 1, 1)));
        addTearDown(harness.dispose);
        harness.wake.devices = const <InputDevice>[
          InputDevice(id: 'd1', label: 'Mic One'),
          InputDevice(id: 'd2', label: 'Mic Two'),
        ];
        harness.wake.rememberedId = 'd2';
        harness.wake.failKind = WakeListenerFailureKind.capture;

        unawaited(harness.controller.initialize());
        // Cold start (default) at t=0; the first round starts 1 s later and
        // walks the remembered device and the rest at the 250 ms device step.
        elapseUntil(
          async,
          () => harness.wake.startDeviceIds.length >= 4,
          const Duration(seconds: 3),
        );

        expect(
          harness.wake.startDeviceIds,
          <String?>[null, 'd2', 'd1', null],
          reason: 'round order is [remembered, real mics, default last]',
        );
      });
    });

    test('S4d: virtual endpoints are never tried while a real mic exists', () {
      fakeAsync((async) {
        final harness = _Harness(clock: async.getClock(DateTime(2026, 1, 1)));
        addTearDown(harness.dispose);
        harness.wake.devices = const <InputDevice>[
          InputDevice(id: 'mix', label: 'Stereo Mix (Realtek(R) Audio)'),
          InputDevice(id: 'd1', label: 'Microphone (USB Audio Device)'),
          InputDevice(id: 'cable', label: 'CABLE Output (VB-Audio Virtual Cable)'),
        ];
        harness.wake.failKind = WakeListenerFailureKind.capture;

        unawaited(harness.controller.initialize());
        elapseUntil(
          async,
          () => harness.wake.startDeviceIds.length >= 5,
          const Duration(seconds: 6),
        );

        // The round is [d1, default]: a loopback endpoint carries audio that is
        // not the microphone, so it is never opened while a real mic exists.
        expect(
          harness.wake.startDeviceIds,
          <String?>[null, 'd1', null, 'd1', null],
          reason: 'virtual ids stay out of the round entirely',
        );
      });
    });

    test('S4e: with only virtual inputs the virtual endpoint precedes default',
        () {
      fakeAsync((async) {
        final harness = _Harness(clock: async.getClock(DateTime(2026, 1, 1)));
        addTearDown(harness.dispose);
        harness.wake.devices = const <InputDevice>[
          InputDevice(id: 'cable', label: 'CABLE Output (VB-Audio Virtual Cable)'),
        ];
        harness.wake.failKind = WakeListenerFailureKind.capture;

        unawaited(harness.controller.initialize());
        elapseUntil(
          async,
          () => harness.wake.startDeviceIds.length >= 3,
          const Duration(seconds: 4),
        );

        // A loopback endpoint beats nothing when it is literally the only
        // input: it is tried before the system default (which may be it).
        expect(harness.wake.startDeviceIds, <String?>[null, 'cable', null]);
      });
    });

    test('S4c: a working pinned device is remembered', () {
      fakeAsync((async) {
        final harness = _Harness(clock: async.getClock(DateTime(2026, 1, 1)));
        addTearDown(harness.dispose);
        harness.wake.devices = const <InputDevice>[
          InputDevice(id: 'd1', label: 'Mic One'),
        ];
        harness.wake.failKind = WakeListenerFailureKind.capture;
        harness.wake.workingDeviceIds = {'d1'};

        unawaited(harness.controller.initialize());
        elapseUntil(
          async,
          () => harness.controller.isWakeListenerRunning,
          const Duration(seconds: 3),
        );

        expect(harness.controller.isWakeListenerRunning, isTrue);
        expect(harness.wake.rememberedId, 'd1');
        expect(harness.controller.isWakeRetryPending, isFalse);
      });
    });

    test('S5: enumeration failure degrades to time-only backoff', () {
      fakeAsync((async) {
        final harness = _Harness(clock: async.getClock(DateTime(2026, 1, 1)));
        addTearDown(harness.dispose);
        harness.wake.enumerationFails = true;
        harness.wake.failKind = WakeListenerFailureKind.capture;

        unawaited(harness.controller.initialize());
        async.elapse(const Duration(seconds: 9));

        // Only the system default is ever tried, at the time backoff steps.
        expect(harness.wake.startDeviceIds, everyElement(isNull));
        final times = harness.wake.startOffsetsMs;
        expect(times.length, 4, reason: 'attempts at t = 0, 1, 3, 8 s');
        expect(times[1] - times[0], 1000);
        expect(times[2] - times[1], 2000);
        expect(times[3] - times[2], 5000);
        // Exactly one enumeration per round (rounds at t = 1, 3, 8 s); the
        // cold start never enumerates.
        expect(harness.wake.enumerations, 3);
      });
    });

    test('S6: a model failure is fatal — latched, no retry, settings unlatches',
        () {
      fakeAsync((async) {
        final harness = _Harness(clock: async.getClock(DateTime(2026, 1, 1)));
        addTearDown(harness.dispose);
        harness.wake
          ..failKind = WakeListenerFailureKind.model
          ..failPhase = WakeListenerPhase.modelLoad;

        unawaited(harness.controller.initialize());
        async.elapse(const Duration(minutes: 2));
        expect(harness.wake.starts, 1);
        expect(harness.controller.isWakeRetryPending, isFalse);
        expect(
          harness.controller.wakeListenerFailure?.kind,
          WakeListenerFailureKind.model,
        );

        // An explicit settings edit clears the fatal latch and retries.
        harness.wake.failKind = null;
        unawaited(
          harness.controller.updateSettings(
            harness.controller.settings.copyWith(wakeThreshold: 0.55),
          ),
        );
        async.elapse(const Duration(milliseconds: 10));
        expect(harness.wake.starts, 2);
        expect(harness.controller.isWakeListenerRunning, isTrue);
        expect(harness.controller.wakeListenerError, isEmpty);
      });
    });

    test('S7: no device is opened while dictation owns the mic; re-arms after',
        () {
      fakeAsync((async) {
        final harness = _Harness(
          clock: async.getClock(DateTime(2026, 1, 1)),
          metaGated: true,
        );
        addTearDown(harness.dispose);
        harness.wake.failKind = WakeListenerFailureKind.capture;

        unawaited(harness.controller.initialize());
        async.elapse(const Duration(milliseconds: 10));
        expect(harness.wake.starts, 1);

        // Start a dictation turn: the wake retry is cancelled and the STT mic
        // opens. Nothing may start the wake listener while it is open.
        unawaited(harness.controller.startListening());
        async.elapse(const Duration(milliseconds: 10));
        expect(harness.controller.phase, VoicePhase.listening);
        final startsBeforeDictation = harness.wake.starts;
        async.elapse(const Duration(seconds: 5));
        expect(
          harness.wake.starts,
          startsBeforeDictation,
          reason: 'zero wake starts while the STT microphone is open',
        );

        // Finish the turn (thinking blocks the wake mic too). The reply is
        // gated, so the turn parks in `thinking` until meta.release().
        harness.stt.emit('What time is it?');
        unawaited(harness.controller.stopListeningAndSend());
        elapseUntil(
          async,
          () => harness.controller.phase == VoicePhase.thinking,
          const Duration(seconds: 2),
        );
        expect(harness.controller.phase, VoicePhase.thinking);
        async.elapse(const Duration(seconds: 5));
        expect(harness.wake.starts, startsBeforeDictation);

        // Release the reply: the turn reaches `speaking` (where the wake
        // listener is suspended for self-wake prevention), then playback ends
        // and the retry self-rearms within the busy re-check.
        harness.meta.release();
        elapseUntil(
          async,
          () => harness.controller.phase == VoicePhase.speaking,
          const Duration(seconds: 3),
        );
        expect(harness.controller.phase, VoicePhase.speaking);
        expect(
          harness.wake.starts,
          startsBeforeDictation,
          reason: 'no wake listener while Gerald speaks its own reply',
        );
        harness.playback.complete();
        async.elapse(const Duration(seconds: 3));
        expect(
          harness.wake.starts,
          greaterThan(startsBeforeDictation),
          reason: 'the retry must self-rearm after the STT turn ended',
        );
      });
    });

    test('S8: stop and dispose cancel a pending retry', () {
      fakeAsync((async) {
        final harness = _Harness(clock: async.getClock(DateTime(2026, 1, 1)));
        harness.wake.failKind = WakeListenerFailureKind.capture;

        unawaited(harness.controller.initialize());
        async.elapse(const Duration(milliseconds: 10));
        expect(harness.wake.starts, 1);
        expect(harness.controller.isWakeRetryPending, isTrue);

        // Starting a capture turn cancels the pending retry.
        unawaited(harness.controller.startListening());
        elapseUntil(
          async,
          () => harness.controller.phase == VoicePhase.listening,
          const Duration(seconds: 1),
        );
        expect(harness.controller.phase, VoicePhase.listening);
        expect(harness.controller.isWakeRetryPending, isFalse);

        // The turn ends: cancel() returns to idle and re-arms the retry (the
        // mic is free again, so the listener start fails and schedules again).
        unawaited(harness.controller.cancel());
        elapseUntil(
          async,
          () => harness.controller.isWakeRetryPending,
          const Duration(seconds: 1),
        );
        expect(harness.controller.isWakeRetryPending, isTrue);
        final startsBeforeDispose = harness.wake.starts;

        // dispose() kills the timer for good: no attempt ever runs again.
        harness.controller.dispose();
        elapseUntil(
          async,
          () => harness.controller.isWakeRetryPending == false,
          const Duration(milliseconds: 500),
        );
        expect(harness.controller.isWakeRetryPending, isFalse);
        async.elapse(const Duration(minutes: 2));
        expect(harness.wake.starts, startsBeforeDispose);
      });
    });
  });
}

class _Harness {
  _Harness({
    Clock? clock,
    this.metaGated = false,
  }) {
    wake = _ScriptedWakeService(clock: clock);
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
      wakeWordService: wake,
      // The post-speech suppression deadline must run on the same fake clock
      // as the timers, otherwise a real `DateTime.now` deadline never expires
      // under `fakeAsync`.
      wakeClock: clock?.now,
    );
  }

  final bool metaGated;
  late final _ScriptedWakeService wake;
  late final _FakeSttClient stt;
  late final _FakeMicrophone mic;
  late final _FakePlayback playback;
  late final _FakeMetaClient meta;
  late final VoiceConversationController controller;

  void dispose() {
    controller.dispose();
  }
}

class _ScriptedWakeService implements WakeWordService {
  _ScriptedWakeService({Clock? clock}) : _clock = clock?.now ?? DateTime.now;

  final DateTime Function() _clock;
  final _detections = StreamController<String>.broadcast();
  final List<WakeWordConfig> configs = [];
  final List<String?> startDeviceIds = [];
  final List<int> startOffsetsMs = [];

  int starts = 0;
  int stops = 0;
  int disposes = 0;
  int enumerations = 0;
  bool _running = false;
  WakeListenerState _state = WakeListenerState.off;
  String _lastError = '';
  WakeListenerFailure? _lastFailure;

  WakeListenerFailureKind? failKind;
  String failPhase = WakeListenerPhase.open;
  String failMessage = 'microphone busy';
  List<InputDevice> devices = const <InputDevice>[];
  Set<String> workingDeviceIds = const <String>{};
  bool enumerationFails = false;
  String? rememberedId;
  DateTime? _firstStartAt;

  @override
  Stream<String> get detections => _detections.stream;

  @override
  bool get isRunning => _running && _state == WakeListenerState.listening;

  @override
  WakeListenerState get state => _state;

  @override
  String get lastError => _lastError;

  @override
  WakeListenerFailure? get lastFailure => _lastFailure;

  @override
  Future<void> start({InputDevice? device}) async {
    starts++;
    final now = _clock();
    _firstStartAt ??= now;
    startOffsetsMs.add(now.difference(_firstStartAt!).inMilliseconds);
    startDeviceIds.add(device?.id);
    _lastError = '';
    _lastFailure = null;
    final kind = failKind;
    // A pinned device opens only when it is listed as working; the system
    // default (null) is always treated as the busy endpoint in these tests.
    final works =
        kind == null ||
        (device != null && workingDeviceIds.contains(device.id));
    if (!works) {
      _running = false;
      _state = WakeListenerState.failed;
      _lastError = failMessage;
      _lastFailure = WakeListenerFailure(
        kind: kind,
        phase: failPhase,
        message: failMessage,
      );
      return;
    }
    _running = true;
    _state = WakeListenerState.listening;
  }

  /// Flips the service into a failed state (test shortcut for an audio error).
  void simulateFailure(WakeListenerFailureKind kind) {
    _running = false;
    _state = WakeListenerState.failed;
    _lastError = failMessage;
    _lastFailure = WakeListenerFailure(
      kind: kind,
      phase: WakeListenerPhase.stream,
      message: failMessage,
    );
  }

  @override
  Future<void> stop() async {
    stops++;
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
  Future<List<InputDevice>> availableInputDevices() async {
    enumerations++;
    if (enumerationFails) return const <InputDevice>[];
    return devices;
  }

  @override
  void rememberInputDevice(InputDevice device) {
    rememberedId = device.id;
  }

  @override
  void forgetInputDevice() {
    rememberedId = null;
  }

  @override
  InputDevice? resolveRememberedDevice(List<InputDevice> list) {
    final id = rememberedId;
    if (id == null) return null;
    for (final device in list) {
      if (device.id == id) return device;
    }
    return null;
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
    // Never `await _events.close()` here: `close()` completes in the zone the
    // controller was created in, which under `fakeAsync` is not the test zone,
    // so awaiting it would hang every cleanup forever.
    if (!_events.isClosed) unawaited(_events.close());
  }
}

class _FakePlayback implements VoicePlaybackService {
  final _completions = StreamController<void>.broadcast();
  bool playing = false;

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
    if (gated) await _release.future;
    return 'Spoken reply.';
  }
}
