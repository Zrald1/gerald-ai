Execute the fix plan at Intermediate/subagent/briefs/research_gerald_window_nav.md (mirrored under gerald_overlay/Intermediate/subagent/briefs/). Repo C:\Users\Zrald\Gerald-ai, work in tools/** + the two Dart files named.

1. `win_focus` (desktop.py ~:192): replace bare SetForegroundWindow with the AttachThreadInput sequence — foreground hwnd→thread id, AttachThreadInput(cur,fg,TRUE), ShowWindow(SW_RESTORE) when iconic, SetForegroundWindow, BringWindowToTop, detach FALSE in finally; short verify poll GetForegroundWindow()==hwnd (~300ms); honest `focus_failed` result when still not foreground; keep protected/minimized guards. Helper functions must be import-safe off-Windows (existing IS_WINDOWS guard pattern).
2. NEW `win_move_to_monitor {hwnd, monitor:int|"next"|"prev"|"primary", keep_size:bool=true}` — use _monitor_work_areas, preserve fractional position/current size (or center), clamp via existing helpers, refuse window_protected, return observed rect+monitor info.
3. Register in __init__.py + policy.py group (same group as win_move_resize) — catalog 90→91; bump every count assert (test_catalog_count.py, test_gerald_tools.py, test_browser_observe.py, test_desktop_observe.py) and Dart tool_policy.dart catalog entry + test/agent_core_tools_test.dart count (Dart becomes 92).
4. Tests: off-Windows-safe unit tests for monitor math/fractional-position + focus-failure envelope; existing suites must stay green: python -m unittest discover -s tests from tools/ → 0 failures.
5. tools/README.md + AGENTS.md window-control section: document the foreground-lock workaround and win_move_to_monitor.

Report: diffs summary, test results verbatim, anything NOT done.
