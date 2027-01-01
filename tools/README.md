# Gerald computer tools — Python MCP daemon

Provider-neutral local computer tools for Gerald AI, exposed over the
Model Context Protocol (MCP) stdio transport. Any LLM provider (Meta, OpenAI,
Anthropic, Gemini, …) can use them: the Flutter app lists the tools, converts
the schemas into that provider's function-calling format, and calls back into
this daemon after applying its own approval policy.

No web-search tool is exposed (models supply that themselves).

## Layout

```text
tools/
  gerald_mcp_server.py      # stdio entry point (FastMCP, mcp 1.30.0)
  requirements.txt
  README.md
  gerald_tools/
    __init__.py             # tool registry, error envelope, audit wrapper, build_mcp_server()
    policy.py               # allowed roots, path confinement, redaction, shell rules
    audit.py                # append-only JSONL audit log
    files.py                # fs_* file/directory operations
    search.py               # fs_find_files, fs_search_text
    terminal.py             # shell_run_command
    processes.py            # proc_list, proc_kill, sys_info
    desktop.py              # clipboard/screen/window/input/ui_snapshot + window geometry control
desktop_observe.py      # desktop_observe: UIA realtime tree cache (refs, epochs, events)
    browser_bridge.py       # loopback WebSocket bridge to the browser extension
    browser_pairing.py      # pairing: current browser (default) + managed profile via CDP (fallback)
    browser.py              # browser_* tools (32, incl. browser_observe + browser_pair + browser_setup + browser_silent)
    memory.py               # memory_* daily context tools (5)
    devin.py                # devin_* bridge tools (6): read-only Devin state + mailbox append
    devin_bridge.py         # devin session bridge (3): registry listing + CLI send/spawn
  user_generated/           # scripts Gerald wrote itself at runtime (README index)
  tests/                    # unittest suite + raw stdio smoke test
```

Adjacent to `tools/` (not part of this daemon) lives the MV3 extension in
`browser_extension/`, which connects to the bridge described below.

## Run

```text
python tools/gerald_mcp_server.py
```

It speaks newline-delimited JSON-RPC on stdin/stdout (`initialize`,
`notifications/initialized`, `tools/list`, `tools/call`). Nothing else is
written to stdout; logs go to stderr.

## Environment

| Variable | Meaning |
| --- | --- |
| `GERALD_ALLOWED_ROOTS` | `os.pathsep`-separated list overriding the allowed roots |
| `GERALD_AUDIT_LOG` | JSONL audit log path (default `%LOCALAPPDATA%/Gerald/audit/tools_audit.jsonl`) |
| `GERALD_AUDIT_DISABLE` | `1`/`true` disables audit logging (and the auto-pair diagnostic log) |
| `GERALD_BROWSER_PAIR_LOG` | token-safe auto-pair diagnostic JSONL log (default `%LOCALAPPDATA%/Gerald/audit/browser_autopair.jsonl`) |
| `GERALD_SCREENSHOT_DIR` | default directory for `screen_screenshot` (must be inside an allowed root) |
| `GERALD_SHELL_TIMEOUT_S` | default `shell_run_command` timeout (1–120, default 30) |
| `GERALD_MCP_LOG_LEVEL` | FastMCP log level (default `WARNING`) |
| `GERALD_BROWSER_PORT` | loopback port for the browser bridge (default `43839`) |
| `GERALD_BROWSER_TOKEN_FILE` | pairing token file (default `%LOCALAPPDATA%/Gerald/browser_bridge/token.txt`) |
| `GERALD_BROWSER_DISABLE` | `1`/`true` disables the bridge and refuses browser tools |
| `GERALD_BROWSER_TARGET` | `current` (default) = the user's current/default browser through the installed extension; `managed` = explicit fallback that launches a Gerald-owned profile |
| `GERALD_BROWSER_SILENT` | silent browser work — no focus/screen theft (default **on**; `0`/`false`/`no`/`off` disables). Per-session override: `browser_silent` tool; per-call override: the `silent` argument on tab/window tools |
| `GERALD_BROWSER_AUTO_PAIR` | auto-pair the browser extension (default on; `0`/`false`/`no`/`off` disables) |
| `GERALD_BROWSER_PROFILE_DIR` | managed browser profile, `managed` mode only (default `%LOCALAPPDATA%/Gerald/browser-profile`) |
| `GERALD_BROWSER_CDP_PORT` | loopback DevTools port for the managed browser, `managed` mode only (default `9222`) |
| `GERALD_BROWSER_EXTENSION_DIR` | extension folder passed to `Extensions.loadUnpacked`, `managed` mode only (default source/packaged `browser_extension`) |
| `GERALD_BROWSER_EXECUTABLE` | browser executable for the managed profile, `managed` mode only (default Chrome, then Edge) |
| `GERALD_BROWSER_AUTO_PAIR_TIMEOUT_S` | pairing wait budget in seconds (default `30`, clamped 5–30) |
| `GERALD_BROWSER_SETUP_ASSIST` | auto-open the one-time Browser Setup helper once per cooldown when `current_browser_not_paired` (default on; `0`/`false`/`no`/`off` suppresses it) |
| `GERALD_BROWSER_ALLOW_EVAL` | `1`/`true` enables `browser_evaluate_script` (default off) |
| `GERALD_BROWSER_SEARCH_URL` | search URL template with `{q}`; default `browser-default` = no URL sent, the extension calls `chrome.search.query` so the browser's own configured provider is used. A concrete URL overrides it. |
| `GERALD_BROWSER_MAX_TEXT` | page/search text cap in characters (500–60000, default 20000) |
| `GERALD_CONTEXT_DIR` | override the daily context folder (default `Documents/Gerald Context`) |
| `GERALD_DEVIN_DB_PATH` | Devin CLI session database, opened read-only (default `%APPDATA%/devin/cli/sessions.db`) |
| `GERALD_DEVIN_EXE` | `devin` CLI binary the session-bridge tools execute (default `%LOCALAPPDATA%/Programs/Devin/resources/app/extensions/windsurf/devin/bin/devin.exe`) |
| `GERALD_DEVIN_PROJECT_DIR` | default workdir for `devin_send_to_session` / `devin_spawn_session` (default `C:/Users/Zrald/Gerald-ai/gerald_overlay`) |
| `GERALD_DEVIN_SEND_TIMEOUT_S` | `devin_send_to_session` timeout in seconds, clamped 5–300 (default 60) |
| `GERALD_DEVIN_MAILBOX_DIR` | Devin governor mailbox folder (default `C:/Users/Zrald/mycall/extensiondevin/runtime/mailbox`) |
| `GERALD_TASK_LOOP_PATH` | Devin task-loop file (default `C:/Users/Zrald/Gerald-ai/.devin/task-loop.json`) |

Default allowed roots (when `GERALD_ALLOWED_ROOTS` is unset):
`C:/Users/Zrald/GeraldWork`, `C:/Users/Zrald/Desktop`, `C:/Users/Zrald/Documents`,
`C:/Users/Zrald/Downloads`, `C:/Users/Zrald/Gerald-ai`. Missing roots are
ignored.

## Tool surface (94 canonical tools)

