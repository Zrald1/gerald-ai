"""Off-Windows unit tests for ``win_focus`` activation and monitor targeting.

Covers the two window/screen-navigation fixes:

* ``win_focus`` — the ``AttachThreadInput`` activation sequence plus the
  ``GetForegroundWindow()`` verify loop and the honest ``focus_failed``.
* ``win_move_to_monitor`` / its pure helpers — monitor selection and the
  fractional-position relocation math.

Everything here runs without Windows: pywin32 is faked the same way
``test_window_control.py`` does it, and the thread-input glue degrades to a
no-op when the real pywin32 modules are absent.

Run with::

    python -m unittest discover -s tools/tests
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

from gerald_tools import desktop  # noqa: E402
from gerald_tools.policy import PolicyConfig, PolicyError  # noqa: E402


class _FakeGui:
    """Stand-in for ``win32gui`` covering focus + monitor moves."""

    def __init__(self, hwnds=None, classes=None, states=None, rects=None) -> None:
        self.hwnds = set(hwnds if hwnds is not None else [101])
        self.classes = dict(classes or {})
        self.states = dict(states or {})
        self.rects = dict(rects or {})
        self.shown: list[tuple[int, int]] = []
        self.positions: list[tuple] = []
        self.order: list[str] = []
        self.foreground = 999
        #: Set to make SetForegroundWindow a silent no-op (foreground lock).
        self.foreground_refused = False

    # ---- queries --------------------------------------------------------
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
        return self.rects.get(int(hwnd), (0, 0, 400, 300))

    def GetForegroundWindow(self):
        return self.foreground

    # ---- mutations ------------------------------------------------------
    def ShowWindow(self, hwnd, command):
        self.order.append("show")
        self.shown.append((int(hwnd), int(command)))
        state = self.states.setdefault(int(hwnd), {})
        if int(command) == 9:  # SW_RESTORE
            state["minimized"] = False
            state["maximized"] = False
        return True

    def SetForegroundWindow(self, hwnd):
        self.order.append("set_foreground")
        if not self.foreground_refused:
            self.foreground = int(hwnd)
        return True

    def BringWindowToTop(self, hwnd):
        self.order.append("bring_to_top")
        return True

    def SetWindowPos(self, hwnd, insert_after, left, top, width, height, flags):
        self.positions.append(
            (int(hwnd), int(left), int(top), int(width), int(height), int(flags))
        )
        self.rects[int(hwnd)] = (
            int(left),
            int(top),
            int(left) + int(width),
            int(top) + int(height),
        )
        return True


_MONITORS = [
    {"left": 0, "top": 0, "width": 1920, "height": 1040, "primary": True},
    {"left": 1920, "top": 0, "width": 1280, "height": 1024, "primary": False},
]

_WORK_LEFT = desktop._as_rect(0, 0, 1920, 1040)
_WORK_RIGHT = desktop._as_rect(1920, 0, 1280, 1024)


class _Base(unittest.TestCase):
    def setUp(self) -> None:
        self.root = tempfile.mkdtemp(prefix="gerald_focus_test_")
        self.cfg = PolicyConfig(allowed_roots=(self.root,), audit_enabled=False)

    def tearDown(self) -> None:
        shutil.rmtree(self.root, ignore_errors=True)

    def _patch(self, gui: _FakeGui):
        con = type(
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


# ---------------------------------------------------------------------------
# Pure helpers (no pywin32 at all)
# ---------------------------------------------------------------------------


class AwaitForegroundTests(unittest.TestCase):
    def test_immediate_match_returns_true_without_sleeping(self) -> None:
        slept: list[float] = []
        self.assertTrue(
            desktop._await_foreground(lambda: 101, 101, sleep=slept.append)
        )
        self.assertEqual(slept, [])

    def test_polls_until_the_window_becomes_foreground(self) -> None:
        answers = iter([0, 0, 101])
        slept: list[float] = []
        clock = iter([0.0, 0.01, 0.02, 0.03, 0.5])
        self.assertTrue(
            desktop._await_foreground(
                lambda: next(answers),
                101,
                timeout_s=0.3,
                poll_s=0.03,
                sleep=slept.append,
                clock=lambda: next(clock),
            )
        )
        self.assertEqual(len(slept), 2)

    def test_timeout_returns_false_after_the_budget(self) -> None:
        slept: list[float] = []
        readings = iter([0.0, 0.0, 0.1, 0.2, 0.3, 0.4])

        def clock() -> float:
            return next(readings)

        self.assertFalse(
            desktop._await_foreground(
                lambda: 999,
                101,
                timeout_s=0.3,
                poll_s=0.1,
                sleep=slept.append,
                clock=clock,
            )
        )
        # Never sleeps past the budget: 3 polls, the 4th finds the deadline
        # reached and returns False without a trailing sleep.  The clock is a
        # fake float iterator, so compare rounded values (float arithmetic on
        # 0.3 - 0.2 is 0.09999999999999998, not 0.1).
        self.assertEqual(len(slept), 3)
        for got, want in zip(slept, [0.1, 0.1, 0.1]):
            self.assertAlmostEqual(got, want, places=9)
        self.assertLessEqual(sum(slept), 0.3 + 1e-9)

    def test_the_final_sleep_is_capped_to_the_remaining_budget(self) -> None:
        slept: list[float] = []
        readings = iter([0.0, 0.0, 0.25, 0.3])

        def clock() -> float:
            return next(readings)

        self.assertFalse(
            desktop._await_foreground(
                lambda: 999,
                101,
                timeout_s=0.3,
                poll_s=0.1,
                sleep=slept.append,
                clock=clock,
            )
        )
        # A 0.1 poll with only 0.05 left sleeps the remaining 0.05, never 0.1.
        self.assertEqual(len(slept), 2)
        self.assertAlmostEqual(slept[0], 0.1, places=9)
        self.assertAlmostEqual(slept[1], 0.05, places=9)
        # The last sleep is exactly the remaining budget, and the loop never
        # sleeps past the deadline.
        self.assertAlmostEqual(slept[1], 0.3 - 0.25, places=9)
        self.assertLessEqual(sum(slept), 0.3 + 1e-9)

    def test_zero_budget_probes_once_and_never_sleeps(self) -> None:
        slept: list[float] = []
        self.assertFalse(
            desktop._await_foreground(
                lambda: 999, 101, timeout_s=0.0, sleep=slept.append
            )
        )
        self.assertEqual(slept, [])

    def test_a_raising_probe_is_not_foreground(self) -> None:
        def boom():
            raise RuntimeError("no foreground window")

        self.assertFalse(desktop._await_foreground(boom, 101))


class ThreadInputGlueTests(unittest.TestCase):
    def test_attach_is_a_noop_without_ids_or_modules(self) -> None:
        # Same thread id, zero ids and a missing win32process all degrade to
        # "not attached" instead of raising off-Windows.
        with mock.patch.dict(sys.modules, {"win32process": None}):
            self.assertFalse(desktop._attach_input_threads(0, 55))
            self.assertFalse(desktop._attach_input_threads(55, 0))
            self.assertFalse(desktop._attach_input_threads(55, 55))
            self.assertFalse(desktop._attach_input_threads(55, 66))
            desktop._detach_input_threads(55, 66)  # never raises
            desktop._detach_input_threads(0, 0)

    def test_attach_and_detach_call_win32process_attachthreadinput(self) -> None:
        calls: list[tuple[int, int, bool]] = []
        fake = type(
            "FakeWin32Process",
            (),
            {
                "AttachThreadInput": staticmethod(
                    lambda a, b, flag: calls.append((int(a), int(b), bool(flag))) or True
                ),
                "GetWindowThreadProcessId": staticmethod(lambda hwnd: (4242, 7)),
            },
        )
        with mock.patch.dict(sys.modules, {"win32process": fake}):
            self.assertTrue(desktop._attach_input_threads(11, 22))
            desktop._detach_input_threads(11, 22)
        self.assertEqual(calls, [(11, 22, True), (11, 22, False)])

    def test_attach_failure_is_reported_as_not_attached(self) -> None:
        def boom(_a, _b, _flag):
            raise RuntimeError("no shared input queue")

        fake = type(
            "FakeWin32Process",
            (),
            {"AttachThreadInput": staticmethod(boom)},
        )
        with mock.patch.dict(sys.modules, {"win32process": fake}):
            self.assertFalse(desktop._attach_input_threads(11, 22))
            desktop._detach_input_threads(11, 22)  # still never raises

    def test_foreground_thread_pair_uses_the_foreground_window_thread(self) -> None:
        gui = _FakeGui()
        gui.foreground = 555
        fake = type(
            "FakeWin32Process",
            (),
            {"GetWindowThreadProcessId": staticmethod(lambda hwnd: (int(hwnd) * 10, 1))},
        )
        with mock.patch.dict(sys.modules, {"win32process": fake}):
            self.assertEqual(desktop._foreground_thread_pair(gui, 101), (555, 5550))
        # No foreground window -> (0, 0); missing pywin32 -> thread id 0.
        gui.foreground = 0
        self.assertEqual(desktop._foreground_thread_pair(gui, 101), (0, 0))
        gui.foreground = 555
        with mock.patch.dict(sys.modules, {"win32process": None}):
            self.assertEqual(desktop._foreground_thread_pair(gui, 101), (555, 0))


class MonitorMathTests(unittest.TestCase):
    def test_monitor_index_for_rect_picks_the_monitor_holding_most_of_it(self) -> None:
        self.assertEqual(desktop._monitor_index_for_rect(_MONITORS, _as(100, 100, 400, 300)), 0)
        self.assertEqual(desktop._monitor_index_for_rect(_MONITORS, _as(2000, 100, 400, 300)), 1)
        # Straddling: the side with more area wins.
        self.assertEqual(
            desktop._monitor_index_for_rect(_MONITORS, _as(1800, 100, 200, 300)), 0
        )
        self.assertEqual(
            desktop._monitor_index_for_rect(_MONITORS, _as(1800, 100, 600, 300)), 1
        )
        # Off-screen windows fall back to the nearest monitor centre.
        self.assertEqual(desktop._monitor_index_for_rect(_MONITORS, _as(9000, 9000, 10, 10)), 1)
        self.assertEqual(desktop._monitor_index_for_rect([], _as(0, 0, 10, 10)), 0)

    def test_resolve_monitor_index_accepts_index_and_keywords(self) -> None:
        self.assertEqual(desktop._resolve_monitor_index(_MONITORS, 0, 0), 0)
        self.assertEqual(desktop._resolve_monitor_index(_MONITORS, 1, 0), 1)
        self.assertEqual(desktop._resolve_monitor_index(_MONITORS, "1", 0), 1)
        self.assertEqual(desktop._resolve_monitor_index(_MONITORS, "next", 0), 1)
        self.assertEqual(desktop._resolve_monitor_index(_MONITORS, "next", 1), 0)
        self.assertEqual(desktop._resolve_monitor_index(_MONITORS, "prev", 0), 1)
        self.assertEqual(desktop._resolve_monitor_index(_MONITORS, "prev", 1), 0)
        self.assertEqual(desktop._resolve_monitor_index(_MONITORS, "primary", 1), 0)
        self.assertEqual(desktop._resolve_monitor_index(_MONITORS, "NEXT", 0), 1)

    def test_resolve_monitor_index_refuses_bad_selectors(self) -> None:
        for bad in (2, -1, "sideways", "", None, True, 1.5):
            with self.assertRaises(PolicyError) as cm:
                desktop._resolve_monitor_index(_MONITORS, bad, 0)
            self.assertEqual(cm.exception.code, "invalid_argument", repr(bad))
        with self.assertRaises(PolicyError) as cm:
            desktop._resolve_monitor_index([], 0, 0)
        self.assertEqual(cm.exception.code, "os_error")

    def test_relocate_rect_preserves_fractional_position_and_size(self) -> None:
        # A centred window stays centred on the differently-sized right monitor:
        # frac = 480/(1920-960) = 0.5 of the 320 px free room -> +160.
        rect = _as(480, 260, 960, 520)
        moved = desktop._relocate_rect(rect, _WORK_LEFT, _WORK_RIGHT, keep_size=True)
        self.assertEqual((moved["width"], moved["height"]), (960, 520))
        self.assertEqual(moved["left"], 1920 + 160)  # 0.5 of the 320 px free room
        self.assertEqual(moved["left"], 1920 + (1280 - 960) // 2)
        self.assertEqual(moved["top"], 252)  # 260 is 0.5 of the 520 px free room
        self.assertEqual(moved["top"], (1024 - 520) // 2)
        # A quarter of the free room on the source lands a quarter of the way
        # across the target's free room.
        quarter = desktop._relocate_rect(
            _as(380, 0, 400, 300), _WORK_LEFT, _WORK_RIGHT, keep_size=True
        )
        self.assertEqual(quarter["left"], 1920 + int(round(0.25 * (1280 - 400))))
        # Top-left stays top-left.
        corner = _as(0, 0, 400, 300)
        self.assertEqual(
            desktop._relocate_rect(corner, _WORK_LEFT, _WORK_RIGHT, keep_size=True),
            _as(1920, 0, 400, 300),
        )
        # Flush-right on the source is flush-right on the target, even though
        # the target is narrower (same absolute inset would NOT do this).
        bottom = desktop._relocate_rect(
            _as(1920 - 400, 1040 - 300, 400, 300), _WORK_LEFT, _WORK_RIGHT
        )
        self.assertEqual(bottom["left"], 1920 + (1280 - 400))
        self.assertEqual(bottom["top"], 1024 - 300)
        # Round trip back to the original monitor is lossless within a pixel.
        back = desktop._relocate_rect(moved, _WORK_RIGHT, _WORK_LEFT)
        for key in ("left", "top", "width", "height"):
            self.assertLessEqual(abs(back[key] - rect[key]), 1, key)

    def test_relocate_rect_keep_size_false_fills_the_target_area(self) -> None:
        moved = desktop._relocate_rect(
            _as(100, 100, 400, 300), _WORK_LEFT, _WORK_RIGHT, keep_size=False
        )
        self.assertEqual(moved, _WORK_RIGHT)

    def test_relocate_rect_shrinks_a_window_larger_than_the_target(self) -> None:
        moved = desktop._relocate_rect(
            _as(0, 0, 1900, 1000), _WORK_LEFT, _WORK_RIGHT, keep_size=True
        )
        self.assertEqual(moved["width"], 1280)
        self.assertEqual(moved["height"], 1000)
        self.assertGreaterEqual(moved["left"], 1920)


class HonestFocusFailureTests(_Base):
    def test_focus_that_windows_refuses_reports_focus_failed(self) -> None:
        gui = _FakeGui(hwnds=[101])
        gui.foreground = 999
        gui.foreground_refused = True
        with self._patch(gui), mock.patch.object(
            desktop, "_current_thread_id", return_value=0
        ), mock.patch.object(desktop, "_await_foreground", return_value=False):
            with self.assertRaises(PolicyError) as cm:
                desktop.win_focus(self.cfg, 101)
        self.assertEqual(cm.exception.code, "focus_failed")
        self.assertIn("999", cm.exception.message)

    def test_hidden_window_is_refused(self) -> None:
        gui = _FakeGui(hwnds=[101], states={101: {"visible": False}})
        with self._patch(gui):
            with self.assertRaises(PolicyError) as cm:
                desktop.win_focus(self.cfg, 101)
        self.assertEqual(cm.exception.code, "focus_failed")
        self.assertEqual(gui.shown, [])

    def test_missing_window_and_protected_shell_are_refused(self) -> None:
        gui = _FakeGui(hwnds=[7], classes={7: "Shell_TrayWnd"})
        with self._patch(gui):
            with self.assertRaises(PolicyError) as cm:
                desktop.win_focus(self.cfg, 404)
            self.assertEqual(cm.exception.code, "window_not_found")
            with self.assertRaises(PolicyError) as cm:
                desktop.win_focus(self.cfg, 7)
            self.assertEqual(cm.exception.code, "window_protected")
        self.assertEqual(gui.shown, [])


class FocusSuccessTests(_Base):
    def test_focus_attaches_restores_and_verifies(self) -> None:
        gui = _FakeGui(hwnds=[101], states={101: {"minimized": True, "title": "Notes"}})
        gui.foreground = 999
        attach_calls: list[tuple[int, int, bool]] = []
        fake_process = type(
            "FakeWin32Process",
            (),
            {
                "AttachThreadInput": staticmethod(
                    lambda a, b, flag: attach_calls.append((int(a), int(b), bool(flag))) or True
                ),
                "GetWindowThreadProcessId": staticmethod(lambda hwnd: (31337, 1)),
            },
        )
        fake_api = type(
            "FakeWin32Api", (), {"GetCurrentThreadId": staticmethod(lambda: 1234)}
        )
        with self._patch(gui), mock.patch.dict(
            sys.modules, {"win32process": fake_process, "win32api": fake_api}
        ):
            result = desktop.win_focus(self.cfg, 101)
        self.assertTrue(result["ok"])
        self.assertTrue(result["focused"])
        self.assertTrue(result["verified"])
        self.assertTrue(result["shared_input_queue"])
        self.assertEqual(result["hwnd"], 101)
        self.assertEqual(result["title"], "Notes")
        # attach -> restore -> set foreground -> bring to top -> detach
        self.assertEqual(attach_calls, [(1234, 31337, True), (1234, 31337, False)])
        self.assertEqual(gui.shown, [(101, 9)])
        self.assertEqual(gui.order, ["show", "set_foreground", "bring_to_top"])
        self.assertEqual(gui.foreground, 101)

    def test_focus_without_pywin32_thread_api_still_verifies(self) -> None:
        gui = _FakeGui(hwnds=[101])
        gui.foreground = 999
        with self._patch(gui), mock.patch.dict(
            sys.modules, {"win32process": None, "win32api": None}
        ):
            result = desktop.win_focus(self.cfg, 101)
        self.assertTrue(result["verified"])
        self.assertFalse(result["shared_input_queue"])
        # Not minimized -> no SW_RESTORE.
        self.assertEqual(gui.shown, [])
        self.assertEqual(gui.foreground, 101)


class MoveToMonitorToolTests(_Base):
    def test_next_monitor_keeps_size_and_relative_position(self) -> None:
        gui = _FakeGui(hwnds=[101], rects={101: (480, 260, 1440, 780)})
        with self._patch(gui), mock.patch.object(
            desktop, "_monitor_work_areas", return_value=[dict(m) for m in _MONITORS]
        ):
            result = desktop.win_move_to_monitor(self.cfg, 101, "next")
        self.assertTrue(result["ok"])
        self.assertEqual(result["source_monitor"], 0)
        self.assertEqual(result["target_monitor"], 1)
        self.assertEqual(result["observed_monitor"], 1)
        self.assertTrue(result["moved_to_target_monitor"])
        self.assertTrue(result["keep_size"])
        self.assertEqual(result["monitor_count"], 2)
        self.assertEqual(result["target_work_area"], _WORK_RIGHT)
        hwnd, left, top, width, height, flags = gui.positions[-1]
        self.assertEqual(hwnd, 101)
        self.assertEqual((width, height), (960, 520))
        self.assertGreaterEqual(left, 1920)
        self.assertEqual(flags, 4 | 16)
        self.assertEqual(result["left"], left)

    def test_prev_and_primary_and_index_selectors(self) -> None:
        for selector, expected in (("prev", 0), ("primary", 0), (0, 0), ("0", 0)):
            gui = _FakeGui(hwnds=[101], rects={101: (2000, 100, 2400, 400)})
            with self._patch(gui), mock.patch.object(
                desktop, "_monitor_work_areas", return_value=[dict(m) for m in _MONITORS]
            ):
                result = desktop.win_move_to_monitor(self.cfg, 101, selector)
            self.assertEqual(result["source_monitor"], 1, selector)
            self.assertEqual(result["target_monitor"], expected, selector)
            self.assertEqual(result["observed_monitor"], expected, selector)

    def test_bad_selector_is_invalid_argument_and_nothing_moves(self) -> None:
        gui = _FakeGui(hwnds=[101])
        with self._patch(gui), mock.patch.object(
            desktop, "_monitor_work_areas", return_value=[dict(m) for m in _MONITORS]
        ):
            with self.assertRaises(PolicyError) as cm:
                desktop.win_move_to_monitor(self.cfg, 101, 5)
            self.assertEqual(cm.exception.code, "invalid_argument")
            with self.assertRaises(PolicyError) as cm:
                desktop.win_move_to_monitor(self.cfg, 101, "sideways")
            self.assertEqual(cm.exception.code, "invalid_argument")
        self.assertEqual(gui.positions, [])

    def test_keep_size_false_fills_the_target_monitor(self) -> None:
        gui = _FakeGui(hwnds=[101], rects={101: (100, 100, 500, 400)})
        with self._patch(gui), mock.patch.object(
            desktop, "_monitor_work_areas", return_value=[dict(m) for m in _MONITORS]
        ):
            result = desktop.win_move_to_monitor(self.cfg, 101, "next", keep_size=False)
        self.assertFalse(result["keep_size"])
        self.assertEqual(result["requested"], _WORK_RIGHT)
        self.assertEqual((result["left"], result["top"]), (1920, 0))
        self.assertEqual((result["width"], result["height"]), (1280, 1024))

    def test_minimized_window_is_restored_before_moving(self) -> None:
        gui = _FakeGui(
            hwnds=[101],
            rects={101: (0, 0, 400, 300)},
            states={101: {"minimized": True}},
        )
        with self._patch(gui), mock.patch.object(
            desktop, "_monitor_work_areas", return_value=[dict(m) for m in _MONITORS]
        ):
            result = desktop.win_move_to_monitor(self.cfg, 101, "next")
        self.assertEqual(gui.shown, [(101, 9)])
        self.assertFalse(result["minimized"])
        self.assertEqual(result["observed_monitor"], 1)

    def test_protected_shell_window_is_refused(self) -> None:
        for klass in ("Progman", "WorkerW", "Shell_TrayWnd"):
            gui = _FakeGui(hwnds=[7], classes={7: klass})
            with self._patch(gui), mock.patch.object(
                desktop, "_monitor_work_areas", return_value=[dict(m) for m in _MONITORS]
            ):
                with self.assertRaises(PolicyError) as cm:
                    desktop.win_move_to_monitor(self.cfg, 7, "next")
                self.assertEqual(cm.exception.code, "window_protected", klass)
            self.assertEqual(gui.positions, [])
            self.assertEqual(gui.shown, [])

    def test_missing_hwnd_is_window_not_found(self) -> None:
        gui = _FakeGui(hwnds=[101])
        with self._patch(gui), mock.patch.object(
            desktop, "_monitor_work_areas", return_value=[dict(m) for m in _MONITORS]
        ):
            with self.assertRaises(PolicyError) as cm:
                desktop.win_move_to_monitor(self.cfg, 404, "next")
            self.assertEqual(cm.exception.code, "window_not_found")


def _as(left: int, top: int, width: int, height: int) -> dict[str, int]:
    return desktop._as_rect(left, top, width, height)


if __name__ == "__main__":
    unittest.main()
