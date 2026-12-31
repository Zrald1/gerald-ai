Write the delegation test suite. Read plans FIRST: Intermediate/subagent/plans/merged_gerald_subagents.md + sub_gerald_subagents.md (§3.x contracts, §7 verification). Your files ONLY: test/subagent_*.dart (new files), test/agent_core_tools_test.dart, tools/tests/test_catalog_count.py.

New test files (fake provider adapter implementing LlmProviderAdapter + fake AgentToolRuntime — no network, no MCP):
- test/subagent_scope_policy_test.dart — ScopedSubAgentRuntime: allowlist filtering, default-safe-set, approval-gated refused (approval_required_in_worker), unlisted-name refused (not_permitted_for_worker), unknown name refused, delegate_* never listed, report_progress answered locally + never forwarded.
- test/subagent_manager_test.dart — start N>maxParallel queues (semaphore), status snapshots, collect wait+result, cancel one/all, per-worker failure doesn't sink batch, tasks.length>16 refusal, event ring bounded + drains.
- test/composite_tool_runtime_test.dart — listTools union (mcp-dead → local-only), routing by name, MCP mutex (two concurrent calls serialize — prove with a fake runtime that records order), invalid_arguments on malformed delegate_start.
- test/subagent_progress_test.dart — worker emits started/step/note/done; report_progress ≤140-char clamp; no secrets/args in events.
- test/subagent_settings_test.dart — provider config resolution: subagent.* set → used; unset → meta fallback; reasoningEffort meta-only.

Edits:
- test/agent_core_tools_test.dart — assert delegate_* names are NOT in kCanonicalToolNames and catalog count still 91 (90+app_open_path); add the LOCAL_AGENT_TOOLS split assertion.
- tools/tests/test_catalog_count.py — companion assert: CANONICAL_TOOLS holds exactly 90 and contains no delegate_* name (comment noting delegate tools are Dart-local only).

Style: match existing test conventions (find agent_core_tools_test.dart, voice tests for fakeAsync if needed). Try C:\flutter\bin\flutter.bat test on your files + python -m unittest tests.test_catalog_count from tools/; paste output; if flutter can't run, say so. Report: files changed, NOT-done, results.
