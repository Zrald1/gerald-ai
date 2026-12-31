# Research digest: Gerald-internal multi-agent delegation (orchestrator-worker)

## Sources
- https://www.anthropic.com/research/multi-agent-research-system — orchestrator-worker: lead decomposes the query, spawns specialized subagents in parallel, each with scoped task+tools, results return to lead for synthesis. Proven at scale; our user's ask maps 1:1.
- https://gturitto.github.io/Agentic-Systems-Patterns/book/multi-agent-systems/supervisor-worker/ — worker contract = narrow task + scoped context + allowed tools + expected output + timeout; supervisor owns merge + final accountability. Workers own task-local state only.
- https://microsoft.github.io/multi-agent-reference-architecture/docs/agents-communication/Request-Based.html — stream ONLY orchestrator→client, never worker→orchestrator (ordering/consistency). Progress = explicit request/response (status calls), not free-form streaming.
- https://hermesagent.com/docs/user-guide/features/delegation — progress batched and relayed to parent's progress callback; compact notices ≠ full results.

## User requirements (verbatim constraints)
1. Gerald (main agent) decides how many sub-agents per task — no fixed limit.
2. Sub-agents do the manual labor; main agent orchestrates + reports progress to user.
3. Progress must be spoken (TTS) so the user hears per-tool-task progress.
4. Sub-agents are "capable, with harness and context like Devin's" — own context window + tool access.
5. "Same architecture, different AI provider" — the existing Meta pipeline shape, sub-agents on a different provider.

## Code facts (verified this session)
- `lib/agent/llm_provider_adapter.dart` — `LlmProviderAdapter` interface: `completeTurn(apiKey, model, reasoningEffort, messages, tools) -> ProviderTurnResult`.
- `lib/agent/meta_provider_adapter.dart` — thin Chat-Completions adapter; `MetaModelClient(baseUrl:...)` is already parameterizable (`lib/voice/meta_model_client.dart:167` default `https://api.meta.ai/v1`). ANY OpenAI-compatible endpoint works by changing baseUrl+key+model → "different provider" = config, not new code.
- `lib/agent/agent_tool_loop.dart` + `tool_runtime.dart` (`AgentToolRuntime` iface) + `mcp_tool_runtime.dart` (`McpToolRuntime.callTool` → stdio MCP daemon; `listTools()` supplies the catalog).
- `lib/agent/tool_policy.dart` — Dart-side risk classification; `test/agent_core_tools_test.dart` mirrors the 90-tool canonical catalog (drift-guard exists in python `test_catalog_count.py`).
- `voice_conversation_controller.dart` — `toolActivityNotifier` listener exists (line ~1336); phases idle/listening/thinking/speaking; TTS only in `speaking`.
- `voice_settings.dart` — `metaApiKey`/`metaModel`/`metaReasoningEffort` persisted under `gerald.meta.*`; sub-agent provider needs parallel keys (`gerald.subagent.*`).
- `tools/gerald_tools/` — 90 canonical tools; `LOCAL_BROWSER_TOOLS` precedent for in-process tools that never hit a bridge.

## Design decisions (lead)
1. **Sub-agents live in Dart** (`lib/agent/subagent/`): the LLM client + tool loop are Dart; the Python daemon cannot run a conversation (stdio MCP is request-response, no callbacks INTO Dart mid-call). New module: `SubAgent` (own message list + provider adapter + scoped tool allowlist + step cap + timeout) and `SubAgentManager` (spawn/track/progress/cancel/collect).
2. **Provider**: reuse `MetaProviderAdapter` + `MetaModelClient` pointed at a second OpenAI-compatible endpoint. New settings `subagentBaseUrl/subagentApiKey/subagentModel` (default: aimlapi.com + a cheap strong model — DeepSeek, same provider subagent.py uses; fallback to the main Meta creds when unset).
3. **Local tools for the MAIN agent**: `delegate_start` (tasks[] + optional context + tool_scope + max parallel), `delegate_status`, `delegate_collect`, `delegate_cancel`. These are Dart-local — dispatched by a `CompositeToolRuntime` (local names → SubAgentManager, else MCP). Catalog merge: runtime `listTools()` = MCP catalog + LOCAL_AGENT_TOOLS specs (mirror `LOCAL_BROWSER_TOOLS`; drift-guard gets a local-tools companion list in Dart + python test updated to know the split).
4. **Sub-agent tool scope**: workers get a SAFE subset by default (read/compute/browser/desktop-observe family) with per-call allowlist from the main agent; approval-gated tools are refused inside workers (workers can't surface approval cards — fail-closed, supervisor reviews).
5. **Progress → TTS**: worker milestones (started/first-step/finished/failed + optional short note via a `report_progress` worker-internal pseudo-call in the runner) → SubAgentManager event queue → controller drains it: if phase ∈ {idle, speaking} synthesize a one-line progress TTS; during thinking accumulate — the main agent's reply narrates the batch (MS guidance: only orchestrator streams to user). Progress lines also feed `toolActivityNotifier` for the UI.
6. **Failure honesty**: per-worker status {queued,running,done,failed,timeout,cancelled}; collect returns result-or-error per worker; never fabricate.
