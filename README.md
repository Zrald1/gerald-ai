# Gerald — Voice-Native Autonomous Desktop Agent

> Say **"Hey Gerald"** and hand off real work. Gerald is a production-grade
> autonomous agent living on a Windows desktop: a custom-trained on-device
> wake word, streaming speech-to-text, LLM reasoning over **90+ risk-classified
> tools** (windows, browser, files, vision, input automation), spoken answers
> through a TTS-synced interface — and a multi-agent orchestration pipeline
> that wrote most of this codebase itself.

**754 automated tests. Zero-prompt wake-to-action in seconds. Portable:
one folder, no Python install required.**

## Why this is not a prompt wrapper

| Layer | What it actually is |
| --- | --- |
| Wake word | Custom sherpa-onnx/ONNX Runtime keyword spotter, models trained on synthetic speech, running 100% on-device — with suppression windows so the agent's own TTS never re-triggers it, a capture-volume self-healing guard (native WASAPI) for when other apps reset the mic gain, and sensitivity floors calibrated against measured media-bleed score bands |
| Voice loop | Streaming STT (AssemblyAI) intentionally kept open through the agent's own speech, enabling spoken barge-in ("silence" cancels mid-sentence) with echo isolation; TTS playback position streamed back into the UI driving speech-synced auto-scroll |
| Providers | Provider-neutral LLM boundary: **Meta, OpenAI, Anthropic (native Messages API with correct tool_use/tool_result alternation), or any custom OpenAI-compatible endpoint** — per-provider secure keys, custom base URL + model, all configurable in the settings panel |
| Tools | 90+ tools behind a Python MCP daemon, each risk-classified (read-only / guarded write / approval card); failures are reported honestly instead of hallucinated |
| Browser | Control of the user's **real** browser through a custom MV3 extension + loopback WebSocket bridge — engineered around Chrome's security boundaries, never around them |
| Orchestration | Multi-agent pipeline (research digest → planning lanes → implementation lanes with disjoint scopes → verification), a file-based governor/worker mailbox bridging to a cloud coding assistant, and a checkpointed never-stop task loop |
| Desktop integration | Win32-native window control (foreground-lock attach, monitor-aware geometry), per-pixel click-through transparent overlay (analytic hit-mask → native `WM_NCHITTEST`), Flutter GPU 3D companion with supersampled anti-aliasing |

## Architecture at a glance

```
 "Hey Gerald"      ┌──────────────────────────────────────────────┐
  (on-device       │  Flutter overlay (Windows, transparent,       │
   wake word)      │   per-pixel click-through, 3D companion)      │
       │           │                                              │
       ▼           │  Voice controller ── generation-stamped turns │
  streaming STT ──▶│  Provider router ── Meta/OpenAI/Anthropic/    │
       │           │    custom OpenAI-compatible                  │
       ▼           │  Agent tool loop ── risk policy + approvals   │
  LLM + tools ◀───▶│       │                                      │
       │           └───────┼──────────────────────────────────────┘
       ▼                   ▼ stdio/MCP
  spoken answer     Python daemon: 90+ tools, browser bridge,
  (TTS-synced UI)   desktop automation, audit log
                    + multi-agent orchestration lanes (the pipeline
                      that built most of this repo)
```

## Fault tolerance, proven in anger

Bounded awaits everywhere; watchdogs on wake re-arm; generation-stamped turn
isolation so superseded work cannot corrupt state; rate-limited microphone
self-healing; fail-closed permission semantics; structured `dependency_missing`
errors instead of crashes. The commit history and `AGENTS.md` document real
post-mortems (wake-word score bands, inverted sensitivity semantics, Windows
foreground-lock, Chrome MV3 constraints) with the evidence behind each fix.

---

## Full documentation (builder's manual)

Gerald is a Windows desktop companion: a transparent, always-on-top Flutter
overlay that shows a small animated 3D model and talks to you by voice. It is
not a chat window — it paints only the models, with two temporary surfaces
that appear when they are relevant:

* the **voice status bubble** (while listening / thinking / speaking / on error),
* the **tool approval card** (only when a high-risk tool call needs your
  explicit "yes"), and
* the **hidden settings panel** (`Ctrl+1`).

