# Sub-plan: Gerald internal multi-agent delegation (orchestrator–worker)

Author: sub-agent (planning only). Scope of this document: design + workstream split.
No code was edited; the only file written is this plan.

> NOTE on inputs: `Intermediate/subagent/briefs/research_gerald_subagents.md` does **not**
> exist on disk (checked; only `lead_gerald_self_wake.md`, `merged_gerald_self_wake.md`,
> `sub_gerald_self_wake.md` are present). Every fact below was re-verified directly against
> the source, with `file:line` references, so the plan stands on its own.

---

## 1. Understanding

### 1.1 The ask
Gerald (the main agent, a voice companion) must be able to delegate work to 1..N internal
worker sub-agents. Gerald decides how many workers a task needs; the workers do the manual
labour (real tool calls), Gerald orchestrates and reports progress to the user **by voice**.
Sub-agents must be "capable, with harness and context like Devin's" (own context window +
own tool access), and must run on a **different AI provider** using the *same architecture*
as the existing Meta pipeline — i.e. different base URL / key / model, not a new code path.

### 1.2 Why Dart, not the Python daemon
The Python daemon (`tools/gerald_mcp_server.py:39`) is a stdio MCP server: strictly
request/response over newline-delimited JSON-RPC (`server.run(transport="stdio")`). It cannot
run a conversation or call back into Dart mid-call, so it cannot host a provider-driven
worker loop. The LLM client (`lib/voice/meta_model_client.dart`) and the tool loop
(`lib/agent/agent_tool_loop.dart`) are both Dart. Therefore workers live in Dart, and the
Python daemon stays exactly what it is: a tool executor.

### 1.3 Verified code facts (file:line)

| Fact | Where |
|---|---|
| Provider-neutral turn interface: `completeTurn({apiKey, model, reasoningEffort, messages, tools}) -> ProviderTurnResult` | `lib/agent/llm_provider_adapter.dart:12-20`, `ProviderTurnResult` at `:22-36` |
| `MetaProviderAdapter` is a thin Chat-Completions adapter; ctor takes an injectable `MetaModelClient` | `lib/agent/meta_provider_adapter.dart:11-15`, `completeTurn` at `:18-38`, `encodeTools` at `:40-53` |
| `MetaModelClient` is already endpoint-parameterizable: `baseUrl` default `https://api.meta.ai/v1`, `timeout` 90 s, injectable `http.Client` | `lib/voice/meta_model_client.dart:164-173`; URL used at `:221`; `completeDetailed` at `:200-311` |
| So "a different provider" == `MetaModelClient(baseUrl: …)` + different key + different model. **No new adapter class needed.** | above |
| Agent loop: unbounded by default, optional `maxToolRounds`, `toolActivityNotifier`, `toolVisualCueNotifier`, per-call approval gate for `ToolRisk.highRisk` | `lib/agent/agent_tool_loop.dart:46-124`, approval gate at `:583-595`, `_executeCall` at `:536`, cap handling at `:248-269` |
| `AgentToolLoop.run` takes apiKey/model/reasoningEffort/messages/includeTools per call — it is re-entrant-per-run but holds one `_runToken`, so **one loop instance per worker** | `lib/agent/agent_tool_loop.dart:128-140` (`var token = ++_runToken;`) |
| Runtime boundary: `listTools()`, `callTool(call)`, `dispose()`; contract says failures come back as `AgentToolResult(isError:true)`, never thrown | `lib/agent/tool_runtime.dart:8-26` |
| `McpToolRuntime`: lazy single client (`_client`), `_connecting` future dedupes concurrent connects (`_ensureClient` at `:735-748`), per-call `.timeout(requestTimeout)` at `:639-641`, **no mutex/serialization around `callTool`**, single retry only for `ToolRisk.readOnly` (`:623-628`), `_dropClient()` on timeout/rpc error (`:655-687`, `:699-709`) | `lib/agent/mcp_tool_runtime.dart:481-537, 580-694, 735-748` |
| Transport: stdio `send()` writes one JSON line to `process.stdin` (ordered, buffered) and the client correlates replies by JSON-RPC id (`mcp_client` `Client._requestCompleters` keyed by `_requestId`); the FastMCP server processes requests on one event loop | `mcp_client-3.0.2/lib/src/transport/transport_io.dart:227-240`; `client.dart:55-58` |
| Risk catalogue in Dart: `kAgentToolCatalog` (`AgentToolCatalogEntry{name,risk,summary}`), `classifyToolRisk` **fails closed to `ToolRisk.highRisk` for unknown names**, `isCanonicalToolName`, `describeTool`, `toolNeedsApproval` | `lib/agent/tool_policy.dart:30-559`, `:562-580` |
| Catalogue size: Dart holds **91** entries — 90 daemon names + `app_open_path` (daemon does not register it). Python `CANONICAL_TOOLS` is exactly 90 = 85 + `WAVE_C_TOOLS` | `test/agent_core_tools_test.dart:173-182`; `tools/gerald_tools/__init__.py:47-158` |
| Secret redaction helpers already exist and are reusable for progress lines: `isSensitiveArgumentKey`, `redactSecrets`, `truncateForPreview`, `buildArgumentsPreview` | `lib/agent/tool_policy.dart:586-750` |
| Precedent for "in-process, never hits a bridge" tools: `LOCAL_BROWSER_TOOLS` (Python side, `frozenset({"browser_pair","browser_setup"})` plus `browser_silent` added later) | `tools/gerald_tools/browser.py:2475-2484`; asserted in `tools/tests/test_browser_silent.py:417` |
| Python drift guards that pin the 90-name catalog | `tools/tests/test_catalog_count.py:59-77`, plus `tools/tests/test_gerald_tools.py:117`, `test_browser_observe.py:81`, `test_desktop_observe.py:127` |
| Python policy groups: `TOOL_POLICY_GROUPS` with 4 groups; every grouped name must be canonical (`test_catalog_count.py:99-105`) | `tools/gerald_tools/policy.py:969-1012` |
| Settings: `VoiceSettings` + `SecureVoiceSettingsStore`; Meta keys under `gerald.meta.api_key` / `gerald.meta.model` / `gerald.meta.reasoning_effort`; `copyWith`, `load()` positional `Future.wait` list, `save()` `Future.wait` list | `lib/voice/voice_settings.dart:9-130, 245-286, 302-414` |
| Controller phases: `VoicePhase {idle, listening, thinking, speaking, error}`; `_phase` transitions at `:566` (listening), `:624` (thinking), `:668` (speaking), `:725`/`:747` (idle), `:1325` (error) | `lib/voice/voice_conversation_controller.dart:30, 361` |
| `toolActivityNotifier` listener already wired: `_handleToolActivityChanged` at `:396-401`; attached at `:183` (injected loop) and `:390-393` (lazily created loop); detached at `:1337-1338` | `lib/voice/voice_conversation_controller.dart:180-184, 377-401, 1336-1338` |
| The controller only ever speaks through `ttsClient.synthesizeWav(...)` + `playback.playWav(wav)` inside the single `stopListeningAndSend` turn (`:680-688`); `speaking` phase is entered once at `:668` and left on playback completion (`:173-179`) | `lib/voice/voice_conversation_controller.dart:173-179, 668-688` |
| App wiring builds the stack in one place: `McpToolRuntime(...) -> MetaProviderAdapter() -> AgentToolLoop(...)`, injected into the controller as `toolLoop`; runtime disposed in `dispose()` | `lib/app.dart:229-267, 340-352` |
| `ToolApprovalCoordinator` is a FIFO single-card queue with a 60 s deny-on-timeout; `alwaysAllow` short-circuits | `lib/agent/tool_approval_coordinator.dart:55-115, 190-198` |
| Tool schema validator exposes `isValidToolName` (used to drop malformed names) | `lib/agent/tool_schema_validator.dart:34`; used at `mcp_tool_runtime.dart:555, 595` |

