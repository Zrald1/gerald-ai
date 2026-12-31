# Lead plan: exclude Gerald's own TTS from wake activation

## Understanding
During `speaking`, `_syncWakeListener()` re-arms the wake listener (barge-in design). Speaker output containing "Gerald" re-fires `_onWakeDetection` → `interruptAndListen` → self-cutoff + spurious record turn. Deterministic fix (no AEC available): never listen for the wake word while Gerald is speaking, plus a short post-speech cooldown, plus drop straggler detections on a suppress-until timestamp.

## Changes (all in lib/voice/voice_conversation_controller.dart + policy/tests)

1. **Policy gate**: wherever the wake-should-run predicate lives (`_syncWakeListener`/`shouldRunWakeListener`/`_canOwnWakeMic`), add `_phase == VoicePhase.speaking || _suppressWakeUntil != null && now < _suppressWakeUntil` → do not start (or stop if running). Keep `_wakeSync` serialization.

2. **Suppress-until timestamp**: `DateTime? _wakeSuppressUntil` (or int ticks via the existing clock injection — check how tests fakeAsync time; use the injectable clock/DateTime.now consistently with file conventions). Set `_wakeSuppressUntil = now + kWakeRearmAfterSpeechMs` in the turn `finally` BEFORE `_syncWakeListener()` when the turn ended in/after `speaking` (i.e., playback was attempted or phase was speaking at cleanup). Also set it inside `interruptSpeakingAndListen`? NO — barge-in goes straight to a new `listening` turn; suppression only applies to the wake listener, which stays off during listening anyway. Keep it simple: set on speaking-exit only.

3. **Cooldown re-arm**: when `_syncWakeListener` sees suppression active and `shouldRun` would otherwise be true, schedule a generation-stamped `Timer(kWakeRearmAfterSpeechMs remaining)` that calls `_syncWakeListener()` again — same `_wakeRetryGeneration`-style stamping as the retry ladder so config changes/dispose/new turns cancel stale timers. Cap: no more than one pending re-arm timer (`_wakeRearmTimer`).

4. **Detection guard**: in `_onWakeDetection`, before the action switch: `if (_phase == VoicePhase.speaking || (now < _wakeSuppressUntil)) return;` — drop stragglers. Note `_wakeHandling` serialization means a detection queued during speaking may run post-transition; the timestamp check catches it.

5. **`wakeWordAction` policy**: leave the `speaking→interruptAndListen` mapping OR change to `ignore` — decide after reading `wake_word_policy.dart`: if `_onWakeDetection` guards suppress the path entirely, the mapping is dead code for self-wake but documents intent; prefer changing it to `ignore` ONLY if tests show it isn't used for a real barge-in-via-wake feature flag. Simpler: keep mapping, add the suppress guard — mapping then only matters if suppression is bypassed by a queued detection.

6. **Constants**: `const int kWakeRearmAfterSpeechMs = 500;` near `kCapsLockHoldThresholdMs`-style constants. 500ms covers small-room echo tail without noticeably deadening wake after replies.

## Test matrix (extend the existing fakeAsync controller suite)
- S-self-1: turn ends in speaking → wake listener NOT running during playback; re-arms only after elapsing 500ms.
- S-self-2: detection fired during speaking → ignored (no interruptSpeakingAndListen call; phase stays speaking until playback completes).
- S-self-3: detection fired during cooldown (after playback, before 500ms) → ignored; wake live after window.
- S-self-4: Caps Lock interrupt during speaking still barges (cancelAndListen path unaffected).
- S-self-5: wake disabled → no listeners/timers created.
- S-self-6: new turn supersedes during cooldown → stale re-arm timer cannot start the listener (generation check).

## Risks
- Suppression window must not deadlock wake after long TTS — it's time-based, not event-based.
- `_wakeSync` chain ordering: re-arm timer must enter the same serialized gate to avoid racing `_stopWakeListener`.
- fakeAsync: all new waits must be bounded/ellapse-able (lesson from S3b/S7/S8).

## Companion feature in the same wave: spoken "silence" cancel
User chose the word **"silence"** (deliberately rare — won't collide with task content or TTS output) as the universal cancel. REVISED per user: it must ALSO work during `speaking` — "Gerald" is the word blocked during playback, "silence" is the word allowed.

KEY ENABLER (verified `voice_conversation_controller.dart:688-701`): the STT session stays OPEN during `speaking` — `_cleanupAudioSession()` runs in the `finally` AFTER `playback.playWav()`. So transcript events keep flowing during playback; matching "silence" there costs zero extra capture.

- **Match rule** (all phases where a stream exists — `listening`, `thinking`, `speaking`): normalized utterance (trim, lowercase, strip trailing punctuation) equals exactly `"silence"` — whole-utterance equality, never substring/suffix. TTS's own reply arrives as multi-word utterances so it can never match; residual risk = TTS pausing around a lone word "silence." (astronomically rare, user accepted). Constant: `const String kVoiceCancelWord = 'silence'` (user already renamed once — keep it one-line changeable). Wire as `_maybeHandleCancelWord` next to `_maybeHandleProceedWord` in `_handleSttEvent` (~line 790).
- **Action — `listening`/`thinking`**: cancel the turn → `idle`, no send (distinct from `stopListeningAndSend`; the proceed path sends, this one discards).
- **Action — `speaking`**: cancel playback → `idle`. Reuse the `interruptSpeakingAndListen` internals minus the re-listen (extract `cancelActiveTurn({bool thenListen})` or add `cancelSpeaking()`): bump `_playbackGeneration`, null `_activeTurn`, `playback.stop()`, `_cleanupAudioSession()`, `_phase = idle`, then `_syncWakeListener()` — which now hits the suppress-until cooldown, so the wake re-arms after the tail without the just-spoken "silence" leaking into a fresh turn.
- **`idle`/`error`**: no-op.
- Caps Lock `interruptSpeakingAndListen` during speaking stays unchanged (barge-in → new listen).
- "proceed" stays the execute/confirm word — unchanged.
- `_proceedTriggered`-style one-shot flag `_cancelWordConsumed` so a second transcript event of the same utterance cannot double-cancel.

## Verification
`flutter test --concurrency=1 --name "wake|Wake|voice"` focused suite + `flutter analyze lib/voice`.
