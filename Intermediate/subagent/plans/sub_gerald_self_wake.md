# Plan — Gerald self-wake on its own TTS output

> Note on inputs: the research digest was supplied inline in the task message
> (the file `Intermediate/subagent/briefs/research_gerald_self_wake.md` does not
> exist in this checkout — `Intermediate/` is absent). All file:line facts below
> were re-verified directly against the code, so the plan does not depend on it.

## 1. Understanding

Gerald's TTS plays through the speaker; the always-on wake keyword spotter
(`WakekitWakeWordService`) opens the same microphone. Today
`shouldRunWakeListener(VoicePhase.speaking, enabled: true)` returns **true**
(`lib/voice/wake_word_policy.dart:47`) and `wakeWordAction(VoicePhase.speaking)`
returns `WakeWordAction.interruptAndListen` (`wake_word_policy.dart:28`) —
`speaking` deliberately keeps the wake mic live so a spoken "Gerald" can barge
in. A reply whose text contains "Gerald" is therefore played into the mic,
scored as a detection, and `_onWakeDetection` → `interruptSpeakingAndListen()`
cuts the reply off and opens a new STT turn.

Without an AEC reference channel or a mic array (research: iAEC needs a
playback reference feed we don't have; reference-free AEC needs multi-mic;
US 20240363112's remedy class = suppress wakeword detections during device
playback unless near-end speech is present) we cannot separate Gerald's voice
from the user's acoustically. The only deterministic, patent-aligned exclusion
is to **not listen while Gerald is producing its own audio, and to swallow
anything that leaks past playback end**.

