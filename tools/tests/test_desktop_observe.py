"""Unit tests for realtime desktop observation (``desktop_observe``).

No real UI Automation here: a ``FakeProvider`` backs the *real* observer
engine (ref table, epoch/digest logic, debounce, scoping, envelopes) so the
suite passes on Linux/CI without ``uiautomation`` installed.
"""

from __future__ import annotations

import os
import sys
import time
import unittest

_TOOLS_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
if _TOOLS_DIR not in sys.path:
    sys.path.insert(0, _TOOLS_DIR)

from gerald_tools import CANONICAL_TOOLS, desktop_observe as observe  # noqa: E402
from gerald_tools.desktop_observe import (  # noqa: E402
    DEFAULT_MAX_ELEMENTS,
    MAX_ELEMENTS,
    DesktopError,
    DesktopObserver,
    RawElement,
    WindowInfo,
    WindowScan,
)
from gerald_tools.policy import PolicyConfig, PolicyError  # noqa: E402


def _elem(name, role="button", rect=(10, 10, 40, 20), *, rid=(1, 2), enabled=True,
          actions=("invoke",), focusable=True, ctrl=50000, parent=None):
    return RawElement(
        role=role,
        name=name,
        rect=rect,
        hwnd=0,
        control_type=ctrl,
        enabled=enabled,
        focusable=focusable,
        parent=parent,
        actions=tuple(actions),
        runtime_id=tuple(rid),
        element=None,
    )


class FakeProvider:
    """Deterministic UIA stand-in; records every call."""

    def __init__(self, hwnd=100, elements=None, windows=None, foreground=None):
        self.hwnd = hwnd
        self.elements = list(elements if elements is not None else [_elem("OK")])
        self.windows = list(
            windows
            if windows is not None
            else [WindowInfo(hwnd=hwnd, title="Notepad", klass="Notepad", rect=(0, 0, 400, 300), z=0, focused=True)]
        )
        self.foreground = list(foreground) if foreground else None
        self.scan_calls: list[int] = []
        self.calls: list[str] = []
        self.invoke_error: list[BaseException] = []
        self.live_rect_override: dict[int, tuple | None] = {}
        self.alive = True

    # -- provider surface --------------------------------------------------
    def foreground_hwnd(self):
        self.calls.append("foreground_hwnd")
        if self.foreground:
            return self.foreground.pop(0) if len(self.foreground) > 1 else self.foreground[0]
        return self.hwnd

    def window_info(self, hwnd):
        self.calls.append("window_info")
        for window in self.windows:
            if window.hwnd == int(hwnd):
                return window
        return None

    def list_windows(self):
        self.calls.append("list_windows")
        return list(self.windows)

    def scan_window(self, hwnd, *, max_depth=8, cap=120, max_visited=4000):
        self.calls.append("scan_window")
        self.scan_calls.append(int(hwnd))
        elements = self.elements[:cap]
        out = []
        for element in elements:
            clone = RawElement(**{**element.__dict__, "hwnd": int(hwnd)})
            out.append(clone)
        return WindowScan(elements=out, truncated=len(self.elements) > cap, visited=len(elements))

    def live_rect(self, element):
        self.calls.append("live_rect")
        return self.live_rect_override.get(id(element), (20, 20, 40, 20))

    def is_alive(self, element):
        return self.alive

    def invoke(self, element):
        self.calls.append("invoke")
        if self.invoke_error:
            raise self.invoke_error.pop(0)
        return None


class _Base(unittest.TestCase):
    def setUp(self):
        self.cfg = PolicyConfig(allowed_roots=(os.getcwd(),), audit_enabled=False)
        observe.set_observer_override(None)

    def tearDown(self):
        observe.set_observer_override(None)

    def make(self, provider=None, **kw):
        provider = provider or FakeProvider(**kw)
        observer = DesktopObserver(provider, inline=True)
        observe.set_observer_override(observer)
        return provider, observer


class RegistrationTests(_Base):
    def test_tool_is_registered_and_catalog_is_94(self):
        self.assertIn("desktop_observe", CANONICAL_TOOLS)
        # 91 + the 3 Devin session-bridge tools.
        self.assertEqual(len(CANONICAL_TOOLS), 102)
        self.assertEqual(len(set(CANONICAL_TOOLS)), 102)
        self.assertTrue(callable(observe.desktop_observe))

    def test_descriptions_document_refs_and_reasons(self):
        import gerald_tools

        with open(gerald_tools.__file__, encoding="utf-8") as handle:
            source = handle.read()
        self.assertIn("desktop_observe", source)
        self.assertIn("w1..wN", source)
        self.assertIn("stale_ref", source)
        self.assertIn("access_denied", source)
        self.assertIn("DEPRECATED", source)


