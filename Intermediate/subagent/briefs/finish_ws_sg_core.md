FINISH ws_sg_core — compile fix + one small addition in lib/agent/subagent/. flutter analyze reports 2 errors: `lib/agent/subagent/subagent.dart:317` and `:318` use `_messages` — the field is `_notes` (line 90). Fix both lines to `_notes`.

While in there: `SubAgentResult` currently drops the worker's progress notes — `delegate_collect` should return them so the main agent can summarize progress. In `lib/agent/subagent/subagent_models.dart`: add `final List<String> notes` to `SubAgentResult` (default `const []`, immutable list from caller), include `'notes': notes` in `toJson()` (emit even when empty — cheap, keeps shape stable), extend `toString` if trivial. In `subagent.dart` `_buildResult`, pass `notes: List.unmodifiable(_notes)`. Keep everything else as-is.

Verify: `C:\flutter\bin\flutter.bat analyze lib/agent/` → 0 errors (info lints fine). Report: files changed + analyze tail.
