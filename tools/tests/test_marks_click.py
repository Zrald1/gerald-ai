"""Unit tests for mark-targeted clicking (``browser_click`` / ``desktop_click``).

Covers (sub plan §9):
* a mark with a live ref resolves to the ref path (``via: "mark_ref"``);
* a mark without a ref falls back to the rectangle centre
  (``via: "mark_rect_fallback"`` + ``ref_stale: true``);
* ``unknown_mark`` (with ``known_marks``) dispatches nothing;
* a mark from the wrong domain is rejected (``wrong_domain``);
* combining ``mark`` with ``ref``/``x``/``y`` is an ``invalid_argument``;
* the existing ``ref`` path is untouched (``via: "invoke"`` / ``"mouse"``);
* an OCR ``o*`` ref is never invoked (``unsupported_for_source``).
"""

from __future__ import annotations

import os
import shutil
import sys
import tempfile
import unittest

_TOOLS_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
if _TOOLS_DIR not in sys.path:
    sys.path.insert(0, _TOOLS_DIR)

from gerald_tools import browser, browser_bridge, desktop, desktop_observe as observe, marks  # noqa: E402
from gerald_tools.desktop_observe import (  # noqa: E402
    DesktopError,
    DesktopObserver,
    RawElement,
    WindowInfo,
    WindowScan,
)
from gerald_tools.policy import PolicyConfig, PolicyError  # noqa: E402


class FakeBridge:
    def __init__(self, envelope=None) -> None:
        self.calls: list[tuple[str, dict, float]] = []
        self.envelope = envelope or {"ok": True, "result": {"clicked": True}}
        self._status = {"connected": True, "running": True, "port": 43839}

    def status(self):
        return dict(self._status)

    def request_sync(self, method, params=None, *, timeout_s=20.0):
        self.calls.append((method, dict(params or {}), timeout_s))
        return self.envelope

    @property
    def last(self):
        return self.calls[-1] if self.calls else None


def _pair_disabled(config, *, force_refresh=False, timeout_s=None):
    return {"auto_paired": False, "outcome": "disabled", "reason": "auto_pair_disabled"}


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
        self.live_rect_value = (10, 10, 40, 20)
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
        return self.live_rect_value

    def is_alive(self, element):
        return True

    def invoke(self, element):
        self.calls.append("invoke")
        return None


class FakeMouse:
    def __init__(self):
        self.clicks: list[tuple] = []

    def __call__(self):
        sink = self

        class _PG:
            FAILSAFE = False
            PAUSE = 0.0

            def click(self, x=None, y=None, clicks=1, interval=0.0, button="left"):
                sink.clicks.append((x, y, clicks, button))

        return _PG()


class _Base(unittest.TestCase):
    def setUp(self):
        self.root = tempfile.mkdtemp(prefix="gerald_marks_click_")
        self.cfg = PolicyConfig(
            allowed_roots=(self.root,),
            audit_enabled=False,
            screenshot_dir=os.path.join(self.root, "shots"),
            browser_enabled=True,
            browser_port=43839,
            browser_max_text=4000,
        )
        marks.clear_tables()
        browser.set_bridge_override(None)
        browser.set_pairing_override(_pair_disabled)
        browser_bridge.set_session_silent_override(None)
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
        browser.set_bridge_override(None)
        browser.set_pairing_override(None)
        browser_bridge.set_session_silent_override(None)
        marks.clear_tables()
        shutil.rmtree(self.root, ignore_errors=True)

    def use(self, fake: FakeBridge) -> FakeBridge:
        browser.set_bridge_override(fake)  # type: ignore[arg-type]
        return fake