Chosen design (lead's direction, all four parts):

1. **No wake listener during `speaking`** — policy-level, so self-wake is
   impossible by construction.
2. **Detections during/just-after speaking are dropped** — monotonic
   suppress-until guard, not just a phase check (a detection queued on the
   serialized `_wakeHandling` chain can land after the phase already flipped).
3. **Post-playback cooldown** (~400–700 ms) before the listener re-arms, to
   swallow the room echo tail of the last word; generation-stamped so a
   superseding turn / dispose cancels it and never blocks the *new* turn.
4. **Caps Lock barge-in during `speaking` is unchanged** — that is the
   user-intended interrupt path and is not acoustic.

Wake OFF ⇒ zero behavior change (everything already gates on
`_settings.wakeWordEnabled` inside `shouldRunWakeListener` /
`wakeWordAction`).

## 2. Affected systems (verified file:line)

### `lib/voice/wake_word_policy.dart`
- `:24-31` `wakeWordAction(phase, {enabled})` — `speaking => interruptAndListen`.
- `:40-50` `shouldRunWakeListener(phase, {enabled, listenerAvailable})` —
  `idle || error || speaking => true`.
- `:10-19` `enum WakeWordAction { startListening, interruptAndListen, ignore }`.

### `lib/voice/voice_conversation_controller.dart`
- `:86-97` existing timing constants (`kWakeRetryBackoffSeconds`,
  `kWakeDeviceStepDelay`, `kWakeRetryBusyRecheckDelay`) — the new
  `kWakeRearmAfterSpeechMs` constant belongs in this block.
- `:30` `enum VoicePhase { idle, listening, thinking, speaking, error }`.
- `:173-179` playback completion listener: `speaking → idle` + `_syncWakeListener()`.
- `:309-314` wake retry timer + `_wakeRetryGeneration` (the generation-stamp
  pattern to mirror for the cooldown timer).
- `:296` `_wakeSync` serialization; `:300` `_wakeHandling` detection chain.
- `:426-439` `initialize()` → `_syncWakeListener()`.
- `:487-576` `startListening()` (releases wake mic first, `:507`).
- `:580-703` `stopListeningAndSend()`: `_phase = VoicePhase.speaking` at `:668`,
  `playback.playWav(wav)` at `:688`, `finally` `_syncWakeListener()` at `:700`
  (comment at `:698-699` says "listening/thinking keep it suspended" — must be
  corrected/updated to include `speaking`).
- `:711-736` `interruptSpeakingAndListen()` — Caps Lock barge-in: bumps
  `_playbackGeneration`, stops playback, `_stopWakeListener()` at `:729`, then
  `startListening()`. **Unchanged** except it must clear any pending cooldown so
  the new turn is never delayed (`_clearWakeSuppression()`).
- `:739-753` `cancel()` — `_stopWakeListener()` then `_syncWakeListener()`
  (`:752`). Must also clear suppression (a Cancel is an explicit user gesture;
  and after a `speaking` cancel the cooldown could otherwise delay the re-arm —
  keeping it here is optional, see risks).
- `:954-962` `_canOwnWakeMic` → `shouldRunWakeListener(_phase, enabled:…)`.
- `:966` `_shouldRunWakeNow => _canOwnWakeMic && !_wakeListenerFatal`.
- `:976` `isWakeRetryPending`.
- `:991-1014` `_scheduleWakeRetry({forced})` — bails (`_cancelWakeRetry()`) when
  `!_canOwnWakeMic`; `:1023-1032` `_rearmWakeRetryWhileBusy`;
  `:1035-1039` `_cancelWakeRetry` (+ generation bump);
  `:1042-1049` `_resetWakeRetryState`.
- `:1099-1154` `_runWakeRetry` / `_runWakeRetrySerialized` (re-checks
  `_canOwnWakeMic` inside the serialization at `:1116` and `:1134`).
- `:1210-1217` `_syncWakeListener()` (chains on `_wakeSync`, runs in a later
  microtask).
- `:1219-1254` `_applyWakeListenerState()` — the one place that decides
  start vs. stop; `:1232-1236` "a pending retry owns the next attempt";
  `:1244-1253` else-branch cancels the retry and stops the listener.
- `:1260-1277` `_stopWakeListener()`.
- `:1279-1297` `_handleWakeDetection(label)` (serialized `_wakeHandling` chain).
- `:1299-1322` `_onWakeDetection(label)` — guards
  `_starting || _stopping || _interrupting`, then `wakeWordAction(_phase,
  enabled: …)` at `:1303`, `_stopWakeListener()` at `:1312`, switch at
  `:1314-1321`.
- `:1332-1351` `dispose()` — `_cancelWakeRetry()` at `:1334`.
- No clock/`DateTime.now` in this file today (grep confirmed); the cooldown
  should be Timer-based (like the retry ladder) so `fake_async` drives it, and
  any timestamp comparison must use an injectable clock (see §3.3).

### `lib/voice/wake_word_service.dart`
- `:73` `enum WakeListenerState { off, starting, listening, suspended, failed }`.
- `:674-724` `abstract class WakeWordService` (start/stop/dispose/updateConfig,
  `detections`, `isRunning`, `state`, `lastError`, `lastFailure`).
- `:942-1029` `_start()`; `:1011` `_setState(listening)`; `:1206-1217`
  `_maybeEmit` (min detection gap via injected `_clock`, `:739`).
- `:1220-1249` `stop()` / `_stop()` (`_stopEpoch++` cancels an in-flight start).
- **No changes needed in this file** — the policy + controller own all of it.

### `lib/app.dart`
- `:566-597` `_onCapsLockHotkey` → `resolveCapsLockAction` →
  `CapsLockVoiceAction.interruptAndListen` → `interruptSpeakingAndListen()`
  (`:586`). **Must stay byte-for-byte equivalent in behavior.**
- `:602-619` `_armCapsLockCancelAndListen` (`thinking` path, unaffected).

### `lib/ui/voice_settings_panel.dart`
- `:294-296` help text: "Stays off while Gerald is listening or thinking." —
  becomes inaccurate; extend to mention speaking (copy-only change).

### Tests (existing, to be updated / extended)
- `test/wake_word_policy_test.dart`
  - `:11` expects `speaking => WakeWordAction.interruptAndListen`.
  - `:41` expects `shouldRunWakeListener(speaking) == true`.
  - `:46` test name "runs only while idle, errored or speaking when enabled".
  - `:93-95` parity block asserting wake == capsLock on `speaking`.
  All four must flip to the new expectation, and the parity block's `speaking`
  case becomes an explicit *divergence* assertion (Caps Lock
  `interruptAndListen`, wake `ignore`) with a comment explaining why.
- `test/wake_word_controller_test.dart`
  - `:204-236` "detection during speaking interrupts TTS and starts listening"
    — becomes the regression test for the *fix*: the listener must be **not
    running** in `speaking` and an emitted detection must be dropped (phase
    stays `speaking`, playback keeps playing, `mic.starts`/`stt.connects`
    unchanged).
  - `:240-266` "listener stops while listening/thinking and resumes at
    speaking/idle" — becomes "…resumes after the post-speech cooldown";
    `:257-258` and `:260-264` assertions change (see §4 for the new timing).
  - Harness `_Harness` (`:564`), `_FakeWakeWordService` (`:598-674`),
    `_FakePlayback` (`:744-772`) reused as-is.
- `test/voice_conversation_controller_wake_retry_test.dart`
  - `fakeAsync` + `elapseUntil` helper (`:31-38`) is the style to use for the
    cooldown tests; `:285-334` S7 (mic-ownership) and the retry ladder S2/S3
    must keep passing unchanged.
- `test/voice_services_test.dart:514-581` Caps Lock barge-in group (line 537)
  — must keep passing unchanged (barge-in during `speaking` unaffected).

## 3. Step-by-step approach

### 3.1 Policy: `lib/voice/wake_word_policy.dart`

1. `shouldRunWakeListener`: drop `VoicePhase.speaking` from the `true` arm so
   only `idle || error` return `true`. Update the doc comment (`:33-39`): the
   listener is off during `speaking` because the speaker output *is* the wake
   word's own acoustic input (US 20240363112 class of remedy; no AEC reference
   channel exists here). Keep `enabled` / `listenerAvailable` gates untouched.
