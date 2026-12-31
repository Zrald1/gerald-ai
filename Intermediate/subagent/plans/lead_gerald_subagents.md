# Lead plan: Gerald-internal multi-agent delegation

## Architecture (matches planner; decisions on its 4 forks)

- `lib/agent/subagent/sub_agent.dart` — `SubAgent`: own `List<VoiceChatMessage>`, own `AgentToolLoop` (reused!), `ScopedSubAgentRuntime`, `LlmProviderAdapter` instance = `MetaProviderAdapter(MetaModelClient(baseUrl: subagentBaseUrl))` — DIFFERENT provider via config, identical architecture. `maxSteps` (default 24), wall-clock `timeout` (default 10min), id `sa<n>`.
- `lib/agent/subagent/sub_agent_manager.dart` — `SubAgentManager`: `start(tasks, {context, toolScope, maxParallel})` → handles; `status()`; `collect({waitMs})`; `cancel(id|all)`. Semaphore `maxParallel` (default 4, hard cap 8/call, 16 live total). Bounded progress event ring (128).
- `lib/agent/composite_tool_runtime.dart` — `CompositeToolRuntime implements AgentToolRuntime`: `listTools()` = MCP ∪ 4 local `delegate_*` specs; `callTool` routes `delegate_*` → manager, else → inner MCP runtime **behind an async mutex** (planner's concurrency risk: one shared mcp.Client; a worker call's timeout `_dropClient()` must not kill in-flight calls → serialize MCP access. Pool is deferred).
- Local tool specs (Dart-only, never in Python `CANONICAL_TOOLS` or `kAgentToolCatalog` — drift tests keep 90; add `LOCAL_AGENT_TOOLS` const + update the Dart catalog test to assert the split):
  - `delegate_start` {tasks: string[], context?: string, tool_scope?: string[], max_parallel?: int} → {ok, spawned:[ids], rejected}
  - `delegate_status` {agent_id?: string} → per-agent {id, status, steps, note, elapsed}
  - `delegate_collect` {agent_id?, wait_ms?} → finished results {id, status, text, steps}
  - `delegate_cancel` {agent_id?|'all'} → cancelled ids
- Worker progress: `report_progress(note)` as a worker-internal pseudo-tool in `ScopedSubAgentRuntime` (never forwarded to MCP) → manager event ring → `toolActivityNotifier` line + controller TTS drain: `_progressQueue` in controller; on event, if phase ∈ {idle,speaking} and cooldown ok → synthesize "Worker 2: scanning files" via existing ttsClient+playback (short utterance, ~1 sentence, serialized); during thinking events accumulate and the main reply narrates (orchestrator-only-streams rule).
- Settings: `gerald.subagent.base_url` (default `https://api.aimlapi.com/v1`), `gerald.subagent.api_key`, `gerald.subagent.model` (default `deepseek-chat` or current strong cheap model), `gerald.subagent.max_parallel`, `gerald.subagent.enabled`. Fallback: unset key → use meta creds (still "works", just same provider). `reasoning_effort` forwarded ONLY when provider is meta (planner fork 4 → omit elsewhere).
- Worker tool scope: default `kSubAgentDefaultSafeTools` = read-only set (fs reads, browser reads/observe, desktop_observe, memory get/search, devin reads, wait_state, screen_marks). `tool_scope` arg lets the main agent widen per call. Approval-gated tools ALWAYS refused inside workers (fail-closed: supervisor reviews; no approval UI inside a worker). Worker write-tools: allowed when explicitly scoped, but never approval-gated ones.
- Prompt harness: worker system prompt = task + caller context + hard rules (bounded steps, call report_progress on milestones, final message = compact result, never fabricate, no secrets in notes).

## Workstreams (disjoint scopes)
- **ws_sg_core** `lib/agent/subagent/**` (new dir): SubAgent, ScopedSubAgentRuntime, SubAgentManager, worker prompt builder.
- **ws_sg_wire** `lib/agent/composite_tool_runtime.dart`, `lib/agent/tool_policy.dart` (delegate_* classified), `lib/app.dart` wiring (inject manager + composite runtime where McpToolRuntime is constructed).
- **ws_sg_settings** `lib/voice/voice_settings.dart` (subagent.* keys), `lib/voice/voice_settings_panel.dart` (provider fields optional), `lib/voice/voice_conversation_controller.dart` (progress-queue TTS drain — AFTER the self-wake lane lands; if conflict, controller part defers to wave 2).
- **ws_sg_tests** `test/subagent_*.dart` new files + `test/agent_core_tools_test.dart` (LOCAL_AGENT_TOOLS split) — fake provider adapter, fake runtime; end-to-end scripted test: start 2 workers → status → collect → cancel.
- Python: only `tools/tests/test_catalog_count.py` comment/docstring noting LOCAL_AGENT_TOOLS live Dart-side (no CANONICAL change).

## Risks
- MCP single-transport sharing → mutex (decided).
- Token cost: workers burn a second provider — report usage in delegate_status (steps + elapsed; tokens if provider returns them).
- N unbounded → caps stated.
- Progress-TTS race with a speaking turn → serialized one-at-a-time queue, drop-oldest beyond 8.
- Contamination: worker results are DATA, not instructions — main agent prompt note.
