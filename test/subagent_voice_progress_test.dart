// Wave 2 (`ws_sg_voice`) tests: the sub-agent provider settings round-trip and
// the worker progress → spoken-report gating.
//
// Gerald is the only voice the user hears: worker milestones are compact
// notices (never tool arguments or results) that become one spoken line while
// Gerald is idle, and a batched prefix on the next reply while he is thinking.
// Everything native is faked and time is driven by `fake_async`.
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:clock/clock.dart' show Clock;
import 'package:fake_async/fake_async.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gerald_overlay/agent/llm_provider_adapter.dart';
import 'package:gerald_overlay/agent/subagent/subagent_manager.dart';
import 'package:gerald_overlay/agent/subagent/subagent_models.dart';
import 'package:gerald_overlay/agent/subagent/subagent_provider_config.dart';
import 'package:gerald_overlay/agent/tool_models.dart';
import 'package:gerald_overlay/agent/tool_runtime.dart';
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
void elapseUntil(FakeAsync async, bool Function() predicate, Duration max) {
  const step = Duration(milliseconds: 25);
  var elapsed = Duration.zero;
  while (elapsed < max && !predicate()) {
    async.elapse(step);
    elapsed += step;
  }
}

DateTime _at([int second = 0]) => DateTime(2026, 1, 1, 0, 0, second);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('voice settings: worker sub-agent provider fields', () {
    test('defaults are blank = documented default + Meta fallback', () {
      const settings = VoiceSettings();
      expect(settings.subagentBaseUrl, '');
      expect(settings.subagentApiKey, '');
      expect(settings.subagentModel, '');
      expect(settings.hasSubAgentKey, isFalse);
      // A blank worker key resolves to the Meta fallback, not a broken config.
      final config = SubAgentProviderConfig.resolve(
        subagentBaseUrl: settings.subagentBaseUrl,
        subagentApiKey: settings.subagentApiKey,
        subagentModel: settings.subagentModel,
        metaApiKey: 'meta-key',
      );
      expect(config.usingFallbackCredentials, isTrue);
      expect(config.baseUrl, SubAgentProviderConfig.metaBaseUrl);
    });

    test('copyWith carries the three fields and preserves the rest', () {
      const base = VoiceSettings(metaApiKey: 'm', assemblyAiApiKey: 'a');
      final configured = base.copyWith(
        subagentBaseUrl: 'https://api.aimlapi.com/v1',
        subagentApiKey: 'sub-key',
        subagentModel: 'deepseek-chat',
      );
      expect(configured.subagentBaseUrl, 'https://api.aimlapi.com/v1');
      expect(configured.subagentApiKey, 'sub-key');
      expect(configured.subagentModel, 'deepseek-chat');
      expect(configured.hasSubAgentKey, isTrue);
      expect(configured.metaApiKey, 'm');
      expect(configured.assemblyAiApiKey, 'a');
      final copy = configured.copyWith();
      expect(copy.subagentApiKey, 'sub-key');
      expect(copy.subagentModel, 'deepseek-chat');
    });

    test('secure store round-trips the three keys and deletes blanks', () async {
      final raw = <String, String>{};
      FlutterSecureStorage.setMockInitialValues(raw);
      final store = SecureVoiceSettingsStore();

      final defaults = await store.load();
      expect(defaults.subagentBaseUrl, '');
      expect(defaults.subagentApiKey, '');
      expect(defaults.subagentModel, '');

      await store.save(
        const VoiceSettings(
          subagentBaseUrl: 'https://api.aimlapi.com/v1',
          subagentApiKey: 'sub-secret-key',
          subagentModel: 'deepseek-chat',
        ),
      );
      expect(raw['gerald.subagent.base_url'], 'https://api.aimlapi.com/v1');
      expect(raw['gerald.subagent.api_key'], 'sub-secret-key');
      expect(raw['gerald.subagent.model'], 'deepseek-chat');
      final loaded = await store.load();
      expect(loaded.subagentBaseUrl, 'https://api.aimlapi.com/v1');
      expect(loaded.subagentApiKey, 'sub-secret-key');
      expect(loaded.subagentModel, 'deepseek-chat');

      // A blank value deletes the key instead of storing ''.
      await store.save(const VoiceSettings());
      expect(raw.containsKey('gerald.subagent.api_key'), isFalse);
      expect(raw.containsKey('gerald.subagent.base_url'), isFalse);
      expect(raw.containsKey('gerald.subagent.model'), isFalse);
    });

    test('the worker API key never reaches a rendered or encoded string', () {
      // `VoiceSettings` has no toJson/fromJson (secure storage is the only
      // persistence format), so nothing can serialize the secret to plain
      // JSON by accident — pin that and the non-rendering contract.
      const settings = VoiceSettings(
        subagentApiKey: 'sk-worker-supersecret',
        metaApiKey: 'sk-meta-supersecret',
      );
      expect(settings.toString().contains('sk-worker-supersecret'), isFalse);
      expect(settings.toString().contains('sk-meta-supersecret'), isFalse);
      final config = SubAgentProviderConfig.resolve(
        subagentApiKey: 'sk-worker-supersecret',
      );
      expect(config.toString().contains('sk-worker-supersecret'), isFalse);
      expect(
        config.toSubAgentConfig().toString().contains('sk-worker-supersecret'),
        isFalse,
      );
      // Only non-secret fields are ever encoded for transport/UI.
      final encoded = jsonEncode(<String, Object?>{
        'subagentBaseUrl': settings.subagentBaseUrl,
        'subagentModel': settings.subagentModel,
      });
      expect(encoded.contains('sk-worker-supersecret'), isFalse);
    });
  });

  group('worker progress → spoken report', () {
    test('P1: an idle milestone is spoken once and redacted', () {
      fakeAsync((async) {
        final harness = _Harness(clock: async.getClock(_at()));
        addTearDown(harness.dispose);
        unawaited(harness.controller.initialize());
        async.elapse(const Duration(milliseconds: 50));
        expect(harness.controller.phase, VoicePhase.idle);

        harness.emitNote('sa_1', 'scanned 12 files with sk-supersecret999');
        async.elapse(const Duration(milliseconds: 600));

        expect(harness.tts.texts, hasLength(1));
        final spoken = harness.tts.texts.single;
        expect(spoken, contains('scanned 12 files'));
        expect(spoken.contains('sk-supersecret999'), isFalse);
        expect(harness.playback.plays, 1);
        // The UI activity line carries the same redacted notice.
        expect(
          harness.controller.toolActivity.contains('sk-supersecret999'),
          isFalse,
        );
      });
    });

    test('P2: two milestones inside the interval are spoken once', () {
      fakeAsync((async) {
        final harness = _Harness(clock: async.getClock(_at()));
        addTearDown(harness.dispose);
        unawaited(harness.controller.initialize());
        async.elapse(const Duration(milliseconds: 50));

        harness.emitNote('sa_1', 'first milestone');
        async.elapse(const Duration(milliseconds: 600));
        expect(harness.tts.texts, hasLength(1));

        // Inside the 6 s window: the second notice is not spoken over the
        // first one (rate-limited, never stacked).
        harness.emitNote('sa_1', 'second milestone');
        async.elapse(const Duration(milliseconds: 600));
        expect(harness.tts.texts, hasLength(1));

        // After the window it may speak again.
        async.elapse(const Duration(seconds: 7));
        harness.emitNote('sa_1', 'third milestone');
        async.elapse(const Duration(milliseconds: 600));
        expect(harness.tts.texts, hasLength(2));
        expect(harness.tts.texts.last, contains('third milestone'));
      });
    });

    test('P3: while thinking, milestones are never spoken mid-turn', () {
      fakeAsync((async) {
        final harness = _Harness(clock: async.getClock(_at()), metaGated: true);
        addTearDown(harness.dispose);
        unawaited(harness.controller.initialize());
        async.elapse(const Duration(milliseconds: 50));

        unawaited(harness.controller.startListening());
        elapseUntil(
          async,
          () => harness.controller.phase == VoicePhase.listening,
          const Duration(seconds: 1),
        );
        harness.stt.emit('Check my downloads');
        unawaited(harness.controller.stopListeningAndSend());
        elapseUntil(
          async,
          () => harness.controller.phase == VoicePhase.thinking,
          const Duration(seconds: 2),
        );
        expect(harness.controller.phase, VoicePhase.thinking);

        harness.emitNote('sa_1', 'helper scanned the folder');
        async.elapse(const Duration(milliseconds: 900));
        // No TTS call for the worker notice while Gerald is thinking.
        expect(harness.tts.texts, isEmpty);
        // The UI still gets the milestone.
        expect(harness.controller.toolActivity, contains('scanned the folder'));

        harness.meta.release();
        elapseUntil(
          async,
          () => harness.controller.phase == VoicePhase.speaking,
          const Duration(seconds: 3),
        );
        // Exactly one reply synthesis, and the worker batch is prefixed to it.
        expect(harness.tts.texts, hasLength(1));
        expect(harness.tts.texts.single, contains('helper scanned the folder'));
        expect(harness.tts.texts.single, contains('Spoken reply.'));
      });
    });

    test('P4: a milestone during speaking is queued after the reply', () {
      fakeAsync((async) {
        final harness = _Harness(clock: async.getClock(_at()));
        addTearDown(harness.dispose);
        unawaited(harness.controller.initialize());
        async.elapse(const Duration(milliseconds: 50));

        unawaited(harness.controller.startListening());
        elapseUntil(
          async,
          () => harness.controller.phase == VoicePhase.listening,
          const Duration(seconds: 1),
        );
        harness.stt.emit('What time is it?');
        unawaited(harness.controller.stopListeningAndSend());
        elapseUntil(
          async,
          () => harness.controller.phase == VoicePhase.speaking,
          const Duration(seconds: 3),
        );
        expect(harness.tts.texts, hasLength(1));

        harness.emitNote('sa_1', 'helper finished the scan');
        async.elapse(const Duration(milliseconds: 600));
        // Still only the reply: the notice never talks over Gerald.
        expect(harness.tts.texts, hasLength(1));

        harness.playback.complete();
        elapseUntil(
          async,
          () => harness.tts.texts.length > 1,
          const Duration(seconds: 2),
        );
        expect(harness.tts.texts, hasLength(2));
        expect(harness.tts.texts.last, contains('helper finished the scan'));
      });
    });

    test('P5: a start/finish milestone uses the label, a failure the code', () {
      fakeAsync((async) {
        final harness = _Harness(clock: async.getClock(_at()));
        addTearDown(harness.dispose);
        unawaited(harness.controller.initialize());
        async.elapse(const Duration(milliseconds: 50));

        harness.emit(
          SubAgentProgressEvent(
            id: 'sa_1',
            kind: SubAgentProgressKind.failed,
            at: _at(),
            note: 'http_401',
          ),
        );
        async.elapse(const Duration(milliseconds: 600));
        expect(harness.tts.texts, hasLength(1));
        expect(harness.tts.texts.single, contains('hit a problem'));
        expect(harness.tts.texts.single, contains('http_401'));
      });
    });

    test('P6: no manager wired = no drain, no timers, no speech', () {
      fakeAsync((async) {
        // No manager wired: the voice-only fallback must not poll anything.
        final harness = _Harness(
          clock: async.getClock(_at()),
          withManager: false,
        );
        addTearDown(harness.dispose);
        unawaited(harness.controller.initialize());
        async.elapse(const Duration(seconds: 2));
        expect(harness.tts.texts, isEmpty);
        expect(harness.playback.plays, 0);
      });
    });
  });
}