### 1.4 Consequences worth calling out up front
1. **Provider swap is configuration only.** `MetaProviderAdapter(client: MetaModelClient(baseUrl: subagentBaseUrl))`
   is the whole "different AI provider" story. Keep `MetaProviderAdapter` untouched.
2. **One `AgentToolLoop` per worker.** `_runToken` is per-instance, so sharing one loop across
   workers would make each run cancel the previous one.
3. **The MCP channel is shared, and it is request/response with id correlation — concurrent
   worker calls are protocol-safe but not latency-safe.** Details in §5.
4. **New local tools must not touch the 90-name canonical catalog.** The drift guards assert
   `len(CANONICAL_TOOLS) == 90` in four Python test files and `kCanonicalToolNames` minus
   `app_open_path` == 90 in Dart. The delegation tools are **Dart-local** and must live in a
   *separate* list, never appended to `kAgentToolCatalog`/`CANONICAL_TOOLS` (§4.5).
5. **The controller currently speaks exactly once per turn.** Progress TTS is a second,
   independent speaking path and must not race `stopListeningAndSend` (§4.4).

---

## 2. Affected systems (file:line)

### New files
- `lib/agent/subagent/subagent_models.dart` — `SubAgentTask`, `SubAgentStatus`,
  `SubAgentProgressEvent`, `SubAgentResult`, `SubAgentConfig`.
- `lib/agent/subagent/subagent.dart` — the worker: own message list, own
  `AgentToolLoop`+provider, scoped tool allowlist, step cap, timeout.
- `lib/agent/subagent/subagent_manager.dart` — spawn/track/progress/cancel/collect, event
  queue, id generation, N clamping, concurrency control.
- `lib/agent/subagent/subagent_tool_runtime.dart` — the *worker-facing* runtime wrapper
  (allowlist + fail-closed approval refusal) and the *worker-internal* pseudo-tool.
- `lib/agent/subagent/local_agent_tools.dart` — the 4 local tool `AgentToolSpec`s
  (`delegate_start|status|collect|cancel`) + their names.
- `lib/agent/composite_tool_runtime.dart` — `AgentToolRuntime` that dispatches local names
  to `SubAgentManager` and everything else to the MCP runtime; `listTools()` = MCP ∪ local.
- `test/subagent_manager_test.dart`, `test/composite_tool_runtime_test.dart`,
  `test/subagent_scope_policy_test.dart`, `test/subagent_progress_tts_test.dart`,
  `test/subagent_settings_test.dart`.
- `tools/tests/test_local_agent_tools_companion.py` — Python-side companion drift guard.

