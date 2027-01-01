"""Unit tests for ref-based desktop clicking (Invoke-first + move guard).

The observer runs inline over a fake provider and the real mouse sink is
replaced by a recorder, so nothing here touches a real cursor or real UIA.
"""

from __future__ import annotations

import os
import sys
import unittest

_TOOLS_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
if _TOOLS_DIR not in sys.path:
    sys.path.insert(0, _TOOLS_DIR)

from gerald_tools import desktop, desktop_observe as observe  # noqa: E402
from gerald_tools.desktop_observe import (  # noqa: E402
    DesktopError,
    DesktopObserver,
    RawElement,
    WindowInfo,
    WindowScan,
)
from gerald_tools.policy import PolicyConfig, PolicyError  # noqa: E402


def _elem(name="Save", *, rid=(1, 1), actions=("invoke",), enabled=True, rect=(10, 10, 40, 20)):
    return RawElement(
        role="button",
        name=name,
        rect=rect,
        hwnd=0,
        control_type=50000,
        enabled=enabled,
        focusable=True,
        parent=None,
        actions=tuple(actions),
        runtime_id=tuple(rid),
        element=f"raw:{name}",
    )


class FakeProvider:
    def __init__(self, elements=None):
        self.elements = list(elements if elements is not None else [_elem()])
        self.calls: list[str] = []
        self.invoke_error: list[BaseException] = []
        self.live_rect_value = (10, 10, 40, 20)
        self.live_rect_none = False
        self.foreground = 100
        self.window = WindowInfo(hwnd=100, title="Notepad", klass="Notepad", focused=True)

    def foreground_hwnd(self):
        return self.foreground

    def window_info(self, hwnd):
        return self.window if int(hwnd) == 100 else None

    def list_windows(self):
        return [self.window]

    def scan_window(self, hwnd, *, max_depth=8, cap=120, max_visited=4000):
        out = [RawElement(**{**e.__dict__, "hwnd": int(hwnd)}) for e in self.elements[:cap]]
        return WindowScan(elements=out, truncated=False, visited=len(out))

    def live_rect(self, element):
        self.calls.append("live_rect")
        if self.live_rect_none:
            return None
        return self.live_rect_value

    def is_alive(self, element):
        return True

    def invoke(self, element):
        self.calls.append("invoke")
        if self.invoke_error:
            raise self.invoke_error.pop(0)
        return None


class FakeMouse:
    def __init__(self):
        self.clicks: list[tuple] = []

    class _PG:
        FAILSAFE = False
        PAUSE = 0.0

        def __init__(self, sink):
            self.sink = sink

        def click(self, x=None, y=None, clicks=1, interval=0.0, button="left"):
            self.sink.clicks.append((x, y, clicks, button))

    def __call__(self):
        sink = self

        class _PG2:
            FAILSAFE = False
            PAUSE = 0.0

            def click(self, x=None, y=None, clicks=1, interval=0.0, button="left"):
                sink.clicks.append((x, y, clicks, button))

        return _PG2()