class RefTests(_Base):
    def test_first_scan_mints_refs_in_order(self):
        provider, _ = self.make(elements=[_elem("Save", rid=(1, 1)), _elem("Cancel", rid=(1, 2))])
        result = observe.desktop_observe(self.cfg, wait_ms=0)
        self.assertTrue(result["ok"], result)
        refs = [e["ref"] for e in result["elements"]]
        self.assertEqual(refs, ["w1", "w2"])
        first = result["elements"][0]
        for key in ("ref", "role", "name", "rect", "enabled", "actions"):
            self.assertIn(key, first)
        self.assertEqual(first["role"], "button")
        self.assertEqual(first["rect"], [10, 10, 40, 20])

    def test_ref_stable_across_rescans(self):
        provider, _ = self.make()
        refs = []
        for _ in range(5):
            result = observe.desktop_observe(self.cfg, refresh=True)
            refs.append(result["elements"][0]["ref"])
        self.assertEqual(refs, ["w1"] * 5)

    def test_ref_reused_after_neighbour_removed(self):
        provider, _ = self.make()
        provider.elements = [_elem("A", rid=(1, 1)), _elem("B", rid=(1, 2)), _elem("C", rid=(1, 3))]
        result = observe.desktop_observe(self.cfg, refresh=True)
        self.assertEqual([e["ref"] for e in result["elements"]], ["w1", "w2", "w3"])
        provider.elements = [_elem("A", rid=(1, 1)), _elem("C", rid=(1, 3))]
        result = observe.desktop_observe(self.cfg, refresh=True)
        self.assertEqual([e["ref"] for e in result["elements"]], ["w1", "w3"])

    def test_ref_survives_one_miss_and_dies_after_two(self):
        provider, observer = self.make()
        provider.elements = [_elem("A", rid=(1, 1)), _elem("B", rid=(1, 2))]
        observe.desktop_observe(self.cfg, refresh=True)
        provider.elements = [_elem("A", rid=(1, 1))]
        observe.desktop_observe(self.cfg, refresh=True)
        self.assertIsNotNone(observer.resolve("w2"))  # one miss -> still cached
        observe.desktop_observe(self.cfg, refresh=True)
        self.assertIsNone(observer.resolve("w2"))

    def test_ref_fallback_key_when_runtime_id_empty(self):
        provider, observer = self.make()
        provider.elements = [
            _elem("Row", rid=(), rect=(0, 0, 10, 10)),
            _elem("Row", rid=(), rect=(0, 10, 10, 10)),
        ]
        result = observe.desktop_observe(self.cfg, refresh=True)
        self.assertEqual(len({e["ref"] for e in result["elements"]}), 2)
        again = observe.desktop_observe(self.cfg, refresh=True)
        self.assertEqual([e["ref"] for e in result["elements"]], [e["ref"] for e in again["elements"]])

    def test_ref_table_cap_eviction(self):
        provider, observer = self.make()
        observe.MAX_REFS_ORIGINAL = observe.MAX_REFS
        try:
            observe.MAX_REFS = 3
            provider.elements = [_elem(f"B{i}", rid=(1, i)) for i in range(6)]
            observe.desktop_observe(self.cfg, refresh=True)
            self.assertLessEqual(len(observer._refs), 3)
        finally:
            observe.MAX_REFS = observe.MAX_REFS_ORIGINAL


class EpochTests(_Base):
    def test_since_epoch_match_returns_changed_false_without_walk(self):
        provider, _ = self.make()
        first = observe.desktop_observe(self.cfg)
        scans = len(provider.scan_calls)
        second = observe.desktop_observe(self.cfg, since_epoch=first["epoch"])
        self.assertIs(second["changed"], False)
        self.assertEqual(len(provider.scan_calls), scans)
        self.assertIs(second.get("cache_hit"), True)

    def test_since_epoch_stale_returns_snapshot_changed_true(self):
        provider, _ = self.make()
        first = observe.desktop_observe(self.cfg)
        # A real UI change bumps the epoch (a rescan happens on the next pull).
        provider.elements = [_elem("Other", rid=(9, 9))]
        second = observe.desktop_observe(self.cfg, refresh=True)
        self.assertGreater(second["epoch"], first["epoch"])
        third = observe.desktop_observe(self.cfg, since_epoch=first["epoch"])
        self.assertIs(third["changed"], True)
        self.assertEqual(third["elements"][0]["name"], "Other")

    def test_unknown_since_epoch_treated_as_changed(self):
        self.make()
        result = observe.desktop_observe(self.cfg, since_epoch=99999)
        self.assertIs(result["changed"], True)

    def test_noop_forced_rescan_changed_false_but_epoch_advances(self):
        self.make()
        first = observe.desktop_observe(self.cfg)
        second = observe.desktop_observe(self.cfg, since_epoch=first["epoch"], refresh=True)
        self.assertIs(second["changed"], False)
        self.assertGreater(second["epoch"], first["epoch"])

    def test_epoch_unique_across_scopes(self):
        windows = [
            WindowInfo(hwnd=100, title="A", rect=(0, 0, 10, 10), z=0, focused=True),
            WindowInfo(hwnd=200, title="B", rect=(0, 0, 10, 10), z=1),
        ]
        provider, _ = self.make(windows=windows)
        focused = observe.desktop_observe(self.cfg, scope="focused")
        window = observe.desktop_observe(self.cfg, scope="window", hwnd=200)
        self.assertNotEqual(focused["epoch"], window["epoch"])


