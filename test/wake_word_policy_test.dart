import 'package:flutter_test/flutter_test.dart';
import 'package:gerald_overlay/voice/voice_conversation_controller.dart'
    show CapsLockVoiceAction, VoicePhase, capsLockVoiceAction;
import 'package:gerald_overlay/voice/wake_word_policy.dart';
import 'package:record/record.dart' show InputDevice;

void main() {
  group('wakeWordAction', () {
    const expected = <VoicePhase, WakeWordAction>{
      VoicePhase.idle: WakeWordAction.startListening,
      VoicePhase.error: WakeWordAction.startListening,
      // Self-wake exclusion: Gerald's own TTS is the wake word's input, so a
      // detection while speaking is dropped instead of barging in.
      VoicePhase.speaking: WakeWordAction.ignore,
      VoicePhase.listening: WakeWordAction.ignore,
      VoicePhase.thinking: WakeWordAction.ignore,
    };

    test('covers every phase when enabled', () {
      for (final phase in VoicePhase.values) {
        expect(
          wakeWordAction(phase, enabled: true),
          expected[phase],
          reason: 'phase $phase',
        );
      }
    });

    test('never acts when disabled', () {
      for (final phase in VoicePhase.values) {
        expect(
          wakeWordAction(phase, enabled: false),
          WakeWordAction.ignore,
          reason: 'phase $phase',
        );
      }
    });
  });

  group('shouldRunWakeListener', () {
    const expectedEnabled = <VoicePhase, bool>{
      VoicePhase.idle: true,
      VoicePhase.error: true,
      // No kernel while Gerald speaks its own reply into the mic.
      VoicePhase.speaking: false,
      VoicePhase.listening: false,
      VoicePhase.thinking: false,
    };

    test('runs only while idle or errored when enabled', () {
      for (final phase in VoicePhase.values) {
        expect(
          shouldRunWakeListener(phase, enabled: true),
          expectedEnabled[phase],
          reason: 'phase $phase',
        );
      }
    });

    test('never runs when disabled or unavailable', () {
      for (final phase in VoicePhase.values) {
        expect(
          shouldRunWakeListener(phase, enabled: false),
          isFalse,
          reason: 'disabled phase $phase',
        );
        expect(
          shouldRunWakeListener(
            phase,
            enabled: true,
            listenerAvailable: false,
          ),
          isFalse,
          reason: 'unavailable phase $phase',
        );
      }
    });

    test('never runs while the STT microphone owns capture', () {
      expect(
        shouldRunWakeListener(VoicePhase.listening, enabled: true),
        isFalse,
      );
      expect(
        shouldRunWakeListener(VoicePhase.thinking, enabled: true),
        isFalse,
      );
    });

    test('never runs while Gerald is speaking its own reply', () {
      expect(
        shouldRunWakeListener(VoicePhase.speaking, enabled: true),
        isFalse,
      );
    });
  });

  group('parity with the Caps Lock fallback policy', () {
    test('agrees with capsLockVoiceAction on speak/listen/ignore', () {
      for (final phase in VoicePhase.values) {
        final capsLock = capsLockVoiceAction(phase);
        final wake = wakeWordAction(phase, enabled: true);
        switch (phase) {
          case VoicePhase.speaking:
            // Deliberate divergence: Caps Lock stays the user-intended,
            // non-acoustic barge-in, while the spoken wake word is ignored
            // during playback so Gerald's own TTS ("... Gerald ...") can
            // never cut the reply off and start a recording turn.
            expect(capsLock, CapsLockVoiceAction.interruptAndListen);
            expect(wake, WakeWordAction.ignore);
          case VoicePhase.listening:
            expect(capsLock, CapsLockVoiceAction.stopAndSend);
            expect(wake, WakeWordAction.ignore);
          case VoicePhase.thinking:
            // Caps Lock cancels the running turn (a new task starts from the
            // hold); a bare spoken wake word is still ignored so a late reply
            // can never race into a new turn.
            expect(capsLock, CapsLockVoiceAction.cancelAndListen);
            expect(wake, WakeWordAction.ignore);
          case VoicePhase.idle || VoicePhase.error:
            // Caps Lock waits for a hold; the spoken wake word is the arming
            // gesture so it starts listening immediately.
            expect(capsLock, CapsLockVoiceAction.holdToStart);
            expect(wake, WakeWordAction.startListening);
        }
      }
    });
  });

  group('isVoiceCancelUtterance', () {
    test('matches the cancel word alone, normalized', () {
      for (final input in ['silence', 'Silence.', '  SILENCE!  ', 'silence…']) {
        expect(isVoiceCancelUtterance(input), isTrue, reason: input);
      }
    });

    test('never matches content that merely contains the word', () {
      for (final input in [
        '',
        '   ',
        'silence the notification',
        'set the phone to silence',
        'silences',
        'please be quiet',
      ]) {
        expect(isVoiceCancelUtterance(input), isFalse, reason: input);
      }
    });

    test('supports a custom cancel word', () {
      expect(isVoiceCancelUtterance('Stop', word: 'stop'), isTrue);
      expect(isVoiceCancelUtterance('stop the music', word: 'stop'), isFalse);
      expect(isVoiceCancelUtterance('silence', word: 'stop'), isFalse);
      expect(isVoiceCancelUtterance('silence', word: '  '), isFalse);
    });

    test('default constant is the spoken cancel word', () {
      expect(kVoiceCancelWord, 'silence');
    });
  });

  group('stripProceedWord', () {
    test('strips a trailing proceed word and keeps the spoken casing', () {
      final result = stripProceedWord('What Is The Weather proceed', 'proceed');
      expect(result.triggered, isTrue);
      expect(result.cleaned, 'What Is The Weather');
      expect(result.hasText, isTrue);
    });

    test('handles trailing punctuation and mixed case', () {
      final result = stripProceedWord('Book the flight, Proceed.', 'proceed');
      expect(result.triggered, isTrue);
      expect(result.cleaned, 'Book the flight');
    });

    test('proceed alone triggers with an empty cleaned transcript', () {
      for (final input in ['proceed', 'Proceed.', '  PROCEED!  ', 'proceed:']) {
        final result = stripProceedWord(input, 'proceed');
        expect(result.triggered, isTrue, reason: input);
        expect(result.cleaned, '', reason: input);
        expect(result.hasText, isFalse, reason: input);
      }
    });

    test('strips a duplicated trailing word completely', () {
      final spaced = stripProceedWord('Do it proceed proceed', 'proceed');
      expect(spaced.triggered, isTrue);
      expect(spaced.cleaned, 'Do it');

      final punctuated = stripProceedWord('Nice work, proceed; proceed!', 'proceed');
      expect(punctuated.triggered, isTrue);
      expect(punctuated.cleaned, 'Nice work');
    });

    test('mid-utterance proceed does not trigger', () {
      const input = 'proceed to the next step';
      final result = stripProceedWord(input, 'proceed');
      expect(result.triggered, isFalse);
      expect(result.cleaned, input);
    });

    test('proceed inside a longer word does not trigger', () {
      for (final input in ['it proceeds nicely', 'we proceeded anyway', 'proceed2']) {
        final result = stripProceedWord(input, 'proceed');
        expect(result.triggered, isFalse, reason: input);
        expect(result.cleaned, input, reason: input);
      }
    });

    test('supports a custom proceed word case-insensitively', () {
      final result = stripProceedWord('Ship the box Dispatch', 'dispatch');
      expect(result.triggered, isTrue);
      expect(result.cleaned, 'Ship the box');

      final ignored = stripProceedWord('Ship the box proceed', 'dispatch');
      expect(ignored.triggered, isFalse);
      expect(ignored.cleaned, 'Ship the box proceed');
    });

    test('supports a multi-word configured proceed word', () {
      final result = stripProceedWord(
        'Ready when you are go ahead',
        'go ahead',
      );
      expect(result.triggered, isTrue);
      expect(result.cleaned, 'Ready when you are');

      final partial = stripProceedWord('Ready when you are go', 'go ahead');
      expect(partial.triggered, isFalse);
      expect(partial.cleaned, 'Ready when you are go');
    });

    test('preserves apostrophes and non-ASCII kept text', () {
      final apostrophe = stripProceedWord("Don't stop proceed", 'proceed');
      expect(apostrophe.triggered, isTrue);
      expect(apostrophe.cleaned, "Don't stop");

      final accented = stripProceedWord('Écoute ça proceed', 'proceed');
      expect(accented.triggered, isTrue);
      expect(accented.cleaned, 'Écoute ça');
    });

    test('leaves transcripts without a trigger untouched', () {
      const input = '  Tell me about  tides ';
      final result = stripProceedWord(input, 'proceed');
      expect(result.triggered, isFalse);
      expect(result.cleaned, input);
    });

    test('blank configured word or blank transcript never triggers', () {
      expect(stripProceedWord('do it proceed', '   ').triggered, isFalse);
      expect(stripProceedWord('do it proceed', '').triggered, isFalse);
      final empty = stripProceedWord('', 'proceed');
      expect(empty.triggered, isFalse);
      expect(empty.cleaned, '');
    });

    test('ProceedStrip carries value equality', () {
      expect(
        const ProceedStrip(cleaned: 'a', triggered: true),
        const ProceedStrip(cleaned: 'a', triggered: true),
      );
      expect(
        const ProceedStrip(cleaned: 'a', triggered: true),
        isNot(const ProceedStrip(cleaned: 'a', triggered: false)),
      );
    });
  });

  group('stripProceedFromParts', () {
    test('detects the trigger split across committed and partial parts', () {
      final result = stripProceedFromParts(
        'Turn on the lights',
        'proceed',
        'proceed',
      );
      expect(result.triggered, isTrue);
      expect(result.cleaned, 'Turn on the lights');
    });

    test('detects the trigger inside the committed transcript', () {
      final result = stripProceedFromParts(
        'Turn On The Lights, Proceed.',
        '',
        'proceed',
      );
      expect(result.triggered, isTrue);
      expect(result.cleaned, 'Turn On The Lights');
    });

    test('returns the cleaned full transcript, not a delta', () {
      final result = stripProceedFromParts(
        'First part',
        'second part proceed',
        'proceed',
      );
      expect(result.triggered, isTrue);
      expect(result.cleaned, 'First part second part');
    });

    test('does not trigger on partial words still being spoken', () {
      final result = stripProceedFromParts('Set a timer', 'for ten', 'proceed');
      expect(result.triggered, isFalse);
      expect(result.cleaned, 'Set a timer for ten');
    });

    test('handles blank parts', () {
      final empty = stripProceedFromParts('', '', 'proceed');
      expect(empty.triggered, isFalse);
      expect(empty.cleaned, '');

      final onlyPartial = stripProceedFromParts(
        '   ',
        'Proceed',
        'proceed',
      );
      expect(onlyPartial.triggered, isTrue);
      expect(onlyPartial.cleaned, '');
    });
  });

  group('stripWakeWordPrefix', () {
    test('removes one leading wake word and keeps the rest', () {
      expect(
        stripWakeWordPrefix('Gerald what time is it', 'gerald'),
        'what time is it',
      );
      expect(
        stripWakeWordPrefix('Gerald, what time is it?', 'gerald'),
        'what time is it?',
      );
    });

    test('drops the separator that followed the wake word', () {
      // Both words and the separator between them belong to the trigger.
      expect(
        stripWakeWordPrefix('GERALD: open the file', 'gerald'),
        'open the file',
      );
      expect(stripWakeWordPrefix('gerald. do it', 'gerald'), 'do it');
    });

    test('a lone wake word becomes empty', () {
      expect(stripWakeWordPrefix('Gerald', 'gerald'), '');
      expect(stripWakeWordPrefix('Gerald!', 'gerald'), '');
      expect(stripWakeWordPrefix('  gerald  ', 'gerald'), '');
    });

    test('removes only the first leading occurrence', () {
      expect(
        stripWakeWordPrefix('Gerald gerald is my name', 'gerald'),
        'gerald is my name',
      );
    });

    test('supports a multi-word wake phrase', () {
      expect(
        stripWakeWordPrefix('Hey Gerald open the file', 'hey gerald'),
        'open the file',
      );
      expect(stripWakeWordPrefix('Hey Gerald', 'hey gerald'), '');
    });

    test('does not match a mid-sentence or partial wake word', () {
      const mid = 'what did Gerald say';
      expect(stripWakeWordPrefix(mid, 'gerald'), mid);

      const longer = 'Geralds folder is open';
      expect(stripWakeWordPrefix(longer, 'gerald'), longer);

      const heyOnly = 'hey open the file';
      expect(stripWakeWordPrefix(heyOnly, 'hey gerald'), heyOnly);
    });

    test('blank wake word or blank transcript leaves text unchanged', () {
      expect(stripWakeWordPrefix('Gerald hi', '  '), 'Gerald hi');
      expect(stripWakeWordPrefix('Gerald hi', ''), 'Gerald hi');
      expect(stripWakeWordPrefix('', 'gerald'), '');
      expect(stripWakeWordPrefix('   ', 'gerald'), '   ');
    });
  });

  group('isVirtualCaptureEndpoint', () {
    const virtualLabels = <String>[
      'Stereo Mix (Realtek(R) Audio)',
      'StereoMix',
      'stereomix',
      'What U Hear (Sound Blaster)',
      'Loopback',
      'CABLE Output (VB-Audio Virtual Cable)',
      'Voicemeeter Out B1',
      'Virtual Audio Cable',
      'Wave (Sound Blaster)',
      'OBS Virtual Audio',
      '  STEREO MIX  ',
    ];

    const physicalLabels = <String>[
      'Microphone (USB Audio Device)',
      'Headset Microphone',
      'Array Microphone (Intel Smart Sound)',
      'Realtek High Definition Audio Mic',
      'Microphone (Realtek(R) Audio)',
      'Microphone Array (2- USB2.0 MIC)',
      '',
    ];

    test('matches virtual and loopback labels case-insensitively', () {
      for (final label in virtualLabels) {
        expect(isVirtualCaptureEndpoint(label), isTrue, reason: label);
      }
    });

    test('never matches a real microphone label', () {
      for (final label in physicalLabels) {
        expect(isVirtualCaptureEndpoint(label), isFalse, reason: label);
      }
    });
  });

  group('buildWakeCandidatePlan', () {
    test('remembered first, then real mics, then the system default', () {
      final plan = buildWakeCandidatePlan(
        devices: const <InputDevice>[
          InputDevice(id: 'd1', label: 'Mic One'),
          InputDevice(id: 'd2', label: 'Mic Two'),
          InputDevice(id: 'd3', label: 'Mic Three'),
        ],
        rememberedId: 'd2',
      );
      expect(plan, <String?>['d2', 'd1', 'd3', null]);
    });

    test('physical microphones come before virtual endpoints', () {
      final plan = buildWakeCandidatePlan(
        devices: const <InputDevice>[
          InputDevice(id: 'mix', label: 'Stereo Mix (Realtek Audio)'),
          InputDevice(id: 'd1', label: 'Microphone (USB Audio Device)'),
          InputDevice(id: 'cable', label: 'CABLE Output (VB-Audio)'),
          InputDevice(id: 'd2', label: 'Headset Microphone'),
        ],
      );
      expect(plan, <String?>['d1', 'd2', null],
          reason: 'virtual endpoints are never tried while a real mic exists');
    });

    test('an all-virtual enumeration still tries them, before the default',
        () {
      final plan = buildWakeCandidatePlan(
        devices: const <InputDevice>[
          InputDevice(id: 'mix', label: 'Stereo Mix (Realtek Audio)'),
          InputDevice(id: 'cable', label: 'CABLE Output (VB-Audio)'),
        ],
      );
      expect(plan, <String?>['mix', 'cable', null]);
    });

    test('a remembered device wins regardless of its label', () {
      final plan = buildWakeCandidatePlan(
        devices: const <InputDevice>[
          InputDevice(id: 'd1', label: 'Microphone (USB Audio Device)'),
          InputDevice(id: 'cable', label: 'CABLE Output (VB-Audio)'),
        ],
        rememberedId: 'cable',
      );
      expect(plan, <String?>['cable', 'd1', null]);
    });

    test('empty enumeration falls back to the system default only', () {
      expect(
        buildWakeCandidatePlan(devices: const <InputDevice>[]),
        <String?>[null],
      );
      expect(
        buildWakeCandidatePlan(
          devices: const <InputDevice>[InputDevice(id: '', label: 'Mic One')],
        ),
        <String?>[null],
        reason: 'an id-less endpoint can never be pinned',
      );
    });

    test('drops duplicate and empty ids and keeps the default last', () {
      final plan = buildWakeCandidatePlan(
        devices: const <InputDevice>[
          InputDevice(id: 'd1', label: 'Mic One'),
          InputDevice(id: 'd1', label: 'Mic One (dup)'),
          InputDevice(id: '', label: 'Mic Ghost'),
          InputDevice(id: 'd2', label: 'Mic Two'),
        ],
      );
      expect(plan, <String?>['d1', 'd2', null]);
    });

    test('never opens a virtual endpoint while a real mic is available', () {
      final plan = buildWakeCandidatePlan(
        devices: const <InputDevice>[
          InputDevice(id: 'cable', label: 'CABLE Output (VB-Audio)'),
          InputDevice(
            id: 'array',
            label: 'Array Microphone (Intel Smart Sound)',
          ),
        ],
        rememberedId: '',
      );
      expect(plan, <String?>['array', null]);
    });

    test('remembered virtual device does not revive the other virtuals', () {
      final plan = buildWakeCandidatePlan(
        devices: const <InputDevice>[
          InputDevice(id: 'mix', label: 'Stereo Mix'),
          InputDevice(id: 'cable', label: 'CABLE Output (VB-Audio)'),
          InputDevice(id: 'd1', label: 'Microphone (USB Audio Device)'),
        ],
        rememberedId: 'cable',
      );
      expect(plan, <String?>['cable', 'd1', null]);
    });
  });
}