class BrowserMarkClickTests(_Base):
    def _table(self, marks_id: str, entries: dict) -> None:
        marks.store_table(marks_id, {"domain": "browser", "marks": entries})

    def test_mark_with_ref_uses_the_ref_path(self) -> None:
        fake = self.use(FakeBridge())
        self._table("m1", {"2": {"ref": "e17@3", "rect": [10, 10, 40, 20], "point": {"x": 30, "y": 20}, "source": "browser"}})
        result = browser.browser_click(self.cfg, mark=2, marks_id="m1")
        self.assertTrue(result["ok"], result)
        method, params, _ = fake.last
        self.assertEqual(method, "click")
        self.assertEqual(params, {"ref": "e17@3"})
        self.assertEqual(result["result"]["via"], "mark_ref")
        self.assertEqual(result["result"]["mark"], 2)
        self.assertEqual(result["result"]["marks_id"], "m1")
        self.assertNotIn("ref_stale", result["result"])

    def test_mark_without_ref_falls_back_to_rect_center(self) -> None:
        fake = self.use(FakeBridge())
        self._table("m2", {"1": {"ref": None, "rect": [10, 20, 100, 40], "point": {"x": 60, "y": 40}, "source": "browser"}})
        result = browser.browser_click(self.cfg, mark=1, marks_id="m2")
        self.assertTrue(result["ok"], result)
        params = fake.last[1]
        self.assertEqual(params, {"x": 60, "y": 40})
        self.assertEqual(result["result"]["via"], "mark_rect_fallback")
        self.assertIs(result["result"]["ref_stale"], True)

    def test_unknown_mark_dispatches_nothing(self) -> None:
        fake = self.use(FakeBridge())
        self._table("m3", {"1": {"ref": "e1@1", "rect": [0, 0, 10, 10], "source": "browser"}})
        result = browser.browser_click(self.cfg, mark=7, marks_id="m3")
        self.assertFalse(result["ok"])
        self.assertEqual(result["reason"], "unknown_mark")
        self.assertEqual(result["known_marks"], [1])
        self.assertEqual(fake.calls, [])

    def test_unknown_marks_id_dispatches_nothing(self) -> None:
        fake = self.use(FakeBridge())
        result = browser.browser_click(self.cfg, mark=1, marks_id="nope")
        self.assertFalse(result["ok"])
        self.assertEqual(result["reason"], "unknown_mark")
        self.assertEqual(fake.calls, [])

    def test_wrong_domain_is_rejected(self) -> None:
        fake = self.use(FakeBridge())
        marks.store_table("m4", {"domain": "desktop", "marks": {"1": {"ref": "w1", "rect": [0, 0, 10, 10]}}})
        result = browser.browser_click(self.cfg, mark=1, marks_id="m4")
        self.assertFalse(result["ok"])
        self.assertEqual(result["reason"], "wrong_domain")
        self.assertEqual(result["marks_domain"], "desktop")
        self.assertEqual(fake.calls, [])

    def test_mark_is_mutually_exclusive_with_ref_and_coords(self) -> None:
        fake = self.use(FakeBridge())
        self._table("m5", {"1": {"ref": "e1@1", "rect": [0, 0, 10, 10], "source": "browser"}})
        with self.assertRaises(PolicyError) as ctx:
            browser.browser_click(self.cfg, mark=1, marks_id="m5", ref="e2@2")
        self.assertEqual(ctx.exception.code, "invalid_argument")
        with self.assertRaises(PolicyError) as ctx:
            browser.browser_click(self.cfg, mark=1, marks_id="m5", x=1, y=2)
        self.assertEqual(ctx.exception.code, "invalid_argument")
        self.assertEqual(fake.calls, [])

    def test_mark_requires_marks_id(self) -> None:
        self.use(FakeBridge())
        with self.assertRaises(PolicyError) as ctx:
            browser.browser_click(self.cfg, mark=1)
        self.assertEqual(ctx.exception.code, "invalid_argument")

    def test_trusted_still_travels_with_a_mark_click(self) -> None:
        fake = self.use(FakeBridge())
        self._table("m6", {"1": {"ref": "e4@1", "rect": [0, 0, 10, 10], "source": "browser"}})
        browser.browser_click(self.cfg, mark=1, marks_id="m6", trusted=True)
        self.assertEqual(fake.last[1], {"ref": "e4@1", "trusted": True})

    def test_existing_ref_path_is_unchanged(self) -> None:
        fake = self.use(FakeBridge())
        result = browser.browser_click(self.cfg, ref="e17@3")
        self.assertTrue(result["ok"])
        self.assertEqual(fake.last[1], {"ref": "e17@3"})
        self.assertNotIn("via", result.get("result", {}))

    def test_possibly_ignored_passes_through(self) -> None:
        self.use(FakeBridge({"ok": True, "result": {"clicked": True, "possibly_ignored": True}}))
        marks.store_table("m7", {"domain": "browser", "marks": {"1": {"ref": "e1@1", "rect": [0, 0, 10, 10]}}})
        result = browser.browser_click(self.cfg, mark=1, marks_id="m7")
        self.assertIs(result["result"]["possibly_ignored"], True)
        self.assertEqual(result["result"]["via"], "mark_ref")