2. `wakeWordAction`: `VoicePhase.speaking => WakeWordAction.ignore`. Keep the
   `interruptAndListen` enum value (still used by Caps Lock policy — do *not*
   remove it, `voice_conversation_controller.dart:1307/1317` still references
   it and app.dart:585 uses the Caps Lock one). Update the doc comment
   (`:21-23`) and the note that semantics "mirror `capsLockVoiceAction`"
   (`:3-9`) — they no longer mirror on `speaking`, and that divergence is
   intentional and should be spelled out.
3. Do **not** touch `capsLockVoiceAction` / `resolveCapsLockAction`
   (`voice_conversation_controller.dart:55-84`).

### 3.2 Constant

In `lib/voice/voice_conversation_controller.dart` next to `:93-97`:

```dart
/// Post-playback cooldown before the wake listener may re-arm: the room echo
/// tail of Gerald's last word can still reach the mic after `play()` returns.
/// Long enough to swallow the tail, short enough not to feel like a dead mic.
const Duration kWakeRearmAfterSpeechMs = Duration(milliseconds: 500);
```

(500 ms sits inside the lead's 400–700 ms window. Tests must use the constant,
never a literal, so tuning stays a one-line change.)

### 3.3 Controller: monotonic suppress-until + generation-stamped cooldown timer

New state near the other wake fields (`:291-334`):

```dart
/// Monotonic wall clock for suppression checks (injectable for fake_async).
final DateTime Function() _wakeClock;      // default DateTime.now
/// No wake detection may act before this instant. Set when `speaking` starts
/// and extended by the cooldown when playback ends; never moved backwards.
DateTime? _wakeSuppressUntil;
/// Single pending post-speech re-arm timer (generation-stamped like the retry
/// ladder so a supersede/dispose cancels a queued callback).
Timer? _wakeRearmTimer;
int _wakeRearmGeneration = 0;
```

Why a timestamp rather than a bool: the `_wakeHandling` chain is async
(`:1287-1288`), so a detection emitted mid-playback can reach
`_onWakeDetection` *after* playback already flipped the phase to `idle`. A pure
phase check would let it through; a monotonic `suppressUntil` cannot.

Helper methods (new, private):