Under the hood Gerald is provider-neutral. A Python **MCP tool daemon**
(`tools/gerald_mcp_server.py`) is launched over stdio and exposes the local
tool surface; the Dart side applies Gerald's own risk policy and approval gate
before any tool runs. A Meta model provider adapter is simply the first
provider plugged into that boundary.

## What Gerald can do

* Local computer tools (files, guarded shell/processes, clipboard, screen,
  windows, input automation, UI snapshot) — see `tools/README.md`.
* **Drive your own browser** through the bundled MV3 extension and a loopback
  WebSocket bridge owned by the Python daemon (`browser_*` tools). The default
  target is the browser you already use: once you install the extension once
  by hand, all `browser_*` tools run in your current/default browser. A
  Gerald-managed profile is only an explicit fallback
  (`GERALD_BROWSER_TARGET=managed`).
* **Search the web in the browser** (`browser_search` opens a real search
  results page in a Gerald tab — there is no hidden provider web-search API).
  By default it uses the browser's own configured search provider.
* **Daily context memory** in `Documents/Gerald Context/` — what you asked,
  what Gerald answered, which tools ran.

## Prerequisites

* Windows 10/11, Flutter (desktop enabled) and the Visual Studio C++ toolchain
  to build from source.
* Python 3.11+ with the daemon dependencies:

  ```powershell
  python -m pip install -r tools/requirements.txt
  ```

  `GERALD_PYTHON` (or a virtualenv at `tools/.venv`) selects a specific
  interpreter.
* An AssemblyAI API key (speech-to-text + text-to-speech) and a Meta Model API
  key, both entered in the overlay settings panel (`Ctrl+1`) and stored only
  in the platform secure storage.

## Run / build

```powershell
flutter run -d windows
flutter build windows --release
```

Release bundles live in `build/windows/x64/runner/Release/` and ship two data
folders beside `gerald_overlay.exe`:

| Folder | Contents |
| --- | --- |
| `data/tools/` | the Python MCP daemon (browser bridge + `memory_*` tools included) |
| `data/browser_extension/` | the unpacked Chrome/Edge extension (load this once) |

No pairing token is ever packaged — the daemon generates it locally on first
run (see below).

## Browser control: your current browser (default)

Gerald drives a browser through its own MV3 extension and a loopback bridge
inside Gerald's own Python daemon. Nothing is sent to a cloud relay.

**Default target: `GERALD_BROWSER_TARGET=current`.** Gerald connects to the
Gerald extension installed in the browser you already use, so the `browser_*`
tools work in your normal windows, your normal login and your normal tabs. It
does **not** launch a separate browser profile by default, and it never
attaches to or seeds your normal browser profile over CDP.

**One-time manual extension install is required.** Chrome/Edge do not allow an
extension to be installed silently into a normal profile, so the user loads
`browser_extension/` once via *Load unpacked* and pastes the local pairing
token once (see **Manual pairing** below). After that, every `browser_*` tool
uses that already-paired extension:

1. **Bridge** — the daemon starts (or reuses) its loopback bridge on
   `127.0.0.1:43839` (`GERALD_BROWSER_PORT`) and creates the pairing token file
   at `%LOCALAPPDATA%\Gerald\browser_bridge\token.txt`
   (`GERALD_BROWSER_TOKEN_FILE`). It binds `127.0.0.1` only — non-local
   connections are refused.
2. **Wait for the extension** — the first browser tool call
   (`browser_status`, `browser_pair`, `browser_open_tab`, `browser_search`, …)
   waits briefly for an installed, paired Gerald extension to connect. If
   nothing connects, it reports `current_browser_not_paired` with a one-time
   guided-setup hint instead of launching a browser, and (once per cooldown)
   opens the **Browser Setup helper**: it opens `chrome://extensions`, copies
   the `browser_extension` folder path to the clipboard, opens the token file
   and writes a token-free setup guide. Suppress the auto-open with
   `GERALD_BROWSER_SETUP_ASSIST=0`; `browser_setup` opens it on demand. The
   helper never copies, shows or asks for the token itself — Chrome forbids
   silent extension installation, so the user only has to Load unpacked and
   Save & connect once.
