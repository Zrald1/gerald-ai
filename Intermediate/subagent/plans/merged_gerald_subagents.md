# Merged plan: Gerald internal multi-agent delegation

**Adopted wholesale: `sub_gerald_subagents.md`** — its architecture, file map, worker contract, scoped-runtime design, catalog invariants, and risk table are all correct and verified against source. This merge records the lead's decisions on its 4 open forks and the launch scoping.

## Fork decisions (lead answers to plan §6)
1. **MCP concurrency → mutex.** `CompositeToolRuntime` serializes all non-local `callTool`s through one async mutex in v1 (a worker timeout's `_dropClient()` must never kill another worker's in-flight call). Runtime pool deferred.
2. **Progress → spoken.** Required by user. One-line TTS when phase ∈ {idle, speaking} via a serialized controller queue (drop-oldest >8); during `thinking` events accumulate — the reply narrates (orchestrator-only-streams).
3. **Worker writes → opt-in.** Default = `kSubAgentDefaultSafeTools` exactly as the sub plan curates; `tool_scope` widens per call; high-risk ALWAYS refused + stripped names reported in `delegate_start` result.
4. **reasoning_effort → Meta-only.** `SubAgentProviderConfig` forwards it only when baseUrl is the Meta endpoint; omitted for other providers (unknown params on some OpenAI-compatible endpoints 400).

## Corrections carried into implementation
- Dart catalog is **91** (90 canonical + `app_open_path`) — tests assert the split, not "90".
- One `AgentToolLoop` PER worker (`_runToken` per-instance: sharing cancels runs).
- Delegate tool names stay OUT of `kAgentToolCatalog`/`CANONICAL_TOOLS` — `LOCAL_AGENT_TOOLS` Dart const + companion asserts in both test files.

## Launch waves
- **Wave 1 (now, 3 lanes, disjoint):**
  - `ws_sg_core`: `lib/agent/subagent/**` (new dir — models, subagent, manager, tool_runtime, local_agent_tools, provider_config)
  - `ws_sg_wire`: `lib/agent/composite_tool_runtime.dart`, `lib/agent/tool_policy.dart`, `lib/app.dart`
  - `ws_sg_tests`: `test/subagent_*.dart` (new), `test/agent_core_tools_test.dart`, `tools/tests/test_catalog_count.py` (companion assert only)
- **Wave 2 (after self-wake lane frees `voice_conversation_controller.dart`):**
  - `ws_sg_voice`: `voice_settings.dart` (subagent.*), `voice_conversation_controller.dart` (system-prompt paragraph + progress TTS drain + cancel-all on `cancel()`/dispose), `voice_settings_panel.dart` (optional fields)
