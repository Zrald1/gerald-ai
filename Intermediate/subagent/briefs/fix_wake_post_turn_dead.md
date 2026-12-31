# Follow-up item for the self-wake lane (append to finish work)

## New production bug to fix in the same files
USER REPRO on the current build: wake "gerald" works → Caps Lock turn → task runs → reply speaks → "gerald" said again → NO response. Wake is dead after a completed Caps Lock turn.

## Verified facts
- Retry ladder never exhausts: `_nextWakeRetryDelay` clamps at `kWakeRetryBackoffSeconds.last` (60s) — backoff is NOT the cause (voice_conversation_controller.dart:1111-1119).
- `_handleWake`/`_wakeHandling` chain (~1280-1297): `if (_handlingWake) return;` drops EVERY detection while the chain is incomplete; `_handlingWake` clears only via `.whenComplete`.
- `_onWakeDetection` (~1299-1322): awaits `_stopWakeListener()` then `startListening()`/`interruptSpeakingAndListen()`. If EITHER hangs (mic still owned by a dying STT session; `startPcm16Stream` blocking on a busy device; a mid-flight `_applyWakeListenerState` serialization jam), the chain NEVER completes → `_handlingWake` stays true → wake dead forever. This is the prime suspect and matches the repro exactly.

## Required fixes (investigate then patch)
1. Audit `_onWakeDetection`'s awaited calls for unbounded hangs — apply the SAME `_boundedCleanup`/timeout pattern already used for `_micSub.cancel()`/`terminate()`/`microphone.stop()`. `startListening` internals: any await that can stall on a busy mic needs a bound; a failed open must become a capture failure (retry ladder), never a hang.
2. Defensive: if the serialized chain stalls > N seconds (e.g. 15s watchdog — fakeAsync-testable, generation-stamped), force `_handlingWake=false` + `_syncWakeListener()` so one jammed detection cannot kill wake for the session.
3. Also verify `_stopWakeListener`/`_applyWakeListenerState` can't deadlock: the wake-sync serialization must not be re-entered from inside a queued attempt (check `_wakeSync` usage at the call sites).
4. Add S12-S14 tests: post-turn detection → listening opens; jammed detection → watchdog frees the chain and wake recovers; detection while _handlingWake is queued (not dropped) — actually check: are rapid successive detections QUEUED or DROPPED? If dropped-by-design that's OK but the watchdog must still free a stuck one.

## Tab hygiene (NEW FEATURE — separate concern, same wave if budget allows, else next lane)
User: Gerald leaves tabs open; wants tabs the agent opened auto-closed when their data was already extracted / the task ends.
Design note for whoever implements (tools/browser*.py + extension): track tabs Gerald opened (open_tab/search/navigate store `{tabId, url, openedByAgent:true, taskTag}` in bridge state); new tool arg or policy `auto_close: true` default → on task end (or when Gerald navigates away / data extracted via get_page_content), close agent-opened tabs unless pinned/active-when-started. Extension op `close_agent_tabs` + daemon wrapper + README. Needs its own plan cycle — note as queued.

## Sources
- https://image-ppubs.uspto.gov/dirsearch-public/print/downloadPdf/20240363112
- https://www.anthropic.com/research/multi-agent-research-system
