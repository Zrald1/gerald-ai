PIN wake capture to a real microphone. Research digest: Intermediate/subagent/briefs/research_wake_mic_pinning.md. Symptom: during a voice call the wake word never fires — the retry plan tries `null` (system default capture) second, and defaults flip to virtual/call endpoints; silent-stream detection only arms for explicit devices.

File: lib/voice/voice_conversation_controller.dart `_beginWakeRetryRound` (~:1447) + a new pure helper (put next to the wake policy helpers or in lib/voice/wake_word_policy.dart if it fits that file's role).

1. New pure helper `isVirtualCaptureEndpoint(String label)` (or `classifyWakeCandidate(InputDevice)`): returns true for virtual/loopback capture labels — case-insensitive substring set: 'stereo mix','stereomix','what u hear','loopback','cable output','voicemeeter','virtual audio','virtual cable','wave (','obs virtual'. Unit-test the exact label list incl. real mic labels that must NOT match ('Microphone (USB...)','Headset Microphone','Array Microphone','Realtek...Mic').
2. `_beginWakeRetryRound` candidate order becomes: remembered device (always first, regardless of label) -> explicit non-virtual device ids (enumeration order) -> explicit VIRTUAL device ids (only if no physical candidates — a virtual endpoint beats nothing when it's literally the only input) -> `null` LAST. Update the comment at :1460 explaining null-last (default follows flipped endpoints, so it is the last resort, not the default choice).
3. If `_armLiveness(device)` in wake_word_service.dart can arm for a null device (check ~:1038 — `armed = kDetectSilentWakeStream && device != null`): arm it for the null candidate too ONLY if harmless; if the path requires device!=null semantics, leave as-is and note it.
4. STT path: `microphone.startPcm16Stream()` at ~:828 — if passing `resolveRememberedDevice(...)` there is a 3-line change, do it (user's dictation should follow the same mic); if it interacts with session lifecycle, skip + note.
5. Tests: extend the self-wake/policy test coverage — candidate ordering (remembered first, physical before virtual, null last), label classifier table, "only virtual devices" -> virtual tried before null, empty enumeration -> [null] fallback. Match existing test fakes for InputDevice.

Do NOT regress: wake-suppression machinery (_wakeSuppressUntil/_scheduleWakeRearm/kVoiceCancelWord), the in-flight watchdog work (_handlingWake bounds), retry-ladder delays, _wakeSync serialization.

Verify: C:\flutter\bin\flutter.bat analyze lib/voice/ + focused tests. Report files changed + results.
