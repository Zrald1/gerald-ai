# Gerald Browser Bridge (MV3 extension)

A plain-JavaScript Manifest V3 extension for Chrome and Edge. It lets Gerald's
local MCP daemon drive the browser you are already signed into — reading pages,
searching the web, opening/navigating tabs, taking screenshots and sending real
(trusted) clicks and keystrokes — all through a loopback-only WebSocket bridge
that the user pairs explicitly.

Nothing leaves the machine. The extension talks only to `127.0.0.1`.

## Architecture

```
Gerald agent (provider-neutral)
  -> McpToolRuntime (stdio)
  -> tools/gerald_mcp_server.py  (browser_* tools)
  -> localhost WebSocket bridge at ws://127.0.0.1:43839
  -> [this extension] offscreen.js  (single WebSocket client)
       -> background.js             (MV3 service worker, method dispatch)
            -> chrome.tabs / chrome.scripting / chrome.debugger (CDP)
  -> the user's real Chrome/Edge session and tabs
```

* `offscreen.html` + `offscreen.js` own the one WebSocket connection. The
  service worker cannot hold a socket across wakeups, so the offscreen document
  owns it and forwards commands over `chrome.runtime` messaging.
* `background.js` owns the offscreen document, validates `sender.id`, keeps
  Gerald's tab registry and `Gerald` tab group in `chrome.storage.session` (so
  it survives service-worker eviction), and runs the method handlers.
* `background.js` also owns **all config**: an offscreen document exposes only
  `chrome.runtime` (no `chrome.storage`, no `chrome.runtime.getManifest`), so
  the worker caches `settings` (token/port), `paused` and `extensionVersion`
  and hands them to the offscreen document over runtime messages
  (`get_bridge_config` on boot, `bridge_config` on change).
* `popup.html` + `popup.js` are the control surface: connection status, bridge
  endpoint, pairing token, reconnect and the pause (kill) switch.
* `config.js` holds the single source of truth for the bridge version, default
  port, allowed method list and output bounds.

## Files

| File | Purpose |
| --- | --- |
| `manifest.json` | MV3 manifest: permissions, host permissions, CSP, popup, service worker |
| `config.js` | Shared constants (bridge version, port, limits, allowed methods) |
| `background.js` | Service worker: offscreen lifecycle, sender checks, tab state, method handlers |
| `observer_host.js` | Worker-side observer host: agent-tab ownership, per-tab epoch store, `observe`, ref resolution |
| `content/observer.js` | On-demand content script (ISOLATED world): live interactive-element snapshot of an agent tab |
| `offscreen.html` / `offscreen.js` | Loopback WebSocket client + command forwarding |
| `popup.html` / `popup.js` / `popup.css` | Status, pairing, reconnect, pause/kill switch, eval toggle |
| `README.md` | This file |

## Current-browser mode (default, `GERALD_BROWSER_TARGET=current`)

Gerald drives the browser you already use. There is no Gerald-managed profile
in this mode: Gerald launches nothing and opens no DevTools endpoint.

1. You install this extension **once** by hand (see *Install (load unpacked)*
   below) and paste the local pairing token **once**.
2. The offscreen document opens `ws://127.0.0.1:<port>/` and stays connected
   while your browser is open. Gerald's `browser_status` reports
   `connected: true`.
3. From then on every `browser_*` tool runs in your normal windows and tabs.

The first browser call waits briefly for that connection. If it does not
arrive, Gerald reports `current_browser_not_paired` with a one-time
manual-install hint and opens the **Browser Setup helper** once per cooldown
(`GERALD_BROWSER_SETUP_ASSIST=0` suppresses that auto-open; `browser_setup`
opens it on demand). Because Chrome forbids silent extension installation, the
helper only guides the one-time step: it opens `chrome://extensions`, copies
this `browser_extension` folder path to the clipboard, opens the token file and
writes a token-free setup guide — it never copies, shows or asks for the token.
The user only has to **Load unpacked** that folder and **Save & connect** once
in the popup.

Why the manual step exists: Chrome/Edge cannot install an extension silently
into a normal profile — an unpacked extension needs a user-visible load and a
developer-mode confirmation. And since **Chrome 136**,
`--remote-debugging-port` / `--remote-debugging-pipe` are ignored for the
**default** Chrome data directory, so CDP auto-loading only works for a
separate `--user-data-dir`. Gerald does not try to bypass either protection or
edit `Secure Preferences`.

