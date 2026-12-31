"""Focused tests for the desktop/browser window-control tool surface.

Run with::

    python -m unittest tools.tests.test_window_control
"""

from __future__ import annotations

import os
import shutil
import sys
import tempfile
import unittest
from unittest import mock

_TOOLS_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
if _TOOLS_DIR not in sys.path:
    sys.path.insert(0, _TOOLS_DIR)

from gerald_tools import browser, browser_bridge, desktop  # noqa: E402
from gerald_tools.policy import PolicyConfig, PolicyError  # noqa: E402


class _FakeGui:
    """Minimal stand-in for ``win32gui`` so window tools stay unit-testable."""

    def __init__(self, hwnds=None, classes=None, states=None, rects=None) -> None:
        self.hwnds = set(hwnds if hwnds is not None else [101])
        self.classes = dict(classes or {})
        self.states = dict(states or {})
        self.rects = dict(rects or {})
        self.calls: list[tuple] = []
        self.shown: list[tuple[int, int]] = []
        self.positions: list[tuple] = []
        self.foreground = 101

    # ---- window queries -------------------------------------------------
    def IsWindow(self, hwnd):
        return int(hwnd) in self.hwnds

    def IsWindowVisible(self, hwnd):
        return bool(self.states.get(int(hwnd), {}).get("visible", True))

    def IsIconic(self, hwnd):
        return bool(self.states.get(int(hwnd), {}).get("minimized", False))

    def IsZoomed(self, hwnd):
        return bool(self.states.get(int(hwnd), {}).get("maximized", False))

    def GetWindowText(self, hwnd):
        return self.states.get(int(hwnd), {}).get("title", "Fake Window")

    def GetClassName(self, hwnd):
        return self.classes.get(int(hwnd), "Notepad")

    def GetWindowRect(self, hwnd):
        rect = self.rects.get(int(hwnd), (0, 0, 400, 300))
        return rect

    def GetForegroundWindow(self):
        return self.foreground

    def EnumWindows(self, callback, extra):
        for hwnd in sorted(self.hwnds):
            callback(hwnd, extra)

    # ---- mutations ------------------------------------------------------
    def ShowWindow(self, hwnd, command):
        self.shown.append((int(hwnd), int(command)))
        state = self.states.setdefault(int(hwnd), {})
        if int(command) == 6:  # SW_MINIMIZE
            state["minimized"] = True
            state["maximized"] = False
        elif int(command) == 3:  # SW_MAXIMIZE
            state["maximized"] = True
            state["minimized"] = False
        elif int(command) == 9:  # SW_RESTORE
            state["minimized"] = False
            state["maximized"] = False
        return True

    def SetWindowPos(self, hwnd, insert_after, left, top, width, height, flags):
        self.positions.append((int(hwnd), int(left), int(top), int(width), int(height), int(flags)))
        self.rects[int(hwnd)] = (int(left), int(top), int(left) + int(width), int(top) + int(height))
        return True


_WORK = desktop._as_rect(0, 0, 1920, 1040)