- `bool get _wakeSuppressed` — `final until = _wakeSuppressUntil; return until
  != null && _wakeClock().isBefore(until);`
- `void _suppressWakeFor(Duration window)` — `final next = _wakeClock().add(
  window); final cur = _wakeSuppressUntil; if (cur == null || next.isAfter(cur))
  _wakeSuppressUntil = next;` (monotonic: never shortens).
- `void _clearWakeSuppression()` — `_wakeRearmTimer?.cancel(); _wakeRearmTimer =
  null; ++_wakeRearmGeneration; _wakeSuppressUntil = null;`
- `void _scheduleWakeRearm()` — cancel + bump generation + `Timer(
  kWakeRearmAfterSpeechMs, () { _wakeRearmTimer = null; if (_disposed ||
  generation != _wakeRearmGeneration) return; _syncWakeListener(); })`.

Wire it in **five** places:

1. **`speaking` entry** (`stopListeningAndSend`, right after `:668`
   `_phase = VoicePhase.speaking;`): `_suppressWakeFor(kWakeRearmAfterSpeechMs)`
   is *not* enough on its own — the phase gate already stops the listener; the
   suppress window is armed here so any detection emitted in the last frames of
   `listening`/`thinking` that is still queued cannot act. Arm it **before**
   `notifyListeners()`.
2. **Playback completion listener** (`:173-179`): after `_phase =
   VoicePhase.idle`, call `_suppressWakeFor(kWakeRearmAfterSpeechMs)` and
   `_scheduleWakeRearm()` instead of the bare `_syncWakeListener()`. This is
   the echo-tail cooldown: the listener re-arms 500 ms after the audio ends.
3. **`stopListeningAndSend` finally** (`:693-701`): the turn can end without a
   playback-completion event (TTS throw → `_setError` → `error` phase; a
   `superseded()` early return; a barge-in). Do **not** let the `finally`'s
   `_syncWakeListener()` re-arm the mic inside the cooldown window: guard it —
   if `_phase == VoicePhase.speaking` the policy already blocks; if the phase
   is `error`/`idle` and `_wakeSuppressed` is true, call `_scheduleWakeRearm()`
   instead of `_syncWakeListener()`. (`_applyWakeListenerState` will also
   refuse to start while suppressed — belt + suspenders, see 3.4.)
4. **Barge-in** (`interruptSpeakingAndListen`, `:716-736`): call
   `_clearWakeSuppression()` right where `_playbackGeneration++` happens
   (`:720`), so a Caps Lock interrupt during `speaking` never delays the *new*
   turn's listener and never blocks `startListening()` (which stops the wake
   mic anyway). Caps Lock behavior otherwise byte-identical.
5. **`cancel()`** (`:739-753`) and **`dispose()`** (`:1332-1351`): call
   `_clearWakeSuppression()` (cancel path: an explicit user cancel is a fresh
   user gesture, the echo tail is the user's own keypress action and the next
   `_syncWakeListener()` should behave exactly as before); `dispose` must also
   cancel `_wakeRearmTimer` and bump `_wakeRearmGeneration` (mirrors
   `_cancelWakeRetry()` at `:1334`).

Constructor: add an optional `DateTime Function()? wakeClock` (or reuse a
`clock` package `Clock` — `clock: ^1.1.3` is already a direct dev-dep,
`pubspec.yaml:73-75`; but it would have to become a regular dependency for
`lib/`, so prefer an injectable `DateTime Function()` defaulting to
`DateTime.now`, exactly like `WakekitWakeWordService._clock` at
`wake_word_service.dart:739` and `GeraldContextService` at
`gerald_context_service.dart:30`). Tests pass `async.getClock(base).now`.

### 3.4 Controller: gate the start path on suppression

`_shouldRunWakeNow` (`:966`) stays the phase/latch predicate; add suppression
at the **start decision** in `_applyWakeListenerState` (`:1219-1254`):

```dart
final shouldRun = _shouldRunWakeNow && !_wakeSuppressed;
```

