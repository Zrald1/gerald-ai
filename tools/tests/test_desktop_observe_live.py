"""Live smoke for real UI Automation (Windows, opt-in).

Skipped unless ``GERALD_LIVE_UIA=1``.  Requires ``pip install uiautomation``
(2.0.29) in the daemon venv.  These tests drive the *real* STA observer thread,
the real cache request and the real event subscriptions against whatever
window is on screen, so they assert only bounded, environment-tolerant facts.
"""

from __future__ import annotations

import os
import sys
import unittest

_TOOLS_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
if _TOOLS_DIR not in sys.path:
    sys.path.insert(0, _TOOLS_DIR)

LIVE = os.environ.get("GERALD_LIVE_UIA") == "1" and sys.platform == "win32"

if LIVE:  # pragma: no cover - only on a real Windows desktop
    from gerald_tools import desktop, desktop_observe as observe
    from gerald_tools.policy import PolicyConfig, PolicyError


@unittest.skipUnless(LIVE, "set GERALD_LIVE_UIA=1 on a Windows desktop")
class LiveObserveTests(unittest.TestCase):  # pragma: no cover - live only
    @classmethod
    def setUpClass(cls):
        cls.cfg = PolicyConfig(allowed_roots=(os.getcwd(),), audit_enabled=False)
        observe.reset_observer()

    @classmethod
    def tearDownClass(cls):
        observe.reset_observer()

    def test_focused_scan_is_fast_and_indexed(self):
        import time

        result = observe.desktop_observe(self.cfg, scope="focused")
        self.assertTrue(result["ok"], result)
        self.assertIn("epoch", result)
        self.assertIn("window", result)
        if not result.get("empty"):
            first = result["elements"][0]
            for key in ("ref", "role", "name", "rect", "enabled", "actions"):
                self.assertIn(key, first)
            self.assertTrue(first["ref"].startswith("w"))
        # Cache-hit pull must be effectively free.
        start = time.perf_counter()
        again = observe.desktop_observe(self.cfg, since_epoch=result["epoch"])
        elapsed_ms = (time.perf_counter() - start) * 1000.0
        self.assertIs(again["changed"], False)
        self.assertLess(elapsed_ms, 300.0)

    def test_desktop_scope_lists_windows_within_budget(self):
        result = observe.desktop_observe(self.cfg, scope="desktop", max_elements=40)
        self.assertTrue(result["ok"], result)
        self.assertGreaterEqual(len(result["windows"]), 1)
        self.assertLessEqual(result["element_count"], 40)
        self.assertIn("foreground_hwnd", result)

    def test_wait_ms_long_poll_does_not_hang_the_sta_thread(self):
        first = observe.desktop_observe(self.cfg, scope="focused")
        result = observe.desktop_observe(
            self.cfg, scope="focused", since_epoch=first["epoch"], wait_ms=300
        )
        self.assertTrue(result["ok"], result)
        self.assertIn("changed", result)

    def test_ref_click_prefers_invoke(self):
        result = observe.desktop_observe(self.cfg, scope="focused", max_elements=40)
        invokable = [e for e in result["elements"] if "invoke" in e["actions"] and e["enabled"]]
        if not invokable:
            self.skipTest("no invokable element in the foreground window")
        ref = invokable[0]["ref"]
        try:
            out = desktop.input_mouse_click(self.cfg, ref=ref)
        except PolicyError as exc:
            # Honest refusals are acceptable outcomes on a live desktop.
            self.assertIn(exc.code, {"stale_ref", "access_denied", "target_moved", "element_disabled"})
            return
        self.assertTrue(out["ok"], out)
        self.assertIn(out["via"], {"invoke", "mouse"})

    def test_unknown_ref_is_stale(self):
        observe.desktop_observe(self.cfg, scope="focused")
        with self.assertRaises(PolicyError) as ctx:
            desktop.input_mouse_click(self.cfg, ref="w999999")
        self.assertEqual(ctx.exception.code, "stale_ref")

    def test_window_scope_with_bad_hwnd(self):
        with self.assertRaises(PolicyError) as ctx:
            observe.desktop_observe(self.cfg, scope="window", hwnd=1)
        self.assertIn(ctx.exception.code, {"window_not_found", "access_denied"})


if __name__ == "__main__":  # pragma: no cover
    unittest.main()
