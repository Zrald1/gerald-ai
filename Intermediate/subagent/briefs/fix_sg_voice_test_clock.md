FIX compile error in test/subagent_voice_progress_test.dart: `_Harness(clock: async.getClock(_at()))` — `getClock` returns `Clock` but `_Harness`'s `clock` param is `DateTime Function()?` (7+ sites: ~145,169,195,237,275,299 + any others).

Mirror the self-wake harness (test/voice_conversation_controller_self_wake_test.dart ~:551): change `_Harness`'s param to `Clock? clock` (import `package:clock/clock.dart` show Clock), keep a `DateTime Function()` getter or pass `clock?.now` (or `clock ?? Clock()` then `.now`) wherever `DateTime Function()` is needed — `VoiceConversationController(wakeClock:)` and `_ScriptedManager(clock:)` (make _ScriptedManager accept Clock? too if it currently takes a function). Match how the self-wake file forwards it exactly.

Verify: `C:\flutter\bin\flutter.bat test test/subagent_voice_progress_test.dart --concurrency=1` must compile + pass. Report result.