### Edited files
- `lib/voice/voice_settings.dart` — `subagentBaseUrl` / `subagentApiKey` / `subagentModel`
  (+ `subagentEnabled`? see §4.3), `copyWith`, `load()`/`save()` (`:328-414`).
- `lib/voice/voice_conversation_controller.dart` — progress event drain → `toolActivity`
  + optional one-line TTS; cancel path (`:739-753`) must cancel workers; `dispose`
  (`:1330-1345`).
- `lib/app.dart` — build `SubAgentManager` + `CompositeToolRuntime`, pass into the loop
  (`:229-267`), dispose (`:340-352`).
- `lib/voice/voice_conversation_controller.dart` system prompt (`:100-126`) — one paragraph
  telling Gerald the delegation tools exist and when to use them.
- `test/agent_core_tools_test.dart` — companion assertion that local delegation names are
  **not** in `kCanonicalToolNames` and that the 90-count still holds (`:173-182`).
- `tools/tests/test_catalog_count.py` — companion assertion that the Python catalog still
  holds exactly 90 and contains no `delegate_*` name.

---

## 3. Architecture

### 3.1 `SubAgent` (the worker)

```
SubAgent(
  id,                       // "sa_1", stable, never a secret
  task,                     // narrow natural-language task from Gerald
  context,                  // optional bounded context blob from Gerald
  toolScope,                // Set<String>? allowlist from Gerald; null = default safe set
  config: SubAgentConfig(
    baseUrl, apiKey, model, reasoningEffort,
    maxSteps        (default 12, clamped 1..40),
    timeout         (default 180 s, clamped 10..600),
  ),
  runtime,                  // AgentToolRuntime = ScopedSubAgentRuntime(MCP runtime, toolScope)
  provider,                 // LlmProviderAdapter = MetaProviderAdapter(MetaModelClient(baseUrl))
  onProgress,               // void Function(SubAgentProgressEvent)
)
```