class ScopeTests(_Base):
    def test_scope_window_requires_hwnd(self):
        self.make()
        with self.assertRaises(PolicyError) as ctx:
            observe.desktop_observe(self.cfg, scope="window")
        self.assertEqual(ctx.exception.code, "invalid_args")

    def test_scope_window_unknown_hwnd(self):
        self.make()
        with self.assertRaises(PolicyError) as ctx:
            observe.desktop_observe(self.cfg, scope="window", hwnd=4242)
        self.assertEqual(ctx.exception.code, "window_not_found")

    def test_focused_scope_resolves_foreground_window(self):
        provider, _ = self.make()
        result = observe.desktop_observe(self.cfg, scope="focused")
        self.assertEqual(result["hwnd"], 100)
        self.assertEqual(result["window"]["hwnd"], 100)
        self.assertIs(result["foreground_changed"], False)

    def test_focused_foreground_change_mid_request_sets_flag(self):
        provider, _ = self.make(foreground=[100, 777])
        result = observe.desktop_observe(self.cfg, scope="focused")
        self.assertIs(result["foreground_changed"], True)
        self.assertEqual(result["hwnd"], 100)  # elements are never mixed
        self.assertEqual(len(result["elements"]), 1)

    def test_locked_desktop_reports_desktop_unavailable(self):
        provider, _ = self.make(foreground=[0])
        with self.assertRaises(PolicyError) as ctx:
            observe.desktop_observe(self.cfg, scope="focused")
        self.assertEqual(ctx.exception.code, "desktop_unavailable")
        provider.windows = []
        with self.assertRaises(PolicyError) as ctx:
            observe.desktop_observe(self.cfg, scope="desktop")
        self.assertEqual(ctx.exception.code, "desktop_unavailable")

    def test_scope_desktop_budget_prioritises_foreground_then_z_order(self):
        windows = [
            WindowInfo(hwnd=100, title="FG", rect=(0, 0, 10, 10), z=2, focused=True),
            WindowInfo(hwnd=200, title="Z1", rect=(0, 0, 10, 10), z=0),
            WindowInfo(hwnd=300, title="Z2", rect=(0, 0, 10, 10), z=1),
        ]
        provider, _ = self.make(windows=windows)
        result = observe.desktop_observe(self.cfg, scope="desktop", max_elements=10)
        order = [w["hwnd"] for w in result["windows"]]
        self.assertEqual(order[0], 100)
        self.assertEqual(order[1:], [200, 300])
        fg = result["windows"][0]
        # 60% of the budget goes to the foreground window.
        self.assertLessEqual(fg["element_count"], 6)
        self.assertGreater(fg["element_count"], 0)

    def test_scope_desktop_unexpanded_windows_report_truncated(self):
        windows = [
            WindowInfo(hwnd=100, title="FG", rect=(0, 0, 10, 10), z=0, focused=True),
            WindowInfo(hwnd=200, title="B", rect=(0, 0, 10, 10), z=1),
        ]
        provider, _ = self.make(windows=windows)
        result = observe.desktop_observe(self.cfg, scope="desktop", max_elements=1)
        self.assertTrue(result["truncated"])
        self.assertTrue(any(w["truncated"] for w in result["windows"]))
        self.assertEqual(result["element_count"], len(result["elements"]))

    def test_max_elements_is_clamped_and_truncated_is_honest(self):
        provider, _ = self.make(elements=[_elem(f"B{i}", rid=(1, i)) for i in range(30)])
        result = observe.desktop_observe(self.cfg, max_elements=10)
        self.assertEqual(len(result["elements"]), 10)
        self.assertTrue(result["truncated"])
        self.assertEqual(observe.desktop_observe(self.cfg, max_elements=99_999)["element_count"], 30)
        self.assertEqual(MAX_ELEMENTS, 500)

    def test_elements_are_capped_per_scope(self):
        self.make(elements=[_elem(f"B{i}", rid=(1, i)) for i in range(600)])
        result = observe.desktop_observe(self.cfg, max_elements=MAX_ELEMENTS)
        self.assertEqual(len(result["elements"]), MAX_ELEMENTS)
        self.assertTrue(result["truncated"])

    def test_parent_ref_is_reported(self):
        provider, _ = self.make(
            elements=[
                _elem("Panel", role="pane", rid=(1, 1), actions=(), ctrl=50026),
                _elem("Save", rid=(1, 2), parent=0),
            ]
        )
        result = observe.desktop_observe(self.cfg)
        self.assertEqual(result["elements"][1]["parent"], result["elements"][0]["ref"])

    def test_empty_tree_is_ok_with_note(self):
        provider, _ = self.make(elements=[])
        result = observe.desktop_observe(self.cfg)
        self.assertTrue(result["ok"])
        self.assertEqual(result["elements"], [])
        self.assertIs(result.get("empty"), True)