and when `shouldRun` is false only because of suppression (phase would allow
it), keep the listener stopped but **don't** drop a pending re-arm: the
`else` branch (`:1244-1253`) calls `_cancelWakeRetry()` + `service.stop()`,
which is fine, but it must not clear `_wakeSuppressUntil` and must not prevent
the scheduled `_wakeRearmTimer` from firing. Since `_scheduleWakeRearm` is
independent of `_wakeRetryTimer`, this holds — verify by reading the order:
`_cancelWakeRetry()` only touches `_wakeRetryTimer`/`_wakeRetryGeneration`.

Important non-interaction: `_canOwnWakeMic` (`:954-962`) is what the **retry**
path gates on (`:1116`, `:1134`, and `_scheduleWakeRetry` at `:993`). Leave
`_canOwnWakeMic` as the pure phase predicate (`shouldRunWakeListener(_phase,
…)`). Because the policy change makes `shouldRunWakeListener(speaking) ==
false`, a capture-failure retry that fires during `speaking` will now hit the
existing `!_canOwnWakeMic` branch at `:1116-1124` → `_rearmWakeRetryWhileBusy`
→ re-check every `kWakeRetryBusyRecheckDelay` (2 s) — the retry ladder is
**untouched** (backoff step not advanced, `_wakeRetryPlan` preserved). Once the
cooldown expires and phase is idle, the next sync/retry proceeds normally. The
only behavioral delta: a capture failure that happens *entering* `speaking`
now recovers up to 2 s later than the phase change itself — acceptable, and the
2 s re-check is already the documented contract for "STT owns the mic".

### 3.5 Controller: drop late detections

In `_onWakeDetection` (`:1299-1322`), before the `wakeWordAction` call:

```dart
if (_wakeSuppressed) {
  debugPrint('Gerald voice: wake word "$label" ignored (post-speech cooldown)');
  return;
}
```

Belt + suspenders with the phase check: the policy change (`speaking =>
ignore`) covers the phase, `_wakeSuppressed` covers the queued-across-transition
case (detection emitted while `speaking`, handled after `speaking → idle`).
Also consider gating in `_handleWakeDetection` (`:1279`) if you want the
suppression checked at *emit-scheduling* time as well — **not** required: the
monotonic deadline already makes a late-handled detection fail the
`isBefore(until)` check as long as the deadline was set after the emit. Keep
the guard in `_onWakeDetection` only (one place, easy to test).

`_onWakeDetection`'s existing guards (`_starting || _stopping || _interrupting`,
`:1302`) stay; the `switch` at `:1314-1321` keeps the `interruptAndListen` arm
(it becomes unreachable from the wake path but keeps the enum exhaustive and
the code compiles with `CapsLockVoiceAction` untouched).

`isWakeRetryPending` (`:976`) — no change.

### 3.6 UI copy

`lib/ui/voice_settings_panel.dart:295-296`: "Stays off while Gerald is
listening or thinking." → "Stays off while Gerald is listening, thinking or
speaking." (Optional but keeps the settings honest; no test asserts this
string — `voice_settings_panel_test.dart` doesn't reference it, grep
confirmed.)

## 4. Test matrix (fakeAsync, matching `voice_conversation_controller_wake_retry_test.dart` style)

New file **`test/voice_conversation_controller_self_wake_test.dart`** (fake
`WakeWordService` that lets the test `emit(label)` and read
`startDeviceIds`/`starts`/`isRunning`; `_FakeSttClient` whose `connect` records;
`_FakePlayback` that exposes a manual `complete()`; `_FakeMetaClient` gated;
`_FakeTtsClient`; `_FakeMicrophone`; controller built with
`wakeClock: async.getClock(base).now`). Use `elapseUntil` copied from the retry
test (`:31-38`) plus `fakeAsync((async) { … })`.