Read/safe — always allowed, path-confined:
`fs_list_directory`, `fs_read_file`, `fs_find_files`, `fs_search_text`,
`fs_get_metadata`, `proc_list`, `sys_info`, `clipboard_read`, `screen_size`,
`screen_screenshot`, `screen_work_area`, `win_list`, `win_get`, `ui_snapshot`,
`desktop_observe`, `desktop_wait_state`, `screen_marks`,
`browser_status`, `browser_list_tabs`, `browser_get_active_tab`,
`browser_get_page_content`, `browser_find_elements`, `browser_screenshot`,
`browser_wait_for`, `browser_list_windows`, `browser_get_window`,
`browser_get_tab_metrics`, `memory_status`, `memory_read_recent`,
`devin_status`, `devin_list_sessions`, `devin_read_session`,
`devin_task_progress`, `devin_mailbox_status`, `devin_sessions`.

Guarded writes — auto-allowed only inside allowed roots (for browser tools:
only allowlisted URLs, only Gerald-owned tabs):
`fs_write_file`, `fs_append_file`, `fs_edit_file`, `fs_create_directory`,
`fs_move_path`, `fs_copy_path`, `clipboard_write`, `browser_open_tab`,
`browser_navigate`, `browser_search`, `browser_switch_tab`, `browser_scroll`,
`browser_pair` (waits for/pairs the extension in the user's current browser; in
`managed` mode it launches the dedicated managed browser), `browser_silent`
(reads/changes silent browser operation and can relaunch the managed browser),
`browser_setup`
(opens the one-time Browser Setup helper: `chrome://extensions`, a token-free
setup guide and the token file, and copies the extension folder path to the
clipboard — never the token) — bounded local side effects, so they need no
approval card), `browser_window_update`, `browser_window_create`,
`browser_detach_tabs`, `browser_move_tab`, `browser_focus_window`,
`browser_restore_windows`,
`memory_append_entry`, `memory_write_daily_summary`, `memory_update_current`,
`devin_send_to_session`, `devin_spawn_session`.

High risk — the Flutter app always requires explicit user approval before it
calls these:
`fs_delete_path`, `shell_run_command`, `proc_kill`, `win_focus`, `win_close`,
`win_move_resize`, `win_show_state`, `win_snap`, `win_move_to_monitor`,
`desktop_arrange`,
`input_mouse_move`, `input_mouse_click`, `input_mouse_scroll`,
`input_type_text`, `input_press_key`, `input_hotkey`, `browser_click`,
`browser_type_text`, `browser_press_key`, `browser_close_tab`,
`browser_evaluate_script`, `browser_window_close`, `browser_workspace_arrange`,
`devin_send_message`.

### Desktop window control (`win_*`, `desktop_arrange`)

Windows + pywin32 only. Read-only: `screen_work_area` (primary work area +
primary-first monitor list), `win_get`. Mutators (all high risk in the Flutter
app, so they always get an approval card): `win_focus`, `win_close`,
`win_move_resize`, `win_show_state`, `win_snap`, `win_move_to_monitor`,
`desktop_arrange`. Every mutating tool restores a minimized/maximized window
first, clamps to the work area with a 200×120 minimum, refuses the shell
windows `Progman`/`WorkerW`/`Shell_TrayWnd` with `window_protected`, and
returns the **observed** rect/state (never the requested one).

**`win_focus` and the Windows foreground lock.** A background process may not
call `SetForegroundWindow` unless it owns the last input event, is already the
foreground process, or the foreground lock timed out. Windows does **not**
return an error when it refuses — the taskbar button merely flashes, and the
old bare `SetForegroundWindow` call therefore reported `focused: true` for a
window that never came forward ("Gerald can't move to that window").
`win_focus` now runs the field-proven sequence and *verifies* it:

1. resolve the foreground window and its thread id
   (`win32process.GetWindowThreadProcessId`),
2. `AttachThreadInput(our_tid, foreground_tid, TRUE)` — sharing the input
   queue with the foreground thread lifts the lock check,
3. `ShowWindow(hwnd, SW_RESTORE)` only when the window is iconic,
4. release any stuck Alt, then `SetForegroundWindow` + `BringWindowToTop`,
5. detach in a `finally` (`AttachThreadInput(..., FALSE)`),
6. poll `GetForegroundWindow()` for ~300 ms (`FOCUS_VERIFY_TIMEOUT_S`, step
   `FOCUS_VERIFY_POLL_S`).

Success is only reported when the target really is the foreground window
(`{ok, hwnd, title, focused: true, verified: true, shared_input_queue}`).
Otherwise the tool fails with **`focus_failed`** — an honest error instead of
a claim — and a hidden window is refused with `focus_failed` as well. The
thread-input glue (`_foreground_thread_pair`, `_current_thread_id`,
`_attach_input_threads`, `_detach_input_threads`, `_await_foreground`) is
import-safe off Windows and degrades to a no-op, so the whole path is
unit-testable without pywin32. Use `desktop_wait_state` with
`window_title_matches` when you need to confirm the activation later.

**`win_move_to_monitor`.** `{hwnd, monitor, keep_size}` moves a window to
another screen. `monitor` is an index into the primary-first list reported by
`screen_work_area`, or `next` / `prev` / `primary` (an out-of-range index is
refused with `invalid_argument`, never silently clamped onto another screen).
The window keeps its pixel size and its **fractional** position inside its
current work area (`_relocate_rect`), or fills the target work area with
`keep_size: false`; the result is clamped into that monitor's work area and
reports `source_monitor`, `target_monitor`, `observed_monitor`,
`moved_to_target_monitor`, `monitor_count`, `target_work_area` and the
observed rect. `_monitor_index_for_rect` picks the monitor holding most of the
window (nearest centre when it is off-screen).

Browser window/tab geometry tools: read-only `browser_list_windows`,
`browser_get_window`, `browser_get_tab_metrics`; guarded writes
`browser_window_update`, `browser_window_create`, `browser_detach_tabs`,
`browser_move_tab`, `browser_focus_window`, `browser_restore_windows` (bounded
geometry only, Gerald-owned tabs only — foreign tabs are never moved and
`browser_window_close` refuses a window without Gerald-owned tabs unless
`allow_foreign=true`). `browser_click`, selector-driven `browser_scroll` and
selector-driven `browser_type_text` additionally return bounded numeric
`screen_x`/`screen_y` (plus `screen_point_approx`) so the overlay cursor can
land at the real point.

Every tool returns a JSON-serializable dict. Failures use the envelope

```json
{"ok": false, "error": {"code": "path_not_allowed", "message": "..."}}
```

Common error codes: `path_not_allowed`, `path_protected`, `path_not_found`,
`not_a_directory`, `not_a_file`, `file_exists`, `destination_exists`,
`text_not_found`, `ambiguous_edit`, `command_denied`, `invalid_argument`,
`dependency_missing`, `unsupported_platform`, `window_not_found`, `os_error`,
`window_protected`, `focus_failed`, `target_moved`,
`internal_error`, `browser_not_connected`, `browser_disabled`, `browser_busy`,
`browser_timeout`, `browser_disconnected`, `browser_send_failed`,
`browser_eval_disabled`, `url_scheme_not_allowed`, `browser_screenshot_invalid`,
`daily_file_full`, `devin_db_missing`, `devin_db_unreadable`,
`devin_schema_mismatch`, `session_not_found`, `task_loop_not_found`,
`task_loop_invalid`, `mailbox_dir_missing`, `mailbox_target_required`,
`ambiguous_mailbox`, `message_too_long`, `mailbox_injection`,
`secret_in_message`, `mailbox_file_full`, `path_traversal`.