Own context: the worker builds its **own** `List<VoiceChatMessage>`:
1. one system message (worker persona, no Gerald memory, explicit "you are a worker, your
   final message is a report to your supervisor, never address the user directly"),
2. one `user` message with the task + the bounded context blob, fenced and labelled
   untrusted exactly like `buildGeraldSystemPrompt` does (`voice_conversation_controller.dart:133-140`).

Own harness: one `AgentToolLoop` instance per worker, constructed with
`maxToolRounds: config.maxSteps` (the loop already reports `truncatedByRoundLimit` honestly,
`agent_tool_loop.dart:248-269`) and a `ToolApprovalCoordinator` that **always denies**
(see §3.3). `providerMaxAttempts` stays 2, `providerRetryDelay` stays 1 s.

Timeout: `Future.timeout(config.timeout)` around `loop.run(...)`; on timeout call
`loop.cancel()` and report `SubAgentStatus.timeout` with the honest partial text.

Progress milestones emitted by the worker (each is a tiny immutable event, no tool args,
no results):
- `started` (on run begin),
- `step` (after each tool round; carries tool *name* only, from `ToolTraceEntry`),
- `note` (optional: worker may call the worker-internal pseudo-tool `report_progress`
  — see §3.2 — with a ≤140-char line; it is stripped from the tool list handed to the model
  and answered locally by the scoped runtime),
- `done` / `failed` / `timeout` / `cancelled`.

Final result: `SubAgentResult{id, status, summary (final assistant text, bounded),
steps, toolTrace, errorCode?, durationMs}`. `summary` is bounded by the loop's own
`maxToolResultChars` and by an explicit `boundToolOutput(..., maxLength: 4000)`.

### 3.2 Worker-internal pseudo-tool `report_progress`

A `report_progress({note: string})` spec is injected into the worker's tool list only
(never into Gerald's). It is answered by `ScopedSubAgentRuntime.callTool` before any MCP
dispatch, is `ToolRisk.readOnly`, and never reaches the daemon. This gives workers an
explicit, bounded channel to say "reading the log file now" without streaming their
transcript. Mirrors the Hermes delegation guidance (compact notices ≠ full results).

### 3.3 Scoped runtime: allowlist + fail-closed approvals

`ScopedSubAgentRuntime implements AgentToolRuntime`:

- `listTools()` = MCP `listTools()` filtered to
  - the worker's allowlist when Gerald supplied one (`tool_scope`), else
  - `kSubAgentDefaultSafeTools`, a **hardcoded, curated** default set (see below);
  - **minus** every tool whose `classifyToolRisk(name).requiresApproval` is true;
  - **minus** the 4 delegation tools (no recursive delegation in v1).
- `callTool(call)`: re-checks the same predicate **at call time** (the model may hallucinate a
  tool that was never listed) and returns
  `AgentToolResult.error(errorCode: 'not_permitted_for_worker')` for anything outside scope,
  `'approval_required_in_worker'` for a high-risk tool, `'unknown_tool'` for a name that is
  not in the merged catalog at all.
- Because unknown names classify as `highRisk` (`tool_policy.dart:564-567`), any newly added
  daemon tool is refused inside workers **by default**. Fail-closed, as required.

Default safe set (`kSubAgentDefaultSafeTools`) — read/compute/observe only, chosen from
`kAgentToolCatalog`:
`fs_list_directory, fs_read_file, fs_find_files, fs_search_text, fs_get_metadata, sys_info,
proc_list, screen_size, screen_work_area, win_list, win_get, clipboard_read,
desktop_observe, desktop_wait_state, ui_snapshot, screen_screenshot, screen_marks,
browser_status, browser_observe, browser_list_tabs, browser_list_windows, browser_get_window,
browser_get_active_tab, browser_get_page_content, browser_find_elements, browser_get_tab_metrics,
browser_wait_for, browser_wait_state, browser_screenshot, memory_status, memory_read_recent,
devin_status, devin_list_sessions, devin_read_session, devin_task_progress,
devin_mailbox_status, view_image, view_images, toolforge_list`.

Deliberately **excluded by default** (Gerald must pass them in `tool_scope` explicitly, and
even then only non-high-risk ones can ever pass): all `fs_write_*`/`fs_edit_*`/`fs_move_*`/
`fs_copy_*`/`fs_create_directory`, `clipboard_write`, `memory_append_entry`,
`memory_write_daily_summary`, `memory_update_current`, `browser_open_tab`,
`browser_navigate`, `browser_search`, `browser_scroll`, all window/tab mutators,
`browser_silent`, `browser_pair`, `browser_setup`, `toolforge_replay`. Rationale: writes
made by a worker are invisible to the user until Gerald collects; a worker that must write
should be given that scope explicitly and Gerald then narrates it.

High-risk tools (`browser_click`, `input_*`, `shell_run_command`, `fs_delete_path`,
`toolforge_create/record`, `win_focus/close/...`, `devin_send_message`, …) are **never**
available to a worker in v1. They surface only to Gerald, who gets the approval card and
stays accountable. If Gerald asks for one in `tool_scope`, `delegate_start` strips it and
reports the stripped names in its own result so Gerald can tell the user.

### 3.4 `SubAgentManager`

```
class SubAgentManager extends ChangeNotifier {
  SubAgentManager({
    required AgentToolRuntime baseRuntime,      // the MCP runtime
    required LlmProviderAdapter workerProvider, // MetaProviderAdapter(subagent client)
    required SubAgentProviderConfig Function() providerConfig, // read from settings
    int maxConcurrentWorkers = 4,
    int hardMaxWorkers = 16,
  });
}
```

State: `Map<String, SubAgent> _agents`, a monotonic `int _nextId`,
`List<SubAgentProgressEvent> _events` (bounded ring, e.g. 200) + a `Stream`/
`List<SubAgentProgressEvent> drainEvents()` for the controller.

API:
- `Future<List<SubAgentResult>> start({required List<SubAgentTask> tasks, String? context,
  List<String>? toolScope, int? maxParallel})`
  - **N is decided by Gerald** via the length of `tasks` — no fixed limit in the tool schema.
  - Clamping is a *safety rail*, not a product limit: `tasks.length` beyond `hardMaxWorkers`
    (16) is refused with an honest error naming the cap; `maxParallel` (default
    `maxConcurrentWorkers` = 4) gates how many run at once, the rest stay `queued`.
  - Returns immediately after enqueueing (workers run in the background) with per-worker
    `{id, status: queued|running}` so `delegate_start` can come back fast and Gerald can
    keep talking. Progress arrives through the event queue.
- `Map<String, SubAgentSnapshot> status({List<String>? ids})` — per-worker
  `{id, status, steps, toolNames (names only), lastNote, elapsedMs}`.
- `Future<List<SubAgentResult>> collect({List<String>? ids, Duration? wait, bool
  clearCompleted = true})` — awaits completion up to `wait` (default 0 = immediate snapshot),
  returns result-or-error per worker. Never fabricates: a still-running worker is returned
  as `status: running` with `summary: null`.
- `void cancel({List<String>? ids})` — cancels the named workers, or all when `ids` is null.
- `Future<void> dispose()` — cancels all, disposes loops.

Concurrency: a tiny semaphore (`maxParallel`) around the per-worker run; the queue is FIFO.
No `Future.wait` over the whole batch — each worker is an independent `Future` whose errors
are caught and turned into a `failed` result, so one bad worker never sinks the batch.

### 3.5 `CompositeToolRuntime`

```
class CompositeToolRuntime implements AgentToolRuntime {
  CompositeToolRuntime({required AgentToolRuntime mcp, required SubAgentManager manager});
}
```
- `listTools()` = `await mcp.listTools()` ∪ `kLocalAgentToolSpecs` (the 4 delegation tools,
  each `ToolRisk.readOnly` — they only orchestrate, they do not touch the machine).
  MCP failure degrades to local-only (so delegation still works with a dead daemon) —
  matching `McpToolRuntime.listTools()`'s "unreachable ⇒ empty list, never throw" contract
  (`tool_runtime.dart:11-14`).
- `callTool(call)` → if `kLocalAgentToolNames.contains(call.name)` dispatch to the
  `SubAgentManager`-backed handler; else `mcp.callTool(call)`.
- Local tool argument validation uses the existing `ToolSchemaValidator`
  (`lib/agent/tool_schema_validator.dart`) so a malformed `tasks` array is an honest
  `invalid_arguments` result, exactly like an MCP call.
- `dispose()` → `mcp.dispose()` (the manager is disposed by its owner, `app.dart`).

Local tool schemas (all `inputSchema` JSON Schema objects, `type: object`):
- `delegate_start`: `{tasks: array<{task: string, label?: string}> (required, minItems 1),
  context?: string, tool_scope?: array<string>, max_parallel?: integer}`
- `delegate_status`: `{ids?: array<string>}`
- `delegate_collect`: `{ids?: array<string>, wait_seconds?: integer, clear_completed?: boolean}`
- `delegate_cancel`: `{ids?: array<string>}`

### 3.6 Provider config ("same architecture, different provider")

`lib/agent/subagent/subagent_provider_config.dart` (new, tiny):

```
class SubAgentProviderConfig {
  final String baseUrl, apiKey, model, reasoningEffort;
  bool get isUsable => apiKey.trim().isNotEmpty && baseUrl.trim().isNotEmpty;
}
```
Resolution order (no new secrets in logs, ever):
1. `settings.subagentApiKey` + `settings.subagentBaseUrl` + `settings.subagentModel`
2. fallback: `settings.metaApiKey` + `https://api.meta.ai/v1` + `settings.metaModel`
   (so an untouched install still works, just on the same provider — and `delegate_start`
   says so in its result when the fallback is in use).

Defaults (per the brief): `subagentBaseUrl = 'https://api.aimlapi.com/v1'`,
`subagentModel = 'deepseek-chat'` (the same provider family the Python `subagent.py`
reference uses). `reasoningEffort` reuses `settings.reasoningEffort`; note that a
non-Meta provider may reject `reasoning_effort` — `MetaModelClient.completeDetailed`
already omits it when blank (`meta_model_client.dart:211-212`), so the worker config sets
it to `''` unless the model is known to accept it. **Open question for the lead** (§6.4).

The provider object itself is `MetaProviderAdapter(client: MetaModelClient(baseUrl: …))`
constructed once in `app.dart`; `apiKey`/`model` are passed per `completeTurn` call
(`llm_provider_adapter.dart:13-19`), so a settings change needs no rebuild.

### 3.7 Progress pipeline (worker → controller → voice/UI)

```
SubAgent milestone
  → SubAgentManager._emit(SubAgentProgressEvent)      // bounded, secret-free
      ├─ notifyListeners()                            // UI can read latest snapshot
      └─ _events.add(event)                           // drained by the controller
  → VoiceConversationController._drainSubAgentEvents() // on a microtask/timer, not per-event
      ├─ _toolActivity = one-liner (redacted, ≤120 chars) → notifyListeners()  [UI]
      └─ if _phase ∈ {idle, speaking}: speak one-liner
         if _phase == thinking: accumulate only (the reply narrates the batch)
```

Rules, per the Microsoft "only the orchestrator streams to the client" guidance and the
Hermes batching note:
- **Only Gerald speaks to the user.** Workers never talk to the user; their events are
  compact notices (worker id + label + phase), never their transcript or tool output.
- During `thinking` (the normal case while Gerald is orchestrating) events **accumulate**
  and are never spoken mid-turn — they feed `_toolActivity` for the UI only. Gerald's own
  reply then narrates the batch. This keeps the single-TTS-turn invariant of
  `stopListeningAndSend` intact (`voice_conversation_controller.dart:668-688`).
- When the phase is `idle` or `speaking` (i.e. Gerald already answered and workers are still
  finishing in the background), the controller may speak a **one-line** progress notice.
  This must be implemented as a *separate* serialized speak helper that:
  - refuses to run while `_stopping`/`_starting`/`_activeTurn != null`/`_interrupting`,
  - bumps `_playbackGeneration` before playing so a barge-in supersedes it,
  - is rate-limited (min interval ~6 s, and a hard cap of e.g. 6 spoken notices per turn),
  - coalesces: at most one pending notice; a newer notice replaces an older unspoken one.
- Every progress string passes through `redactSecrets` + `truncateForPreview`
  (`tool_policy.dart:617-694`) before it can reach TTS, the UI, a log, or Gerald's transcript.
  Worker `context` and `tool_scope` are never echoed into a progress line.
- `_toolActivity` from the main `AgentToolLoop` and the sub-agent one-liners share the same
  field; the controller keeps the two sources distinguishable (`"Worker 2/3: reading files"`
  vs the loop's own `"Running fs_read_file…"`), and the loop's own activity wins while a
  main-agent tool call is in flight.

### 3.8 Failure honesty

`SubAgentStatus { queued, running, done, failed, timeout, cancelled }`. Every transition is
driven by a real outcome:
- provider error → `failed` + `errorCode` (reuses `AgentToolLoop`'s error classification,
  `agent_tool_loop.dart:506-525`),
- `maxSteps` hit → `done` with `truncatedByRoundLimit: true` surfaced in the result,
- wall-clock timeout → `timeout` + honest partial summary (the loop's own
  `_timeoutFallback` wording style, `:527-534`),
- user cancel / app dispose → `cancelled`.
`delegate_collect` returns `result-or-error` per worker. Nothing is ever synthesised.

---

## 4. Workstream split (DISJOINT file scopes)

Five lanes. **No two lanes write the same file.** Each lane can land independently as long as
lane 0's interfaces land first.

### Lane 0 — contracts + models (blocker for everyone; small)
Files: `lib/agent/subagent/subagent_models.dart`, `lib/agent/subagent/local_agent_tools.dart`,
`lib/agent/subagent/subagent_provider_config.dart`.
Deliver: `SubAgentTask`, `SubAgentStatus`, `SubAgentProgressEvent`, `SubAgentSnapshot`,
`SubAgentResult`, `SubAgentConfig`, `SubAgentProviderConfig`, `kLocalAgentToolNames`,
`kLocalAgentToolSpecs` (the 4 `AgentToolSpec`s with full JSON schemas).
No behaviour, no imports of the loop or the manager.

### Lane 1 — worker + manager (core)
Files: `lib/agent/subagent/subagent.dart`, `lib/agent/subagent/subagent_manager.dart`,
`lib/agent/subagent/subagent_tool_runtime.dart`.
Deliver: `SubAgent`, `ScopedSubAgentRuntime` (+ `kSubAgentDefaultSafeTools`,
`kWorkerInternalToolNames = {'report_progress'}`), `SubAgentManager`.
Depends on Lane 0 only (plus existing `lib/agent/*` read-only).

### Lane 2 — runtime composition + app wiring
Files: `lib/agent/composite_tool_runtime.dart`, `lib/app.dart`.
Deliver: `CompositeToolRuntime`, `SubAgentManager` construction in `_createVoiceController`
(`app.dart:229-267`) with the `MetaProviderAdapter(MetaModelClient(baseUrl: …))` worker
provider, disposal in `dispose()` (`app.dart:340-352`), and handing the manager to the
controller (new optional ctor arg — the controller edit itself belongs to Lane 3; Lane 2 only
adds the call site).
Depends on Lanes 0 + 1.

### Lane 3 — settings + controller (voice/UI surface)
Files: `lib/voice/voice_settings.dart`, `lib/voice/voice_conversation_controller.dart`.
Deliver:
- `subagentBaseUrl` / `subagentApiKey` / `subagentModel` fields, `copyWith` entries,
  `load()` + `save()` list entries, new keys `gerald.subagent.base_url`,
  `gerald.subagent.api_key`, `gerald.subagent.model` (`voice_settings.dart:302-414`).
  **Careful:** `load()` uses positional `Future.wait` indices (`:329-345`) — append at the
  end and extend the index mapping; do not reorder.
- controller: optional `SubAgentManager? subAgentManager` ctor arg, event drain +
  `_toolActivity` + the serialized one-line TTS helper, `cancel()` (`:739-753`) cancels
  workers, `dispose()` (`:1330-1345`) removes listeners, and the system-prompt paragraph
  describing delegation (`:100-126`).
Depends on Lane 0 (models) and a read of Lane 1's public API. If Lane 1 slips, Lane 3 can
code against the Lane-0 signatures plus an interface the lead pins.

### Lane 4 — tests + drift-guard companions
Files: `test/subagent_manager_test.dart`, `test/composite_tool_runtime_test.dart`,
`test/subagent_scope_policy_test.dart`, `test/subagent_progress_tts_test.dart`,
`test/subagent_settings_test.dart`, `test/agent_core_tools_test.dart`,
`tools/tests/test_local_agent_tools_companion.py`.
Deliver: fakes for `AgentToolRuntime`/`LlmProviderAdapter` (the repo already uses fakes for
these — `tool_runtime.dart:5-7`), a scripted end-to-end, and the two companion drift guards:
- Dart (`test/agent_core_tools_test.dart`): every `kLocalAgentToolName` is **not** in
  `kCanonicalToolNames`; the existing `90` assertions (`:173-182`) still pass; the local
  specs' schemas validate against `ToolSchemaValidator`.
- Python (`tools/tests/test_local_agent_tools_companion.py`): `len(CANONICAL_TOOLS) == 90`
  and no name starts with `delegate_`; the 4 local names are absent from
  `TOOL_POLICY_GROUPS` (they are Dart-only and never reach the daemon).
Depends on all lanes; can start immediately against Lane 0 + fake implementations.

### Ordering
`0 → 1 → 2 → 3`, with `4` in parallel from the start. Lane 3's controller changes are the
only ones with real race risk; land them last.

---

## 5. Risks

### 5.1 MCP concurrency — are worker tool calls on one stdio channel safe?
**Checked the code.** `McpToolRuntime` holds **one** `mcp.Client` (`mcp_tool_runtime.dart:529`)
and `_ensureClient` (`:735-748`) returns the same instance to every concurrent caller — the
`_connecting` future only dedupes *connecting*, not *calling*. So N workers will issue N
concurrent `tools/call` requests on the same stdio pipe.

- **Protocol safety: OK.** `StdioClientTransport.send` writes one JSON line per message to
  `process.stdin` (`transport_io.dart:227-240`; `dart:io` `IOSink` serializes writes and the
  server reads line-by-line), and the client correlates replies by JSON-RPC id
  (`client.dart:55-58`, `_requestCompleters` keyed by `_requestId`). No id collision, no
  interleaved-response corruption.
- **Server-side execution: serialized-ish.** The Python FastMCP daemon processes requests on
  one asyncio loop; sync tool bodies run in a threadpool, so slow tools do not block the loop,
  but daemon-side mutable state (`browser_bridge` session flags, `macros` recorder
  ContextVar, `audit` file appends) is shared. The recorder uses a `ContextVar`
  (`tools/gerald_tools/__init__.py:213-245`) which is per-task — but a worker tool call
  landing while Gerald runs `toolforge_record` could capture the wrong step. **Mitigation:**
  `toolforge_record`/`toolforge_replay` are not in the worker default set, and Gerald's
  `delegate_start` is expected to be used before arming a macro; call this out in the system
  prompt.
- **The real hazard is `_dropClient()`.** Any single call that times out (60 s,
  `mcp_tool_runtime.dart:639-641`) or errors drops the shared client for *everybody*
  (`:655-687`, `:699-709`), so a slow worker call can kill the transport under Gerald's own
  in-flight call, and the reconnect (`_connect`, `:750-795`) takes up to 30 s
  (`connectTimeout`, `:488`). **Mitigation (recommended, cheap):** in
  `CompositeToolRuntime`, wrap `mcp.callTool` in a per-runtime **async mutex** so only one
  MCP call is in flight at a time. This trades worker parallelism on tool calls for
  correctness. Provider turns (the slow part: seconds) still run fully in parallel — only the
  tool *dispatch* is serialized. A better-but-larger option is a small client pool (2–3
  `McpToolRuntime` instances, one per running worker, round-robin) — the daemon is
  stateless per connection, so that is safe; leave it as a follow-up.
  → **Decision requested from lead** (§6.1).
- Read-only retry (`maxReadOnlyRetries`, `:623-628`) means a worker's read tool may be
  silently replayed once after a transport drop. That is fine for `readOnly` tools and
  exactly why the worker default set excludes mutators.

### 5.2 Token cost
N workers × (system prompt + task + context) × steps is real money on a second provider.
Mitigations: `maxSteps` default 12 (clamped ≤40); `maxParallel` default 4; `hardMaxWorkers`
16; worker `context` bounded (e.g. 4000 chars, truncated with a visible note); worker system
prompt short (no Gerald memory digest, no browser how-to prose — that block in
`kGeraldBaseSystemPrompt` is ~1.4 KB); `delegate_collect` returns bounded summaries
(≤4000 chars each) not transcripts. Gerald's own prompt tells it to prefer fewer, larger
tasks over many tiny ones.

### 5.3 Unbounded N
Requirement 1 says Gerald decides N with no fixed limit; the plan honors that at the *tool
schema* level (no `maxItems`) but keeps two honest rails: `hardMaxWorkers = 16` per
`delegate_start` (refused with a clear message, never silently truncated) and `maxParallel`
for actual concurrency. Both are constructor parameters, so the lead can raise them. Also
cap total *live* workers across calls (e.g. 24) so a loop of `delegate_start` calls cannot
exhaust memory/sockets.

### 5.4 Secrets never in progress lines
- Worker `apiKey` lives only in `SubAgentProviderConfig`, never in a `SubAgentProgressEvent`,
  a `SubAgentSnapshot`, a tool result, or `debugPrint`.
- Every outbound progress string goes through `redactSecrets` + `truncateForPreview`
  (`tool_policy.dart:617-694`) — the same helpers the approval card uses.
- Worker `context` and `tool_scope` are never echoed into progress lines (they may contain
  paths, which are fine, but the rule keeps it simple and safe).
- `delegate_*` tool results carry ids, statuses, step counts and tool *names* — never worker
  transcripts, never tool output. Gerald gets summaries only when it calls `delegate_collect`,
  and those summaries are the worker's own final message, which the worker was told contains
  no secrets (same instruction Gerald already has, `voice_conversation_controller.dart:124-125`).
- `voice_settings.dart` already deletes empty keys and never logs (`:429-438`); the new keys
  follow the same pattern.

### 5.5 Progress TTS races the single speaking turn
Highest-risk integration point. The controller speaks only inside `stopListeningAndSend`
(`:668-688`) and leaves `speaking` on playback completion (`:173-179`). A second speaker must
be strictly serialized: gate on `_activeTurn == null && !_starting && !_stopping &&
!_interrupting`, bump `_playbackGeneration` so barge-in supersedes it, and never start while
`_phase == listening` or `thinking`. If the lead prefers zero risk, ship **UI-only** progress
(`_toolActivity`) in v1 and gate spoken notices behind a settings flag — the pipeline is
identical, only the `playWav` call is conditional.

### 5.6 Catalogue drift
Adding the 4 delegation names to `kAgentToolCatalog` would break `test/agent_core_tools_test.dart:173-182`
and would make `classifyToolRisk` say "known" for a tool the daemon does not have. They must
stay in `kLocalAgentToolNames` only, and `CompositeToolRuntime` must classify them itself
(`ToolRisk.readOnly`) when building specs. Lane 4's companions pin this.

### 5.7 Other
- `AgentToolLoop` disposes with the app; each worker loop must be disposed in
  `SubAgentManager.dispose()` to avoid leaked notifiers.
- `_rememberTurn` history (`voice_conversation_controller.dart:885-907`) never sees worker
  turns — correct, workers are not part of Gerald's conversation history.
- `GeraldContextService.recordTurn` (`:865-883`) receives Gerald's `toolTrace`; delegation
  calls will appear as 4 `ToolTraceEntry` rows with tool *names* only. Fine.

---

## 6. Open questions for the lead

1. **MCP serialization (5.1):** accept a mutex in `CompositeToolRuntime` (simple, slower tool
   dispatch) or build a small `McpToolRuntime` pool (faster, more code)? Plan defaults to the
   mutex.
2. **Spoken progress scope (5.5):** speak during `idle`/`speaking` in v1, or UI-only with a
   settings flag? Plan defaults to spoken-with-gate.
3. **Worker write tools:** confirm the default set is read/observe only and that Gerald must
   name write tools in `tool_scope` explicitly. Plan defaults to that.
4. **`reasoning_effort` on a non-Meta provider:** `MetaModelClient` always sends it when
   non-blank (`meta_model_client.dart:211-212`). aimlapi/DeepSeek may reject or ignore it.
   Plan defaults to sending `''` for the worker provider unless the lead confirms the model
   accepts it.

---

## 7. Verification

### 7.1 Static
- `flutter analyze` — must be clean.
- `python -m unittest discover -s tools/tests` — existing 90-name drift guards plus the new
  companion must pass.

### 7.2 Focused Dart tests (`flutter test --concurrency=1`)
- `test/subagent_manager_test.dart`
  - `delegate_start` with 2 tasks spawns 2 workers with distinct ids and both reach `done`
    against a fake provider + fake runtime; N=1 and N=5 also work (no fixed limit);
    N=17 is refused with the cap named.
  - `max_parallel` queues the excess: with `max_parallel: 1`, worker 2 stays `queued` until
    worker 1 finishes.
  - a worker whose provider throws ends `failed` with an `errorCode`, its sibling still `done`
    (batch isolation).
  - a worker hitting `maxSteps` ends `done` with `truncatedByRoundLimit: true`.
  - a worker exceeding its timeout ends `timeout` and `loop.cancel()` was called.
  - `delegate_collect` returns per-worker result-or-error and never fabricates a summary.
- `test/composite_tool_runtime_test.dart`
  - `listTools()` = MCP specs ∪ the 4 local specs; with MCP unavailable, local specs are still
    listed and `delegate_start` still works.
  - `callTool('fs_read_file', …)` goes to MCP; `callTool('delegate_status', …)` goes to the
    manager; malformed `delegate_start` arguments → `invalid_arguments`, not a throw.
- `test/subagent_scope_policy_test.dart`
  - a worker asking for `browser_click` (high risk) gets `approval_required_in_worker`;
  - a worker asking for `fs_write_file` (guarded write, not in the default set) gets
    `not_permitted_for_worker` unless Gerald listed it;
  - a worker asking for an unknown name gets `unknown_tool`;
  - the default set contains **no** tool with `toolNeedsApproval(name) == true`;
  - no delegation tool is visible inside a worker.
- `test/subagent_progress_tts_test.dart`
  - during `thinking`, events update `toolActivity` and **no** TTS call is made;
  - in `idle`, a milestone produces exactly one `synthesizeWav`/`playWav` with a one-line
    string; two events inside the rate-limit window produce one;
  - a progress line containing `sk-…`/`Bearer …`/`"token":"…"` is redacted before it reaches
    TTS or `toolActivity`.
- `test/subagent_settings_test.dart`
  - round-trip of the 3 new keys; empty key is deleted, not stored as `''`;
  - `SubAgentProviderConfig` falls back to the Meta creds when `subagentApiKey` is blank.

### 7.3 Scripted end-to-end (fake provider, no network)
One test (or a `flutter test` with `GERALD_RUN_SUBAGENT_E2E=1`) driving the real
`CompositeToolRuntime` + `SubAgentManager` + two fake worker providers:
1. `delegate_start` with 2 tasks → 2 ids, both `queued`/`running`;
2. `delegate_status` → both `running`, with a step count and a tool *name* (no args/results);
3. workers complete → `delegate_collect` returns 2 `done` results with bounded summaries;
4. assert the progress event log contains `started`/`step`/`done` per worker and that no
   event string contains the fake API key or any tool result body;
5. `delegate_cancel` on a running worker → `cancelled`, and its loop was cancelled.

### 7.4 Real-provider smoke (manual, lead-run, optional)
Set `gerald.subagent.api_key` + `subagent_base_url` + `subagent_model` in settings, ask Gerald
by voice: "have two helpers check what's in my Documents folder and summarize it", confirm
(a) 2 workers spawn on the second provider, (b) the UI shows per-worker progress, (c) TTS
speaks at most one short notice, (d) Gerald's reply narrates the collected summaries, (e) a
worker cannot perform a write or an approval-gated action.
Also run `GERALD_RUN_MCP_DART_SMOKE=1 flutter test test/mcp_live_integration_test.dart` to
confirm the composite runtime has not broken the live MCP path.

---

## 8. What is NOT in this plan (deferred)
- Recursive delegation (workers spawning workers) — refused in v1.
- Cross-provider parallelism (different workers on different providers) — one worker provider.
- Streaming worker tokens to the UI.
- A `McpToolRuntime` pool (see §6.1).
- Any change to the Python daemon: **none is required.** The daemon stays a 90-tool executor.
