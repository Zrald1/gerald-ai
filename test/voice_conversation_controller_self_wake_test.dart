// Self-wake exclusion + spoken cancel word ("silence") tests for
// `VoiceConversationController`.
//
// Gerald's TTS output is the wake word's own acoustic input: without an AEC
// reference channel a reply containing "Gerald" would self-trigger the wake
// listener, cut the reply off and open a new recording turn. The exclusion is
// structural (no listener during `speaking`), a monotonic suppression deadline
// (late/queued detections are dropped) and a post-playback cooldown
// (`kWakeRearmAfterSpeechMs`) before the listener re-arms.
//
// Everything native is faked and timers are driven by `fake_async`, using the
// same bounded `elapseUntil` helper style as
// `voice_conversation_controller_wake_retry_test.dart` (never an unbounded
// `elapse`).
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
/// Phase transitions are a chain of microtasks plus timers, so the exact
/// millisecond an assertion lands on depends on how many hops preceded it:
/// waiting on the state itself (bounded) keeps assertions exact.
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

  group('self-wake exclusion (Gerald\'s own TTS cannot wake it)', () {
    test('S1: no wake listener while speaking', () {
      fakeAsync((async) {
        final harness = _Harness(clock: async.getClock(DateTime(2026, 1, 1)));
        addTearDown(harness.dispose);
        unawaited(harness.controller.initialize());
        elapseUntil(
          async,
          () => harness.controller.isWakeListenerRunning,
          const Duration(milliseconds: 500),
        );
        expect(harness.wake.isRunning, isTrue);
        final startsBeforeTurn = harness.wake.starts;

        harness.driveTurnIntoSpeaking(async);
        expect(harness.controller.phase, VoicePhase.speaking);
        expect(harness.playback.playing, isTrue);
        // The speaking phase must NOT open the wake microphone, not even for
        // "barge-in": the speaker output is the wake word's own input.
        async.elapse(const Duration(milliseconds: 200));
        expect(harness.wake.isRunning, isFalse);
        expect(harness.wake.starts, startsBeforeTurn);
        expect(harness.controller.isWakeListenerRunning, isFalse);
      });
    });

    test('S2: a detection emitted while speaking is ignored', () {
      fakeAsync((async) {
        final harness = _Harness(clock: async.getClock(DateTime(2026, 1, 1)));
        addTearDown(harness.dispose);
        unawaited(harness.controller.initialize());
        elapseUntil(
          async,
          () => harness.controller.isWakeListenerRunning,
          const Duration(milliseconds: 500),
        );

        harness.driveTurnIntoSpeaking(async);
        expect(harness.controller.phase, VoicePhase.speaking);
        final micStarts = harness.mic.starts;
        final connects = harness.stt.connects;
        final stops = harness.playback.stops;

        // The reply itself contains the wake word: the mic picks it up.
        harness.wake.emit('gerald');
        harness.wake.emit('hey_gerald');
        async.elapse(const Duration(milliseconds: 100));

        expect(harness.controller.phase, VoicePhase.speaking);
        expect(harness.playback.playing, isTrue);
        expect(harness.playback.stops, stops);
        expect(harness.mic.starts, micStarts);
        expect(harness.stt.connects, connects);
        expect(harness.controller.assistantText, isNotEmpty);
      });
    });

    test('S3: a late detection during the cooldown is still dropped', () {
      fakeAsync((async) {
        final harness = _Harness(clock: async.getClock(DateTime(2026, 1, 1)));
        addTearDown(harness.dispose);
        unawaited(harness.controller.initialize());
        elapseUntil(
          async,
          () => harness.controller.isWakeListenerRunning,
          const Duration(milliseconds: 500),
        );

        harness.driveTurnIntoSpeaking(async);
        final micStarts = harness.mic.starts;
        final connects = harness.stt.connects;

        // Playback ends -> phase flips to idle, cooldown armed. A detection
        // that was queued mid-playback now lands while the phase is `idle`.
        harness.playback.complete();
        elapseUntil(
          async,
          () => harness.controller.phase == VoicePhase.idle,
          const Duration(milliseconds: 250),
        );
        expect(harness.controller.phase, VoicePhase.idle);
        harness.wake.emit('gerald');
        async.elapse(const Duration(milliseconds: 50));

        expect(harness.controller.phase, VoicePhase.idle);
        expect(harness.mic.starts, micStarts);
        expect(harness.stt.connects, connects);
      });
    });

    test('S4: the listener re-arms only after the post-speech cooldown', () {
      fakeAsync((async) {
        final base = DateTime(2026, 1, 1);
        final harness = _Harness(clock: async.getClock(base));
        addTearDown(harness.dispose);
        unawaited(harness.controller.initialize());
        elapseUntil(
          async,
          () => harness.controller.isWakeListenerRunning,
          const Duration(milliseconds: 500),
        );

        harness.driveTurnIntoSpeaking(async);
        harness.playback.complete();
        final endedAt = async.getClock(base).now();
        elapseUntil(
          async,
          () => harness.controller.phase == VoicePhase.idle,
          const Duration(milliseconds: 250),
        );

        // Not armed immediately inside the cooldown window.
        async.elapse(
          kWakeRearmAfterSpeechMs - const Duration(milliseconds: 100),
        );
        expect(
          harness.wake.isRunning,
          isFalse,
          reason: 'the listener must stay off during the cooldown window',
        );

        elapseUntil(
          async,
          () => harness.controller.isWakeListenerRunning,
          kWakeRearmAfterSpeechMs + const Duration(milliseconds: 500),
        );
        expect(harness.controller.isWakeListenerRunning, isTrue);
        final rearmedAfter =
            async.getClock(base).now().difference(endedAt).inMilliseconds;
        expect(
          rearmedAfter,
          greaterThanOrEqualTo(kWakeRearmAfterSpeechMs.inMilliseconds),
        );
        expect(
          rearmedAfter,
          lessThanOrEqualTo(
            kWakeRearmAfterSpeechMs.inMilliseconds + 250,
          ),
        );
      });
    });

    test('S5: a detection after the cooldown starts listening again', () {
      fakeAsync((async) {
        final harness = _Harness(clock: async.getClock(DateTime(2026, 1, 1)));
        addTearDown(harness.dispose);
        unawaited(harness.controller.initialize());
        elapseUntil(
          async,
          () => harness.controller.isWakeListenerRunning,
          const Duration(milliseconds: 500),
        );

        harness.driveTurnIntoSpeaking(async);
        final connects = harness.stt.connects;
        harness.playback.complete();
        elapseUntil(
          async,
          () => harness.controller.isWakeListenerRunning,
          kWakeRearmAfterSpeechMs + const Duration(milliseconds: 500),
        );
        expect(harness.wake.isRunning, isTrue);

        harness.wake.emit('gerald');
        elapseUntil(
          async,
          () => harness.controller.phase == VoicePhase.listening,
          const Duration(seconds: 2),
        );
        expect(harness.controller.phase, VoicePhase.listening);
        expect(harness.stt.connects, connects + 1);
        expect(harness.wake.isRunning, isFalse);
      });
    });

    test('S6: Caps Lock barge-in during speaking still interrupts at once', () {
      fakeAsync((async) {
        final harness = _Harness(clock: async.getClock(DateTime(2026, 1, 1)));
        addTearDown(harness.dispose);
        unawaited(harness.controller.initialize());
        elapseUntil(
          async,
          () => harness.controller.isWakeListenerRunning,
          const Duration(milliseconds: 500),
        );

        harness.driveTurnIntoSpeaking(async);
        expect(harness.controller.phase, VoicePhase.speaking);
        final micStarts = harness.mic.starts;

        // The Caps Lock path is the user-intended interrupt and must not be
        // delayed or blocked by the self-wake suppression.
        unawaited(harness.controller.interruptSpeakingAndListen());
        elapseUntil(
          async,
          () => harness.controller.phase == VoicePhase.listening,
          const Duration(milliseconds: 500),
        );
        expect(harness.controller.phase, VoicePhase.listening);
        expect(harness.playback.stops, 1);
        expect(harness.playback.playing, isFalse);
        expect(harness.mic.starts, micStarts + 1);
        expect(harness.wake.isRunning, isFalse);

        // The barge-in cleared the suppression: cancelling the new turn
        // re-arms the listener immediately, with no cooldown delay.
        unawaited(harness.controller.cancel());
        elapseUntil(
          async,
          () => harness.controller.isWakeListenerRunning,
          const Duration(milliseconds: 250),
        );
        expect(harness.controller.phase, VoicePhase.idle);
        expect(
          harness.controller.isWakeListenerRunning,
          isTrue,
          reason: 'an explicit barge-in/cancel clears the cooldown',
        );
      });
    });

    test('S7: a new turn cancels the pending cooldown timer', () {
      fakeAsync((async) {
        final harness = _Harness(clock: async.getClock(DateTime(2026, 1, 1)));
        addTearDown(harness.dispose);
        unawaited(harness.controller.initialize());
        elapseUntil(
          async,
          () => harness.controller.isWakeListenerRunning,
          const Duration(milliseconds: 500),
        );

        harness.driveTurnIntoSpeaking(async);
        harness.playback.complete();
        elapseUntil(
          async,
          () => harness.controller.phase == VoicePhase.idle,
          const Duration(milliseconds: 250),
        );

        // A fresh listening turn starts inside the cooldown window: the
        // generation-stamped timer must not restart the wake listener while
        // the STT microphone is open.
        unawaited(harness.controller.startListening());
        elapseUntil(
          async,
          () => harness.controller.phase == VoicePhase.listening,
          const Duration(seconds: 1),
        );
        expect(harness.controller.phase, VoicePhase.listening);
        final startsInTurn = harness.wake.starts;
        async.elapse(kWakeRearmAfterSpeechMs + const Duration(seconds: 1));
        expect(harness.wake.isRunning, isFalse);
        expect(harness.wake.starts, startsInTurn);
      });
    });

    test('S8: dispose cancels the cooldown timer for good', () {
      fakeAsync((async) {
        final harness = _Harness(clock: async.getClock(DateTime(2026, 1, 1)));
        unawaited(harness.controller.initialize());
        elapseUntil(
          async,
          () => harness.controller.isWakeListenerRunning,
          const Duration(milliseconds: 500),
        );

        harness.driveTurnIntoSpeaking(async);
        harness.playback.complete();
        elapseUntil(
          async,
          () => harness.controller.phase == VoicePhase.idle,
          const Duration(milliseconds: 250),
        );
        final startsAtDispose = harness.wake.starts;

        harness.controller.dispose();
        async.elapse(const Duration(seconds: 5));
        expect(harness.wake.starts, startsAtDispose);
        expect(harness.wake.isRunning, isFalse);
      });
    });

    test('S9: wake disabled keeps the old behavior (zero starts)', () {
      fakeAsync((async) {
        final harness = _Harness(
          clock: async.getClock(DateTime(2026, 1, 1)),
          settings: const VoiceSettings(
            assemblyAiApiKey: 'a',
            metaApiKey: 'm',
            wakeWordEnabled: false,
          ),
        );
        addTearDown(harness.dispose);
        unawaited(harness.controller.initialize());
        async.elapse(const Duration(milliseconds: 100));
        expect(harness.wake.starts, 0);

        harness.driveTurnIntoSpeaking(async);
        harness.playback.complete();
        elapseUntil(
          async,
          () => harness.controller.phase == VoicePhase.idle,
          const Duration(milliseconds: 250),
        );
        async.elapse(kWakeRearmAfterSpeechMs + const Duration(seconds: 1));
        expect(harness.wake.starts, 0);
        expect(harness.wake.isRunning, isFalse);
      });
    });

    test('S10: a speak that errors before playback still bounds the cooldown',
        () {
      fakeAsync((async) {
        final harness = _Harness(
          clock: async.getClock(DateTime(2026, 1, 1)),
          ttsThrows: true,
        );
        addTearDown(harness.dispose);
        unawaited(harness.controller.initialize());
        elapseUntil(
          async,
          () => harness.controller.isWakeListenerRunning,
          const Duration(milliseconds: 500),
        );

        harness.driveTurnIntoSpeaking(async);
        // The TTS client throws: the turn lands in `error`, never playing.
        elapseUntil(
          async,
          () => harness.controller.phase == VoicePhase.error,
          const Duration(seconds: 2),
        );
        expect(harness.controller.phase, VoicePhase.error);
        expect(harness.playback.playing, isFalse);

        elapseUntil(
          async,
          () => harness.controller.isWakeListenerRunning,
          kWakeRearmAfterSpeechMs + const Duration(milliseconds: 500),
        );
        expect(
          harness.controller.isWakeListenerRunning,
          isTrue,
          reason: 'an errored turn must never block the wake listener for long',
        );
      });
    });

    test('S11: retry ladder is unchanged and recovery survives a turn', () {
      fakeAsync((async) {
        final harness = _Harness(clock: async.getClock(DateTime(2026, 1, 1)));
        addTearDown(harness.dispose);
        harness.wake.failKind = WakeListenerFailureKind.capture;

        unawaited(harness.controller.initialize());
        // Cumulative: t = 0, 1, 3 s for the 1 -> 2 s steps of the ladder.
        async.elapse(const Duration(milliseconds: 3010));
        final times = harness.wake.startOffsetsMs;
        expect(harness.wake.starts, 3);
        expect(times[1] - times[0], 1000);
        expect(times[2] - times[1], 2000);

        // A dictation turn runs through `speaking` while the listener is
        // failing; the turn must never open the wake mic mid-speech.
        unawaited(harness.controller.startListening());
        elapseUntil(
          async,
          () => harness.controller.phase == VoicePhase.listening,
          const Duration(seconds: 1),
        );
        final startsInTurn = harness.wake.starts;
        harness.driveTurnIntoSpeakingFromListening(async);
        expect(harness.controller.phase, VoicePhase.speaking);
        async.elapse(const Duration(milliseconds: 100));
        expect(harness.wake.starts, startsInTurn);
        harness.playback.complete();
        elapseUntil(
          async,
          () => harness.controller.phase == VoicePhase.idle,
          const Duration(milliseconds: 250),
        );

        // The device is released: recovery still completes after the cooldown
        // (the retry machinery and the cooldown do not stall each other).
        harness.wake.failKind = null;
        elapseUntil(
          async,
          () => harness.controller.isWakeListenerRunning,
          kWakeRearmAfterSpeechMs + const Duration(seconds: 8),
        );
        expect(harness.controller.isWakeListenerRunning, isTrue);
        expect(harness.controller.wakeListenerError, isEmpty);
      });
    });
  });

  group('wake keeps working after a completed turn', () {
    test('S12: post-turn detection opens a new listening turn', () {
      fakeAsync((async) {
        final harness = _Harness(clock: async.getClock(DateTime(2026, 1, 1)));
        addTearDown(harness.dispose);
        unawaited(harness.controller.initialize());
        elapseUntil(
          async,
          () => harness.controller.isWakeListenerRunning,
          const Duration(milliseconds: 500),
        );

        // Full user-visible cycle: wake -> reply -> playback ends -> cooldown.
        harness.driveTurnIntoSpeaking(async);
        harness.playback.complete();
        elapseUntil(
          async,
          () => harness.controller.isWakeListenerRunning,
          kWakeRearmAfterSpeechMs + const Duration(milliseconds: 500),
        );
        expect(harness.controller.isWakeListenerRunning, isTrue);

        // Saying "gerald" again must open a new turn (the reported bug: wake
        // went dead after a completed turn).
        harness.wake.emit('gerald');
        elapseUntil(
          async,
          () => harness.controller.phase == VoicePhase.listening,
          const Duration(seconds: 2),
        );
        expect(harness.controller.phase, VoicePhase.listening);
        expect(harness.stt.connects, 2);

        // And it keeps working across repeated cycles.
        unawaited(harness.controller.cancel());
        elapseUntil(
          async,
          () => harness.controller.isWakeListenerRunning,
          const Duration(seconds: 1),
        );
        harness.wake.emit('gerald');
        elapseUntil(
          async,
          () => harness.controller.phase == VoicePhase.listening,
          const Duration(seconds: 2),
        );
        expect(harness.controller.phase, VoicePhase.listening);
        expect(harness.stt.connects, 3);
      });
    });

    test('S13: a jammed detection is freed by the watchdog and wake recovers',
        () {
      fakeAsync((async) {
        final harness = _Harness(clock: async.getClock(DateTime(2026, 1, 1)));
        addTearDown(harness.dispose);
        unawaited(harness.controller.initialize());
        elapseUntil(
          async,
          () => harness.controller.isWakeListenerRunning,
          const Duration(milliseconds: 500),
        );

        // The native stop hangs forever (a microphone still owned by a dying
        // capture session): the detection handler must not jam the chain.
        harness.wake.hangStop = true;
        harness.wake.emit('gerald');
        async.elapse(kWakeHandlingWatchdog + const Duration(seconds: 1));

        // Nothing is stuck: the listener is resynced and a later detection
        // still opens a turn.
        harness.wake.hangStop = false;
        elapseUntil(
          async,
          () => harness.controller.isWakeListenerRunning,
          kWakeRearmAfterSpeechMs + const Duration(seconds: 5),
        );
        harness.wake.emit('gerald');
        elapseUntil(
          async,
          () => harness.controller.phase == VoicePhase.listening,
          const Duration(seconds: 8),
        );
        expect(
          harness.controller.phase,
          VoicePhase.listening,
          reason: 'one jammed detection must never kill wake for the session',
        );
      });
    });

    test('S14: detections during an in-flight handler are dropped, not queued',
        () {
      fakeAsync((async) {
        final harness = _Harness(clock: async.getClock(DateTime(2026, 1, 1)));
        addTearDown(harness.dispose);
        unawaited(harness.controller.initialize());
        elapseUntil(
          async,
          () => harness.controller.isWakeListenerRunning,
          const Duration(milliseconds: 500),
        );

        harness.wake.hangStop = true;
        harness.wake.emit('gerald');
        async.elapse(const Duration(milliseconds: 10));
        // Rapid duplicates while the handler is still running are dropped: a
        // second listening turn must never open behind the first one.
        harness.wake.emit('gerald');
        harness.wake.emit('hey_gerald');
        async.elapse(kWakeHandlingWatchdog + const Duration(seconds: 1));
        expect(harness.mic.starts, lessThanOrEqualTo(1));

        // After the chain settles the next detection works normally.
        harness.wake.hangStop = false;
        elapseUntil(
          async,
          () => harness.controller.isWakeListenerRunning,
          const Duration(seconds: 8),
        );
        harness.wake.emit('gerald');
        elapseUntil(
          async,
          () => harness.controller.phase == VoicePhase.listening,
          const Duration(seconds: 8),
        );
        expect(harness.controller.phase, VoicePhase.listening);
        expect(harness.stt.connects, lessThanOrEqualTo(2));
      });
    });
  });

  group('spoken cancel word ("silence")', () {
    test('a whole-utterance cancel word cancels listening without a send', () {
      fakeAsync((async) {
        final harness = _Harness(clock: async.getClock(DateTime(2026, 1, 1)));
        addTearDown(harness.dispose);
        unawaited(harness.controller.initialize());
        elapseUntil(
          async,
          () => harness.controller.isWakeListenerRunning,
          const Duration(milliseconds: 500),
        );
        unawaited(harness.controller.startListening());
        elapseUntil(
          async,
          () => harness.controller.phase == VoicePhase.listening,
          const Duration(seconds: 1),
        );

        harness.stt.emit('Silence.');
        elapseUntil(
          async,
          () => harness.controller.phase == VoicePhase.idle,
          const Duration(seconds: 1),
        );
        expect(harness.controller.phase, VoicePhase.idle);
        expect(harness.controller.errorMessage, isEmpty);
        expect(harness.meta.userMessages, isEmpty);
        expect(harness.playback.playing, isFalse);
      });
    });

    test('a sentence containing the cancel word is ordinary content', () {
      fakeAsync((async) {
        final harness = _Harness(clock: async.getClock(DateTime(2026, 1, 1)));
        addTearDown(harness.dispose);
        unawaited(harness.controller.initialize());
        elapseUntil(
          async,
          () => harness.controller.isWakeListenerRunning,
          const Duration(milliseconds: 500),
        );
        unawaited(harness.controller.startListening());
        elapseUntil(
          async,
          () => harness.controller.phase == VoicePhase.listening,
          const Duration(seconds: 1),
        );

        harness.stt.emit('Silence the notification');
        elapseUntil(
          async,
          () => harness.controller.phase == VoicePhase.listening,
          const Duration(milliseconds: 250),
        );
        expect(harness.controller.phase, VoicePhase.listening);
        expect(harness.stt.connects, 1);
      });
    });

    test('an earlier conversation is never mistaken for a cancel', () {
      fakeAsync((async) {
        final harness = _Harness(clock: async.getClock(DateTime(2026, 1, 1)));
        addTearDown(harness.dispose);
        unawaited(harness.controller.initialize());
        elapseUntil(
          async,
          () => harness.controller.isWakeListenerRunning,
          const Duration(milliseconds: 500),
        );
        unawaited(harness.controller.startListening());
        elapseUntil(
          async,
          () => harness.controller.phase == VoicePhase.listening,
          const Duration(seconds: 1),
        );

        // First turn: the cancel word is spoken alone (consumed as a cancel).
        harness.stt.emit('silence');
        elapseUntil(
          async,
          () => harness.controller.phase == VoicePhase.idle,
          const Duration(seconds: 1),
        );
        expect(harness.controller.phase, VoicePhase.idle);

        // New turn: the latch was reset, but the accumulated transcript (if
        // any) never re-triggers because each event is matched on its own.
        unawaited(harness.controller.startListening());
        elapseUntil(
          async,
          () => harness.controller.phase == VoicePhase.listening,
          const Duration(seconds: 1),
        );
        harness.stt.emit('Open the file');
        elapseUntil(
          async,
          () => harness.controller.phase == VoicePhase.listening,
          const Duration(milliseconds: 250),
        );
        expect(harness.controller.phase, VoicePhase.listening);
      });
    });
  });

  group('spoken cancel word during speaking (stream stays open)', () {
    test('S15: "silence" while speaking cancels exactly once and stops TTS',
        () {
      fakeAsync((async) {
        final harness = _Harness(clock: async.getClock(DateTime(2026, 1, 1)));
        addTearDown(harness.dispose);
        unawaited(harness.controller.initialize());
        elapseUntil(
          async,
          () => harness.controller.isWakeListenerRunning,
          const Duration(milliseconds: 500),
        );

        harness.driveTurnIntoSpeaking(async);
        expect(harness.controller.phase, VoicePhase.speaking);
        expect(harness.playback.playing, isTrue);
        final stopsBefore = harness.playback.stops;
        // The capture stack must still be alive in `speaking`: the whole point
        // of keeping the STT session open through the turn.
        expect(harness.stt.sessions.single.terminated, 0);

        harness.stt.emit('Silence.');
        // A duplicate must not cancel twice: the one-shot latch holds.
        harness.stt.emit('silence');
        elapseUntil(
          async,
          () => harness.controller.phase == VoicePhase.idle,
          const Duration(seconds: 2),
        );

        expect(harness.controller.phase, VoicePhase.idle);
        expect(harness.controller.errorMessage, isEmpty);
        expect(harness.playback.playing, isFalse);
        expect(harness.playback.stops, stopsBefore + 1);
        // Real teardown happened in `_cleanupAudioSession`.
        expect(harness.stt.sessions.single.terminated, 1);
        expect(harness.meta.userMessages, hasLength(1));
      });
    });

    test('S16: a sentence with the cancel word never cancels during speaking',
        () {
      fakeAsync((async) {
        final harness = _Harness(clock: async.getClock(DateTime(2026, 1, 1)));
        addTearDown(harness.dispose);
        unawaited(harness.controller.initialize());
        elapseUntil(
          async,
          () => harness.controller.isWakeListenerRunning,
          const Duration(milliseconds: 500),
        );

        harness.driveTurnIntoSpeaking(async);
        final stopsBefore = harness.playback.stops;
        harness.stt.emit('Silence the notification');
        async.elapse(const Duration(milliseconds: 250));

        expect(harness.controller.phase, VoicePhase.speaking);
        expect(harness.playback.playing, isTrue);
        expect(harness.playback.stops, stopsBefore);
      });
    });

    test('S17: TTS echo transcribed during speaking never pollutes the '
        'committed transcript', () {
      fakeAsync((async) {
        final harness = _Harness(clock: async.getClock(DateTime(2026, 1, 1)));
        addTearDown(harness.dispose);
        unawaited(harness.controller.initialize());
        elapseUntil(
          async,
          () => harness.controller.isWakeListenerRunning,
          const Duration(milliseconds: 500),
        );

        harness.driveTurnIntoSpeaking(async);
        expect(harness.controller.phase, VoicePhase.speaking);
        final transcriptWhileSpeaking = harness.controller.transcript;

        // Gerald's own reply is picked up by the still-open microphone.
        harness.stt.emit('Spoken reply.');
        harness.stt.emitPartial('Spoken rep');
        async.elapse(const Duration(milliseconds: 100));

        expect(harness.controller.phase, VoicePhase.speaking);
        expect(
          harness.controller.transcript,
          transcriptWhileSpeaking,
          reason: 'only `listening` may accumulate the user transcript',
        );
      });
    });
  });

  group('wake re-arm after a superseded turn', () {
    test('S18: a turn cancelled mid-flight still clears _stopping and re-arms '
        'wake', () {
      fakeAsync((async) {
        final harness = _Harness(
          clock: async.getClock(DateTime(2026, 1, 1)),
          metaGated: true,
        );
        addTearDown(harness.dispose);
        unawaited(harness.controller.initialize());
        elapseUntil(
          async,
          () => harness.controller.isWakeListenerRunning,
          const Duration(milliseconds: 500),
        );

        unawaited(harness.controller.startListening());
        elapseUntil(
          async,
          () => harness.controller.phase == VoicePhase.listening,
          const Duration(seconds: 1),
        );
        harness.stt.emit('Hello.');
        unawaited(harness.controller.stopListeningAndSend());
        elapseUntil(
          async,
          () => harness.controller.phase == VoicePhase.thinking,
          const Duration(seconds: 2),
        );
        expect(harness.controller.phase, VoicePhase.thinking);
        expect(harness.controller.hasActiveTurn, isTrue);

        // Supersede the turn while it is still thinking.
        unawaited(harness.controller.cancel());
        elapseUntil(
          async,
          () => harness.controller.isWakeListenerRunning,
          const Duration(seconds: 2),
        );
        expect(harness.controller.phase, VoicePhase.idle);
        expect(harness.controller.isWakeListenerRunning, isTrue);

        // The abandoned turn now settles: it must not leave `_stopping` true
        // (which would silently kill every later wake detection) and must not
        // tear down the newer session.
        harness.meta.release();
        async.elapse(const Duration(milliseconds: 250));
        expect(harness.controller.phase, VoicePhase.idle);
        expect(harness.controller.hasActiveTurn, isFalse);
        expect(harness.controller.isWakeListenerRunning, isTrue);

        // Proof the controller is still usable: a new wake detection starts a
        // fresh listening turn.
        harness.wake.emit('gerald');
        elapseUntil(
          async,
          () => harness.controller.phase == VoicePhase.listening,
          const Duration(seconds: 2),
        );
        expect(harness.controller.phase, VoicePhase.listening);
        expect(harness.stt.connects, 2);
      });
    });

    test('S19: a second wake after a completed turn starts listening', () {
      fakeAsync((async) {
        final harness = _Harness(clock: async.getClock(DateTime(2026, 1, 1)));
        addTearDown(harness.dispose);
        unawaited(harness.controller.initialize());
        elapseUntil(
          async,
          () => harness.controller.isWakeListenerRunning,
          const Duration(milliseconds: 500),
        );

        // Turn 1: wake -> listen -> reply -> playback ends -> cooldown.
        harness.wake.emit('gerald');
        elapseUntil(
          async,
          () => harness.controller.phase == VoicePhase.listening,
          const Duration(seconds: 2),
        );
        harness.driveTurnIntoSpeakingFromListening(async);
        harness.playback.complete();
        elapseUntil(
          async,
          () => harness.controller.isWakeListenerRunning,
          kWakeRearmAfterSpeechMs + const Duration(milliseconds: 500),
        );
        expect(harness.controller.isWakeListenerRunning, isTrue);

        // Turn 2: the reported bug is that this second detection never lands.
        harness.wake.emit('gerald');
        elapseUntil(
          async,
          () => harness.controller.phase == VoicePhase.listening,
          const Duration(seconds: 2),
        );
        expect(harness.controller.phase, VoicePhase.listening);
        expect(harness.stt.connects, 2);
        expect(harness.mic.starts, 2);
      });
    });
  });

  group('stream teardown', () {
    test('S20: the STT session and mic stay alive through speaking and are '
        'released when playback completes', () {
      fakeAsync((async) {
        final harness = _Harness(clock: async.getClock(DateTime(2026, 1, 1)));
        addTearDown(harness.dispose);
        unawaited(harness.controller.initialize());
        elapseUntil(
          async,
          () => harness.controller.isWakeListenerRunning,
          const Duration(milliseconds: 500),
        );

        harness.driveTurnIntoSpeaking(async);
        expect(harness.controller.phase, VoicePhase.speaking);
        // The turn's `finally` already ran (playWav resolves when playback
        // starts): it must NOT have torn the capture stack down.
        async.elapse(const Duration(milliseconds: 50));
        expect(
          harness.stt.sessions.single.terminated,
          0,
          reason: 'the session must outlive the turn into speaking',
        );
        expect(harness.mic.stops, 0);

        harness.playback.complete();
        elapseUntil(
          async,
          () => harness.controller.phase == VoicePhase.idle,
          const Duration(milliseconds: 500),
        );
        async.elapse(const Duration(milliseconds: 250));
        expect(harness.stt.sessions.single.terminated, 1);
        expect(harness.mic.stops, greaterThanOrEqualTo(1));
      });
    });
  });
}