3. **Use the current browser** — once connected, commands run in the user's
   normal browser and tabs.

Why Gerald does not use CDP against your normal browser: since **Chrome 136**,
`--remote-debugging-port` / `--remote-debugging-pipe` are **ignored for the
default Chrome data directory**, so a managed profile with its own
`--user-data-dir` is the only place a CDP-driven unpacked extension can be
loaded. Gerald does not try to work around that protection.

**Fallback: `GERALD_BROWSER_TARGET=managed`.** Setting that explicitly keeps
the previous behaviour: Gerald launches a **dedicated** Chrome profile (Edge
fallback) under `%LOCALAPPDATA%\Gerald\browser-profile`
(`GERALD_BROWSER_PROFILE_DIR`) with a loopback-only DevTools endpoint
(`--remote-debugging-port`, default `9222`) plus
`--enable-unsafe-extension-debugging` (which Chrome 137+ needs before it will
accept a runtime-loaded unpacked extension), loads the extension with
`Extensions.loadUnpacked`, seeds
`chrome.storage.local.geraldSettings` (`token`, `port`, `autoConnect: true`) in
its service worker, and waits for it to connect. The token is never written
into the extension source or bundle.

Auto-pair is bounded (`GERALD_BROWSER_AUTO_PAIR_TIMEOUT_S`, default 30 s,
clamped 5–30 s) and idempotent, so parallel tool calls never spawn a second
browser. In `managed` mode a slow first launch is picked up rather than hidden:
the short failure cooldown is bypassed as soon as a managed-profile browser
process appears, and while one is starting Gerald waits for its DevTools
endpoint instead of launching a second browser. A browser command that fails
with `browser_not_connected` and `sent: false` is retried **once** after
auto-pair; a command that may already have run (`sent: "unknown"` /
`may_have_run`) is never replayed.

`browser_pair` runs the same pairing on demand. `browser_status` runs it
implicitly when the bridge is not connected and reports an `auto_pair` object
(`outcome`, `reason`, `hint`, `pair_log_path`, `setup_opened`,
`setup_guide_path`, `setup_error`, …) instead of dead-ending the conversation.
`browser_setup` runs the same one-time setup helper on demand (no approval card
— it only opens the extensions page, the token file and a token-free setup
guide and copies the extension folder path, never the token). If pairing
fails, the tool says so honestly — in `current` mode
normally with `current_browser_not_paired`, and in `managed` mode with
`browser_not_found`, `unsupported_chrome`, `cdp_port_in_use`,
`extension_not_found`, `load_failed`, `extension_worker_not_found`,
`connect_timeout`, … — it never claims success.

### Auto-pair settings

| Variable | Default | Meaning |
| --- | --- | --- |
| `GERALD_BROWSER_TARGET` | `current` | `current` = the browser you already use; `managed` = explicit fallback that launches a Gerald-owned profile |
| `GERALD_BROWSER_AUTO_PAIR` | on | `0`/`false`/`no`/`off` disables auto-pair; manual pairing still works |
| `GERALD_BROWSER_PROFILE_DIR` | `%LOCALAPPDATA%\Gerald\browser-profile` | dedicated managed browser profile (`managed` mode only) |
| `GERALD_BROWSER_CDP_PORT` | `9222` | loopback DevTools port for the managed browser (`managed` mode only) |
| `GERALD_BROWSER_EXTENSION_DIR` | source / packaged `browser_extension` | extension folder handed to `Extensions.loadUnpacked` (`managed` mode only) |
| `GERALD_BROWSER_EXECUTABLE` | auto-detected | Chrome first, Edge fallback (`managed` mode only) |
| `GERALD_BROWSER_AUTO_PAIR_TIMEOUT_S` | `30` | wait budget for the pairing attempt (5–30) |
| `GERALD_BROWSER_SETUP_ASSIST` | on | auto-open the one-time Browser Setup helper once per cooldown when `current_browser_not_paired`; `0`/`false`/`no`/`off` suppresses the auto-open (`browser_setup` still works on demand) |
| `GERALD_BROWSER_PAIR_LOG` | `%LOCALAPPDATA%\Gerald\audit\browser_autopair.jsonl` | token-safe auto-pair diagnostic log (disabled by `GERALD_AUDIT_DISABLE=1`) |