class _Base(unittest.TestCase):
    def setUp(self):
        self.cfg = PolicyConfig(allowed_roots=(os.getcwd(),), audit_enabled=False)
        self.provider = FakeProvider()
        self.observer = DesktopObserver(self.provider, inline=True)
        observe.set_observer_override(self.observer)
        self.mouse = FakeMouse()
        self._saved = (
            desktop._import_pyautogui,
            desktop._require_windows,
            desktop._window_from_point,
            desktop._belongs_to,
        )
        desktop._import_pyautogui = self.mouse  # type: ignore[assignment]
        # The actuation layer is wininput now: intercept it where the
        # production code looks it up (the module attribute, fresh per call).
        from gerald_tools import wininput as _wininput_mod
        self._wininput_saved = (_wininput_mod.click, _wininput_mod.move_to, _wininput_mod.scroll)
        def _fake_click(x=None, y=None, button="left", clicks=1, interval=0.05):
            self.mouse.clicks.append((x, y, clicks, button))
            return {"clicks": clicks, "button": button}
        _wininput_mod.click = _fake_click  # type: ignore[assignment]
        _wininput_mod.move_to = lambda x, y: None  # type: ignore[assignment]
        _wininput_mod.scroll = lambda amount: None  # type: ignore[assignment]
        desktop._require_windows = lambda: None  # type: ignore[assignment]
        # The pointer is always "inside the target window" unless a test says otherwise.
        desktop._window_from_point = lambda x, y: 100  # type: ignore[assignment]
        desktop._belongs_to = lambda expected, hit: int(hit) == int(expected)  # type: ignore[assignment]

    def tearDown(self):
        from gerald_tools import wininput as _wininput_mod
        (_wininput_mod.click, _wininput_mod.move_to, _wininput_mod.scroll) = self._wininput_saved
        (
            desktop._import_pyautogui,
            desktop._require_windows,
            desktop._window_from_point,
            desktop._belongs_to,
        ) = self._saved  # type: ignore[assignment]
        observe.set_observer_override(None)

    def observe_now(self):
        result = observe.desktop_observe(self.cfg)
        return result["elements"][0]["ref"]


class InvokeFirstTests(_Base):
    def test_invoke_preferred_when_pattern_available(self):
        ref = self.observe_now()
        result = desktop.input_mouse_click(self.cfg, ref=ref)
        self.assertTrue(result["ok"], result)
        self.assertEqual(result["via"], "invoke")
        self.assertEqual(result["action"], "invoke")
        self.assertEqual(self.mouse.clicks, [])  # the cursor never moved
        self.assertIn("invoke", self.provider.calls)

    def test_falls_back_to_mouse_center_when_no_invoke(self):
        self.provider.elements = [_elem("Text", actions=("value",))]
        ref = self.observe_now()
        result = desktop.input_mouse_click(self.cfg, ref=ref)
        self.assertEqual(result["via"], "mouse")
        self.assertEqual(self.mouse.clicks[-1][:2], (30, 20))
        self.assertNotIn("invoke", self.provider.calls)

    def test_prefer_mouse_skips_invoke(self):
        ref = self.observe_now()
        result = desktop.input_mouse_click(self.cfg, ref=ref, prefer="mouse")
        self.assertEqual(result["via"], "mouse")
        self.assertNotIn("invoke", self.provider.calls)
        self.assertEqual(self.mouse.clicks[-1][:2], (30, 20))

    def test_invoke_failure_falls_back_to_mouse(self):
        ref = self.observe_now()
        self.provider.invoke_error.append(DesktopError("invoke_failed", "refused"))
        result = desktop.input_mouse_click(self.cfg, ref=ref)
        self.assertEqual(result["via"], "mouse")

    def test_live_rect_used_not_cached_rect(self):
        ref = self.observe_now()
        self.provider.live_rect_value = (200, 300, 60, 20)
        result = desktop.input_mouse_click(self.cfg, ref=ref, prefer="mouse")
        self.assertEqual(self.mouse.clicks[-1][:2], (230, 310))
        self.assertEqual(result["ref"], ref)