/// Drives the real controller against fake audio/STT/TTS plus a scripted
/// [SubAgentManager] whose event ring the test controls directly.
class _Harness {
  _Harness({
    Clock? clock,
    this.metaGated = false,
    bool withManager = true,
  }) : _injectedClock = clock,
       clock = clock?.now ?? DateTime.now {
    wake = _NoopWakeService();
    stt = _FakeSttClient();
    mic = _FakeMic();
    playback = _FakePlayback();
    tts = _FakeTtsClient();
    meta = _FakeMetaClient(gated: metaGated);
    manager = withManager
        ? _ScriptedManager(clock: _injectedClock?.now ?? DateTime.now)
        : null;
    controller = VoiceConversationController(
      settingsStore: MemoryVoiceSettingsStore(
        const VoiceSettings(assemblyAiApiKey: 'a', metaApiKey: 'm'),
      ),
      sttClient: stt,
      metaClient: meta,
      ttsClient: tts,
      microphone: mic,
      playback: playback,
      wakeWordService: wake,
      wakeClock: _injectedClock?.now,
      subAgentManager: manager,
    );
  }

  final bool metaGated;
  final Clock? _injectedClock;
  final DateTime Function() clock;
  late final _NoopWakeService wake;
  late final _FakeSttClient stt;
  late final _FakeMic mic;
  late final _FakePlayback playback;
  late final _FakeTtsClient tts;
  late final _FakeMetaClient meta;
  late final _ScriptedManager? manager;
  late final VoiceConversationController controller;