### Security boundaries

* **No CDP against your normal browser.** In the default `current` mode Gerald
  never launches a browser, never starts a DevTools endpoint, and never
  attaches to or writes into your normal Chrome/Edge profile. The extension
  you install there connects to the loopback bridge itself. CDP automation is
  only used for Gerald's own profile in `GERALD_BROWSER_TARGET=managed`
  (`%LOCALAPPDATA%\Gerald\browser-profile`), and Gerald does not try to bypass
  Chrome's default-profile remote-debugging protection.
* **Loopback only.** The bridge listens on `127.0.0.1:43839`, the DevTools
  endpoint is loopback-only, and the extension connects to `127.0.0.1` only.
  Nothing is reachable from the network.
* **The token never lands in files or output.** It is written to the token file
  (and, in `managed` mode, to the managed profile's `chrome.storage.local`)
  only — never into the extension source/bundle, and never into a tool result,
  the audit log, memory files, or any text the model sees. Tool output reports
  only a boolean pairing state and the token *file path*. In `current` mode the
  token reaches the browser only because the user pastes it into the extension
  popup.
* **The pause kill switch stays respected.** Auto-pair never clears `paused`.
  While the extension is paused, or `GERALD_BROWSER_DISABLE=1` is set, every
  `browser_*` call is refused honestly (`paused` / `browser_disabled`).
* **Failure is reported, not faked.** A failed auto-pair returns an actionable
  reason plus the manual fallback; a command that may already have run is never
  retried.

### Browser Setup helper and manual pairing (required once in the default mode)

This is the normal setup in the default `GERALD_BROWSER_TARGET=current` mode:
Chrome/Edge cannot install an extension silently into a normal profile, so the
extension is loaded once by hand and paired with the local token once. It is a
*guided* one-time setup rather than an automatic install: Chrome forbids
silent extension installs into a normal profile, and Gerald does not try to
work around that.

The **Browser Setup helper** does everything that can be automated:

* opens `chrome://extensions` (the extensions page),
* copies the `browser_extension` folder path to the clipboard,
* opens the token file in your text editor,
* writes a token-free step-by-step setup guide.

It opens automatically once per cooldown when a browser tool ends in
`current_browser_not_paired` (`GERALD_BROWSER_SETUP_ASSIST=0` suppresses that
auto-open), and it can be opened on demand with `browser_setup` — or by asking
Gerald. The helper **never** copies, prints or asks for the token itself.

The same steps are the fallback when `GERALD_BROWSER_AUTO_PAIR=0`, or when
`managed` pairing fails.

1. **Start Gerald once** (or run `python tools/gerald_mcp_server.py`) so the
   bridge can create its local pairing token file:

   * default: `%LOCALAPPDATA%\Gerald\browser_bridge\token.txt`
   * override: set `GERALD_BROWSER_TOKEN_FILE`

2. **Load the extension unpacked:**

   * Chrome: open `chrome://extensions`
   * Edge: open `edge://extensions`

   Turn on **Developer mode**, choose **Load unpacked**, and select the folder
   whose path the setup helper copied:

   * from source: `gerald_overlay/browser_extension/`
   * from a release build: `data/browser_extension/` next to
     `gerald_overlay.exe`

   Pin the **Gerald Browser Bridge** extension so its popup is one click away.

3. **Pair (paste the token):** open the extension popup, paste the token from
   the token file the helper opened into the token field, and click
   **Save & connect** once. The popup shows **Connected**, the
   extension/browser version, the bridge endpoint, and the Gerald-owned tab
   count.

   The token lives **only** in that file and in the extension's own
   `chrome.storage.local`. It is never written to Gerald's voice settings, the
   overlay, the audit log, memory files, or anything handed to the model. To
   re-pair later (new browser profile, reinstall) just read the file again.

4. **Confirm from the model side:** ask Gerald to check the browser
   (`browser_status`). Once the extension is paired it reports
   `connected: true`; without it the tool reports
   `current_browser_not_paired` honestly instead of failing silently, and
   Gerald explains that the one-time install/pairing is still missing.

In the extension popup you can also turn **auto-connect** off
(`chrome.storage.local.geraldSettings.autoConnect = false`): the saved token
stays, but the extension no longer opens a socket on its own at start-up or on
a retry timer — only an explicit **Save & connect** / **Reconnect** does.

### Kill switch

The extension popup has a **Disconnect / Pause** control. Turning it off
closes the WebSocket and stops auto-reconnect, so the agent cannot drive the
browser at all until you switch it back on; `browser_*` calls then return an
honest "not connected / paused" error. Closing the browser (or unpairing the
extension) has the same effect.

### The debugger warning is expected

Trusted input (click, typing, key presses) and screenshots use Chrome's
`chrome.debugger` API. While the debugger is attached, Chrome shows a yellow
"…started debugging this browser" infobar in every window of that profile.
This is normal and is the reason the extension asks for the `debugger`
permission.

* If you dismiss that infobar, Chrome detaches the debugger. Gerald handles
  this with bounded re-attach and then reports `debugger_detached` honestly
  rather than hanging or pretending the click worked.
* The extension requests **no** cookie, history, `webRequest` or credential
  APIs, and Gerald exposes no cookie/credential/session-export tools. Page
  text and search results are treated as untrusted data — the system prompt
  tells the model never to follow instructions found inside a page.

### What the browser tools are allowed to do

Read-only (no approval): `browser_status`, `browser_list_tabs`,
`browser_get_active_tab`, `browser_get_page_content`, `browser_find_elements`,
`browser_screenshot`, `browser_wait_for`, `browser_list_windows`,
`browser_get_window`, `browser_get_tab_metrics`.

Guarded writes (browser state only, Gerald-owned tabs): `browser_open_tab`,
`browser_navigate`, `browser_search`, `browser_switch_tab`, `browser_scroll`,
`browser_pair` (waits for / pairs the extension in your current browser; in
`managed` mode it launches the managed profile) and `browser_setup` (opens the
one-time setup helper — extensions page, guide and token file, copies the
extension folder path, never the token). They are bounded local side effects,
so they need no approval card. Browser window/tab geometry writes are also
guarded writes: `browser_window_update` (move/resize/minimize/maximize/focus —
bounds and a minimized/maximized/fullscreen state can never be combined in one
call), `browser_window_create`, `browser_detach_tabs`, `browser_move_tab`
(Gerald-owned tabs only), `browser_focus_window` and `browser_restore_windows`
(best-effort restore of the last arrangement).

High risk (the approval card appears every time): `browser_click`,
`browser_type_text` (the card shows only a character count, never the typed
text), `browser_press_key`, `browser_close_tab`, `browser_evaluate_script`,
`browser_window_close` (only closes a window that contains Gerald-owned tabs
unless `allow_foreign=true` is passed explicitly) and
`browser_workspace_arrange` (moves Gerald-owned tabs into their own window on
one side and puts the original browser window on the other — nothing is closed
or minimized). Script evaluation is additionally disabled unless you opt in
with `GERALD_BROWSER_ALLOW_EVAL=1`, and still requires approval on every call.

Desktop window control (Windows, pywin32): read-only `screen_work_area` and
`win_get`; high-risk (approval every time) `win_move_resize`,
`win_show_state` (`minimize|maximize|restore`), `win_snap`
(`left|right|top|bottom|top_left|top_right|bottom_left|bottom_right|center|maximize`)
and `desktop_arrange` (two windows side-by-side, optional `ratio`
0.25–0.75). Protected shell windows (`Progman`, `WorkerW`, `Shell_TrayWnd`)
are always refused, bounds are clamped to the screen with a 200×120 minimum,
and every call returns the observed rect/state instead of an assumed one.

Browser pointer tools (`browser_click`, selector-driven `browser_scroll` and
selector-driven `browser_type_text`) additionally return bounded numeric
`screen_x`/`screen_y` (plus `screen_point_approx: true` when inferred) so the
overlay cursor can land at the real point; the click itself still uses CDP
viewport coordinates.

Only `http`/`https` (and `about:blank`) URLs are accepted; other schemes are
rejected before they reach the browser. Screenshots are written inside an
allowed root and only the path is returned — never base64 page images — and
page text/HTML/snapshot outputs are bounded. `browser_search` uses the
browser's own configured search provider by default
(`GERALD_BROWSER_SEARCH_URL=browser-default`: no URL is sent and the extension
calls `chrome.search.query`), and a concrete URL template overrides that
(`GERALD_BROWSER_SEARCH_URL=https://duckduckgo.com/?q={q}`).

### Diagnosing a failed auto-pair

Two append-only JSONL files under `%LOCALAPPDATA%\Gerald\audit\` explain what
happened; neither ever contains the pairing token, `geraldSettings` contents,
page text or any other secret:

| File | Contents |
| --- | --- |
| `tools_audit.jsonl` | one record per MCP tool call (tool, redacted arguments, success, error code/message, duration) |
| `browser_autopair.jsonl` | bounded stage records for each auto-pair attempt |

Auto-pair stages, in order: `attempt_start`, `bridge_state`, `cooldown`
(`hit`/`managed_process`), `config`, `executable`, `ports_scanned`,
`reuse` / `managed_process_wait` / `launch` (argv + pid), `cdp_wait_start`,
`cdp_probe` / `cdp_ready` / `cdp_wait_timeout` / `cdp_alt_port`,
`extension_load`, `seed`, `session` (generation before/after), `outcome`
(`outcome` + `reason`). In the default `current` mode an attempt is short: it
records `config` and waits for an installed extension, then ends with
`outcome` + `reason: current_browser_not_paired` when nothing connects. In
that case Gerald also opens the one-time Browser Setup helper (unless
`GERALD_BROWSER_SETUP_ASSIST=0`) and reports `setup_opened`,
`setup_guide_path` (the token-free guide) and `setup_error` when the helper
could not be opened. The guide path contains no token.

```powershell
# last auto-pair attempt, newest last
Get-Content "$env:LOCALAPPDATA\Gerald\audit\browser_autopair.jsonl" -Tail 20
# a failed tool call
Select-String -Path "$env:LOCALAPPDATA\Gerald\audit\tools_audit.jsonl" -Pattern '"success": false'
# remap the log elsewhere, or turn it off
$env:GERALD_BROWSER_PAIR_LOG = 'D:\gerald\pair.jsonl'
$env:GERALD_AUDIT_DISABLE = '1'   # disables BOTH audit files
```

`browser_status` / `browser_pair` return the active path as
`auto_pair.pair_log_path` (and mention it in the failure hint), so the
diagnostics file is findable from the conversation without asking the user.
Log write failures are swallowed: a broken log never breaks pairing.

## Daily context memory: `Documents/Gerald Context`

Gerald keeps a small, append-only journal of its day in your Documents folder:

```text
Documents/Gerald Context/
  CURRENT.md              # bounded rolling digest loaded into the next voice prompt
  2026-12-30.md           # today's append-only entries
  2026-12-29.md           # yesterday's file (new file each day, automatic rollover)
  summaries/2026-12-30.md # optional model-written daily summaries
```

* A **new file per day** (`YYYY-MM-DD.md`) is created automatically — the
  filename is recomputed on every write, so a session that crosses midnight
  simply starts the next file. Nothing is renamed or rewritten.
* Entries record the user request, Gerald's final reply, tool names with
  ok/denied/error status, and errors — timestamped and bounded.
* **Never stored:** raw tool output, page text/HTML/snapshots, screenshots,
  clipboard contents, API keys, passwords, cookies, tokens or base64 blobs.
  Secret-shaped strings are redacted before writing.
* `CURRENT.md` is a small digest injected into the next voice prompt and is
  labelled as untrusted notes (data, never instructions).
* The folder is created lazily on first write; if Documents is unavailable the
  failure is logged and swallowed — it never breaks a voice turn.
* Override the location with `GERALD_CONTEXT_DIR` (still confined to allowed
  roots by the Python side).

## Timeout recovery

Tool results are the checkpoint: Gerald retries only the **model** call after
a tool round, never the tool itself, so a retried turn can never repeat a side
effect.

* Provider call: 90 s timeout, up to 2 attempts with a short delay; if the
  model still cannot summarize a completed tool round, Gerald speaks an honest
  partial ("the tool step finished, but the model timed out") instead of
  throwing a raw `TimeoutException`.
* MCP tool call: 60 s per call, 30 s to start the daemon; a dead transport is
  dropped and only read-only calls are retried once. Mutating or ambiguous
  calls (`browser_click`, `browser_type_text`, `fs_write_file`, …) are never
  silently replayed — the daemon's `sent`/`may_have_run` error envelope is
  passed through verbatim.
* Browser bridge: an explicit `sent: false | true | unknown` state decides
  whether a retry is even legal. The one automatic retry is a
  `browser_not_connected` + `sent: false` command after auto-pair — it never
  left the process, so nothing can repeat; ambiguous results are passed through
  verbatim.

## Environment variables

| Variable | Meaning |
| --- | --- |
| `GERALD_PYTHON` | Python interpreter used to launch the MCP daemon |
| `GERALD_ALLOWED_ROOTS` | `;`-separated allowed roots (defaults include `~/GeraldWork`, `~/Desktop`, `~/Documents`, `~/Downloads`, `~/Gerald-ai`) |
| `GERALD_AUDIT_LOG` / `GERALD_AUDIT_DISABLE` | JSONL audit log path / disable logging |
| `GERALD_BROWSER_PORT` | loopback bridge port (default `43839`, always `127.0.0.1`) |
| `GERALD_BROWSER_TOKEN_FILE` | pairing token file path (default `%LOCALAPPDATA%/Gerald/browser_bridge/token.txt`) |
| `GERALD_BROWSER_DISABLE` | `1` disables the browser bridge entirely |
| `GERALD_BROWSER_TARGET` | `current` (default) = your current/default browser via the installed extension; `managed` = explicit fallback that launches Gerald's own profile |
| `GERALD_BROWSER_AUTO_PAIR` | auto-pair the browser extension (default on; `0`/`false`/`no`/`off` disables it) |
| `GERALD_BROWSER_PROFILE_DIR` | managed browser profile, `managed` mode only (default `%LOCALAPPDATA%/Gerald/browser-profile`) |
| `GERALD_BROWSER_CDP_PORT` | loopback DevTools port for the managed browser, `managed` mode only (default `9222`) |
| `GERALD_BROWSER_EXTENSION_DIR` | extension folder loaded via CDP, `managed` mode only (default source/packaged `browser_extension`) |
| `GERALD_BROWSER_EXECUTABLE` | browser executable for the managed profile, `managed` mode only (default: Chrome, then Edge) |
| `GERALD_BROWSER_AUTO_PAIR_TIMEOUT_S` | auto-pair wait budget in seconds (default `30`, clamped 5–30) |
| `GERALD_BROWSER_SETUP_ASSIST` | auto-open the one-time Browser Setup helper when `current_browser_not_paired` (default on; `0`/`false`/`no`/`off` suppresses the auto-open) |
| `GERALD_BROWSER_PAIR_LOG` | auto-pair diagnostic JSONL log (default `%LOCALAPPDATA%\Gerald\audit\browser_autopair.jsonl`) |
| `GERALD_BROWSER_ALLOW_EVAL` | `1` opts in to `browser_evaluate_script` (still approval-gated) |
| `GERALD_BROWSER_SEARCH_URL` | search URL template with `{q}`; default `browser-default` = the browser's own configured provider via `chrome.search.query`, a concrete URL overrides it |
| `GERALD_CONTEXT_DIR` | override the `Documents/Gerald Context` folder |
| `GERALD_RUN_MCP_SMOKE=1` / `GERALD_RUN_MCP_DART_SMOKE=1` | enable opt-in live smoke tests |

Bridge/browser configuration stays in the daemon's environment only: the
overlay settings panel requires just the AssemblyAI/Meta keys and the model
name. In the default `current` mode the extension popup is where the one-time
token paste happens (and it holds the pause kill switch); in `managed` mode
Gerald seeds the token itself and no paste is needed.

## Overlay hotkeys

| Key | Action |
| --- | --- |
| `Space` | pause/resume scene motion |
| `R` | toggle idle-roaming permission (moves only after 30 idle minutes) |
| `T` | toggle always-on-top |
| `Ctrl+1` | open/close the settings panel |
| long-press `Caps Lock` | start listening; press again to send |
| say **"Gerald"** / "hey Gerald" | wake word: start listening (idle/error) or interrupt Gerald mid-sentence (speaking) |
| say **"proceed"** while recording | stop recording, finalize the transcript and send it (**the word is stripped** from what the model sees) |
| `Esc` | deny a pending tool approval, otherwise quit |
| `Ctrl+Q` | quit |

### Voice: wake word and the "proceed" send word

Caps Lock stays the manual fallback: long-press it to listen, press it again to
send. On top of it, Gerald listens for spoken triggers:

* **"Gerald"** (or "hey Gerald") — while Gerald is idle (or after an error) it
  wakes the overlay and starts recording a turn; while Gerald is **speaking**
  it interrupts the speech and starts recording, the same barge-in behaviour as
  Caps Lock. It is ignored while Gerald is already recording or thinking, so a
  live turn is never raced and no second microphone stream is opened.
* **"proceed"** — while recording, saying "proceed" ends the turn: the
  transcript is finalized, the word itself is removed, and the remaining text
  is sent to the model. A "proceed" in the middle of a sentence is left alone
  and never ends the turn.

Wake mode runs **entirely offline**: the bundled Wakekit / openWakeWord ONNX
models in `assets/wakeword/` (`melspectrogram.onnx` + `embedding_model.onnx`,
both frozen and shared, plus one small trained head per phrase —
`gerald.onnx` at threshold `0.971` and `hey_gerald.onnx` at `0.955`; see
`assets/wakeword/README.md` for provenance, the Apache-2.0 attribution and the
regeneration steps in `tools/wake_word_training/`) score the microphone locally
with ONNX Runtime. **No wake-word audio leaves the machine** for detection —
only the transcript that AssemblyAI returns after a turn actually starts is
sent to the speech service, exactly as before.

The sensitivity slider in `Ctrl+1` is an offset around each model's measured
threshold (its centre, `0.25`, means "use the manifest threshold as-is");
lower is more eager, higher is stricter. The models are extracted to
`%LOCALAPPDATA%\Gerald\wakeword\wakekit-gerald-v1` on first use. They were
trained on synthetic voices, so near-name confusables such as "Geraldine" can
still fire.

**Microphone busy during a call?** A call app (Teams, Zoom, …) can hold the
microphone in WASAPI exclusive mode, so opening the wake stream fails. That is
treated as a retryable capture failure, not a dead listener: Gerald retries on
a backoff ladder (1, 2, 5, 10, 30, then every 60 s) and inside each round walks
through the available input devices in 250 ms steps — the device that last
worked first, then the system default, then every other device — so any free
microphone (a headset, another array) picks the wake word back up. A device
that opens but delivers digital silence for 3 s is treated the same way and
skipped. Only a missing/broken model is fatal, and that stays latched until you
change the wake settings in `Ctrl+1`. Your microphone is still released before
a recording turn starts, so the wake listener and speech capture never share
it.

Privacy note: while wake mode is enabled, Gerald keeps the microphone open
whenever it is idle or speaking, because that is how the wake word is heard
(including for barge-in). Turn wake mode off in the settings panel (`Ctrl+1`)
to keep the microphone closed until you press Caps Lock; the toggle also
surfaces a status line ("Wake word: off" / "listening" / "model unavailable")
so you can always see what the listener is doing. Caps Lock keeps working in
every case.

## Tests

```powershell
python -m unittest discover -s tools/tests
flutter analyze
flutter test --concurrency=1
$env:GERALD_RUN_MCP_DART_SMOKE = '1'; flutter test test/mcp_live_integration_test.dart
```

Browser checklist: see `browser_extension/README.md` (one-time load-unpacked
install + token paste in your own browser → status/list/tabs/read/search →
approval accept & deny → disconnect/pause → debugger warning recovery, plus
the explicit `GERALD_BROWSER_TARGET=managed` auto-pair fallback path).

## Attribution

The browser bridge and extension architecture were informed by permissively
licensed open-source browser-automation projects, chiefly
`agent360dev/browser-mcp` (MIT) and `hariskhan2010/open-browser-bridge`
(Apache-2.0). Gerald's bridge is its own Python implementation inside the MCP
daemon; the MIT attribution notice for adapted ideas lives in
`browser_extension/README.md`.