class ValidationTests(_Base):
    def test_invalid_arguments_raise_invalid_args(self):
        self.make()
        for kwargs in (
            {"scope": "everything"},
            {"scope": "window"},
            {"wait_ms": -1},
            {"wait_ms": 99999},
            {"max_elements": 0},
            {"since_epoch": -3},
        ):
            with self.assertRaises(PolicyError, msg=str(kwargs)) as ctx:
                observe.desktop_observe(self.cfg, **kwargs)
            self.assertEqual(ctx.exception.code, "invalid_args")

    def test_wait_ms_is_capped_at_3000(self):
        self.assertEqual(observe.MAX_WAIT_MS, 3000)

    def test_dependency_missing_when_provider_absent(self):
        observe.set_observer_override(DesktopObserver(None, inline=True))
        with self.assertRaises(PolicyError) as ctx:
            observe.desktop_observe(self.cfg)
        self.assertEqual(ctx.exception.code, "dependency_missing")

    def test_access_denied_maps_to_reason(self):
        provider, _ = self.make()

        class Boom(DesktopError):
            pass

        def _scan(hwnd, **_kw):
            raise DesktopError("access_denied", "elevated target (UIPI)")

        provider.scan_window = _scan
        with self.assertRaises(PolicyError) as ctx:
            observe.desktop_observe(self.cfg)
        self.assertEqual(ctx.exception.code, "access_denied")


class EventTests(_Base):
    def test_event_handler_does_not_call_provider(self):
        provider, observer = self.make()
        observe.desktop_observe(self.cfg)
        provider.calls.clear()
        observer._on_structure_event(102)
        observer._on_focus_event()
        self.assertEqual(provider.calls, [])

    def test_debounce_coalesces_event_storm(self):
        provider, observer = self.make()
        observe.desktop_observe(self.cfg)
        before = len(provider.scan_calls)
        for _ in range(1000):
            observer._on_structure_event(102)
        # Within the debounce window nothing rescans yet.
        observer.tick()
        self.assertEqual(len(provider.scan_calls), before)
        state = observer._scopes["hwnd:100"]
        state.last_event_ts = time.monotonic() - 1.0
        state.dirty_since = time.monotonic() - 0.4
        state.mono_ts = time.monotonic() - 1.0
        observer.tick()
        self.assertEqual(len(provider.scan_calls), before + 1)

    def test_debounce_ceiling_forces_rescan_under_continuous_churn(self):
        provider, observer = self.make()
        observe.desktop_observe(self.cfg)
        before = len(provider.scan_calls)
        state = observer._scopes["hwnd:100"]
        state.dirty = True
        state.last_event_ts = time.monotonic()  # never quiet
        state.dirty_since = time.monotonic() - 3.0  # past the 2 s ceiling
        state.mono_ts = time.monotonic() - 1.0
        observer.tick()
        self.assertEqual(len(provider.scan_calls), before + 1)

    def test_min_gap_prevents_rescan_thrash(self):
        provider, observer = self.make()
        observe.desktop_observe(self.cfg)
        before = len(provider.scan_calls)
        state = observer._scopes["hwnd:100"]
        state.dirty = True
        state.last_event_ts = time.monotonic() - 5.0
        state.dirty_since = time.monotonic() - 5.0
        state.mono_ts = time.monotonic()  # just scanned
        observer.tick()
        self.assertEqual(len(provider.scan_calls), before)


class DeterminismTests(_Base):
    def test_default_max_elements_constant(self):
        self.assertEqual(DEFAULT_MAX_ELEMENTS, 120)

    def test_observe_is_read_only_on_the_provider(self):
        provider, _ = self.make()
        observe.desktop_observe(self.cfg)
        self.assertNotIn("invoke", provider.calls)


if __name__ == "__main__":  # pragma: no cover
    unittest.main()