Auto-pair (`browser_pair`, and the implicit attempt inside `browser_status`)
reports its outcome in an `auto_pair` object rather than in a new error code:
`outcome` is `already_connected`, `paired`, `disabled` or `failed`, and a
failure carries a `reason` — in the default `current` mode normally
`current_browser_not_paired` (no installed Gerald extension connected in the
user's browser; the `hint` describes the one-time manual install/pairing), and
`auto_pair_disabled`, `browser_disabled`, `browser_not_found`,
`extension_not_found`, `cdp_port_in_use`, `cdp_unreachable`,
`unsupported_chrome`, `load_failed`, `extension_worker_not_found`, `seed_failed`
or `connect_timeout` (the `managed` CDP path) — plus a model-safe `hint`. The
result never contains the pairing token.

## Silent browser operation

Gerald's browser work is **silent by default**: it never steals the user's
screen or focus. `browser_silent` reads or changes the mode
(`{ok, silent, source, target, managed_headless, env_default}`), sets a
per-session override with `silent: true|false`, and relaunches a running
managed browser with `restart_managed: true`.

Resolution order (first real boolean wins): the per-call `silent` argument on
`browser_open_tab` / `browser_navigate` / `browser_search` / `browser_switch_tab`
/ `browser_window_create` / `browser_window_update` / `browser_detach_tabs` /
`browser_move_tab` / `browser_focus_window` / `browser_restore_windows` /
`browser_window_close` / `browser_workspace_arrange` → the session override set
by `browser_silent` → `GERALD_BROWSER_SILENT` → default **on**. The resolved
boolean is sent to the extension in the command params (`open_tab`, `search`,
`restore_windows`), so the extension needs no environment knowledge.

* **`managed` + silent** — the dedicated Gerald profile launches with
  `--headless=new` (Chrome's new headless runs MV3 service workers and content
  scripts for real and still accepts CDP `Extensions.loadUnpacked`). The rest of
  the launch line, `_wait_for_cdp`, the ownership proofs, `loadUnpacked` and the
  storage seed are unchanged. A headless browser has no windows, so
  `browser_window_create`, `browser_focus_window`, `browser_workspace_arrange`,
  `browser_window_update` and `browser_window_close` answer honestly with
  `{ok: false, reason: "silent_unsupported"}` (`sent: false`, nothing leaves the
  daemon). `browser_silent` reports `applied: "restart_required"` while a
  managed browser is already running, and `restart_managed: true` tears it down
  and relaunches it under the pairing lock (`applied: "restarted"`, or
  `{ok: false, reason: "pairing_locked"}` when another pairing attempt holds it).
  Only processes started with `--user-data-dir=<managed profile>` are ever
  signalled.
* **`current` + silent** — the extension routes agent tabs into one dedicated
  minimized window with `active: false`, and never calls
  `tabs.update({active: true})` / `windows.update({focused: true})`.

Honest limits: a headless managed profile is a **separate profile** — sites that
depend on the user's existing logins are not signed in there (credentials
persist in the managed profile after a first login, exactly as with today's
headed managed mode). Silent `current` mode is a minimized window, not an
invisible browser: a screenshot has to capture the active tab of a window, so it
may briefly activate that window and is the one documented exception.

## Browser bridge

The extension (MV3, `browser_extension/`) talks to this daemon over a
**loopback WebSocket** owned by the daemon — no Node runtime, no native
messaging host, no cloud relay::

```text
MCP client -> gerald_mcp_server.py -> browser_* tools
          -> BrowserBridge (asyncio, daemon thread)
          -> ws://127.0.0.1:43839  <-> Gerald Browser extension <-> Chrome/Edge
```

### Pairing

**Current browser (default, `GERALD_BROWSER_TARGET=current`).** The first
browser tool call that needs a live extension (`browser_status`,
`browser_pair`, or any `browser_*` command that comes back
`browser_not_connected` with `sent: false`) runs
`browser_pairing.ensure_paired(config)`:

1. The daemon creates its pairing token lazily at
   `%LOCALAPPDATA%/Gerald/browser_bridge/token.txt`
   (override: `GERALD_BROWSER_TOKEN_FILE`). It is a 256-bit random string and is
   deliberately stored **outside** the MCP allowed roots, so no MCP tool can
   read it.
2. It waits briefly for the extension installed in the user's **current /
   default browser** to connect to the bridge. No browser is launched, no
   DevTools endpoint is opened, and nothing is written into the user's normal
   browser profile.
3. **Autopair healing.** The first accepted `hello` writes a token-free
   sentinel `paired_once.json` next to the token file (only
   `first_hello_at`/`last_hello_at` — never the token). A **rejected** hello
   (stale token) and a token rotation clear it.
   * sentinel **present** (the extension has paired here before, the socket
     just dropped): the daemon waits for it to reconnect — up to **15 s**,
     polled every 500 ms, clamped by `GERALD_BROWSER_AUTO_PAIR_TIMEOUT_S - 5`
     — and the wait takes **no** pairing lock and never touches the setup
     guide. Success reports `outcome: paired` with `reconnected: true`;
     timeout reports `failed` / `reason: browser_reconnecting` with
     `sent: false` (retryable) and `setup_opened: false`.
   * sentinel **absent** (first run, or after rotation): the one-time Browser
     Setup helper may open (below) and the result is `current_browser_not_paired`.
   The command itself is retried **once**, and only when the first failure was
   `browser_not_connected` with `sent: false`. The bridge registry also evicts
   zombie sessions (a socket that closed but was never cleared) before
   deciding that nothing is connected.
4. If nothing connects, it reports `failed` with `reason:
   current_browser_not_paired` and a one-time manual-install `hint` (load
   `browser_extension/` unpacked and paste the token once). That is expected on
   a fresh machine: Chrome 136+ ignores `--remote-debugging-port` for the
   default user-data directory, and Chrome/Edge cannot install an extension
   silently into a normal profile, so the guided manual step is the supported
   path rather than a workaround. Because the install cannot be silent, Gerald
   opens the **Browser Setup helper** once per cooldown when
   `GERALD_BROWSER_SETUP_ASSIST` is on (default): it opens
   `chrome://extensions`, copies the extension folder path to the clipboard,
   opens the token file and writes a token-free setup guide
   (`setup_opened`, `setup_guide_path`, `setup_error` in the pairing result).
   The `browser_setup` tool (guarded write, no approval card) runs the same
   helper on demand; `GERALD_BROWSER_SETUP_ASSIST=0` suppresses the automatic
   open. The helper never copies or reveals the token itself.

**Managed profile (explicit fallback, `GERALD_BROWSER_TARGET=managed`).** With
that variable set the old path is used:

1. Gerald launches a **dedicated** managed profile under
   `%LOCALAPPDATA%/Gerald/browser-profile` (`GERALD_BROWSER_PROFILE_DIR`) with a
   loopback-only DevTools endpoint (`GERALD_BROWSER_CDP_PORT`, default `9222`)
   and `--enable-unsafe-extension-debugging`. Chrome first, Edge fallback;
   `GERALD_BROWSER_EXECUTABLE` overrides the choice.
2. Over CDP it calls `Extensions.getExtensions` / `Extensions.loadUnpacked` with
   the extension folder (`GERALD_BROWSER_EXTENSION_DIR`, else the source
   checkout or the packaged `data/browser_extension`) and, for
   `force_refresh=True`, `Extensions.uninstall` first.
3. It finds the extension's service-worker target and seeds
   `chrome.storage.local.geraldSettings` (`token`, `port`, `autoConnect: true`)
   through `Runtime.evaluate`. The token is never copied into extension files.
4. It waits for a **new** bridge session. `ensure_paired` returns
   `{auto_paired, outcome, reason?, hint?, browser?, profile_dir?,
   extension_dir?, cdp_port, extension_id?, pair_log_path?, setup_opened?,
   setup_guide_path?, setup_error?, elapsed_ms}` — never the token. The
   `setup_*` fields appear when the one-time Browser Setup helper ran (in
   `current` mode on `current_browser_not_paired`, or via `browser_setup`);
   the guide file is token-free.

