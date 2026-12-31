# Research digest: Gerald self-wake on its own TTS output

## Sources
- https://image-ppubs.uspto.gov/dirsearch-public/print/downloadPdf/20240363112 — US Patent App 20240363112 "SELF-TRIGGER PREVENTION": when a device outputs audio containing the wakeword, the echoed TTS can self-trigger the KWS engine. Remedy class: suppress wakeword detections during device playback unless near-end speech is present; correlation between AEC output and reference signal decides. Without near-end speech, suppression applies.
- https://arxiv.org/html/2111.10639v3 — "Implicit Acoustic Echo Cancellation for KWS and Device-Directed Speech Detection": echoed TTS degrades KWS; iAEC uses a reference-channel mic — heavy ML approach, needs playback reference feed we don't have.
- https://doi.org/10.1121/10.0008019 — Reference-free AEC for Alexa barge-in: multi-mic array approach; Gerald is single-mic, not applicable.

## Problem (user report)
Gerald's TTS reply contains the word "Gerald" (or sounds close enough). The wake listener is LIVE during `speaking` phase by design (voice barge-in). The mic hears the speaker output → `_onWakeDetection` fires → `wakeWordAction(speaking)` returns `interruptAndListen` → Gerald cuts off its own reply and opens a recording turn ("it stops because it says gerald so it tries to record again").

## Code facts (file:line, verified)
- `lib/voice/voice_conversation_controller.dart:668` — `_phase = VoicePhase.speaking` before TTS synth; `playback.playWav(wav)` at ~688.
- `voice_conversation_controller.dart:693-701` — finally: `_cleanupAudioSession()` + `_syncWakeListener()` runs after playback; comment: "listening/thinking keep it suspended" — `speaking` currently ALLOWS wake listening (barge-in feature).
- `voice_conversation_controller.dart:1299-1322` — `_onWakeDetection`: guards `_starting/_stopping/_interrupting`, then `wakeWordAction(_phase)`; `interruptAndListen` → `interruptSpeakingAndListen()`.
- `voice_conversation_controller.dart:711-734` — `interruptSpeakingAndListen` = the Caps Lock barge-in path (stops playback, cleanup, `_stopWakeListener()`); works independent of wake word.
- `wake_word_service.dart` — `WakeListenerState{off,starting,listening,suspended,failed}`; controller `_stopWakeListener()`/`_syncWakeListener()` own lifecycle. Detections arrive via `_wakeSub`/callback → `_handleWake(label)` → serialized `_wakeHandling` chain (1280-1297).
- `lib/voice/wake_word_policy.dart` — `wakeWordAction(phase, {enabled})` maps phase→action; `speaking` maps to `interruptAndListen` (see controller:1303).

## Design decision (lead)
Without an AEC reference channel or mic array we CANNOT distinguish Gerald's own TTS from the user's voice acoustically. The deterministic, patent-aligned exclusion is:

1. **Do not run the wake listener during `speaking` at all** — `_syncWakeListener` policy/`shouldRunWakeListener` must return false while `_phase == VoicePhase.speaking` (and during `interruptSpeakingAndListen`'s transition). This makes self-wake impossible by construction.
2. **Drop late detections**: any detection that arrives while phase is `speaking` (queued in `_wakeHandling` across the transition) must map to `WakeWordAction.ignore` — `wakeWordAction` policy change for `speaking` (or a controller-side guard before the action switch). Belt + suspenders for the transition race.
3. **Post-speech cooldown**: after playback ends, room echo tail can still carry the tail of "Gerald" — re-arm the wake listener only after a short cooldown (constant `kWakeRearmAfterSpeechMs`, ~400-700ms, timer generation-stamped like the existing retry machinery so a newer turn/supersede cancels it).
4. **Barge-in unchanged**: Caps Lock `interruptSpeakingAndListen` during `speaking` is the user-intended interrupt path and stays. Wake-word barge-in during Gerald's own speech is sacrificed — it was the vector for self-wake, and the user explicitly asked to exclude Gerald's voice from wake activation.

## Edge cases to cover in plan/tests
- Detection queued mid-transition (speaking→idle): cooldown guard must still drop it — gate on a monotonic "suppressUntil" timestamp, not just current phase.
- Barge-in already ran (phase speaking→idle via Caps Lock): cooldown must not block the NEW turn's listeners.
- `updateConfig`/dispose during cooldown: generation-stamp cancels stale timers.
- Wake OFF → no behavior change.
- `speaking` phase very short (error before playback): cooldown still bounded, never blocks idle wake for long.
