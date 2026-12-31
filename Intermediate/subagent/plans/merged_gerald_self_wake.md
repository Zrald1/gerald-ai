# Merged plan: self-wake exclusion + spoken "silence" cancel

Sources merged: `sub_gerald_self_wake.md` (suppression machinery, test matrix — adopted nearly verbatim) + `lead_gerald_self_wake.md` (silence-cancel spec, revised after user clarification) + lead re-verification of `cancel()` (controller:739-753) and `wake_word_policy.dart` (full read).

## Decisions

**A. Self-wake exclusion (from sub plan, adopted).**
1. `wake_word_policy.dart:28` — `VoicePhase.speaking => WakeWordAction.ignore` (enum value `interruptAndListen` kept for Caps Lock semantics docs; it becomes unreachable for wake word).
2. `wake_word_policy.dart:47` — `VoicePhase.speaking` removed from the `shouldRunWakeListener` true-branch → listener never runs during TTS. (`_canOwnWakeMic` stays the pure phase predicate — retry ladder untouched.)
3. `kWakeRearmAfterSpeechMs = 500` const; injectable clock; monotonic `_wakeSuppressUntil`; helpers `_wakeSuppressed`/`_suppressWakeFor`/`_clearWakeSuppression`/`_scheduleWakeRearm`; generation-stamped `_wakeRearmTimer` (same stamping pattern as `_wakeRetryGeneration`). Set when a turn exits `speaking` (finally after `playWav`) and on the playback-completed listener path; cleared in `interruptSpeakingAndListen`; timer torn down in `dispose` and in `_stopWakeListener` (sub plan's open choice → DO cancel it there, harmless).
4. Gate in `_applyWakeListenerState`: `shouldRun = _shouldRunWakeNow && !_wakeSuppressed`; drop late detections in `_onWakeDetection` via `_wakeSuppressed` check before the action switch.
5. Caps Lock `interruptSpeakingAndListen` + `cancelAndListen` unchanged.

**B. "silence" voice cancel (lead spec, new).**
6. `const String kVoiceCancelWord = 'silence'` near other controller constants.
7. `_maybeHandleCancelWord(String utteranceText)` called from `_handleSttEvent` beside `_maybeHandleProceedWord()` — pass the per-event `text` (utterance transcript, line ~778), NOT the accumulated transcript (TTS pollutes it during speaking).
   - Match: normalized (reuse the file's token normalization — `_scanTokens`/`_normalizeWords` equivalents or a small `isStandaloneWord(text, kVoiceCancelWord)` helper exported for tests) equality → utterance == exactly "silence". Whole-utterance only: "add silence to the doc" never matches; TTS's multi-word replies can't self-cancel.
   - Gate: `!_stopping && !_cancelWordConsumed && _phase ∈ {listening, thinking, speaking}`.
   - Action: `_cancelWordConsumed = true; unawaited(cancel())` — `cancel()` already: bumps `_playbackGeneration`, nulls `_activeTurn`, cancels tool loop, `playback.stop()`, `_cleanupAudioSession()`, `idle`, `_stopWakeListener()`, `_syncWakeListener()` (which then hits the suppression cooldown → re-arms after tail). No new machinery needed.
   - `_cancelWordConsumed` reset in `startListening` beside `_proceedTriggered=false` (~line 499).
8. Residual documented: a TTS utterance that is literally a lone "silence." would self-cancel — accepted (astronomically rare; user chose the tradeoff).

## Test matrix (single lane scope)
New `test/voice_conversation_controller_self_wake_test.dart` (S1–S11 from sub plan):
- no listener while speaking; detection during speaking ignored; late detection inside 500ms cooldown dropped; re-arm fires after window; detection post-cooldown starts turn; superseding turn cancels stale re-arm; dispose during cooldown; wake-disabled parity; short/error speaking bounded; retry ladder unaffected.
- silence cases: utterance "silence" during speaking → playback stopped, phase idle; during listening → cancel, no send; "please add silence" → no cancel; second silence event → no double-cancel; silence during idle → no-op.
In-place updates (planner-flagged): `wake_word_policy_test.dart:41/93-95` flip speaking→ignore + shouldRun speaking→false; any controller test asserting wake live during speaking.

## Verification
`flutter analyze lib/voice test/` → 0 issues; `flutter test --concurrency=1` focused on voice/wake files → all pass incl. S1–S11 + silence cases.