The attempt is serialized behind a lock and re-checks the connection after
acquiring it, so parallel tool calls never launch two browsers; it is bounded
by `GERALD_BROWSER_AUTO_PAIR_TIMEOUT_S` (default 30 s, clamped 5–30) and has a
short failure cooldown. The cooldown is **bypassed** when a browser for the
managed profile is already running (or a candidate CDP listener is now
Gerald's), and a managed-profile browser that is still starting is waited on
instead of launching a second one; port selection is bounded
(`_PORT_SCAN_BUDGET_S`) and ownership proofs use short CDP timeouts,
`_wait_for_cdp` gets up to 20 s after the launch while the attempt still ends
inside the configured budget. `browser_status` answers honestly with
`connected: false` plus that `auto_pair` object when pairing cannot happen —
that is not an error.

**Manual pairing (required once in `current` mode).** Load
`browser_extension/` unpacked in Chrome or Edge (the Browser Setup helper opens
`chrome://extensions` and copies that folder path), then open the extension
popup, paste the token from the token file (which the helper opens), and
**Save & connect**. The same steps are the fallback with
`GERALD_BROWSER_AUTO_PAIR=0` or when `managed` pairing fails, and
`browser_setup` opens the helper again at any time.

The token never appears in a tool result, the audit log, memory files, error
messages, or logs; only a boolean pairing state and the token *file path* are
exposed.

Security boundaries: in `current` mode nothing is launched and no CDP endpoint
is opened — the user's own extension connects to the loopback bridge itself; in
`managed` mode only the dedicated managed profile is launched or seeded (never
your normal browser profile); the bridge and (in `managed` mode) the DevTools
endpoint are loopback-only; the token is written only to the token file (and,
in `managed` mode, the managed profile's `chrome.storage.local`); Gerald does
not try to bypass Chrome's default-profile remote-debugging protection or edit
`Secure Preferences`; the extension's `paused` kill switch is never cleared by
pairing; and a failed pairing returns an actionable reason instead of claiming
success.

### Protocol

```jsonc
// extension -> bridge (first frame, within 5s)
{"type":"hello","token":"<pairing token>","extensionVersion":"0.1.0",
 "browser":"chrome/edge","capabilities":["tabs","scripting","debugger"]}
// bridge -> extension
{"type":"hello_ok","sessionId":"...","bridgeVersion":1,"maxInflight":16}
// bridge -> extension command
{"id":"...","method":"navigate","tool":"browser_navigate",
 "params":{"url":"https://example.com"},"deadlineMs":25000}
// extension -> bridge
{"id":"...","ok":true,"result":{...}}
{"id":"...","ok":false,"error":{"code":"...","message":"...",
                               "sent":true,"may_have_run":true}}
```

### `sent` / `may_have_run`

Every browser error envelope carries two extra fields:

| `sent` | meaning | retry? |
| --- | --- | --- |
| `false` | the command never left this process | safe to retry |
| `true` | the extension received it and answered | no blind retry |
| `"unknown"` | the socket died or the deadline expired after dispatch | **never** blind retry |

`may_have_run` is `true` when a **state-changing** command (`navigate`, `click`,
`type_text`, `press_key`, `scroll`, `search`, `evaluate`, `open_tab`,
`close_tab`, `switch_tab`, …) ended in `sent: "unknown"` or was answered with
an error after dispatch. Callers must re-read page state instead of repeating
the call.

Other bridge properties:

* Binds **only** `127.0.0.1` (there is no host override); non-loopback peers are
  dropped, and peer addresses are checked.
* One active extension session at a time — a new valid `hello` replaces the old
  session and pending calls of the old session are answered honestly.
* In-flight commands are bounded (`maxInflight`, default 16); excess calls get
  `browser_busy`.
* A missing extension never crashes a tool: every `browser_*` tool returns
  `browser_not_connected` (or `browser_disabled`) instead of raising.
* Shutdown resolves every pending call as `browser_disconnected` with
  `sent: "unknown"` for dispatched commands.

### Browser tool rules

* **URL allowlist** — only `http`, `https` (with a host) and the literal
  `about:blank`. `javascript:`, `data:`, `file:`, `chrome:` and every other
  scheme are refused with `url_scheme_not_allowed`; URLs with embedded
  credentials are refused outright.
* **Bounded output** — page text/HTML/snapshot/search text is capped at
  `GERALD_BROWSER_MAX_TEXT` (20 000 chars default); tabs at 100; elements at
  100; every result is redacted before it reaches the model.
* **No screenshots as base64** — `browser_screenshot` decodes the PNG, writes it
  inside an allowed root and returns only the confined file path.
* **Eval is off by default** — `browser_evaluate_script` returns
  `browser_eval_disabled` unless `GERALD_BROWSER_ALLOW_EVAL=1`, and stays in the
  high-risk tier so every call still needs approval.
* **No secrets** — cookie/localStorage/credential APIs are not exposed in v1;
  result keys such as `token`, `cookie`, `authorization`, `password` are dropped
  even if the extension sends them.
* **Typed text is not echoed** — `browser_type_text` results only report a
  character count, and the audit log masks the `text` argument.

### Realtime page observation — `browser_observe`

`browser_observe` is the read-only "what is on the page right now" tool. The
extension keeps a per-tab live snapshot (elements marked with **stable per-tab
refs** `e<k>@<epoch>`) and the daemon pulls it — nothing is pushed to the model
until it asks.

```text
browser_observe(scope="tab"|"all", tab_id?, since_epoch?, wait_ms?, refresh?)
```

* `scope="tab"` (default) observes one tab (`tab_id`, else the active Gerald
  tab); `scope="all"` returns `{tabs: [...]}` for every Gerald-owned tab, so a
  separate tab-list-context tool is not needed.
* `since_epoch` is the cursor from a previous call. Same epoch → only a diff
  (`changed: false` is a **normal** answer, never an error). A page change bumps
  the epoch and invalidates the old refs.
* `wait_ms` long-polls for a page change; it is clamped to **3000 ms** and the
  per-call bridge budget grows by that amount.
* `refresh` (default `true`) forces a synchronous in-page rescan instead of the
  debounced cache.
* Output is bounded: at most **500** elements per tab (`truncated: true` when
  the extension sent more), names clipped to 300 chars, URLs scrubbed.
* **No secrets**: element records never carry `input.value` / `textarea.value`
  text. Password fields arrive as `sensitive: true` with only their label.
* Honest failures pass through unchanged: `observe_unavailable` (page cannot be
  injected — `chrome://`, the web store, …), `stale_ref` (the ref belongs to an
  older epoch), `not_agent_tab`.

**Refs, and the untrusted-vs-trusted trade-off.** `browser_click`,
`browser_type_text` and `browser_scroll` accept `ref` (the opaque `e<k>@<epoch>`
string from `browser_observe`) instead of a selector; it is forwarded verbatim
and a stale ref answers `stale_ref` with `sent: true, may_have_run: false`
(nothing was dispatched) — call `browser_observe` again rather than retrying
blindly. `browser_click`, `browser_type_text`, `browser_press_key` and
`browser_scroll` also take `trusted` (default **false**):

| `trusted` | path | cost |
| --- | --- | --- |
| `false` (default) | dispatched inside the page (DOM click / synthetic events) | no Chrome debugging banner, but the events are **untrusted** — a site that checks `event.isTrusted` may ignore them, and the envelope reports `possibly_ignored: true` |
| `true` | trusted CDP input through `chrome.debugger` | the input is real, but Chrome shows its debugging infobar while attached |

So the default keeps the browser quiet, and `possibly_ignored: true` is the
signal to retry once with `trusted: true`.

### Realtime desktop observation — `desktop_observe`

`desktop_observe` is the read-only "what is on the desktop right now" tool — the
Windows UI Automation analog of `browser_observe`, so the agent gets the
*changes* on screen without needing a screenshot (screenshots stay available).

```text
desktop_observe(scope="focused"|"window"|"desktop", hwnd?, since_epoch?, wait_ms?, max_elements?, refresh?)
```

* `scope="focused"` (default) rescans the **foreground window** only. The
  foreground hwnd is resolved before AND re-checked after the scan: a mid-request
  focus switch answers `foreground_changed: true` with the new `hwnd`, and
  elements are never mixed across windows.
* `scope="window"` takes `hwnd` (required — `invalid_args` otherwise; unknown
  hwnd → `window_not_found`).
* `scope="desktop"` returns the visible top-level window list (foreground first,
  then z-order) plus a **budgeted** element expansion (foreground window first up
  to 60% of the budget, the rest one at a time round-robin). Unexpanded windows
  report `element_count` with `truncated: true` and `elements: []`.
* `since_epoch` is the cursor from a previous response. A matching epoch (and a
  clean scope) returns `changed: false` with **no UIA walk**. Epochs are globally
  monotonic, so two scopes never share one; a no-op forced rescan still advances
  the epoch but answers `changed: false` via a digest compare.
* `wait_ms` long-polls for a change (clamped to **3000 ms**); it blocks the caller
  thread, never the observer's STA thread.
* `refresh` forces a synchronous rescan.
* `max_elements` defaults to 120 and is clamped to 500; `truncated` flags the cut.
* Output: `{ok, scope, changed, epoch, ts, hwnd, window, elements[{ref, role,
  name, rect (screen px), enabled, actions, parent?, focused}], element_count,
  truncated}` (plus `windows[]` for `scope="desktop"`, `init_ms` on the first
  call and `note` when a window exposes no controls).

**How it works.** A daemon STA thread owns the COM apartment, a Win32 message
pump (UIA events are delivered through it) and every UIA call — the tool handler
only enqueues work onto that thread. Each walk is a `CacheRequest`-batched
bounded BFS (depth ≤ 8, `max_visited` 4000) over interactive ControlTypes.
Subscriptions are the root's **Children** (popups/dialogs are top-level HWNDs),
the focused window's subtree, and `FocusChanged`; callbacks are strictly
UIA-free and only mark scopes dirty. Rescans are debounced (~250 ms trailing,
2 s ceiling, 0.5 s minimum gap).

**Refs.** Each element gets an opaque `w<n>` ref, keyed internally by
`(hwnd, RuntimeId)` (a signature fallback when RuntimeId is empty, e.g. Win32
menu items), minted once and **stable across rescans** — removing a neighbour
never renumbers the rest. A ref that misses two consecutive rescans is dropped,
so `stale_ref` means *the element is gone*, not "the snapshot is old".

**Ref clicking.** `input_mouse_click(ref="w12", hwnd?, prefer="invoke"|"mouse",
force=false)` resolves the ref from the live cache, fetches the element's live
rect, and prefers the element's own UIA `Invoke` pattern (`via: "invoke"` — no
cursor movement, no focus steal, immune to a window moving between resolution
and execution). Without Invoke (or with `prefer: "mouse"`) it clicks the live
centre after a `WindowFromPoint` guard: if another window now covers the point
the click is refused with `target_moved` instead of misfiring. Disabled elements
need `force: true` (`element_disabled`). Without `ref`, the tool is the original
real-mouse click, unchanged.

**Honest limits / failure reasons.** `dependency_missing` (`uiautomation` absent
or non-Windows), `access_denied` (elevated target — UIPI blocks both UIA and
synthetic input; run Gerald elevated or use `screen_screenshot`),
`desktop_unavailable` (locked session / secure desktop), `window_not_found`,
`observe_unavailable`, `observe_timeout` (target app hung). An app with no UIA
provider is **not** an error: the answer is `ok: true, empty: true, note: …`
(use `screen_screenshot`). Chromium/Electron windows may return an empty tree on
the first scan and populate on a retry (or with
`--force-renderer-accessibility`). Non-UIA surfaces stay invisible until an OCR
wave. `ui_snapshot` is deprecated in place in favour of this tool.

### Wave C — `browser_wait_state`, `desktop_wait_state`, `screen_marks`, `toolforge_record`, `toolforge_replay`

Wave C adds five tools (catalog 85 → 90) in one contiguous block of
`gerald_tools/__init__.py`; `browser_wait_for` stays registered and untouched.
Policy groups live in `policy.TOOL_POLICY_GROUPS` and are mirrored in
`lib/agent/tool_policy.dart`; `tools/tests/test_catalog_count.py` is the drift
guard (≤ 90 names, every wave-C name in exactly ONE group).

**State waits — `browser_wait_state`, `desktop_wait_state`** (read-only)

```text
browser_wait_state(predicate, timeout_ms=5000, poll_ms=250, include_observe=false, tab_id?)
desktop_wait_state(predicate, timeout_ms=5000, poll_ms=250, include_observe=false, hwnd?)
```

`predicate` is an object with **exactly one** key (or `all_of` with 2–4 atoms,
depth 1 — atoms only, no nesting):

| Atom | Domain | Shape |
| --- | --- | --- |
| `url_matches` | browser | glob string, `*` within a segment, `**` across |
| `window_title_matches` | desktop | same glob rules |
| `element_present` / `element_absent` | both | selector `{role?, name?, tag?, ref?, id?, automation_id?, text?}` (or a bare name string) |
| `text_present` | both | `{text, regex:false, scope:"visible"\|"page"}` |
| `element_enabled` | both | `{ref, expect:true}` or `{role?, name?, expect}` — the selector matches, then `enabled == expect` |

The waits are a **daemon-side poll loop**, not one long bridge call: each
iteration asks the same observe path `browser_observe` / `desktop_observe` uses
with a per-call budget of `min(3000, remaining)` ms and sleeps `poll_ms` between
polls. `timeout_ms` is 100–18000 (above the cap it is clamped and
`clamped:true`); `poll_ms` is 100–2000.

Envelope: `ok, matched, already, elapsed_ms, polls, matched_at, observed,
ref_refreshed, ref_new, epoch, clamped, domain, predicate, reason` (+ `error` on
failure). A wait that never matched is `ok:true, matched:false,
reason:"wait_timeout"` — a timeout is **not** an error. Predicate refs are pinned
to descriptors at entry: a vanished ref answers `ok:false, reason:"stale_ref"`
and a ref that moves reports `ref_refreshed:true, ref_new:"…"`.

Honest failures: `invalid_predicate` (schema error, `error.key` names the
offending key), `unsupported_predicate` (wrong-domain atom),
`stale_ref`, `bridge_unavailable` (browser), `hwnd_not_found` (desktop).

**Set-of-Marks — `screen_marks`** (same group/tier as `screen_screenshot`)

```text
screen_marks(domain="desktop"|"browser", hwnd?, region=[x,y,w,h]?, max_marks=40, include_table=true)
```

Captures a screenshot, numbers the actionable elements on it and returns the
annotated **downscaled** PNG as a real `ImageContent` block plus a JSON
manifest (`count`, `marks_id`, `marks[{mark, ref, rect, rect_space, source,
role, name}]`, `image`, `region`). `region` applies to the desktop capture only;
`max_marks` is clamped to 1–60. Rects are in the model-visible (downscaled)
pixel space and tagged with the `rect_space` they came from. The PNG is kept
under `<allowed_root>/gerald/marks/` (last 5 retained). Reasons:
`invalid_argument`, `dependency_missing` (Pillow), `screenshot_failed`,
`observe_unavailable` — and a domain with no elements still returns an image
with `count: 0` and the reason in `note` (no silent partial answers).

**Marks-aware clicks and OCR observe params.** `browser_click` and
`input_mouse_click` accept `marks_id` + `mark` instead of a coordinate: the
number refers to the marks manifest returned by `screen_marks`.
`desktop_observe` takes `ocr="auto"|"force"|"off"` to fold OCR-derived elements
(`o<n>` refs, `source:"ocr"`) into the observation when UIA alone is empty.

**Macro record/replay — `toolforge_record`, `toolforge_replay`**

```text
toolforge_record(action="status"|"start"|"stop", name?, save=false, max_steps?)
toolforge_replay(name, vars?, dry_run=false, timeout_ms?)
```

`toolforge_record` is **approval-gated** and shares `toolforge_create`'s
approval group constant (`policy.TOOLFORGE_APPROVAL_GROUP`, never a copied
literal — the drift guard asserts the alias). `action="start"` arms a
ContextVar-scoped recorder at the single dispatch chokepoint
(`_wrap` → `macros.record_step(tool=…, args=…, result_meta=…)`, zero overhead
when no recorder is active), `"status"` reports it, `"stop"` compiles the
recording and, with `save=true` + a `name`, writes
`tools/gerald_tools/dynamic/macros/<name>.macro.json`. Recorded refs become
symbolic selectors (`role`/`name`/`tag`) and secret-looking arguments become
`{{var:<i>.<arg>}}` placeholders, so no plaintext secret reaches the artifact.
Reasons: `invalid_argument`, `already_recording`, `name_taken`,
`not_recording`, `record_limit`, `macro_empty`, `macro_invalid`, `macro_stale`,
`invalid_name`, `write_failed`.

`toolforge_replay` is allow-by-default (default policy group): the envelope's
`approval_required` comes from the **macro's own** `requires_approval` flag,
which a recording inherits when any of its steps is in
`macros.APPROVAL_GATED_TOOLS`. Verify-don't-trust: a recorded ref is never
reused, only its symbolic selector is resolved to a *fresh* ref at replay time
(0 matches → `selector_not_found`, >1 → `selector_ambiguous`), `vars` fills the
redacted placeholders without being persisted, `dry_run=true` returns the plan
with no side effects, and every step must carry a `verify`/`post_check`.
Reasons: `macro_missing`, `macro_invalid`, `approval_required`,
`precondition_failed`, `missing_redacted_arg`, `selector_not_found`,
`selector_ambiguous`, `step_error`, `verify_failed`, `post_check_regressed`,
`wait_timeout`.

## Daily memory / context folder

The `memory_*` tools keep a human-readable record of what Gerald did, in a
single policy-confined folder (default `Documents/Gerald Context`, override
`GERALD_CONTEXT_DIR`)::

```text
Gerald Context/
  CURRENT.md                # bounded digest loaded into a later voice prompt
  2026-05-15.md             # append-only daily log for that date
  2026-05-16.md             # a new file starts automatically next day
  summaries/2026-05-15.md   # refined daily summary (on demand)
```

* `memory_status` — folder, today's file, writable state, recent daily files.
* `memory_append_entry` — append one timestamped, redacted entry
  (`kind`, `text`, optional `tags`, optional `date`).
* `memory_read_recent` — bounded read of `CURRENT.md` plus daily tails.
* `memory_write_daily_summary` — write/refresh `summaries/YYYY-MM-DD.md`.
* `memory_update_current` — atomically replace/append the bounded `CURRENT.md`
  digest.

Safety: entries are redacted (`redact_text` plus `data:`/base64/hex blob
stripping), a single entry is capped at 4 000 chars, a daily file stops growing
past 512 KiB (`daily_file_full`), reads never return more than 4 000 chars, and
an unwritable folder degrades to a structured `os_error` envelope instead of
crashing. No secrets, raw tool outputs or screenshot payloads belong in memory.

## Devin bridge

The `devin_*` tools expose a bounded, read-only view of the Devin side of the
workflow plus one approval-gated message path. Devin state lives outside the
Gerald allowed roots, so these tools never go through `resolve_path`: they read
exactly three documented locations (each overridable) and nothing else.

| Source | Default | Override |
| --- | --- | --- |
| Devin CLI session DB (SQLite) | `%APPDATA%/devin/cli/sessions.db` | `GERALD_DEVIN_DB_PATH` |
| Governor mailbox folder | `C:/Users/Zrald/mycall/extensiondevin/runtime/mailbox` | `GERALD_DEVIN_MAILBOX_DIR` |
| Task-loop file | `C:/Users/Zrald/Gerald-ai/.devin/task-loop.json` | `GERALD_TASK_LOOP_PATH` |

Read-only tools (no approval):

* `devin_status` — where the DB / mailbox / task-loop are, whether each is
  readable, visible vs hidden session counts, mailbox file count, current task
  phase and pending/done counts, plus the active limits. `ok: true` with
  `available: false` is a normal answer.
* `devin_list_sessions(workdir=None, limit=20)` — newest-first session
  summaries (`id`, `title`, `working_directory`, `model`, `agent_mode`,
  `created_at`, `last_activity_at`). Hidden sessions (`hidden != 0`) are
  excluded; `workdir` keeps that folder and its subfolders; `limit` is clamped
  to 1–50 and the response reports `count`, `scanned` and `truncated`.
* `devin_read_session(session_id, tail=12)` — bounded, redacted transcript
  tail from `message_nodes.chat_message` (`role`, `created_at`, `text`,
  bounded `tool_names`). `tail` is clamped to 1–50, each message is capped at
  2 000 chars and the whole tail at 16 000. Unknown session →
  `session_not_found`; missing columns/tables → `devin_schema_mismatch`.
* `devin_task_progress(limit=20)` — `goal`, `checkpoint` (`task`, `phase`,
  `progress`, `nextActions`, `artifacts`) and bounded `pending` (head of the
  queue) / `done` (most recent) slices with totals and truncation flags.
* `devin_mailbox_status(workdir=None, session_id=None)` — resolves the mailbox
  markdown file and reports whether it exists plus a bounded summary of the
  newest `## Governor message` entry (`handled` / `worker_replies_after` show
  whether a `## Worker reply` followed it).

Approval-gated write:

* `devin_send_message(text, workdir=None, session_id=None)` — appends exactly
  one entry to the resolved mailbox file:

  ```text
  ---
  ## Governor message — <ISO-8601 local time>

  <text>
  ```

  It refuses (with an `ok: false` envelope) empty text, text over 2 000
  characters (`message_too_long`), secret-looking text (`secret_in_message`),
  text containing a `## Governor message` / `## Worker reply` heading
  (`mailbox_injection`), a missing mailbox folder (`mailbox_dir_missing`), an
  ambiguous target (`ambiguous_mailbox`), a `..` traversal segment
  (`path_traversal`) and a mailbox file already over 512 KiB
  (`mailbox_file_full`). The message body is never echoed in the result or the
  audit record — only its length and the resolved path.

Mailbox resolution: a `workdir` (or a `session_id`'s recorded working
directory) becomes a slug by lowercasing the path and replacing **every
non-alphanumeric character** with `-`, so `C:\Users\Zrald\mycall` →
`c--users-zrald-mycall.md`. An existing mailbox file is always preferred over
creating a new one (including a dash-collapsed spelling match); two matching
files are reported as `ambiguous_mailbox` instead of guessing. With neither
`workdir` nor `session_id`, only a mailbox matching Gerald's own working
directory is used, and only when that resolves unambiguously.

Safety of the Devin DB: it is opened exclusively through the read-only URI
`file:<path>?mode=ro` with `PRAGMA query_only=ON`, so a write attempt fails at
the SQLite level. Only the `sessions` and `message_nodes` tables are read —
`prompt_history`, `metadata`, `tool_call_state`, `subagent_heads`, logs, keys
and every other file under `%APPDATA%/devin` are never touched. Every string
that leaves these tools is escape-stripped (ANSI CSI/OSC and control
characters) and redacted (`sk-*`, `ghp_*`, AWS `AKIA*`, bearer tokens,
`password=`/`token=`/`api_key=` assignments, long hex/base64 blobs).

### Session bridge (`devin_sessions`, `devin_send_to_session`, `devin_spawn_session`)

These three tools (`gerald_tools/devin_bridge.py`) talk to the Devin **session
registry and CLI**, not the mailbox. They read the same on-disk registry the
`devin-governor` MCP server reads, so the states agree with it exactly.

| Source | Default | Override |
| --- | --- | --- |
| Session registry (SQLite) | `%APPDATA%/devin/cli/sessions.db` | `GERALD_DEVIN_DB_PATH` |
| Liveness locks | `%APPDATA%/devin/cli/session_locks/<id>.lock` | same root as the DB |
| `devin` CLI binary | `%LOCALAPPDATA%/Programs/Devin/resources/app/extensions/windsurf/devin/bin/devin.exe` | `GERALD_DEVIN_EXE` |
| Default workdir | `C:/Users/Zrald/Gerald-ai/gerald_overlay` | `GERALD_DEVIN_PROJECT_DIR` |

State mapping (`source: "registry_db+session_locks"`): a `<id>.lock` file whose
text is a **live** PID is `live`; a lock file that is unreadable or names a dead
PID is `stale`; no lock file at all is `idle`.

* `devin_sessions(workdir=None, limit=20)` — **read-only**. Every visible
  session (hidden ones excluded) newest-first: `id`, `title`, `workdir`,
  `state`, `pid`, `model`, `agent_mode`, `created_at`, `last_activity`.
  `workdir` filters to that folder and its subfolders; `limit` is clamped to
  1–50. The response reports `count`, `total`, `truncated` and per-state
  `counts`.
* `devin_send_to_session(message, session_id=None, workdir=None,
  timeout_s=None)` — **guarded write, audited, no approval card.** Delivers the
  message into the session's chatbox by resuming it headlessly:

  ```text
  devin -r <session-id> -p <message> --permission-mode accept-edits \
        --respect-workspace-trust false
  ```

  `message` is passed as **one argv element** — never a shell string, so
  quotes, `&&`, `$(…)` and backticks are inert. `session_id` defaults to the
  most recent session in the Gerald project workdir; `workdir` filters the
  selection. The send is bounded by a 60 s timeout (clamped 5–300 s,
  `GERALD_DEVIN_SEND_TIMEOUT_S`). Returns `sent`, `session_id`, `state`,
  `concurrent_writer_risk`, `message_chars`, `permission_mode` and a redacted
  `stderr_tail` / `stdout_tail`. The message body is never echoed back and
  never written to the audit log (`_TOOL_SENSITIVE_ARGUMENTS` masks it).
  Refusals: empty message (`invalid_argument`), over 2 000 chars
  (`message_too_long`), secret-looking text (`secret_in_message`). Failures:
  `devin_timeout`, `devin_missing`, `devin_send_failed` (with `returncode`),
  `session_not_found`, `os_error`.
* `devin_spawn_session(prompt, workdir=None)` — **guarded write, audited, no
  approval card.** Starts a NEW headless session:

  ```text
  devin -p <prompt> --permission-mode accept-edits \
        --respect-workspace-trust false
  ```

  It is **detached and fire-and-forget**: `CREATE_NO_WINDOW |
  DETACHED_PROCESS` on Windows, its own session on POSIX, stdin/stdout/stderr
  at `DEVNULL`, and it returns as soon as the process exists (`spawned: true`
  + `pid`). It never waits for the session to finish — poll `devin_sessions`
  for the new session's state. Early launch failures are honest:
  `devin_missing`, `os_error`, `path_not_found` (workdir missing).

**Concurrency caveat (documented in the tool description too).** Resuming a
`live` session opens a **second writer** on a transcript that an open Devin
window is also writing — the `devin-governor` skill warns about this. Direct
send is the default because the user asked for chatbox delivery; every result
reports `concurrent_writer_risk: true` for a `live` target, and the mailbox
path (`devin_send_message`) stays available when the user prefers it.

Deferred (deliberately not exposed): `devin_send`, `devin_spawn`,
`devin_job_status` — those are the governor MCP server's own tool names;
Gerald's daemon exposes the `devin_*` names above instead.

## Safety model

* **Path confinement** — every path must be absolute, is canonicalised with
  `os.path.realpath` (so symlinks and Windows junctions that escape an allowed
  root are rejected), and is compared case-insensitively against the allowed
  roots. Anything else fails closed with `path_not_allowed`.
* **Protected paths** — `.git`, `.ssh`, `Windows`, `System32`, `Program Files`,
  `ProgramData`, `$RECYCLE.BIN`, credential/browser-profile directories and
  credential files (`id_rsa`, `credentials.json`, …) are rejected with
  `path_protected`. An allowed root itself cannot be deleted.
* **No accidental overwrite** — `fs_write_file`, `fs_move_path` and
  `fs_copy_path` refuse an existing destination unless `overwrite=true`;
  `fs_edit_file` refuses missing or ambiguous matches unless `replace_all=true`.
* **Bounded output** — reads capped at 256 KiB, writes 2 MiB, listing 500
  entries, search 200 results, shell stdout/stderr 64 KiB, shell timeout 120 s.
* **Shell guard** — commands run with `shell=False` (verbatim argv is
  preferred; a command string is passed to `cmd.exe /d /s /c`), with a filtered
  allowlisted environment, a timeout that kills the whole process tree, and a
  deny-list of destructive/system commands (`format`, `diskpart`, `bcdedit`,
  `shutdown`, `reg delete`, `rm -rf`, `del /s`, `takeown`, `icacls`,
  `vssadmin`, encoded PowerShell, …).
* **Audit** — every tool call appends a JSONL record (timestamp, tool name,
  redacted arguments, success flag, error code/message, duration) to
  `%LOCALAPPDATA%/Gerald/audit/tools_audit.jsonl`
  (`GERALD_AUDIT_LOG`), and every auto-pair attempt appends bounded,
  token-safe stage records to
  `%LOCALAPPDATA%/Gerald/audit/browser_autopair.jsonl`
  (`GERALD_BROWSER_PAIR_LOG`). Both are disabled by `GERALD_AUDIT_DISABLE=1`,
  and write failures never break a tool call or a pairing attempt. Read them
  with `Get-Content <file> -Tail 20` / `Select-String`; the auto-pair stages
  are `attempt_start`, `bridge_state`, `cooldown`, `executable`,
  `ports_scanned`, `launch`, `cdp_ready`, `extension_load`, `seed`, `session`
  and `outcome` (see `README.md`).
* **Optional dependencies** — `pywinauto` (for the deprecated `ui_snapshot`)
  and `mss` are optional; when missing they return `dependency_missing` instead
  of crashing. `uiautomation` (Windows only, for `desktop_observe`) degrades the
  same way.
  Desktop tools return `unsupported_platform` off Windows. `websockets` is
  required only for the browser bridge; without it browser tools fail with
  `dependency_missing` and every other tool keeps working.
* **Browser confinement** — browser tools only reach pages the extension opens
  in Gerald-owned tabs, only over allowlisted URL schemes, and all output is
  bounded, redacted and never carries the pairing token.

## Tests

```text
python -m unittest discover -s tools/tests
```

The suite covers policy confinement (symlink/junction escape, protected paths,
case-insensitive checks), all filesystem operations, search, shell guards,
audit redaction and desktop dependency degradation.

Browser/memory tests (`tests/test_browser_bridge.py`, `tests/test_browser_tools.py`,
`tests/test_browser_pairing.py`, `tests/test_memory_tools.py`) cover,
deterministically:

* loopback-only binding on an ephemeral port, `hello` token authentication
  (wrong token rejected, right token accepted, token never echoed),
* request correlation, per-call deadlines, `sent` / `may_have_run` states for
  disconnect, timeout and shutdown,
* the single-active-session rule and bounded in-flight commands,
* bridge-down and `GERALD_BROWSER_DISABLE` envelopes,
* auto-pair (`ensure_paired`) with fake CDP/launcher seams: `already_connected`
  short-circuit, `force_refresh` uninstall+load, the managed-profile-only
  launch arguments, the token never appearing in the result, concurrent calls
  serialized to one launch, the failure reasons and the bounded timeout,
* the one-time setup helper (`browser_setup` and the automatic open on
  `current_browser_not_paired`): extensions page + token file opened, extension
  folder path copied (never the token), token-free setup guide, the
  `GERALD_BROWSER_SETUP_ASSIST=0` opt-out and `current_browser_not_paired`
  still being reported when the helper cannot open,
* auto-pair diagnostics: the JSONL stage log written without the token in it,
  a log write failure not breaking pairing, `pair_log_path` in the result,
  cooldown bypass when a managed browser appears, no second launch while a
  managed browser is starting, and bounded port scanning / ownership timeouts,
* the single retry of a `browser_not_connected` / `sent:false` command after
  auto-pair, and no retry for `sent:"unknown"` / `may_have_run`,
* the URL allowlist and eval gating,
* bounded page text / tab output and screenshot path confinement,
* the memory layout, date rollover, append-only entries, redaction of secrets
  and base64 blobs, bounded reads and write-failure envelopes.

The Devin bridge suite (`tests/test_devin_bridge.py`) runs entirely against
temp fixtures — a fixture SQLite DB with the verified Devin schema, a temp
task-loop file and a temp mailbox folder, all reached through the env
overrides — and covers read-only enforcement (`mode=ro` + `query_only`),
schema introspection and mismatch, hidden-session filtering and ordering,
limit/tail validation and clamping transcript redaction, task-loop bounding,
slug resolution and ambiguity, the appended `## Governor message` format, and
every refusal (`devin_db_missing`, `session_not_found`, `task_loop_not_found`,
`task_loop_invalid`, `mailbox_dir_missing`, `ambiguous_mailbox`,
`mailbox_target_required`, `message_too_long`, `mailbox_injection`,
`secret_in_message`, `mailbox_file_full`, `path_traversal`) plus the guarantee
that the message body never lands in the audit log.

The session-bridge suite (`tests/test_devin_bridge_cli.py`) mocks every
subprocess call and runs against a temp SQLite registry plus a temp
`session_locks` folder: the live/idle/stale state mapping, newest-first
ordering and workdir filtering, argv safety (a message full of shell
metacharacters arrives as ONE argv element unchanged), the 60 s timeout path
(`devin_timeout`, no hang), non-zero exit (`devin_send_failed` + `stderr_tail`),
a missing binary (`devin_missing`), message caps/refusals, detached spawn
confirmation, and no secret or message body ever appearing in a result payload.

The `websockets` package is required for the bridge tests; when it is missing
those tests skip instead of failing.

The raw MCP stdio smoke test (`initialize` → `notifications/initialized` →
`tools/list` → `tools/call` `fs_write_file`/`fs_read_file` against a scratch
allowed root) is skipped by default; enable it with:

```text
set GERALD_RUN_MCP_SMOKE=1 && python -m unittest discover -s tools/tests
python tools/tests/test_mcp_stdio_smoke.py
```
