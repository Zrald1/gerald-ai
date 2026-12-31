// Gerald overlay — TTS-synced auto-scroll of the speaking assistant block.
//
// The overlay is mounted the way `app.dart` mounts it (`left/right: 20,
// bottom: 8` inside the real 360x420 overlay), and driven by a REAL
// `VoiceConversationController` wired to fake audio/STT/TTS services, so the
// playback-progress plumbing (player streams -> controller -> overlay scroll)
// is exercised end to end with no audio device and no GPU scene.
import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:gerald_overlay/ui/voice_status_overlay.dart';
import 'package:gerald_overlay/voice/assemblyai_stt_client.dart';
import 'package:gerald_overlay/voice/assemblyai_tts_client.dart';
import 'package:gerald_overlay/voice/audio_playback_service.dart';
import 'package:gerald_overlay/voice/meta_model_client.dart';
import 'package:gerald_overlay/voice/microphone_capture_service.dart';
import 'package:gerald_overlay/voice/voice_conversation_controller.dart';
import 'package:gerald_overlay/voice/voice_settings.dart';
import 'package:material_ui/material_ui.dart';
import 'package:record/record.dart' show InputDevice;

/// Long enough that the reply cannot fit in the three visible lines.
const String _longReply =
    'This is a deliberately long spoken reply that Gerald reads out loud so '
    'that the three visible lines cannot possibly contain all of it at once. '
    'The overlay has to scroll the text downward in sync with playback so the '
    'user can read complete sentences while they are being spoken, instead of '
    'seeing an ellipsis cut the answer off halfway through a sentence. It '
    'keeps going for several more sentences to guarantee real overflow here.';

Future<void> _pumpOverlay(
  WidgetTester tester,
  VoiceConversationController controller,
) async {
  await tester.pumpWidget(
    MaterialApp(
      debugShowCheckedModeBanner: false,
      home: ColoredBox(
        color: const Color(0x00000000),
        child: Center(
          child: SizedBox(
            width: 360,
            height: 420,
            child: Stack(
              children: [
                Positioned(
                  left: 20,
                  right: 20,
                  bottom: 8,
                  child: VoiceStatusOverlay(controller: controller),
                ),
              ],
            ),
          ),
        ),
      ),
    ),
  );
  // The assistant widget is always the same runtimeType across state flips;
  // a keyed slot would remount (and dispose the ScrollController) on every
  // phase change, so the panel must not use one.
  await tester.pump();
}

ScrollPosition _assistantScroll(WidgetTester tester) {
  final scrollable = tester.state<ScrollableState>(
    find.descendant(
      of: find.byType(SingleChildScrollView),
      matching: find.byType(Scrollable),
    ),
  );
  return scrollable.position;
}

/// Lets the overlay's post-frame scroll animation finish, then the caller may
/// assert on the offset.
///
/// Why three pumps: `_AssistantScrollTextState.build` registers the post-frame
/// callback that calls `animateTo`, and the post-frame phase of THAT SAME frame
/// runs it — so frame 1 both rebuilds and starts the animation. The ticker then
/// needs one frame to record its start timestamp (`Ticker._startTime ??= ts`,
/// elapsed 0 on that tick), which is why a single timed `pump` leaves the
/// offset at exactly 0.0. The timed pump after that lands past the 200 ms
/// duration, at the target offset.
Future<void> _settleScroll(WidgetTester tester) async {
  await tester.pump(); // rebuild -> post-frame -> animateTo starts the ticker
  await tester.pump(); // ticker's first tick: elapsed 0, still at begin value
  await tester.pump(const Duration(milliseconds: 250)); // past 200 ms -> target
}

/// Drives one full voice turn (listen -> send -> speak) with fake services.
///
/// This runs on the TEST's own clock inside `runAsync`; the widget tree must
/// then be pumped again (`tester.pump()`) so the overlay's `AnimatedBuilder`
/// rebuilds against the controller's new phase. Never call this and read the
/// tree in the same frame.
Future<void> _startSpeaking(_Harness harness) async {
  await harness.controller.startListening();
  harness.stt.emit('Tell me something long.');
  final send = harness.controller.stopListeningAndSend();
  // The real path has a 700 ms endpoint grace before the model reply.
  await Future<void>.delayed(const Duration(milliseconds: 800));
  await send;
}

void main() {
  testWidgets('idle: keeps the original static 3-line rendering', (
    WidgetTester tester,
  ) async {
    final harness = _Harness();
    addTearDown(harness.dispose);

    await _pumpOverlay(tester, harness.controller);

    // Idle renders nothing at all (no phase bubble, no tool activity).
    expect(find.byType(SingleChildScrollView), findsNothing);
    expect(find.text('Speaking…'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('speaking: the reply scrolls down with playback progress', (
    WidgetTester tester,
  ) async {
    final harness = _Harness();
    addTearDown(harness.dispose);

    // The overlay is mounted FIRST, exactly like the real app (it is always in
    // the stack and renders `SizedBox.shrink()` while idle). Without this the
    // tree has no `VoiceStatusOverlay` at all and every finder below is empty.
    await _pumpOverlay(tester, harness.controller);
    expect(find.text('Speaking…'), findsNothing);

    await tester.runAsync(() => _startSpeaking(harness));
    // The controller moved to `speaking` outside the pump machinery, so one
    // pump is what rebuilds the panel's `AnimatedBuilder`.
    await tester.pump();

    expect(harness.controller.phase, VoicePhase.speaking);
    expect(harness.controller.assistantText, _longReply);
    expect(find.text('Speaking…'), findsOneWidget);

    // Speaking WITHOUT a known duration: still the static clipped Text, never
    // a divide-by-zero and never a scroll region.
    expect(find.byType(SingleChildScrollView), findsNothing);
    expect(harness.controller.speechProgress, 0);

    await tester.runAsync(() async {
      harness.playback.emitDuration(const Duration(seconds: 10));
    });
    await tester.pump();

    final scrollView = find.byType(SingleChildScrollView);
    expect(scrollView, findsOneWidget);
    // The block keeps the exact same 3-line height tier it always had.
    expect(
      tester.getSize(scrollView).height,
      moreOrLessEquals(kAssistantBlockHeight),
    );
    expect(tester.getSize(scrollView).width, greaterThan(0));

    final extent = _assistantScroll(tester).maxScrollExtent;
    expect(extent, greaterThan(0), reason: 'the reply must actually clip');
    expect(_assistantScroll(tester).pixels, 0);

    // Halfway through the audio -> roughly halfway through the text.
    await tester.runAsync(() async {
      harness.playback.emitPosition(const Duration(seconds: 5));
    });
    await _settleScroll(tester);
    expect(
      _assistantScroll(tester).pixels,
      moreOrLessEquals(extent * 0.5, epsilon: 1.0),
    );

    // End of playback reaches the bottom of the reply.
    await tester.runAsync(() async {
      harness.playback.emitPosition(const Duration(seconds: 10));
    });
    await _settleScroll(tester);
    expect(
      _assistantScroll(tester).pixels,
      moreOrLessEquals(extent, epsilon: 1.0),
    );

    // Cancelling drops back to the static rendering with zero progress and a
    // cleanly disposed scroll controller.
    await tester.runAsync(() => harness.controller.cancel());
    await tester.pump();
    expect(harness.controller.phase, VoicePhase.idle);
    expect(harness.controller.speechProgress, 0);
    expect(find.byType(SingleChildScrollView), findsNothing);
    expect(tester.takeException(), isNull);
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

/// Fake playback with test-controlled position/duration streams, exactly the
/// two streams the real service now forwards from the player.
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
    return _longReply;
  }
}
