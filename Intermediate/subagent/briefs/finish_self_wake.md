FINISH the self-wake + silence implementation. You were capped mid-work after ~18 edits to lib/voice/voice_conversation_controller.dart + lib/voice/wake_word_policy.dart. Re-read the merged plan at Intermediate/subagent/plans/merged_gerald_self_wake.md (mirrored under gerald_overlay/Intermediate/subagent/plans/), check your current edits (git diff or re-read the files), then:

1. Verify BOTH features are complete in code:
   A) speaking → WakeWordAction.ignore in policy; speaking out of shouldRunWakeListener; kWakeRearmAfterSpeechMs=500; _wakeSuppressUntil + generation-stamped _wakeRearmTimer; gate in _applyWakeListenerState; straggler drop in _onWakeDetection; cleared in interruptSpeakingAndListen/cancel/dispose.
   B) kVoiceCancelWord='silence'; _maybeHandleCancelWord(per-event text) in _handleSttEvent; whole-utterance normalized match; phases {listening,thinking,speaking}; action unawaited(cancel()); _cancelWordConsumed reset in startListening.
2. Write NEW test/voice_conversation_controller_self_wake_test.dart (S1–S11 + silence cases per the merged plan) using the EXISTING fakeAsync patterns from test/voice_conversation_controller_wake_retry_test.dart (bounded elapseUntil waits only).
3. Update test/wake_word_policy_test.dart (speaking→ignore, shouldRun speaking→false) and any other test asserting the old speaking-wake behavior.
4. Try C:\flutter\bin\flutter.bat analyze lib/voice test/ and flutter test on the touched files; report output verbatim. If flutter is unavailable, say so — the lead verifies.

Report: files changed, what's NOT done, test/analyze output.