class DesktopPureMathTests(unittest.TestCase):
    def test_split_work_area_halves_and_ratio(self) -> None:
        left, right = desktop._split_work_area(_WORK, 0.5, "left")
        self.assertEqual(left["left"], 0)
        self.assertEqual(left["top"], 0)
        self.assertEqual(left["height"], 1040)
        self.assertLessEqual(left["width"] + right["width"], 1920)
        self.assertGreater(right["left"], left["width"] - 1)
        self.assertEqual(right["left"] + right["width"], 1920)

        # side="right" puts the first (ratio) slice on the right.
        first, second = desktop._split_work_area(_WORK, 0.5, "right")
        self.assertEqual(first["left"], right["left"])
        self.assertEqual(second["left"], 0)

        # ratio is clamped to 0.25..0.75.
        narrow, wide = desktop._split_work_area(_WORK, 0.01, "left")
        self.assertGreater(narrow["width"], 0)
        self.assertLess(narrow["width"], wide["width"])
        clamped, _ = desktop._split_work_area(_WORK, 0.01, "left")
        quarter, _ = desktop._split_work_area(_WORK, 0.25, "left")
        self.assertEqual(clamped["width"], quarter["width"])

    def test_clamp_rect_respects_minimum_and_area(self) -> None:
        tiny = desktop._clamp_rect(desktop._as_rect(-500, -500, 10, 10), _WORK)
        self.assertEqual(tiny, desktop._as_rect(0, 0, desktop.MIN_WINDOW_WIDTH, desktop.MIN_WINDOW_HEIGHT))
        huge = desktop._clamp_rect(desktop._as_rect(0, 0, 99999, 99999), _WORK)
        self.assertEqual(huge["width"], 1920)
        self.assertEqual(huge["height"], 1040)
        # Origin is pulled back inside the area.
        offscreen = desktop._clamp_rect(desktop._as_rect(5000, 5000, 400, 300), _WORK)
        self.assertEqual(offscreen["left"] + offscreen["width"], 1920)
        self.assertEqual(offscreen["top"] + offscreen["height"], 1040)

    def test_snap_rect_region_bounds(self) -> None:
        self.assertEqual(
            desktop._snap_rect(_WORK, "left"),
            desktop._as_rect(0, 0, 960, 1040),
        )
        self.assertEqual(
            desktop._snap_rect(_WORK, "right"),
            desktop._as_rect(960, 0, 960, 1040),
        )
        self.assertEqual(desktop._snap_rect(_WORK, "top")["height"], 520)
        self.assertEqual(desktop._snap_rect(_WORK, "bottom")["top"], 520)
        self.assertEqual(
            desktop._snap_rect(_WORK, "top_left"),
            desktop._as_rect(0, 0, 960, 520),
        )
        self.assertEqual(
            desktop._snap_rect(_WORK, "bottom_right"),
            desktop._as_rect(960, 520, 960, 520),
        )
        self.assertEqual(desktop._snap_rect(_WORK, "maximize"), _WORK)
        centre = desktop._snap_rect(_WORK, "center")
        self.assertEqual(centre["width"], int(round(1920 * 0.6)))
        self.assertEqual(centre["left"], (1920 - centre["width"]) // 2)

    def test_every_documented_position_is_supported(self) -> None:
        for position in desktop.WIN_SNAP_POSITIONS:
            rect = desktop._snap_rect(_WORK, position)
            self.assertGreater(rect["width"], 0, position)
            self.assertGreater(rect["height"], 0, position)
            self.assertGreaterEqual(rect["left"], _WORK["left"], position)
            self.assertGreaterEqual(rect["top"], _WORK["top"], position)
        with self.assertRaises(PolicyError) as cm:
            desktop._snap_rect(_WORK, "diagonal")
        self.assertEqual(cm.exception.code, "invalid_argument")


class DesktopToolTests(unittest.TestCase):
    def setUp(self) -> None:
        self.root = tempfile.mkdtemp(prefix="gerald_win_test_")
        self.cfg = PolicyConfig(allowed_roots=(self.root,), audit_enabled=False)

    def tearDown(self) -> None:
        shutil.rmtree(self.root, ignore_errors=True)

    def _patch(self, gui: _FakeGui, win32con=None):
        con = win32con or type(
            "Con",
            (),
            {
                "SW_MINIMIZE": 6,
                "SW_MAXIMIZE": 3,
                "SW_RESTORE": 9,
                "SWP_NOZORDER": 4,
                "SWP_NOACTIVATE": 16,
            },
        )
        return mock.patch.object(desktop, "_import_win32gui", return_value=(gui, con))

    def test_screen_work_area_falls_back_to_screen_size(self) -> None:
        with mock.patch.object(desktop, "_require_windows", return_value=None), mock.patch.object(
            desktop, "_monitor_work_areas", side_effect=PolicyError("dependency_missing", "no pywin32")
        ), mock.patch.object(desktop, "screen_size", return_value={"width": 1280, "height": 720}):
            result = desktop.screen_work_area(self.cfg)
        self.assertTrue(result["ok"])
        self.assertTrue(result["fallback"])
        self.assertEqual(
            (result["left"], result["top"], result["width"], result["height"]),
            (0, 0, 1280, 720),
        )
        self.assertEqual(result["monitors"], [{"left": 0, "top": 0, "width": 1280, "height": 720, "primary": True}])

    def test_screen_work_area_primary_and_monitors(self) -> None:
        monitors = [
            {"left": 1920, "top": 0, "width": 1280, "height": 1024, "primary": False},
            {"left": 0, "top": 0, "width": 1920, "height": 1040, "primary": True},
        ]
        with mock.patch.object(desktop, "_require_windows", return_value=None), mock.patch.object(
            desktop, "_monitor_work_areas", return_value=monitors
        ):
            result = desktop.screen_work_area(self.cfg)
        self.assertTrue(result["ok"])
        self.assertFalse(result["fallback"])
        self.assertEqual((result["left"], result["top"], result["width"], result["height"]), (0, 0, 1920, 1040))
        self.assertEqual(result["monitor_count"], 2)
        self.assertTrue(result["monitors"][0]["primary"])

    def test_win_get_reports_observed_state(self) -> None:
        gui = _FakeGui(hwnds=[101], states={101: {"title": "Notes", "minimized": True}})
        with self._patch(gui):
            result = desktop.win_get(self.cfg, 101)
        self.assertTrue(result["ok"])
        self.assertEqual(result["hwnd"], 101)
        self.assertEqual(result["title"], "Notes")
        self.assertTrue(result["minimized"])
        self.assertFalse(result["maximized"])
        self.assertTrue(result["visible"])
        self.assertTrue(result["foreground"])
        self.assertEqual(result["width"], 400)

    def test_win_get_rejects_missing_and_bad_hwnd(self) -> None:
        gui = _FakeGui(hwnds=[101])
        with self._patch(gui):
            with self.assertRaises(PolicyError) as cm:
                desktop.win_get(self.cfg, 999)
            self.assertEqual(cm.exception.code, "window_not_found")
            with self.assertRaises(PolicyError) as cm:
                desktop.win_get(self.cfg, "not-an-int")
            self.assertEqual(cm.exception.code, "invalid_argument")

    def test_win_move_resize_restores_clamps_and_reports(self) -> None:
        gui = _FakeGui(hwnds=[101], states={101: {"maximized": True}})
        with self._patch(gui):
            result = desktop.win_move_resize(self.cfg, 101, left=-100, top=5, width=50, height=50)
        self.assertTrue(result["ok"])
        # Restored before moving.
        self.assertEqual(gui.shown, [(101, 9)])
        self.assertEqual(result["minimized"], False)
        self.assertEqual(result["maximized"], False)
        hwnd, left, top, width, height, flags = gui.positions[-1]
        self.assertEqual(hwnd, 101)
        self.assertGreaterEqual(width, desktop.MIN_WINDOW_WIDTH)
        self.assertGreaterEqual(height, desktop.MIN_WINDOW_HEIGHT)
        self.assertEqual(flags, 4 | 16)
        self.assertEqual(result["width"], width)
        self.assertEqual(result["requested"]["width"], width)

    def test_win_move_resize_requires_a_bound(self) -> None:
        gui = _FakeGui(hwnds=[101])
        with self._patch(gui):
            with self.assertRaises(PolicyError) as cm:
                desktop.win_move_resize(self.cfg, 101)
            self.assertEqual(cm.exception.code, "invalid_argument")
            with self.assertRaises(PolicyError) as cm:
                desktop.win_move_resize(self.cfg, 101, width=0)
            self.assertEqual(cm.exception.code, "invalid_argument")

    def test_protected_shell_windows_are_refused(self) -> None:
        for klass in ("Progman", "WorkerW", "Shell_TrayWnd"):
            gui = _FakeGui(hwnds=[7], classes={7: klass})
            with self._patch(gui):
                for call in (
                    lambda: desktop.win_move_resize(self.cfg, 7, left=0, top=0),
                    lambda: desktop.win_show_state(self.cfg, 7, "minimize"),
                    lambda: desktop.win_snap(self.cfg, 7, "left"),
                    lambda: desktop.desktop_arrange(self.cfg, 7, 8),
                ):
                    with self.assertRaises(PolicyError) as cm:
                        call()
                    self.assertEqual(cm.exception.code, "window_protected", klass)
            # Nothing was moved.
            self.assertEqual(gui.positions, [])
            self.assertEqual(gui.shown, [])

    def test_win_show_state_minimize_maximize_restore(self) -> None:
        gui = _FakeGui(hwnds=[101])
        with self._patch(gui):
            minimized = desktop.win_show_state(self.cfg, 101, "minimize")
            self.assertEqual(minimized["state"], "minimized")
            self.assertTrue(minimized["minimized"])
            self.assertEqual(minimized["requested_state"], "minimize")
            maximized = desktop.win_show_state(self.cfg, 101, "maximize")
            self.assertEqual(maximized["state"], "maximized")
            restored = desktop.win_show_state(self.cfg, 101, "restore")
            self.assertEqual(restored["state"], "normal")
            with self.assertRaises(PolicyError) as cm:
                desktop.win_show_state(self.cfg, 101, "explode")
            self.assertEqual(cm.exception.code, "invalid_argument")

    def test_win_snap_uses_monitor_work_area(self) -> None:
        gui = _FakeGui(hwnds=[101], states={101: {"maximized": True}})
        with self._patch(gui), mock.patch.object(
            desktop, "_work_area_for_window", return_value=dict(_WORK)
        ), mock.patch.object(desktop, "_primary_work_area", return_value=dict(_WORK)):
            result = desktop.win_snap(self.cfg, 101, "right")
        self.assertTrue(result["ok"])
        self.assertEqual(result["position"], "right")
        self.assertEqual(result["state"], "normal")
        self.assertEqual(result["target"], desktop._as_rect(960, 0, 960, 1040))
        self.assertEqual(result["work_area"], _WORK)
        self.assertEqual(gui.shown, [(101, 9)])  # restored first
        # `side` is accepted as an alias, and disagreement is refused.
        gui2 = _FakeGui(hwnds=[101])
        with self._patch(gui2), mock.patch.object(
            desktop, "_work_area_for_window", return_value=dict(_WORK)
        ):
            aliased = desktop.win_snap(self.cfg, 101, side="left")
            self.assertEqual(aliased["position"], "left")
            with self.assertRaises(PolicyError) as cm:
                desktop.win_snap(self.cfg, 101, position="left", side="right")
            self.assertEqual(cm.exception.code, "invalid_argument")
            with self.assertRaises(PolicyError) as cm:
                desktop.win_snap(self.cfg, 101)
            self.assertEqual(cm.exception.code, "invalid_argument")

    def test_win_snap_maximize_uses_native_state(self) -> None:
        gui = _FakeGui(hwnds=[101])
        with self._patch(gui):
            result = desktop.win_snap(self.cfg, 101, "maximize")
        self.assertEqual(result["position"], "maximize")
        self.assertEqual(result["state"], "maximized")
        self.assertEqual(gui.shown, [(101, 3)])
        self.assertEqual(gui.positions, [])

    def test_desktop_arrange_two_windows(self) -> None:
        gui = _FakeGui(hwnds=[101, 202], states={202: {"minimized": True}})
        with self._patch(gui), mock.patch.object(desktop, "_primary_work_area", return_value=dict(_WORK)):
            result = desktop.desktop_arrange(self.cfg, 101, 202, ratio=0.5)
        self.assertTrue(result["ok"])
        self.assertEqual(result["ratio"], 0.5)
        self.assertEqual(result["work_area"], _WORK)
        self.assertEqual(result["left"]["hwnd"], 101)
        self.assertEqual(result["right"]["hwnd"], 202)
        # Both windows were placed; the minimized one was restored first.
        self.assertIn((202, 9), gui.shown)
        self.assertEqual(len(gui.positions), 2)
        self.assertLess(result["left"]["width"], 1000)
        self.assertLessEqual(result["left"]["left"] + result["left"]["width"], result["right"]["left"])

    def test_desktop_arrange_ratio_is_clamped_and_same_hwnd_refused(self) -> None:
        gui = _FakeGui(hwnds=[101, 202])
        with self._patch(gui), mock.patch.object(desktop, "_primary_work_area", return_value=dict(_WORK)):
            result = desktop.desktop_arrange(self.cfg, 101, 202, ratio=0.99)
            self.assertEqual(result["ratio"], 0.75)
            with self.assertRaises(PolicyError) as cm:
                desktop.desktop_arrange(self.cfg, 101, 101)
            self.assertEqual(cm.exception.code, "invalid_argument")
            with self.assertRaises(PolicyError) as cm:
                desktop.desktop_arrange(self.cfg, 101, 202, ratio="wide")
            self.assertEqual(cm.exception.code, "invalid_argument")

    def test_desktop_arrange_picks_second_window_when_omitted(self) -> None:
        gui = _FakeGui(hwnds=[101, 303], classes={101: "Notepad", 303: "Chrome_WidgetWin_1"})
        with self._patch(gui), mock.patch.object(desktop, "_primary_work_area", return_value=dict(_WORK)):
            result = desktop.desktop_arrange(self.cfg, 101)
        self.assertEqual(result["right"]["hwnd"], 303)

    def test_desktop_arrange_without_second_window_is_honest(self) -> None:
        gui = _FakeGui(hwnds=[101])
        with self._patch(gui), mock.patch.object(desktop, "_primary_work_area", return_value=dict(_WORK)):
            with self.assertRaises(PolicyError) as cm:
                desktop.desktop_arrange(self.cfg, 101)
            self.assertEqual(cm.exception.code, "window_not_found")


class _FakeBridge:
    def __init__(self, envelope=None) -> None:
        self.calls: list[tuple[str, dict, float]] = []
        self.envelope = envelope or {"ok": True, "result": {}}

    def status(self):
        return {"connected": True, "running": True, "port": 43839}

    def request_sync(self, method, params=None, *, timeout_s=20.0):
        self.calls.append((method, dict(params or {}), timeout_s))
        envelope = self.envelope
        if isinstance(envelope, dict) and "by_method" in envelope:
            envelope = envelope["by_method"].get(method, {"ok": True, "result": {}})
        return envelope

    @property
    def last(self):
        return self.calls[-1] if self.calls else None


def _pair_disabled(config, *, force_refresh=False, timeout_s=None):
    return {"auto_paired": False, "outcome": "disabled", "reason": "auto_pair_disabled"}


class BrowserWindowToolTests(unittest.TestCase):
    def setUp(self) -> None:
        self.root = tempfile.mkdtemp(prefix="gerald_bwin_test_")
        self.cfg = PolicyConfig(
            allowed_roots=(self.root,),
            audit_enabled=False,
            browser_enabled=True,
            browser_token_file=os.path.join(self.root, "token.txt"),
        )
        browser.set_bridge_override(None)
        browser.set_pairing_override(_pair_disabled)

    def tearDown(self) -> None:
        browser.set_bridge_override(None)
        browser.set_pairing_override(None)
        shutil.rmtree(self.root, ignore_errors=True)

    def _use(self, envelope=None) -> _FakeBridge:
        fake = _FakeBridge(envelope)
        browser.set_bridge_override(fake)  # type: ignore[arg-type]
        return fake

    def test_every_new_tool_has_a_bridge_method(self) -> None:
        expected = {
            "browser_list_windows": "list_windows",
            "browser_get_window": "get_window",
            "browser_get_tab_metrics": "tab_metrics",
            "browser_window_update": "window_update",
            "browser_window_create": "window_create",
            "browser_detach_tabs": "detach_tabs",
            "browser_move_tab": "move_tab",
            "browser_focus_window": "focus_window",
            "browser_restore_windows": "restore_windows",
            "browser_window_close": "window_close",
            "browser_workspace_arrange": "workspace_arrange",
        }
        for tool, method in expected.items():
            self.assertEqual(browser.BROWSER_TOOL_METHODS.get(tool), method, tool)
            self.assertTrue(callable(getattr(browser, tool, None)), tool)
            self.assertIn(method, browser_bridge.ALL_METHODS, method)
        for method in ("list_windows", "get_window", "tab_metrics"):
            self.assertIn(method, browser_bridge.READ_ONLY_METHODS, method)
        for method in (
            "window_update",
            "window_create",
            "detach_tabs",
            "move_tab",
            "focus_window",
            "restore_windows",
            "window_close",
            "workspace_arrange",
        ):
            self.assertIn(method, browser_bridge.MUTATING_METHODS, method)

    def test_list_windows_projects_bounded_geometry_only(self) -> None:
        fake = self._use(
            {
                "ok": True,
                "result": {
                    "windows": [
                        {
                            "id": 12,
                            "left": 0,
                            "top": 0,
                            "width": 1200,
                            "height": 800,
                            "state": "normal",
                            "focused": True,
                            "tab_count": 3,
                            "gerald_tab_count": 1,
                            "title": "secret title",
                            "url": "https://secret.example/",
                        }
                    ]
                },
            }
        )
        result = browser.browser_list_windows(self.cfg)
        self.assertTrue(result["ok"])
        self.assertEqual(fake.last[0], "list_windows")
        window = result["result"]["windows"][0]
        self.assertEqual(window["id"], 12)
        self.assertEqual(window["width"], 1200)
        self.assertEqual(window["gerald_tab_count"], 1)
        self.assertNotIn("title", window)
        self.assertNotIn("url", window)

    def test_get_window_projects_summary_and_ids(self) -> None:
        fake = self._use(
            {
                "ok": True,
                "result": {
                    "window": {
                        "id": 5,
                        "left": 10,
                        "top": 20,
                        "width": 800,
                        "height": 600,
                        "tab_ids": [1, 2, 3],
                        "page_text": "private page text",
                    }
                },
            }
        )
        result = browser.browser_get_window(self.cfg, window_id=5)
        self.assertTrue(result["ok"])
        self.assertEqual(fake.last, ("get_window", {"window_id": 5}, browser._TIMEOUTS["get_window"]))
        self.assertEqual(result["result"]["window"]["tab_ids"], [1, 2, 3])
        self.assertNotIn("page_text", result["result"]["window"])
        with self.assertRaises(PolicyError) as cm:
            browser.browser_get_window(self.cfg, window_id=-1)
        self.assertEqual(cm.exception.code, "invalid_argument")

    def test_get_tab_metrics_keeps_numbers_only(self) -> None:
        fake = self._use(
            {
                "ok": True,
                "result": {
                    "tab_id": 4,
                    "window_id": 5,
                    "left": 100,
                    "top": 100,
                    "width": 800,
                    "height": 600,
                    "screen_x": 140.6,
                    "device_pixel_ratio": 1.5,
                    "approx": True,
                    "selector": "#secret",
                    "text": "secret page text",
                },
            }
        )
        result = browser.browser_get_tab_metrics(self.cfg, tab_id=4, window_id=5)
        self.assertTrue(result["ok"])
        self.assertEqual(fake.last[0], "tab_metrics")
        self.assertEqual(fake.last[1], {"tab_id": 4, "window_id": 5})
        payload = result["result"]
        self.assertEqual(payload["width"], 800)
        self.assertEqual(payload["screen_x"], 141)
        self.assertEqual(payload["device_pixel_ratio"], 2)  # clamped int projection
        self.assertNotIn("selector", payload)
        self.assertNotIn("text", payload)

    def test_window_update_bounds_and_state_conflict_is_pre_send(self) -> None:
        fake = self._use()
        for state in ("minimized", "maximized", "fullscreen"):
            with self.assertRaises(PolicyError) as cm:
                browser.browser_window_update(self.cfg, 9, left=0, top=0, state=state)
            self.assertEqual(cm.exception.code, "invalid_argument")
        self.assertEqual(fake.calls, [])  # nothing was sent

    def test_window_update_sends_validated_params(self) -> None:
        fake = self._use()
        result = browser.browser_window_update(self.cfg, 9, left=100, top=50, width=800, height=600)
        self.assertTrue(result["ok"])
        self.assertEqual(fake.last[0], "window_update")
        self.assertEqual(
            fake.last[1],
            {"window_id": 9, "left": 100, "top": 50, "width": 800, "height": 600},
        )
        fake2 = self._use()
        browser.browser_window_update(self.cfg, 9, state="minimized")
        self.assertEqual(fake2.last[1], {"window_id": 9, "state": "minimized"})
        fake3 = self._use()
        browser.browser_window_update(self.cfg, 9, focused=True)
        self.assertEqual(fake3.last[1], {"window_id": 9, "focused": True})
        fake4 = self._use()
        with self.assertRaises(PolicyError) as cm:
            browser.browser_window_update(self.cfg, 9)
        self.assertEqual(cm.exception.code, "invalid_argument")
        with self.assertRaises(PolicyError) as cm:
            browser.browser_window_update(self.cfg, 9, state="sideways")
        self.assertEqual(cm.exception.code, "invalid_argument")
        with self.assertRaises(PolicyError) as cm:
            browser.browser_window_update(self.cfg, 9, width=0)
        self.assertEqual(cm.exception.code, "invalid_argument")
        self.assertEqual(fake4.calls, [])

    def test_window_create_validates_url_and_bounds(self) -> None:
        fake = self._use()
        result = browser.browser_window_create(
            self.cfg, url="https://example.com/a", left=100, top=100, width=640, height=480
        )
        self.assertTrue(result["ok"])
        self.assertEqual(fake.last[0], "window_create")
        self.assertEqual(
            fake.last[1],
            {
                "focused": True,
                "url": "https://example.com/a",
                "left": 100,
                "top": 100,
                "width": 640,
                "height": 480,
            },
        )
        with self.assertRaises(PolicyError) as cm:
            browser.browser_window_create(self.cfg, url="javascript:alert(1)")
        self.assertEqual(cm.exception.code, "url_scheme_not_allowed")
        with self.assertRaises(PolicyError) as cm:
            browser.browser_window_create(self.cfg, height=0)
        self.assertEqual(cm.exception.code, "invalid_argument")
        self.assertEqual(len(fake.calls), 1)

    def test_detach_tabs_and_move_tab_validate_ids(self) -> None:
        fake = self._use()
        browser.browser_detach_tabs(self.cfg)
        self.assertEqual(fake.last[1], {"silent": True})
        browser.browser_detach_tabs(self.cfg, tab_ids=[1, 2])
        self.assertEqual(fake.last[1], {"tab_ids": [1, 2], "silent": True})
        with self.assertRaises(PolicyError) as cm:
            browser.browser_detach_tabs(self.cfg, tab_ids="1,2")
        self.assertEqual(cm.exception.code, "invalid_argument")
        with self.assertRaises(PolicyError) as cm:
            browser.browser_detach_tabs(self.cfg, tab_ids=[1] * 101)
        self.assertEqual(cm.exception.code, "invalid_argument")

        fake2 = self._use()
        browser.browser_move_tab(self.cfg, 7, window_id=3, index=-1)
        self.assertEqual(
            fake2.last,
            (
                "move_tab",
                {"tab_id": 7, "window_id": 3, "index": -1, "silent": True},
                fake2.last[2],
            ),
        )
        with self.assertRaises(PolicyError) as cm:
            browser.browser_move_tab(self.cfg, -5)
        self.assertEqual(cm.exception.code, "invalid_argument")
        with self.assertRaises(PolicyError) as cm:
            browser.browser_move_tab(self.cfg, 7, index=-99)
        self.assertEqual(cm.exception.code, "invalid_argument")
        self.assertEqual(len(fake2.calls), 1)

    def test_focus_restore_close_wrappers(self) -> None:
        fake = self._use()
        browser.browser_focus_window(self.cfg)
        self.assertEqual(fake.last[1], {})
        browser.browser_focus_window(self.cfg, window_id=4)
        self.assertEqual(fake.last[1], {"window_id": 4})
        browser.browser_restore_windows(self.cfg)
        self.assertEqual(fake.last[0], "restore_windows")
        browser.browser_window_close(self.cfg, 4)
        self.assertEqual(fake.last, ("window_close", {"window_id": 4}, fake.last[2]))
        browser.browser_window_close(self.cfg, 4, allow_foreign=True)
        self.assertEqual(fake.last[1], {"window_id": 4, "allow_foreign": True})
        with self.assertRaises(PolicyError) as cm:
            browser.browser_window_close(self.cfg, -1)
        self.assertEqual(cm.exception.code, "invalid_argument")

    def test_workspace_arrange_propagates_work_area(self) -> None:
        fake = self._use()
        area = {"left": 0, "top": 0, "width": 1920, "height": 1040}
        with mock.patch.object(desktop, "screen_work_area", return_value=dict(area, ok=True)):
            result = browser.browser_workspace_arrange(self.cfg)
        self.assertTrue(result["ok"])
        self.assertEqual(fake.last[0], "workspace_arrange")
        self.assertEqual(
            fake.last[1],
            {
                "side": "left",
                "split": 0.5,
                "work_left": 0,
                "work_top": 0,
                "work_width": 1920,
                "work_height": 1040,
            },
        )
        self.assertIsInstance(result["result"], dict)

        # Explicit bounds win over the desktop lookup and split/side clamp.
        fake2 = self._use()
        with mock.patch.object(desktop, "screen_work_area", side_effect=AssertionError("called")):
            browser.browser_workspace_arrange(
                self.cfg,
                side="RIGHT",
                split=0.9,
                source_window_id=11,
                work_left=10,
                work_top=20,
                work_width=1000,
                work_height=700,
            )
        self.assertEqual(
            fake2.last[1],
            {
                "side": "right",
                "split": 0.75,
                "source_window_id": 11,
                "work_left": 10,
                "work_top": 20,
                "work_width": 1000,
                "work_height": 700,
            },
        )

    def test_workspace_arrange_omits_work_bounds_when_desktop_unavailable(self) -> None:
        fake = self._use()
        with mock.patch.object(
            desktop, "screen_work_area", side_effect=PolicyError("dependency_missing", "no pywin32")
        ):
            result = browser.browser_workspace_arrange(self.cfg)
        self.assertTrue(result["ok"])
        self.assertEqual(fake.last[1], {"side": "left", "split": 0.5})
        self.assertNotIn("work_left", fake.last[1])

    def test_workspace_arrange_validates_arguments_pre_send(self) -> None:
        fake = self._use()
        with self.assertRaises(PolicyError) as cm:
            browser.browser_workspace_arrange(self.cfg, side="middle")
        self.assertEqual(cm.exception.code, "invalid_argument")
        with self.assertRaises(PolicyError) as cm:
            browser.browser_workspace_arrange(self.cfg, split="wide")
        self.assertEqual(cm.exception.code, "invalid_argument")
        with self.assertRaises(PolicyError) as cm:
            browser.browser_workspace_arrange(self.cfg, work_width=0)
        self.assertEqual(cm.exception.code, "invalid_argument")
        self.assertEqual(fake.calls, [])

    def test_workspace_arrange_projects_window_summaries(self) -> None:
        self._use(
            {
                "ok": True,
                "result": {
                    "gerald_window": {"id": 30, "left": 0, "width": 956, "title": "Gerald tab"},
                    "original_window": {"id": 20, "left": 964, "width": 956, "url": "https://x.example"},
                    "moved_tabs": [1, 2, "bad", 3],
                    "created_window": True,
                    "side": "left",
                    "split": 0.5,
                },
            }
        )
        with mock.patch.object(
            desktop, "screen_work_area", return_value={"ok": True, "left": 0, "top": 0, "width": 1920, "height": 1040}
        ):
            result = browser.browser_workspace_arrange(self.cfg)
        payload = result["result"]
        self.assertEqual(payload["gerald_window"]["id"], 30)
        self.assertNotIn("title", payload["gerald_window"])
        self.assertNotIn("url", payload["original_window"])
        self.assertEqual(payload["moved_tabs"], [1, 2, 3])

    def test_window_tools_keep_sent_honest_and_never_retry(self) -> None:
        self._use(
            {
                "ok": False,
                "error": {
                    "code": "browser_timeout",
                    "message": "no answer",
                    "sent": "unknown",
                    "may_have_run": True,
                },
            }
        )
        fake = browser._BRIDGE_OVERRIDE
        result = browser.browser_move_tab(self.cfg, 5)
        self.assertFalse(result["ok"])
        self.assertEqual(result["error"]["sent"], "unknown")
        self.assertTrue(result["error"]["may_have_run"])
        self.assertEqual(len(fake.calls), 1)  # never retried

    def test_window_tools_report_disabled_bridge_as_unsent(self) -> None:
        cfg = PolicyConfig(allowed_roots=(self.root,), audit_enabled=False, browser_enabled=False)
        result = browser.browser_list_windows(cfg)
        self.assertFalse(result["ok"])
        self.assertEqual(result["error"]["code"], "browser_disabled")
        self.assertIs(result["error"]["sent"], False)

    def test_window_tools_expose_no_pairing_token(self) -> None:
        self._use(
            {
                "ok": True,
                "result": {"window": {"id": 1, "token": "SECRET-TOKEN", "width": 10}},
            }
        )
        result = browser.browser_get_window(self.cfg, window_id=1)
        self.assertNotIn("SECRET-TOKEN", str(result))

    def test_pointer_tools_pass_through_bounded_screen_coordinates(self) -> None:
        self._use(
            {
                "ok": True,
                "result": {
                    "tab_id": 1,
                    "sent": True,
                    "may_have_run": True,
                    "x": 40,
                    "y": 60,
                    "screen_x": 640,
                    "screen_y": 480,
                    "screen_point_approx": True,
                    "selector": "#secret",
                },
            }
        )
        clicked = browser.browser_click(self.cfg, selector="#secret")
        self.assertTrue(clicked["ok"])
        payload = clicked["result"]
        self.assertEqual((payload["screen_x"], payload["screen_y"]), (640, 480))
        self.assertTrue(payload["screen_point_approx"])
        # The documented pointer fields stay intact.
        self.assertEqual(payload["tab_id"], 1)
        self.assertEqual((payload["x"], payload["y"]), (40, 60))

        typed = browser.browser_type_text(self.cfg, "secret text", selector="#field")
        self.assertEqual((typed["result"]["screen_x"], typed["result"]["screen_y"]), (640, 480))
        self.assertEqual(typed["result"]["typed_chars"], len("secret text"))
        self.assertNotIn("secret text", str(typed))

        scrolled = browser.browser_scroll(self.cfg, selector="#target")
        self.assertEqual((scrolled["result"]["screen_x"], scrolled["result"]["screen_y"]), (640, 480))

        # Plain direction scrolling sends no selector and adds no screen point.
        self._use({"ok": True, "result": {"tab_id": 1, "sent": True, "may_have_run": True}})
        plain = browser.browser_scroll(self.cfg, direction="down", amount=10)
        self.assertEqual(browser._BRIDGE_OVERRIDE.last[1], {"direction": "down", "amount": 10})
        self.assertNotIn("trusted", browser._BRIDGE_OVERRIDE.last[1])
        self.assertNotIn("screen_x", plain["result"])
        self.assertNotIn("screen_point_approx", plain["result"])

    def test_screen_coordinates_are_clamped_and_garbage_dropped(self) -> None:
        self._use(
            {
                "ok": True,
                "result": {
                    "sent": True,
                    "screen_x": 99999999,
                    "screen_y": -99999999,
                    "screen_point_approx": "yes",
                },
            }
        )
        result = browser.browser_click(self.cfg, x=1, y=2)
        self.assertEqual(result["result"]["screen_x"], browser.MAX_COORD)
        self.assertEqual(result["result"]["screen_y"], -browser.MAX_COORD)
        self.assertNotIn("screen_point_approx", result["result"])

        self._use({"ok": True, "result": {"sent": True, "screen_x": "not-a-number", "screen_y": 10}})
        dropped = browser.browser_click(self.cfg, x=1, y=2)
        self.assertNotIn("screen_x", dropped["result"])
        self.assertNotIn("screen_y", dropped["result"])


if __name__ == "__main__":
    unittest.main()