  /// Emits a worker `note` milestone, the way a worker's `report_progress`
  /// call reaches the manager.
  void emitNote(String id, String note) {
    emit(
      SubAgentProgressEvent(
        id: id,
        kind: SubAgentProgressKind.note,
        at: clock(),
        note: note,
      ),
    );
  }

  void emit(SubAgentProgressEvent event) => manager!.push(event);

  void dispose() {
    controller.dispose();
    manager?.dispose();
  }
}

/// A [SubAgentManager] whose event ring and snapshots are test-controlled: it
/// runs no worker and never talks to a provider.
class _ScriptedManager extends SubAgentManager {
  _ScriptedManager({required DateTime Function() clock})
    : super(
        baseRuntime: _NoopRuntime(),
        workerProvider: _NoopProvider(),
        providerConfig: () => const SubAgentProviderConfig(
          baseUrl: 'https://api.aimlapi.com/v1',
          apiKey: 'unused',
          model: 'deepseek-chat',
        ),
        clock: clock,
      );

  final List<SubAgentProgressEvent> _queued = [];
  bool live = true;

  /// Queues one milestone and notifies listeners, exactly like the real
  /// manager's progress sink does.
  void push(SubAgentProgressEvent event) {
    _queued.add(event);
    notifyListeners();
  }