class _Harness {
  _Harness({
    Clock? clock,
    VoiceSettings? settings,
    bool metaGated = false,
    this.ttsThrows = false,
  }) {
    wake = _ScriptedWakeService(clock: clock);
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
      ttsClient: _FakeTtsClient(throws: ttsThrows),
      microphone: mic,
      playback: playback,
      wakeWordService: wake,
      wakeClock: clock?.now,
    );
  }

  final bool ttsThrows;
  late final _ScriptedWakeService wake;
  late final _FakeSttClient stt;
  late final _FakeMicrophone mic;
  late final _FakePlayback playback;
  late final _FakeMetaClient meta;
  late final VoiceConversationController controller;

  /// Drives a complete turn from idle into `speaking` with playback running.
  void driveTurnIntoSpeaking(FakeAsync async) {
    unawaited(controller.startListening());
    elapseUntil(
      async,
      () => controller.phase == VoicePhase.listening,
      const Duration(seconds: 1),
    );
    driveTurnIntoSpeakingFromListening(async);
  }

  /// Drives a turn already in `listening` into `speaking`.
  void driveTurnIntoSpeakingFromListening(FakeAsync async) {
    stt.emit('What time is it?');
    unawaited(controller.stopListeningAndSend());
    elapseUntil(
      async,
      () => controller.phase == VoicePhase.speaking,
      const Duration(seconds: 3),
    );
  }

  void dispose() {
    controller.dispose();
  }
}