| id | name | asserts |
|---|---|---|
| S1 | `no wake listener while speaking` | Drive a full turn into `speaking` (stt.emit → `stopListeningAndSend()` → meta release → playback started). `wake.isRunning == false`, `wake.starts` did not increase on entering `speaking`. Existing analogue: `test/wake_word_controller_test.dart:204-236` inverted. |
| S2 | `detection emitted while speaking is ignored` | While `phase == speaking`, `wake.emit('gerald')` (and `'hey_gerald'`). Elapse a few ms; `phase` still `speaking`, `playback.playing == true`, `playback.stops == 0`, `mic.starts`/`stt.connects` unchanged, `assistantText` preserved. |
| S3 | `late detection during the cooldown still dropped` | `playback.complete()`; immediately `wake.emit('gerald')`; elapse 50 ms (inside the 500 ms window). `phase == idle`, `mic.starts` unchanged. This is the case a phase-only check misses — the detection is queued on `_wakeHandling` and handled after the phase flipped. |
| S4 | `re-arms after the cooldown` | `playback.complete()`; `elapseUntil` `isWakeListenerRunning` (max 2 s); assert `wake.isRunning == true` and that the elapsed time was ≥ `kWakeRearmAfterSpeechMs` and ≤ `kWakeRearmAfterSpeechMs + 250 ms` (measure with `async.getClock` deltas or `startOffsetsMs` like the retry test). |
| S5 | `detection after the cooldown starts listening` | After S4's re-arm, `wake.emit('gerald')`; `phase == listening`, `stt.connects` incremented, `wake.isRunning == false`. |
| S6 | `Caps Lock barge-in during speaking is unchanged and not delayed` | In `speaking`, call `interruptSpeakingAndListen()`; `playback.stops == 1`, `phase == listening` at once (no cooldown delay), `mic.starts == 2`, `wake.isRunning == false`. Then finish/cancel that turn and assert the wake listener re-arms immediately on `idle` (the barge-in cleared suppression). |
| S7 | `EOF: cooldown timer is generation-stamped — a new turn cancels it` | `playback.complete()` (cooldown timer armed), then within the window `startListening()` (Caps Lock path) or a new wake-eligible `cancel()`. Elapse past the cooldown; assert the stale timer did **not** restart the wake listener while the STT mic is open (`wake.isRunning == false`, `wake.starts` unchanged). |
| S8 | `dispose during cooldown leaves no timer and no restart` | `playback.complete()`, then `controller.dispose()`, elapse 5 s: `wake.starts` unchanged, no pending timers (fakeAsync's `pendingTimers` may be asserted or simply the starts count). |
| S9 | `wake disabled ⇒ zero behavior change` | `wakeWordEnabled: false`: full turn into `speaking` and through playback. `wake.starts == 0`, no re-arm timer fires a start, phases/timings identical to today (`phase == idle` right after `playback.complete()`). |
| S10 | `short/errored speaking phase is still bounded` | TTS client throws (fake `_FakeTtsClient.synthesizeWav` throws) → `phase == error`; elapse `kWakeRearmAfterSpeechMs + 250 ms`; assert `wake.isRunning == true` (never blocked for long) and never blocked while `_wakeSuppressed`. |
| S11 | `retry ladder is unaffected by the cooldown` | Capture-failure retry active (S2 of the retry test), drive a turn into `speaking`, assert `isWakeRetryPending == true`, `_wakeRetryPlan` intact (via next start device order after the turn ends), and recovery still completes; the 1→2→5→10→30→60 s deltas for a pure retry-only run are re-asserted unchanged (re-run retry test S3). |

Policy unit tests to **update in place** (`test/wake_word_policy_test.dart`):
- `:11` → `VoicePhase.speaking: WakeWordAction.ignore`.
- `:41` → `VoicePhase.speaking: false`.
- `:46` test name → "runs only while idle or errored when enabled".
- `:93-95` parity `speaking` case → assert Caps Lock still
  `interruptAndListen` **and** wake `ignore`, with a comment citing the
  self-wake exclusion (deliberate divergence).

Controller integration tests to **update in place**
(`test/wake_word_controller_test.dart`):
- `:204-236`: rewrite as the S2 analogue (detection during speaking ignored;
  listener not running; playback not stopped).
- `:240-266`: `:257-258` (was: listener running during speaking) → assert
  `wake.isRunning == false`; `:260-264` (was: armed immediately at idle) → use
  `fakeAsync`/elapse or accept the 500 ms cooldown (this file is plain
  `async`, so either convert that one test to `fakeAsync` or `await
  Future.delayed(const Duration(milliseconds: 600))` then `pumpEventQueue`, and
  assert `isRunning == true`).

## 5. Risks & mitigations

- **Retry ladder regressions.** `_canOwnWakeMic` losing `speaking` changes what
  `_scheduleWakeRetry` (`:993`) and `_runWakeRetrySerialized` (`:1116`, `:1134`)
  see while Gerald speaks: they take the existing busy-bail path
  (`_rearmWakeRetryWhileBusy`, 2 s re-check) instead of retrying mid-speech.
  The backoff ladder and `_wakeRetryPlan` must not be advanced/reset by that
  path — verified it isn't (`:1023-1032` only cancels + re-arms). Re-run the
  full retry suite (S2–S8) to prove the ladder deltas are byte-identical.
- **Mic-ownership gate.** `_canOwnWakeMic` is the one-recorder invariant; do
  *not* add the suppression timestamp inside `_canOwnWakeMic` — that would make
  the retry code think "busy" differently from "cooldown" and could stall the
  recovery loop for 2 s cycles. Keep suppression as a separate gate on the
  *start decision* (`_applyWakeListenerState`) and on the *detection handler*
  (`_onWakeDetection`). Flag this in review: `_shouldRunWakeNow` stays
  phase+latch only.
- **Caps Lock barge-in & `cancel()`.** `interruptSpeakingAndListen` must keep
  working mid-`speaking` with zero added latency, and must clear suppression so
  the *new* turn's listeners are not blocked. `cancel()` likewise. The
  `_clearWakeSuppression()` call sites (`:720`, `:741`) are the only places
  that shorten a monotonic deadline — deliberate, documented, and covered by
  S6/S7.
- **Timer leak / double re-arm.** `_wakeRearmTimer` must be cancelled+bumped on:
  `_clearWakeSuppression`, `_scheduleWakeRearm` (re-entry), `_stopWakeListener`,
  and `dispose`. Note `_stopWakeListener` is called from `startListening`
  (`:507`) — a new turn must cancel a pending re-arm (covered by S7). If it
  doesn't, the stale timer could `_syncWakeListener()` while the STT mic is
  open; `_applyWakeListenerState` would then take the `shouldRun = false` path
  (phase listening), so it's harmless — but cancel it anyway for cleanliness.
- **Echo tail longer than 500 ms.** Bluetooth/system latency can stretch the
  tail; the constant is one line so it can be raised to the top of the lead's
  window (700 ms) without touching tests (tests use the constant). If real
  users still self-wake, the next step (out of scope) is a barge-in-only
  allowlist based on post-playback energy/near-end detection — not available
  here.
- **User-visible trade-off.** Wake-word barge-in during Gerald's own speech is
  gone (sacrificed by design); Caps Lock barge-in remains. No UI/behavior
  change beyond the settings help string (`voice_settings_panel.dart:295`).
- **Wake OFF parity.** Every new gate is expressed on top of
  `shouldRunWakeListener`/`wakeWordAction`, which already return false/ignore
  when `wakeWordEnabled` is false; S9 pins it.
- **`_onWakeDetection` switch exhaustiveness.** Keeping `WakeWordAction.
  interruptAndListen` in the enum and switch keeps `app.dart`/Caps Lock code
  compiling untouched; only the policy mapping changes. Do not delete the enum
  value.

## 6. Verification commands

```
flutter analyze
flutter test test/wake_word_policy_test.dart
flutter test test/wake_word_controller_test.dart
flutter test test/voice_conversation_controller_wake_retry_test.dart
flutter test test/voice_conversation_controller_self_wake_test.dart   # new
flutter test test/voice_services_test.dart test/caps_lock_action_test.dart
flutter test --concurrency=1
```

Full-suite run is the gate (per AGENTS.md: `flutter analyze` then `flutter test
--concurrency=1`). No Python/extension impact.