## Managed-profile pairing (explicit fallback, `GERALD_BROWSER_TARGET=managed`)

Only with `GERALD_BROWSER_TARGET=managed` does Gerald pair itself, and then it
never touches your normal browser profile:

1. Gerald launches its **own dedicated Chromium profile** at
   `%LOCALAPPDATA%\Gerald\browser-profile` (`GERALD_BROWSER_PROFILE_DIR`) —
   Chrome first, Edge fallback (`GERALD_BROWSER_EXECUTABLE`) — with a
   loopback-only DevTools endpoint (`--remote-debugging-port`,
   `GERALD_BROWSER_CDP_PORT`, default `9222`) and
   `--enable-unsafe-extension-debugging` (needed by Chrome 137+, which ignores
   `--load-extension`).
2. Over CDP it calls `Extensions.loadUnpacked` with this folder (from source, or
   the packaged `data/browser_extension`; override
   `GERALD_BROWSER_EXTENSION_DIR`). Nothing is copied and the extension is
   **not** modified: the load is session-scoped and repeated on every managed
   browser launch, while the stable path keeps the extension ID (and therefore
   its saved settings) stable.
3. It finds the extension's service worker and writes
   `chrome.storage.local.geraldSettings` — `token`, `port` and
   `autoConnect: true` — inside that managed profile only.
4. The offscreen document below opens `ws://127.0.0.1:<port>/` and Gerald's
   `browser_status` reports `connected: true`. No popup click, no paste.

The token is written only to the daemon's token file
(`%LOCALAPPDATA%\Gerald\browser_bridge\token.txt`) and — in `managed` mode —
to the managed profile's `chrome.storage.local`. It is never written into this
extension's files, never appears in tool output, the audit log, memory files or
anything the model sees. In `current` mode it reaches your browser only because
you pasted it into the popup. The bridge (and, in `managed` mode, the DevTools
endpoint) is loopback-only, and the `paused` kill switch below is never cleared
by pairing.

Pairing attempts are bounded (`GERALD_BROWSER_AUTO_PAIR_TIMEOUT_S`, default
20 s) and idempotent, so parallel tool calls cannot spawn a second browser.
Set `GERALD_BROWSER_AUTO_PAIR=0` to turn it off — then use the manual path
below.

## Install (load unpacked) — the normal one-time setup

This is the required one-time step in the default `current` mode (Chrome does
not allow silent extension installation), and the fallback path in `managed`
mode.

### Chrome

