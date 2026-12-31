FINISH ws_sg_tests deferred work. APIs all landed: lib/agent/subagent/{subagent,subagent_tool_runtime,subagent_manager,local_agent_tools}.dart, lib/agent/composite_tool_runtime.dart, LOCAL_AGENT_TOOLS in lib/agent/tool_policy.dart. READ actual signatures first (manager: start/status/collect/cancel/drainEvents; ScopedSubAgentRuntime error codes; CompositeToolRuntime ctor).

Write the deferred test files per merged plan Intermediate/subagent/plans/merged_gerald_subagents.md:
- test/subagent_scope_policy_test.dart — allowlist recheck, kSubAgentDefaultSafeTools default, approval_required_in_worker for gated tools, not_permitted_for_worker for non-allowlisted, unknown_tool, delegate_* hidden from workers, report_progress handled worker-internally (never reaches MCP).
- test/subagent_manager_test.dart — semaphore queueing (maxParallel), status snapshots, collect wait:true/false + clearCompleted, cancel running vs queued, batch isolation, >cap refusal code, bounded event ring + drainEvents order.
- test/composite_tool_runtime_test.dart — listTools union with dead MCP (local-only, never throws), delegate_* routing to manager, MCP call mutex serialization (in-flight calls never interleave), invalid_arguments on malformed local call, stripped_tools reporting in delegate_start.
- test/subagent_progress_test.dart — started/step/note/done events, ≤140-char note clamp, no args/secrets in events.
- test/agent_core_tools_test.dart — add the LOCAL_AGENT_TOOLS split assertion ONLY (4 delegate_* in LOCAL_AGENT_TOOLS, absent from kAgentToolCatalog; kCanonicalToolNames count unchanged at 91 total catalog incl. app_open_path — read the existing assertions first and match style).

Use existing test fakes where possible (check test/ for FakeToolRuntime/fake adapters patterns in agent_tool_loop tests). If a needed fake is missing, write a minimal one inside the new test file.

Verify: C:\flutter\bin\flutter.bat test --concurrency=1 on the new files (or analyze at minimum). Report files changed + results.