class RefErrorTests(_Base):
    def test_force_required_for_disabled_element(self):
        self.provider.elements = [_elem(enabled=False)]
        ref = self.observe_now()
        with self.assertRaises(PolicyError) as ctx:
            desktop.input_mouse_click(self.cfg, ref=ref)
        self.assertEqual(ctx.exception.code, "element_disabled")
        result = desktop.input_mouse_click(self.cfg, ref=ref, force=True)
        self.assertEqual(result["via"], "invoke")

    def test_stale_ref_when_element_gone(self):
        ref = self.observe_now()
        self.provider.live_rect_none = True
        with self.assertRaises(PolicyError) as ctx:
            desktop.input_mouse_click(self.cfg, ref=ref, prefer="mouse")
        self.assertEqual(ctx.exception.code, "stale_ref")

    def test_stale_ref_when_hwnd_assertion_mismatches(self):
        ref = self.observe_now()
        with self.assertRaises(PolicyError) as ctx:
            desktop.input_mouse_click(self.cfg, ref=ref, hwnd=999)
        self.assertEqual(ctx.exception.code, "stale_ref")

    def test_stale_ref_for_unknown_ref(self):
        self.observe_now()
        with self.assertRaises(PolicyError) as ctx:
            desktop.input_mouse_click(self.cfg, ref="w999")
        self.assertEqual(ctx.exception.code, "stale_ref")

    def test_invoke_element_gone_maps_to_stale_ref(self):
        ref = self.observe_now()
        self.provider.invoke_error.append(DesktopError("stale_ref", "element not available"))
        with self.assertRaises(PolicyError) as ctx:
            desktop.input_mouse_click(self.cfg, ref=ref)
        self.assertEqual(ctx.exception.code, "stale_ref")

    def test_access_denied_maps_to_reason(self):
        ref = self.observe_now()
        self.provider.invoke_error.append(DesktopError("access_denied", "UIPI"))
        with self.assertRaises(PolicyError) as ctx:
            desktop.input_mouse_click(self.cfg, ref=ref)
        self.assertEqual(ctx.exception.code, "access_denied")

    def test_invalid_prefer_is_refused(self):
        ref = self.observe_now()
        with self.assertRaises(PolicyError) as ctx:
            desktop.input_mouse_click(self.cfg, ref=ref, prefer="teleport")
        self.assertEqual(ctx.exception.code, "invalid_argument")


class MoveGuardTests(_Base):
    def test_target_moved_guard_blocks_click(self):
        ref = self.observe_now()
        # Another window now covers the point the element used to occupy.
        desktop._window_from_point = lambda x, y: 4242  # type: ignore[assignment]
        with self.assertRaises(PolicyError) as ctx:
            desktop.input_mouse_click(self.cfg, ref=ref, prefer="mouse")
        self.assertEqual(ctx.exception.code, "target_moved")
        self.assertEqual(self.mouse.clicks, [])

    def test_move_guard_passes_when_target_still_owns_the_point(self):
        ref = self.observe_now()
        desktop._window_from_point = lambda x, y: 100  # type: ignore[assignment]
        result = desktop.input_mouse_click(self.cfg, ref=ref, prefer="mouse")
        self.assertEqual(result["via"], "mouse")
        self.assertEqual(len(self.mouse.clicks), 1)

    def test_belongs_to_shortcuts(self):
        saved = desktop._belongs_to
        desktop._belongs_to = self._saved[3]
        try:
            self.assertTrue(desktop._belongs_to(100, 100))
            self.assertFalse(desktop._belongs_to(100, 0))
        finally:
            desktop._belongs_to = saved


class BackCompatTests(_Base):
    def test_existing_xy_click_unchanged_when_ref_absent(self):
        result = desktop.input_mouse_click(self.cfg, x=5, y=7)
        self.assertEqual(result, {"x": 5, "y": 7, "button": "left", "clicks": 1})
        self.assertEqual(self.mouse.clicks[-1][:2], (5, 7))

    def test_click_without_coordinates_still_clicks_current_position(self):
        result = desktop.input_mouse_click(self.cfg)
        self.assertEqual(result["x"], None)
        self.assertEqual(self.mouse.clicks[-1][:2], (None, None))

    def test_button_validation_still_applies(self):
        with self.assertRaises(PolicyError) as ctx:
            desktop.input_mouse_click(self.cfg, x=1, y=2, button="mouse4")
        self.assertEqual(ctx.exception.code, "invalid_argument")


if __name__ == "__main__":  # pragma: no cover
    unittest.main()