class _ScriptedWakeService implements WakeWordService {
  _ScriptedWakeService({Clock? clock}) : _clock = clock?.now ?? DateTime.now;

  final DateTime Function() _clock;
  final _detections = StreamController<String>.broadcast();
  final List<String?> startDeviceIds = [];
  final List<int> startOffsetsMs = [];

  int starts = 0;
  int stops = 0;
  int disposes = 0;
  bool _running = false;
  WakeListenerState _state = WakeListenerState.off;
  String _lastError = '';
  WakeListenerFailure? _lastFailure;
  DateTime? _firstStartAt;

  WakeListenerFailureKind? failKind;
  String failPhase = WakeListenerPhase.open;
  String failMessage = 'microphone busy';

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
    if (kind != null) {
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

  /// When true, `stop()` never completes (simulates a microphone that stayed
  /// owned by a dying capture session).
  bool hangStop = false;

  @override
  Future<void> stop() {
    stops++;
    if (hangStop) return Completer<void>().future;
    _running = false;
    _state = WakeListenerState.off;
    return Future<void>.value();
  }

  @override
  Future<void> dispose() async {
    disposes++;
    _running = false;
    _state = WakeListenerState.off;
    if (!_detections.isClosed) await _detections.close();
  }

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

class _FakeMicrophone implements MicrophoneCaptureService {
  int starts = 0;
  int stops = 0;

  @override
  Future<Stream<Uint8List>> startPcm16Stream({InputDevice? device}) async {
    starts++;
    return const Stream<Uint8List>.empty();
  }

  @override
  Future<List<InputDevice>> availableInputDevices() async =>
      const <InputDevice>[];

  @override
  Future<void> stop() async {
    stops++;
  }

  @override
  Future<void> dispose() async {}
}

class _FakeSttClient extends AssemblyAiSttClient {
  int connects = 0;
  late _FakeSttSession _session;

  /// Every session handed out, oldest first (teardown assertions).
  final List<_FakeSttSession> sessions = <_FakeSttSession>[];

  @override
  Future<AssemblySttSession> connect({required String apiKey}) async {
    connects++;
    _session = _FakeSttSession();
    sessions.add(_session);
    return _session;
  }

  void emit(String transcript) {
    _session.emit(
      AssemblySttEvent(type: 'Turn', transcript: transcript, endOfTurn: true),
    );
  }

  /// Emits a non-final (partial) turn update.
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
    // Never `await _events.close()`: `close()` completes in the zone the
    // controller was created in, which under `fakeAsync` is not the test zone.
    if (!_events.isClosed) unawaited(_events.close());
  }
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
  _FakeTtsClient({this.throws = false});
  final bool throws;

  @override
  Future<Uint8List> synthesizeWav({
    required String apiKey,
    required String text,
    String? voiceId,
    String? language,
  }) async {
    if (throws) throw StateError('tts exploded');
    return Uint8List(44);
  }
}

class _FakeMetaClient extends MetaModelClient {
  _FakeMetaClient({this.gated = false});
  final bool gated;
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
    if (gated) await _release.future;
    return 'Spoken reply.';
  }
}
