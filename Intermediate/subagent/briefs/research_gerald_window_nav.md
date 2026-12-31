# Research digest: Gerald window/screen navigation fixes

## Sources
- https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-setforegroundwindow — official restriction list: a background process may NOT set foreground unless it received the last input event / is foreground / foreground lock timed out. Denied → taskbar flash only, NO error.
- https://adilrahman.cc/blog/windows-foreground-lock-bypass-attachthreadinput — field-proven Windows 11 recipe: `AttachThreadInput(myTid, foregroundTid, TRUE)` → `ShowWindow(SW_RESTORE)` → `SetForegroundWindow` (+BringWindowToTop) → detach `FALSE`. Shares input-queue authority so the lock check passes.
- https://stackoverflow.com/questions/62966320/setforegroundwindow-not-setting-focus — same AttachThreadInput pattern + post-call verify loop on `GetForegroundWindow()`.

## Verified code facts
- `tools/gerald_tools/desktop.py:192` `win_focus` → `:209` bare `win32gui.SetForegroundWindow(hwnd)` — no restore, no attach, no verify. From the background daemon this is exactly the denied case → silent taskbar flash → "can't move to that window".
- `desktop.py:458-509` `_monitor_work_areas()`/`MonitorFromWindow`/`_work_area_for_hwnd` already enumerate monitors (primary first, sorted) — monitor targeting math exists; no tool exposes "move window to monitor N/next".
- `desktop.py` rect helpers `_clamp_rect`/`_snap_rect`/`_as_rect` + protected-window guard (`window_protected`) exist — reuse.
- Extension (`browser_extension/background.js`) already implements `switch_tab` (`chrome.tabs.update active:true` + `chrome.windows.update focused:true` :2396-2409), `window_update`, `detach_tabs`, `move_tab`, `focus_window` — browser nav is extension-complete; stale unpacked extension is the only live risk (reload at chrome://extensions).
- Catalog: `CANONICAL_TOOLS` = 90; wave-C precedent for adding a tool: register in `__init__.py` + `policy.py` group + bump ALL count asserts (test_catalog_count.py, test_gerald_tools.py, test_browser_observe.py, test_desktop_observe.py) + Dart `lib/agent/tool_policy.dart` + `test/agent_core_tools_test.dart`.

## Required changes
1. **`win_focus` reliable activation** (desktop.py): AttachThreadInput sequence per research — get foreground hwnd + its thread id, attach, `ShowWindow(hwnd, SW_RESTORE)` if minimized/iconic, `SetForegroundWindow`, `BringWindowToTop`, detach in finally; then verify `GetForegroundWindow()==hwnd` (short poll ~300ms); honest `focus_failed` error result if still not foreground (never claim success on flash). Keep `window_protected` guard + minimized/visible pre-checks. Pure-helper the thread-id/attach glue so it unit-tests off-Windows as a no-op fallback path.
2. **NEW `win_move_to_monitor`** (catalog 90→91): `{hwnd, monitor: int index into _monitor_work_areas() | "next"|"prev"|"primary", keep_size: bool default true}` — compute target work area, preserve the window's fractional position within its current monitor (or center when keep_size), restore-if-minimized, clamp, call the existing move path, return observed rect+monitor. Refuse protected shell windows like siblings.
3. **`desktop_wait_state` window_title_matches already covers activation verification** — no change needed.
4. Docs: `tools/README.md` window-control section + AGENTS.md note (foreground-lock lesson is exactly the class of thing AGENTS.md records).

## Lane scope
`tools/gerald_tools/desktop.py`, `tools/gerald_tools/__init__.py`, `tools/gerald_tools/policy.py`, `tools/tests/test_desktop*.py` + `test_catalog_count.py` + count-assert files, `tools/README.md`, `lib/agent/tool_policy.dart`, `test/agent_core_tools_test.dart` — ONE lane (small), NOT parallel (count asserts touch shared files).