class DesktopMarkClickTests(_Base):
    def _table(self, marks_id: str, entries: dict) -> None:
        marks.store_table(marks_id, {"domain": "desktop", "marks": entries})

    def test_mark_with_live_ref_invokes(self) -> None:
        observe.desktop_observe(self.cfg)
        self._table("d1", {"1": {"ref": "w1", "rect": [10, 10, 40, 20], "point": {"x": 30, "y": 20}, "source": "uia"}})
        result = desktop.input_mouse_click(self.cfg, mark=1, marks_id="d1")
        self.assertTrue(result["ok"], result)
        self.assertEqual(result["via"], "mark_ref")
        self.assertEqual(result["mark"], 1)
        self.assertEqual(result["marks_id"], "d1")
        self.assertEqual(self.mouse.clicks, [])  # invoke, not mouse
        self.assertIn("invoke", self.provider.calls)

    def test_mark_without_ref_clicks_the_rect_center(self) -> None:
        self._table("d2", {"1": {"ref": None, "rect": [50, 60, 40, 20], "point": {"x": 70, "y": 70}, "source": "uia"}})
        result = desktop.input_mouse_click(self.cfg, mark=1, marks_id="d2")
        self.assertTrue(result["ok"], result)
        self.assertEqual(self.mouse.clicks[-1][:2], (70, 70))
        self.assertEqual(result["via"], "mark_rect_fallback")
        self.assertIs(result["ref_stale"], True)

    def test_stale_mark_ref_falls_back_to_the_rect(self) -> None:
        observe.desktop_observe(self.cfg)
        self._table("d3", {"1": {"ref": "w999", "rect": [50, 60, 40, 20], "point": {"x": 70, "y": 70}, "source": "uia"}})
        result = desktop.input_mouse_click(self.cfg, mark=1, marks_id="d3")
        self.assertTrue(result["ok"], result)
        self.assertEqual(self.mouse.clicks[-1][:2], (70, 70))
        self.assertEqual(result["via"], "mark_rect_fallback")
        self.assertIs(result["ref_stale"], True)

    def test_unknown_mark_returns_envelope_and_clicks_nothing(self) -> None:
        self._table("d4", {"1": {"ref": "w1", "rect": [0, 0, 10, 10], "source": "uia"}})
        result = desktop.input_mouse_click(self.cfg, mark=4, marks_id="d4")
        self.assertFalse(result["ok"])
        self.assertEqual(result["reason"], "unknown_mark")
        self.assertEqual(result["known_marks"], [1])
        self.assertEqual(self.mouse.clicks, [])

    def test_wrong_domain_rejected(self) -> None:
        marks.store_table("d5", {"domain": "browser", "marks": {"1": {"ref": "e1@1", "rect": [0, 0, 10, 10]}}})
        result = desktop.input_mouse_click(self.cfg, mark=1, marks_id="d5")
        self.assertFalse(result["ok"])
        self.assertEqual(result["reason"], "wrong_domain")
        self.assertEqual(self.mouse.clicks, [])

    def test_mark_mutually_exclusive_with_ref(self) -> None:
        observe.desktop_observe(self.cfg)
        self._table("d6", {"1": {"ref": "w1", "rect": [0, 0, 10, 10], "source": "uia"}})
        with self.assertRaises(PolicyError) as ctx:
            desktop.input_mouse_click(self.cfg, mark=1, marks_id="d6", ref="w1")
        self.assertEqual(ctx.exception.code, "invalid_argument")

    def test_ocr_ref_is_never_invoked(self) -> None:
        observe.desktop_observe(self.cfg)
        result = desktop.input_mouse_click(self.cfg, ref="o3")
        self.assertFalse(result["ok"])
        self.assertEqual(result["reason"], "unsupported_for_source")
        self.assertEqual(result["error"]["code"], "unsupported_for_source")
        self.assertIs(result["invoke_allowed"], False)
        self.assertEqual(result["source"], "ocr")
        self.assertEqual(self.mouse.clicks, [])

    def test_legacy_xy_click_is_unchanged(self) -> None:
        result = desktop.input_mouse_click(self.cfg, x=5, y=7)
        self.assertEqual(result, {"x": 5, "y": 7, "button": "left", "clicks": 1})

    def test_legacy_stale_ref_still_raises(self) -> None:
        observe.desktop_observe(self.cfg)
        with self.assertRaises(PolicyError) as ctx:
            desktop.input_mouse_click(self.cfg, ref="w999")
        self.assertEqual(ctx.exception.code, "stale_ref")


class DesktopOcrRefTests(_Base):
    """OCR pseudo-elements: no invoke, rect-centre mouse, honest envelope."""

    def test_invoke_on_ocr_ref_is_unsupported_for_source(self) -> None:
        observer = self.observer
        with self.assertRaises(DesktopError) as ctx:
            observer.plan_click("o1")
        self.assertEqual(ctx.exception.reason, "unsupported_for_source")

    def test_mouse_on_unknown_ocr_ref_is_stale(self) -> None:
        with self.assertRaises(DesktopError) as ctx:
            self.observer.plan_click("o1", prefer="mouse")
        self.assertEqual(ctx.exception.reason, "stale_ref")

    def test_remembered_ocr_rect_clicks_its_centre(self) -> None:
        self.observer._ocr_remember(
            [{"ref": "o1", "rect": [100, 200, 60, 20], "name": "File"}], 100
        )
        plan = self.observer.plan_click("o1", prefer="mouse")
        self.assertEqual(plan.action, "mouse")
        self.assertEqual((plan.x, plan.y), (130, 210))
        self.assertEqual(plan.via, "mouse")

    def test_ocr_ref_expires_on_next_observe(self) -> None:
        self.observer._ocr_remember(
            [{"ref": "o1", "rect": [100, 200, 60, 20], "name": "File"}], 100
        )
        self.assertIsNotNone(self.observer.ocr_rect("o1"))
        self.observer._ocr_drop()
        self.assertIsNone(self.observer.ocr_rect("o1"))

    def test_is_ocr_ref_recognises_only_o_digits(self) -> None:
        self.assertTrue(observe.is_ocr_ref("o1"))
        self.assertTrue(observe.is_ocr_ref("o42"))
        self.assertFalse(observe.is_ocr_ref("w1"))
        self.assertFalse(observe.is_ocr_ref("o"))
        self.assertFalse(observe.is_ocr_ref("open"))
        self.assertFalse(observe.is_ocr_ref(None))


if __name__ == "__main__":  # pragma: no cover
    unittest.main()