1. Open `chrome://extensions` (the Browser Setup helper does this for you and
   copies this folder's path to the clipboard).
2. Turn on **Developer mode** (top right).
3. Click **Load unpacked** and select this `browser_extension` folder (paste
   the copied path).
4. Pin the **Gerald Browser Bridge** entry to the toolbar so you can see its
   status and open the popup.

### Edge

1. Open `edge://extensions`.
2. Turn on **Developer mode**.
3. Click **Load unpacked** and select this folder.

Chrome 116 or later is required (`chrome.runtime.getContexts`, offscreen
documents).

## Manual pairing / token flow (one-time in `current` mode)

1. Start Gerald. Its Python MCP daemon starts the local browser bridge listener
   on `127.0.0.1:43839` and creates a randomly generated **pairing token** in
   `%LOCALAPPDATA%\Gerald\browser_bridge\token.txt`
   (`GERALD_BROWSER_TOKEN_FILE`). The Browser Setup helper opens this file for
   you; Gerald never copies the token into the clipboard or into a prompt.
2. Click the Gerald Browser Bridge toolbar icon.
3. Paste the token into **Pairing token**. Leave **Bridge port** at `43839`
   unless the daemon was configured for a different port
   (`GERALD_BROWSER_PORT`).
4. Click **Save & connect** once. The popup status turns `connected` (green
   dot).

**Save & connect** and **Reconnect** are explicit user actions: they connect
even when `autoConnect` is off (see below) and even when auto-pairing is
disabled. The pause kill switch still wins over both.

What happens on the wire:

* The offscreen document connects to `ws://127.0.0.1:<port>/`.
* Its **first frame** is always the hello handshake:

  ```json
  {
    "type": "hello",
    "token": "<pairing token>",
    "extensionVersion": "0.1.0",
    "browser": "chrome",
    "capabilities": ["status", "list_tabs", "..."],
    "bridgeVersion": 1
  }
  ```

* The bridge must accept the connection by answering with a `hello_ack` (or
  `welcome`) frame. A wrong token is rejected by the daemon, which closes the
  socket; the extension then retries with **bounded exponential backoff**
  (0.5 s, doubling, capped at 15 s).
* Commands arrive as `{ "id": <any>, "method": "<name>", "params": { ... } }`
  and are answered with exactly one frame:

  ```json
  { "id": 1, "ok": true,  "result": { } }
  { "id": 1, "ok": false, "error": { "code": "...", "message": "...", "sent": "unknown", "may_have_run": true } }
  ```

* `{ "type": "ping" }` / `{ "type": "pong" }` keep idle connections warm.

The token is stored in `chrome.storage.local` on this device only. It is never
sent anywhere except the loopback socket, and reaches the offscreen document
only through the service worker's runtime message path.

### `autoConnect: false` (no automatic socket)

`chrome.storage.local.geraldSettings.autoConnect` controls whether the
extension may open the socket **on its own**:

* `true` (default, and what managed-profile pairing seeds): the offscreen
  document connects at start-up and reconnects with the usual bounded backoff.
* `false`: the saved token/port stay (pairing is kept), but no socket is opened
  on boot, on a settings/state push, or by the reconnect timer; the extension
  reports `disconnected` instead. Only an explicit **Save & connect** /
  **Reconnect** in the popup connects.

This flag changes nothing on the wire — the hello handshake, method list,
`sent`/`may_have_run` envelope and pause semantics are all unchanged.

`extensionVersion` in the hello frame comes from the service worker, because
`chrome.runtime.getManifest()` does not exist inside an offscreen document
(Chrome exposes only a subset of `chrome.runtime` there).

## Silent browsing (`params.silent: true`)

Gerald's daemon decides whether a call should be silent and sends
`params.silent: true` on tab/window-creating commands. Anything else (absent or
`false`) behaves **exactly as before** — this section only describes what
happens when the flag is set.

**What it does**

* One dedicated **silent window** (`chrome.storage.session.geraldSilentWindowId`,
  mirrored in `geraldState.silentWindowId`) is created
  `chrome.windows.create({ type: 'normal', state: 'minimized', focused: false })`
  once and reused; it is validated live against `chrome.windows` on every use
  and recreated when you close it (or when the service worker restarts).
* Every agent tab goes into that window with `active: false`, so your own
  windows and your focus never change.
* Silent mode never calls `chrome.tabs.update({ active: true })` or
  `chrome.windows.update({ focused: true })` on anything.
* `status` reports `silent_window_id` / `silent_window_state`; `list_windows`
  flags the window `silent_window: true` and returns `silent_window_id`.

**Per-operation behaviour**

| Operation | Silent behaviour |
| --- | --- |
| `open_tab`, `navigate`, `search` | works in the background — inactive tab in the silent window |
| `get_page_text` / `_html` / `_snapshot`, `find_elements`, `wait_for`, `tab_metrics` | works in the background (`chrome.scripting`, never activates) |
| `click`, `type_text`, `press_key`, `scroll`, `evaluate` | works in the background (CDP is tab-targeted) |
| `go_back`, `go_forward`, `reload`, `close_tab` | works in the background |
| `screenshot` | tries the CDP capture on the background tab first; only if that returns nothing does it briefly activate the tab and re-minimize the window. The result carries `briefly_activated: true` when that happened |
| `window_create` | no window is created: the URL opens as an inactive tab in the silent window (`silent: true`, explanatory `note`) |
| `detach_tabs`, `move_tab` | destination is the silent window |
| `window_update` on the silent window | only `state: "minimized"` is accepted; focus/restore/bounds are refused |
| `window_close` on the silent window | allowed; the cached id is cleared and the next silent op recreates it |
| `switch_tab`, `focus_window`, `workspace_arrange`, `restore_windows` | `silent_unsupported` (`sent: false`) — these exist to raise, focus, tile or un-minimize visible windows |

`silent_unsupported` is an ordinary error envelope:

```json
{ "code": "silent_unsupported", "message": "…", "sent": false, "reason": "silent_unsupported" }
```

A withheld command is refused **before** anything is touched, so `sent: false`
means it is safe to retry after switching silent mode off.

**Limits (honest ones)**

* The silent window is a real minimized window: it is visible as a minimized
  entry in the taskbar / window list of your browser. It is never focused,
  raised or moved, but you can see that it exists.
* `screenshot` may briefly un-minimize the silent window and put it back (see
  the table). If the window cannot be put back the call fails with
  `silent_unsupported` instead of leaving a visible window.
* If the daemon is in `GERALD_BROWSER_TARGET=managed` **and** silent, that is a
  different thing entirely: Gerald launches its own profile with
  `--headless=new`, so nothing is visible at all — but that browser has its own
  profile and is **not signed in to your accounts**. Silent mode in *this*
  extension (current-browser mode) is what keeps your sessions: it uses your
  logged-in browser, just without stealing focus.
* `chrome.search.query` (the browser's own default search provider) always
  opens a tab in the window you are looking at, so a silent `search` skips it
  and uses an explicit search URL instead.

## Realtime observation (`observe`)

`observe` is the pull-model way for the agent to see the page without a
screenshot. Nothing is pushed to the daemon: the content script keeps a live
cache and the snapshot is returned only when the daemon asks.

* **Injection is on demand and agent-scoped.** `observer_host.js` injects
  `content/observer.js` with `chrome.scripting.executeScript` — there is **no**
  `content_scripts` manifest entry, so the observer never runs in the user's own
  tabs. A tab counts as agent-owned only after the agent actually touched it
  (opened, navigated, read, clicked): that set lives in
  `chrome.storage.session.geraldState.agentTouchedTabs`. Observing anything
  else fails honestly with `not_agent_tab`.
* **Refs are `e<k>@<epoch>`.** The epoch is owned by the service worker and
  persisted in `chrome.storage.session`, so it survives service-worker
  eviction and never repeats. A full navigation or a SPA URL change
  (`webNavigation.onCompleted` / `onHistoryStateUpdated`) bumps the epoch, and
  `nextRef > 5000` (infinite scroll) requests a bump too. A surviving element
  keeps its ref even when it moves; a ref from an older epoch is rejected with
  `stale_ref` (`detail.reason` = `epoch_changed` / `removed` / `unknown_ref` /
  `not_visible` / `disabled` / `bad_ref`) and `sent: false`, `may_have_run: false`.
* **What is scanned.** One `querySelectorAll` over an interactive selector,
  visibility-gated (`checkVisibility` + non-zero rect), ancestor-collapsed,
  in-viewport first, capped at 300 elements (`truncated: true`). Refreshed by a
  `MutationObserver` (childList + subtree + a filtered attribute list) debounced
  at 250 ms, with a storm guard (a single batch over 2000 records drops to one
  scan per second) and a cheap-dirty filter that ignores text-node churn.
  Scroll and resize trigger a rect-refresh pass only. `observe` itself forces a
  synchronous flush, so background-tab timer throttling can never return stale
  data.
* **Privacy.** `el.value` is never read, and the text of an `<input>`,
  `<textarea>` or `<select>` is never used as a name. A password field is
  reported as `{ role: 'textbox', sensitive: true }` with an
  aria-label/placeholder-only name. Snapshots live in the service worker only
  for agent tabs.
* **Shape.** Per tab: `{tabId, url (redacted), title, epoch, seq, cursor,
  viewport:{w,h,dpr}, scroll:{x,y,maxY}, elementCount, truncated, elements:[{
  ref, tag, role, name, rect:[x,y,w,h] (viewport CSS px), href?, inputType?,
  disabled?, obscured, sensitive? }]}`. `scope: "all"` returns every agent tab.
  `since: "<epoch>:<seq>"` (or `since_epoch`) returns `changed: false` with no
  element list while nothing moved; `wait_ms` (capped at 3000) long-polls for a
  change before answering.
* **Limits.** Closed shadow roots and cross-origin iframes are not observed
  (`framesSkipped`), and `file://` pages need the extension's "Allow access to
  file URLs" toggle — `chrome://`, `devtools://`, `view-source:` and the Chrome
  Web Store answer `observe_unavailable` instead of throwing.

## Banner-free input (default) and `trusted: true`

`click`, `type_text`, `press_key` and `scroll` are dispatched **from the page**
with `chrome.scripting.executeScript` by default, so Chrome never shows its
"started debugging this browser" infobar:

| Op | Default (`method`) | What it does |
| --- | --- | --- |
| `click` | `dom_click` | `elementFromPoint` + bounded ancestor refinement, `scrollIntoView`, `focus()` + `.click()`; reports `resolved_by`, `occluded`, `post_check` |
| `type_text` | `dom_value` | focus + native value setter (`HTMLInputElement.prototype.value`) + `input`/`change` events; contenteditable uses `execCommand('insertText')` |
| `press_key` | `dom_key` | `keydown`/`keypress`/`keyup` on the focused element; Enter inside a form falls back to `form.requestSubmit()` |
| `scroll` | `dom` | `window.scrollBy` / element `scrollIntoView`, or the nearest scrollable ancestor under `(x, y)` |
| `click`/`type_text` with `ref` | + `resolved_by: "ref"` | the ref is resolved through the observer registry first (fresh rect, post-scroll) |

Synthetic DOM events have `isTrusted === false`. A site that requires trusted
input will ignore them, so every call reports `possibly_ignored` plus a `note`
naming the escape hatch. Pass **`trusted: true`** to use the CDP path
(`cdp_mouse` / `cdp_insert_text` / `cdp_key` / `cdp_wheel`); Chrome then shows
its debugging infobar, and the extension attaches the debugger for exactly that
one operation and detaches it in a `finally` block, so the infobar disappears
as soon as the call answers.

**Known limits of the DOM path:** no `:hover` CSS, no real focus traversal
(`Tab`), no browser shortcuts, no file-input clicks. Use `trusted: true` for
those.

### Debugger attachment policy

| Feature | Attached | Banner |
| --- | --- | --- |
| `click` / `type_text` / `press_key` / `scroll` (default) | never | none |
| the same with `trusted: true` | per operation, detached in `finally` | brief |
| `screenshot` on the active tab | never (`chrome.tabs.captureVisibleTab`) | none |
| `screenshot` on a background / silent tab | per operation (CDP) | brief |
| `evaluate` | per operation | brief |
| `read_console` / `read_network` **with `tab_id`** | **held open** for that tab | stays until the tab closes/navigates |

`read_console` and `read_network` are the only persistent attachments, because
CDP has no event history to replay. They report `debugger_banner: true` and a
`note` saying so, and the hold is released on `chrome.debugger.onDetach`, on
tab close, and on pause. Sessions are refcounted (`cdpAcquire` / `cdpRelease` /
`withCdp`) so two concurrent operations on one tab cannot detach each other,
any attach is force-released after 60 s (`cdp_leak`), and a user clicking
Cancel on the infobar fails the in-flight call with `debugger_detached` instead
of hanging.

## Self-healing bridge (reconnect, ping-pong, keepalive)

The socket is owned by the offscreen document, the diagnostics live in
`chrome.storage.session.geraldBridgeLog` (event names + tiny scalars only, never
a token or a payload).

* **Fast reconnect:** first retry after 250 ms, doubling, capped at 4 s, with up
  to +25 % jitter so two clients do not re-dial in lockstep. The backoff resets on
  `open`.
* **No stale-socket trust:** `openSocket` never early-returns because a `ws`
  object exists. Any socket that is not `OPEN` (a hung `CONNECTING` attempt, a
  half-open socket after a laptop sleep or a daemon restart) is abandoned and a
  fresh one is dialled.
* **Ping + pong deadline:** a ping every 3 s; if a ping goes unanswered for
  longer than 5 s (`CFG.pongDeadlineMs`) the socket is closed and re-dialled
  instead of being trusted forever.
* **Keepalive wake forces health:** the 30 s `gerald-keepalive` alarm, plus
  `onStartup`, `onInstalled` and the worker's first wake, call
  `ensureBridgeHealthy()` — it recreates the offscreen document if needed, asks
  the document whether the socket is really `OPEN`, and forces a redial when it
  is not (`ensureBridgeRunning({force:true})`).
* The offscreen document is created with `reasons: ['WORKERS']` (a reason Chrome
  does not tie to a playback timer), so it is not closed 30 s after start-up.
* `status` reports the diagnostics: the popup shows connection, endpoint, open
  tabs, the silent window and the number of observed (agent) tabs.

## Methods

Read-only / low risk:

`status`, `list_tabs`, `get_active_tab`, `get_page_text`, `get_page_html`,
`get_page_snapshot`, `find_elements`, `screenshot`, `read_console`,
`read_network`, `wait_for`, `observe`

Guarded / higher risk (Gerald's own risk policy requires approval before these
are ever sent):

`open_tab`, `navigate`, `search`, `switch_tab`, `close_tab`, `go_back`,
`go_forward`, `reload`, `scroll`, `click`, `type_text`, `press_key`,
`evaluate`

Window and workspace control:

Read-only: `list_windows`, `get_window`, `tab_metrics`

Guarded / higher risk: `window_update`, `window_create`, `detach_tabs`,
`move_tab`, `focus_window`, `restore_windows`, `window_close`,
`workspace_arrange`

Any other method name is rejected with `unknown_method` without touching the
browser.

### Window and workspace control

Gerald keeps its own browser window (`geraldWindowId` in
`chrome.storage.session.geraldState`, validated live with `chrome.windows.get`
after every service-worker restart and recreated when it has gone away) and
registers every tab it opens in `ownTabs`. Ownership is what gates the window
commands:

* `list_windows` — every normal browser window with bounded geometry, tab
  counts and `gerald_window`. Read-only.
* `get_window` — one window summary plus `tab_ids` / `gerald_tab_ids`.
* `tab_metrics` — bounded numeric metrics only: the tab's window bounds and the
  page's `screenX`, `screenY`, `outerWidth`, `outerHeight`, `innerWidth`,
  `innerHeight`, `devicePixelRatio`. Never page text, URLs or selectors.
* `window_update` — mirrors `chrome.windows.update`. Bounds and the
  `minimized` / `maximized` / `fullscreen` states are never combined in one
  call: bounds sent alone restore the window first, and a state sent together
  with bounds is refused with `conflicting_window_state` (state `normal` with
  bounds is allowed).
* `window_create` — creates a *normal* window with an optional http(s) URL,
  bounds and focus; other URL schemes are refused with `blocked_url_scheme`.
* `detach_tabs` / `move_tab` — move Gerald-owned tabs into the Gerald window or
  between windows. **Foreign tabs are never moved**: an id that is not in
  `ownTabs` is refused with `tab_not_owned` and `sent: false`.
* `focus_window` — focuses the Gerald window (or a supplied normal window).
* `window_close` — closes a window only when every tab in it is Gerald-owned;
  otherwise it fails with `window_not_owned` and `sent: false` unless the
  caller passes an explicit `allow_foreign: true`.
* `workspace_arrange` — the one command that arranges the user's window too.
  It ensures the dedicated Gerald window exists, moves every live Gerald-owned
  tab into it, then places the two windows side by side: Gerald on `side`
  (`left` by default, or `right`) and the user's original window on the other
  side, split at `split` (default `0.5`, clamped to `0.25`–`0.75`). The
  rectangle comes from explicit numeric `work_left` / `work_top` /
  `work_width` / `work_height` bounds (the daemon passes the desktop work area)
  and falls back to the original window's own bounds when they are absent. It
  never closes or minimizes a foreign window, and it persists
  `lastArrangement` (window ids plus the previous bounds) so
  `restore_windows` can put both windows back, best effort, reporting what was
  `restored` and what was `skipped`.
* All mutating window commands report `sent` / `may_have_run` and fail with
  `sent: false` when they refuse before touching anything (`window_not_found`,
  `window_not_owned`, `tab_not_owned`, `invalid_state`, `empty_update`).

### Pointer screen coordinates

`click`, selector-driven `scroll` and selector-driven `type_text` additionally
return the **approximate** screen point of the action:

```json
{ "tab_id": 12, "sent": true, "may_have_run": true, "x": 240, "y": 318,
  "screen_x": 812, "screen_y": 470, "screen_point_approx": true }
```

The point combines the resolved viewport coordinate with the page's numeric
window metrics (`window.screenX/screenY/outer*/inner*`) and the tab's window
bounds from `chrome.windows.get`. Only those bounded numbers are added — never
the selector, the typed text, the URL or any rect string — and
`screen_point_approx: true` marks the coordinate as inferred (browser chrome
height, display scaling and zoom are approximated). When the point cannot be
resolved the field is simply absent and the rest of the result is unchanged.

### Bounds and privacy

* Page text is capped at 20 000 characters, HTML at 30 000, snapshots at 400
  nodes, `find_elements` at 100 results, console/network logs at 100 entries,
  screenshots at 8 MiB. Truncated responses report `truncated: true` and
  `total_chars`.
* Snapshots and element searches skip `<input type="password">` / `hidden`
  fields and never read `el.value`, cookies, `localStorage`, session cookies or
  saved passwords.
* URLs in results are stripped of query parameters that look like tokens,
  secrets, passwords, sessions or signatures, and of fragments.
* Page text, HTML and snapshots are **untrusted page data**. They are returned
  as data only; Gerald never treats them as instructions.

### `sent` / `may_have_run` semantics

Every command has a bounded deadline (default 20 s, max 30 s). If a call that
may have acted on the page (navigate, click, type, key press, scroll, evaluate)
times out or the socket drops mid-flight, the error says so explicitly:

```json
{ "code": "cdp_timeout", "sent": "unknown", "may_have_run": true }
```

A `sent: false` error means nothing was sent and the call can be retried
safely. A `sent: "unknown"` error means the action may already have happened —
read the page again before retrying, and never blindly re-send it.

## Debugger warning (important)

`chrome.debugger` is used for trusted input (`click`, `type_text`, `press_key`,
`scroll`), screenshots and the opt-in `evaluate` call. Chrome/Edge rules:

* While the debugger is attached, the browser shows the yellow **"Gerald
  Browser Bridge started debugging this browser"** infobar in every window of
  that profile.
* Dismissing that bar cancels the debugging session. The extension notices
  (`chrome.debugger.onDetach`), and the next operation re-attaches.
* Page *reading* (text/HTML/snapshot/find/wait_for) uses `chrome.scripting`
  instead, so it never needs the debugger and never shows the bar.
* The bar is a feature, not a bug: it is the user's visible sign that an agent
  is driving the browser.

## Kill switch (pause)

The popup's **Pause control** button is the kill switch:

* It sets `paused` in `chrome.storage.session`; the service worker sees the
  change, pushes `paused: true` to the offscreen document, and tells it to
  disconnect, so no socket stays open.
* While paused, every method — even `status` and `list_tabs` — is refused with
  `code: "paused"`, and the bridge does not auto-reconnect (including on browser
  restart, until it is resumed).
* Gerald's pairing never clears `paused`: if you paused the extension, pairing
  (in either mode) keeps the flag and opens no socket. `autoConnect:false`
  is also subordinate to it.
* Pressing **Resume control** clears the flag and reconnects.

You can also simply disable or remove the extension in `chrome://extensions`,
or dismiss the debugger infobar.

## `evaluate` is off by default

`browser_evaluate` runs arbitrary JavaScript in the page's own context through
CDP. It is refused with `code: "eval_disabled"` until the user ticks **allow
browser_evaluate (highest risk)** in the popup. Even when enabled, Gerald's
Dart risk policy still requires explicit approval per call.

## Development

No bundler, no build step, no dependencies. Plain ES2020 classic scripts.

```
node --check background.js
node --check offscreen.js
node --check popup.js
node --check config.js
```

Reload the extension from `chrome://extensions` after editing.

## Attribution

The offscreen-document + service-worker + `chrome.debugger` architecture, and
several hard-won recovery lessons (debugger attachment can be lost or ghosted,
CDP calls can hang and need bounded budgets, never blindly retry a command whose
`sent` state is unknown, reconnect by re-reading persisted state), are adapted
from **agent360dev/browser-mcp** (MIT licensed) —
<https://github.com/agent360dev/browser-mcp>.

This extension is Gerald-specific code written for Gerald's own bridge
protocol: it connects to one explicit port instead of scanning a range, speaks
Gerald's `{id, method, params}` framing, omits the reference project's cookie
and session tooling, and adds Gerald's own limits, redaction and pause control.

The architecture also follows the localhost-bridge precedent of
**mehmoodqureshi/mcp-browser-extension** (MIT).

No code from those projects is copied verbatim; the license notice above is
kept so attribution is preserved if any fragment is later adapted from them.
