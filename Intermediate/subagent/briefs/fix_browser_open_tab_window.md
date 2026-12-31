FIX: `browser_open_tab`/`browser_search` open a blank NEW WINDOW every time instead of a tab in the user's existing window. Repro: Gerald overlay focused (voice use) → `chrome.tabs.create` throws "No current window" (service worker's current window falls back to last-active; when it isn't a normal-type window the call rejects) → `createTabInAvailableWindow` fallback calls `chrome.windows.create` → new about:blank window per call.

Root code: `browser_extension/background.js` `createTabInAvailableWindow` (~line 1837) — fallback is meant for the managed profile's zero-window case but fires in the user's normal browser.

Fix (per Chrome docs + field consensus "createTabSafe" pattern):
1. When `windowId` is NOT pinned, FIRST resolve a target normal window: `chrome.windows.getLastFocused({windowTypes:['normal']})` → `.id`; on error/none → `chrome.windows.getAll({windowTypes:['normal']})` → first entry's `.id`. Found → `create.windowId = that id` → `chrome.tabs.create(create)` (keep rethrowing non-window errors).
2. `chrome.windows.create` runs ONLY when resolution found no normal window (managed-headless case — unchanged behavior there).
3. When creating a tab in an existing window AND `active !== false`, also `chrome.windows.update(targetWindowId, {focused:true})` (best-effort, wrapped so a focus failure never fails the call) — the user expects Gerald-opened tabs to come forward.
4. Audit callers: `handlers.open_tab` (~2222), `browser_search` path (~2374), silent-window call sites (pinned windowId path must stay intact). Any OTHER `chrome.tabs.create` in the SW without explicit windowId gets the same treatment (grep for them).
5. Keep `isNoCurrentWindowError` + `tabFromCreatedWindow` + sent/may_have_run contract; the explicit-windowId path makes the fallback unreachable in the normal case but keep it as defense.

Tests: extend the JS-side test harness if one exists (check for *_test/*.test.js or a node test dir for the extension); else add focused unit coverage for the window-resolution order (pinned → lastFocused normal → first normal → windows.create) using the repo's existing extension-test style. Also update `tools/tests` only if a Python test pins the old behavior (grep for No current window / windows.create in tools/tests).

Verify: `node --check browser_extension/background.js`; run any extension test files; python suite grep-check. Report files changed + results.