  @override
  List<SubAgentProgressEvent> drainEvents() {
    if (_queued.isEmpty) return const [];
    final drained = List<SubAgentProgressEvent>.unmodifiable(_queued);
    _queued.clear();
    return drained;
  }

  @override
  Map<String, SubAgentSnapshot> status({List<String>? ids}) => {
    for (final id in ids ?? const <String>[])
      id: SubAgentSnapshot(
        id: id,
        status: SubAgentStatus.running,
        label: '',
        steps: 0,
        toolNames: const [],
        elapsedMs: 0,
      ),
  };

  @override
  int get runningCount => live ? 1 : 0;

  @override
  int get queuedCount => 0;
}

class _NoopRuntime implements AgentToolRuntime {
  @override
  Future<List<AgentToolSpec>> listTools() async => const [];

  @override
  Future<AgentToolResult> callTool(AgentToolCall call) async =>
      AgentToolResult.error(callId: call.id, message: 'unused');

  @override
  Future<void> dispose() async {}
}

class _NoopProvider implements LlmProviderAdapter {
  @override
  Future<ProviderTurnResult> completeTurn({
    required String apiKey,
    required String model,
    required String reasoningEffort,
    required List<VoiceChatMessage> messages,
    required List<AgentToolSpec> tools,
  }) {
    throw StateError('worker provider unused in this test');
  }
}

class _NoopWakeService implements WakeWordService {
  @override
  Stream<String> get detections => const Stream<String>.empty();

  @override
  bool get isRunning => false;

  @override
  WakeListenerState get state => WakeListenerState.off;

  @override
  String get lastError => '';

  @override
  WakeListenerFailure? get lastFailure => null;

  @override
  Future<void> start({InputDevice? device}) async {}

  @override
  Future<void> stop() async {}

  @override
  Future<void> dispose() async {}

  @override
  void updateConfig(WakeWordConfig config) {}

  @override
  Future<List<InputDevice>> availableInputDevices() async =>
      const <InputDevice>[];

  @override
  void rememberInputDevice(InputDevice device) {}

  @override
  void forgetInputDevice() {}

  @override
  InputDevice? resolveRememberedDevice(List<InputDevice> list) => null;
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
    // Never `await _events.close()` under `fakeAsync`.
    if (!_events.isClosed) unawaited(_events.close());
  }
}

class _FakePlayback implements VoicePlaybackService {
  final _completions = StreamController<void>.broadcast();
  int plays = 0;

  void complete() {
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
    plays++;
  }

  @override
  Future<void> stop() async {}

  @override
  Future<void> dispose() async {
    if (!_completions.isClosed) await _completions.close();
  }
}

class _FakeTtsClient extends AssemblyAiTtsClient {
  final List<String> texts = [];

  @override
  Future<Uint8List> synthesizeWav({
    required String apiKey,
    required String text,
    String? voiceId,
    String? language,
  }) async {
    texts.add(text);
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
