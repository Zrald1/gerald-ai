"""Unit tests for the ``wait_state`` daemon-side poll loop (ws_c_wait).

No real browser bridge and no real UI Automation: the browser side uses
``browser.set_bridge_override`` (the same seam ``test_browser_observe.py``
uses) and the desktop side uses ``desktop_observe.set_observer_override`` with
an inline observer over a fake provider (the seam ``test_desktop_observe.py``
uses).  The loop's own timing is driven by an injected clock/sleep so the
assertions are exact and instant.

Covers: ``already`` at poll 0, matched on a later poll, the timeout envelope
(``ok:true, matched:false, reason:"wait_timeout"``), the per-iteration observe
budget (``min(3000, remaining)`` — never one long bridge call), ref turnover
mid-poll (``ref_refreshed``/``ref_new``), entry-stale refs, the 18 s clamp,
the ``poll_ms`` floor, and ``unsupported_predicate`` for the wrong-domain
atoms on each tool.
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

from gerald_tools import browser, browser_bridge, desktop_observe as observe  # noqa: E402
from gerald_tools.desktop_observe import (  # noqa: E402
    DesktopObserver,
    RawElement,
    WindowInfo,
    WindowScan,
)
from gerald_tools.policy import PolicyConfig  # noqa: E402
from gerald_tools import wait_state  # noqa: E402
from gerald_tools.wait_state import (  # noqa: E402
    MAX_OBSERVE_BUDGET_MS,
    MAX_POLL_MS,
    MAX_TIMEOUT_MS,
    MIN_POLL_MS,
    poll_wait_state,
)

# ---------------------------------------------------------------------------
# Fakes
# ---------------------------------------------------------------------------


class FakeBridge:
    """Minimal bridge double: records calls, replays a queued envelope list."""

    def __init__(self, envelopes=None, status=None) -> None:
        self.calls: list[tuple[str, dict, float]] = []
        self.envelopes = list(envelopes or [{"ok": True, "result": {}}])
        self._status = status or {"connected": True, "running": True, "port": 43839}

    def status(self):
        return dict(self._status)

    def request_sync(self, method, params=None, *, timeout_s=20.0):
        self.calls.append((method, dict(params or {}), timeout_s))
        if len(self.envelopes) > 1:
            return self.envelopes.pop(0)
        return self.envelopes[0]

    @property
    def last(self):
        return self.calls[-1] if self.calls else None


def _pair_disabled(config, *, force_refresh=False, timeout_s=None):
    return {"auto_paired": False, "outcome": "disabled", "reason": "auto_pair_disabled"}


def _elem(name, role="button", rect=(10, 10, 40, 20), *, rid=(1, 2), enabled=True,
          actions=("invoke",), ctrl=50000):
    return RawElement(
        role=role,
        name=name,
        rect=rect,
        hwnd=0,
        control_type=ctrl,
        enabled=enabled,
        focusable=True,
        parent=None,
        actions=tuple(actions),
        runtime_id=tuple(rid),
        element=None,
    )


class FakeProvider:
    """Deterministic UIA stand-in (subset used by the observer)."""

    def __init__(self, hwnd=100, elements=None, windows=None):
        self.hwnd = hwnd
        self.elements = list(elements if elements is not None else [_elem("OK")])
        self.windows = list(
            windows
            if windows is not None
            else [
                WindowInfo(
                    hwnd=hwnd, title="Notepad — untitled", klass="Notepad",
                    rect=(0, 0, 400, 300), z=0, focused=True,
                )
            ]
        )
        self.calls: list[str] = []

    def foreground_hwnd(self):
        self.calls.append("foreground_hwnd")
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
        elements = self.elements[:cap]
        out = [RawElement(**{**element.__dict__, "hwnd": int(hwnd)}) for element in elements]
        return WindowScan(elements=out, truncated=len(self.elements) > cap, visited=len(elements))

    def live_rect(self, element):
        return (20, 20, 40, 20)

    def is_alive(self, element):
        return True

    def invoke(self, element):
        return None


class _Base(unittest.TestCase):
    def setUp(self) -> None:
        self.root = tempfile.mkdtemp(prefix="gerald_wait_state_")
        self.outside = tempfile.mkdtemp(prefix="gerald_wait_state_out_")
        self.cfg = PolicyConfig(
            allowed_roots=(self.root,),
            audit_enabled=False,
            screenshot_dir=os.path.join(self.root, "shots"),
            browser_enabled=True,
            browser_port=43839,
            browser_token_file=os.path.join(self.outside, "token.txt"),
            browser_max_text=4_000,
            context_dir=os.path.join(self.root, "ctx"),
        )
        browser.set_bridge_override(None)
        browser.set_pairing_override(_pair_disabled)
        browser_bridge.set_session_silent_override(None)
        observe.set_observer_override(None)

    def tearDown(self) -> None:
        browser.set_bridge_override(None)
        browser.set_pairing_override(None)
        browser_bridge.set_session_silent_override(None)
        observe.set_observer_override(None)
        shutil.rmtree(self.root, ignore_errors=True)
        shutil.rmtree(self.outside, ignore_errors=True)

    def use_bridge(self, fake: FakeBridge) -> FakeBridge:
        browser.set_bridge_override(fake)  # type: ignore[arg-type]
        return fake

    def use_desktop(self, provider: FakeProvider) -> DesktopObserver:
        observer = DesktopObserver(provider, inline=True)
        observe.set_observer_override(observer)
        return observer


class _FakeClock:
    """Deterministic monotonic clock: sleeping advances the clock."""

    def __init__(self, start: float = 1000.0) -> None:
        self.now = float(start)
        self.sleeps: list[float] = []

    def __call__(self) -> float:
        return self.now

    def sleep(self, seconds: float) -> None:
        self.sleeps.append(float(seconds))
        self.now += float(seconds)


def _observe_sequence(snapshots, wait_ms_log=None):
    """Build an observe callable replaying *snapshots* in order (last repeats)."""
    state = {"i": 0}

    def observe_fn(*, wait_ms: int = 0):
        if wait_ms_log is not None:
            wait_ms_log.append(int(wait_ms))
        index = min(state["i"], len(snapshots) - 1)
        state["i"] += 1
        return snapshots[index]

    return observe_fn


def _snap(elements, *, url="https://example.com/app", epoch=1, title="Settings"):
    return {"url": url, "title": title, "epoch": epoch, "elements": elements}


# ---------------------------------------------------------------------------
# Loop structure
# ---------------------------------------------------------------------------


class PollLoopTests(unittest.TestCase):
    def test_matched_at_poll_0_reports_already_true(self) -> None:
        clock = _FakeClock()
        waits: list[int] = []
        result = poll_wait_state(
            {"element_present": {"name": "Save"}},
            _observe_sequence([_snap([{"ref": "e1@1", "role": "button", "name": "Save"}])], waits),
            domain="browser",
            timeout_ms=5000,
            poll_ms=250,
            clock=clock,
            sleep=clock.sleep,
        )
        self.assertTrue(result["ok"])
        self.assertTrue(result["matched"])
        self.assertIs(result["already"], True)
        self.assertEqual(result["matched_at"], "poll_0")
        self.assertEqual(result["polls"], 1)
        self.assertEqual(result["elapsed_ms"], 0)
        self.assertEqual(clock.sleeps, [])
        self.assertEqual(waits, [MAX_OBSERVE_BUDGET_MS])

    def test_matched_on_a_later_poll_is_not_already(self) -> None:
        clock = _FakeClock()
        snapshots = [
            _snap([]),
            _snap([]),
            _snap([{"ref": "e1@1", "role": "button", "name": "Save"}]),
        ]
        result = poll_wait_state(
            {"element_present": {"name": "Save"}},
            _observe_sequence(snapshots),
            domain="browser",
            timeout_ms=5000,
            poll_ms=250,
            clock=clock,
            sleep=clock.sleep,
        )
        self.assertTrue(result["matched"])
        self.assertIs(result["already"], False)
        self.assertEqual(result["polls"], 3)
        self.assertEqual(result["matched_at"], "poll_n")
        self.assertEqual(len(clock.sleeps), 2)
        self.assertTrue(all(0 < s <= 0.25 for s in clock.sleeps))

    def test_timeout_is_ok_true_matched_false_with_reason(self) -> None:
        clock = _FakeClock()
        result = poll_wait_state(
            {"element_present": {"name": "Never"}},
            _observe_sequence([_snap([])]),
            domain="browser",
            timeout_ms=1000,
            poll_ms=250,
            clock=clock,
            sleep=clock.sleep,
        )
        self.assertTrue(result["ok"])
        self.assertFalse(result["matched"])
        self.assertEqual(result["reason"], "wait_timeout")
        self.assertIsNone(result["matched_at"])
        self.assertIs(result["already"], False)
        self.assertGreaterEqual(result["elapsed_ms"], 1000)
        self.assertGreaterEqual(result["polls"], 2)
        self.assertNotIn("error", result)

    def test_observe_budget_is_min_of_3000_and_remaining(self) -> None:
        clock = _FakeClock()
        waits: list[int] = []
        result = poll_wait_state(
            {"element_present": {"name": "Never"}},
            _observe_sequence(
                [[_snap([])], [_snap([])], [_snap([])]][-1], waits
            ),
            domain="browser",
            timeout_ms=4000,
            poll_ms=1000,
            clock=clock,
            sleep=clock.sleep,
        )
        self.assertTrue(result["ok"])
        # First poll: min(3000, 4000) == 3000.
        self.assertEqual(waits[0], 3000)
        self.assertTrue(all(w <= MAX_OBSERVE_BUDGET_MS for w in waits))
        # The last poll's budget must not exceed the remaining wait budget.
        self.assertLessEqual(waits[-1], 1000)

    def test_loop_stops_after_the_deadline(self) -> None:
        clock = _FakeClock()
        waits: list[int] = []
        result = poll_wait_state(
            {"text_present": {"text": "never"}},
            _observe_sequence([_snap([])], waits),
            domain="browser",
            timeout_ms=600,
            poll_ms=200,
            clock=clock,
            sleep=clock.sleep,
        )
        self.assertEqual(result["reason"], "wait_timeout")
        # 0 / 200 / 400 / 600 ms -> 4 polls, 3 sleeps.
        self.assertEqual(result["polls"], 4)
        self.assertEqual(len(clock.sleeps), 3)
        self.assertLessEqual(clock.now - 1000.0, 0.6)

    def test_short_remaining_budget_shrinks_the_observe_wait(self) -> None:
        clock = _FakeClock()
        waits: list[int] = []
        poll_wait_state(
            {"text_present": {"text": "never"}},
            _observe_sequence([_snap([])], waits),
            domain="browser",
            timeout_ms=500,
            poll_ms=250,
            clock=clock,
            sleep=clock.sleep,
        )
        self.assertEqual(waits[0], 500)  # min(3000, 500)
        self.assertTrue(all(0 <= w <= 500 for w in waits))

    def test_poll_ms_floor_does_not_shrink_below_the_minimum(self) -> None:
        clock = _FakeClock()
        result = poll_wait_state(
            {"text_present": {"text": "never"}},
            _observe_sequence([_snap([])]),
            domain="browser",
            timeout_ms=1000,
            poll_ms=250,
            clock=clock,
            sleep=clock.sleep,
        )
        self.assertEqual(result["reason"], "wait_timeout")
        self.assertTrue(all(s >= 0.25 for s in clock.sleeps))


# ---------------------------------------------------------------------------
# Ref pinning
# ---------------------------------------------------------------------------


class RefPinningTests(unittest.TestCase):
    def test_ref_turnover_reports_ref_refreshed_and_ref_new(self) -> None:
        clock = _FakeClock()
        snapshots = [
            _snap([
                # Poll 0: the same element is still disabled, so the wait must
                # keep polling until the epoch (and refs) turn over.
                {"ref": "e1@1", "role": "button", "name": "Save", "disabled": True},
                {"ref": "e2@1", "role": "button", "name": "Cancel"},
            ]),
            _snap([
                {"ref": "e9@2", "role": "button", "name": "Save"},
                {"ref": "e10@2", "role": "button", "name": "Cancel"},
            ], epoch=2),
        ]
        result = poll_wait_state(
            {"element_enabled": {"ref": "e1@1"}},
            _observe_sequence(snapshots),
            domain="browser",
            timeout_ms=2000,
            poll_ms=250,
            clock=clock,
            sleep=clock.sleep,
        )
        self.assertTrue(result["matched"])
        self.assertIs(result["ref_refreshed"], True)
        self.assertEqual(result["ref_new"], "e9@2")
        self.assertEqual(result["epoch"], 2)

    def test_pinned_descriptor_survives_a_ref_renumbering(self) -> None:
        """A pinned ref resolves by descriptor, so the wait still matches."""
        clock = _FakeClock()
        snapshots = [
            _snap([{"ref": "w1", "role": "button", "name": "OK", "enabled": False}]),
            _snap([{"ref": "w7", "role": "button", "name": "OK", "enabled": True}]),
        ]
        result = poll_wait_state(
            {"element_enabled": {"ref": "w1"}},
            _observe_sequence(snapshots),
            domain="desktop",
            timeout_ms=2000,
            poll_ms=250,
            clock=clock,
            sleep=clock.sleep,
        )
        self.assertTrue(result["matched"])
        self.assertEqual(result["polls"], 2)
        self.assertIs(result["ref_refreshed"], True)
        self.assertEqual(result["ref_new"], "w7")

    def test_ref_missing_on_entry_is_stale_ref(self) -> None:
        clock = _FakeClock()
        result = poll_wait_state(
            {"element_enabled": {"ref": "e404@1"}},
            _observe_sequence([_snap([{"ref": "e1@1", "role": "button", "name": "Save"}])]),
            domain="browser",
            timeout_ms=2000,
            poll_ms=250,
            clock=clock,
            sleep=clock.sleep,
        )
        self.assertFalse(result["ok"])
        self.assertFalse(result["matched"])
        self.assertEqual(result["reason"], "stale_ref")
        self.assertEqual(result["error"]["code"], "stale_ref")
        self.assertIn("e404@1", result["error"]["message"])
        self.assertTrue(result.get("hint"))
        self.assertEqual(result["polls"], 1)

    def test_no_ref_refresh_when_the_ref_is_stable(self) -> None:
        clock = _FakeClock()
        snapshots = [
            _snap([{"ref": "e1@1", "role": "button", "name": "Save"}]),
            _snap([{"ref": "e1@1", "role": "button", "name": "Save"}]),
        ]
        result = poll_wait_state(
            {"element_enabled": {"ref": "e1@1"}},
            _observe_sequence(snapshots),
            domain="browser",
            timeout_ms=2000,
            poll_ms=250,
            clock=clock,
            sleep=clock.sleep,
        )
        self.assertTrue(result["matched"])
        self.assertIs(result["ref_refreshed"], False)
        self.assertIsNone(result["ref_new"])


# ---------------------------------------------------------------------------
# Clamps
# ---------------------------------------------------------------------------


class ClampTests(unittest.TestCase):
    def test_poll_ms_floor_and_ceiling(self) -> None:
        self.assertEqual(wait_state._clamp_poll(1), MIN_POLL_MS)
        self.assertEqual(wait_state._clamp_poll(50), MIN_POLL_MS)
        self.assertEqual(wait_state._clamp_poll(99_999), MAX_POLL_MS)

    def test_timeout_clamp_flags_clamped(self) -> None:
        value, clamped = wait_state._clamp_timeout(999_999)
        self.assertEqual(value, MAX_TIMEOUT_MS)
        self.assertEqual(value, 18_000)
        self.assertIs(clamped, True)
        value, clamped = wait_state._clamp_timeout(5000)
        self.assertEqual(value, 5000)
        self.assertIs(clamped, False)

    def test_timeout_below_the_floor_is_an_error(self) -> None:
        from gerald_tools.policy import PolicyError

        with self.assertRaises(PolicyError):
            wait_state._clamp_timeout(50)
        with self.assertRaises(PolicyError):
            wait_state._clamp_timeout("soon")


# ---------------------------------------------------------------------------
# Tool-level behaviour (browser)
# ---------------------------------------------------------------------------


class BrowserToolTests(_Base):
    def test_already_true_at_poll_0(self) -> None:
        fake = self.use_bridge(
            FakeBridge(
                [
                    {
                        "ok": True,
                        "result": {
                            "tabId": 3,
                            "epoch": 7,
                            "url": "https://example.com/app/settings",
                            "title": "Settings",
                            "elements": [
                                {"ref": "e1@7", "role": "button", "name": "Save", "tag": "button"}
                            ],
                        },
                    }
                ]
            )
        )
        result = wait_state.browser_wait_state(
            self.cfg, {"element_present": {"role": "button", "name": "Save"}}, timeout_ms=3000
        )
        self.assertTrue(result["ok"], result)
        self.assertTrue(result["matched"])
        self.assertIs(result["already"], True)
        self.assertEqual(result["polls"], 1)
        self.assertEqual(result["matched_at"], "poll_0")
        self.assertEqual(result["epoch"], 7)
        self.assertEqual(result["domain"], "browser")
        # The poll went through the same wire method browser_observe uses.
        method, params, timeout_s = fake.last
        self.assertEqual(method, "observe")
        self.assertEqual(params["scope"], "tab")
        self.assertGreaterEqual(timeout_s, 8.0)
        self.assertNotIn("observed", result)

    def test_include_observe_adds_the_summary(self) -> None:
        self.use_bridge(
            FakeBridge(
                [
                    {
                        "ok": True,
                        "result": {
                            "tabId": 1,
                            "epoch": 2,
                            "url": "https://example.com/app",
                            "title": "App",
                            "elements": [{"ref": "e1@2", "role": "button", "name": "Go"}],
                        },
                    }
                ]
            )
        )
        result = wait_state.browser_wait_state(
            self.cfg,
            {"text_present": {"text": "Go"}},
            timeout_ms=3000,
            include_observe=True,
        )
        self.assertTrue(result["matched"])
        observed = result["observed"]
        self.assertEqual(observed["element_count"], 1)
        self.assertEqual(observed["url"], "https://example.com/app")
        self.assertEqual(observed["epoch"], 2)

    def test_timeout_envelope_through_the_tool(self) -> None:
        self.use_bridge(
            FakeBridge(
                [
                    {
                        "ok": True,
                        "result": {"tabId": 1, "epoch": 1, "url": "https://example.com/app",
                                   "elements": []},
                    }
                ]
            )
        )
        result = wait_state.browser_wait_state(
            self.cfg,
            {"element_present": {"name": "Never"}},
            timeout_ms=wait_state.MIN_TIMEOUT_MS,
            poll_ms=wait_state.MIN_POLL_MS,
        )
        self.assertTrue(result["ok"])
        self.assertFalse(result["matched"])
        self.assertEqual(result["reason"], "wait_timeout")
        self.assertGreaterEqual(result["polls"], 1)

    def test_18s_clamp_is_reported(self) -> None:
        self.use_bridge(
            FakeBridge(
                [
                    {
                        "ok": True,
                        "result": {"tabId": 1, "epoch": 1, "url": "https://example.com/app",
                                   "elements": [{"ref": "e1@1", "role": "button", "name": "Go"}]},
                    }
                ]
            )
        )
        result = wait_state.browser_wait_state(
            self.cfg, {"element_present": {"name": "Go"}}, timeout_ms=999_999
        )
        self.assertTrue(result["matched"])
        self.assertIs(result["clamped"], True)
        self.assertEqual(result["timeout_ms"], MAX_TIMEOUT_MS)

    def test_unsupported_predicate_window_title_on_browser(self) -> None:
        fake = self.use_bridge(FakeBridge([{"ok": True, "result": {}}]))
        result = wait_state.browser_wait_state(
            self.cfg, {"window_title_matches": "Notepad*"}, timeout_ms=2000
        )
        self.assertFalse(result["ok"])
        self.assertEqual(result["reason"], "unsupported_predicate")
        self.assertEqual(result["key"], "window_title_matches")
        self.assertEqual(fake.calls, [])  # nothing was observed

    def test_invalid_predicate_names_the_offending_key(self) -> None:
        fake = self.use_bridge(FakeBridge([{"ok": True, "result": {}}]))
        result = wait_state.browser_wait_state(
            self.cfg, {"all_of": [{"url_matches": "https://x/**"}]}, timeout_ms=2000
        )
        self.assertFalse(result["ok"])
        self.assertEqual(result["reason"], "invalid_predicate")
        self.assertEqual(result["key"], "all_of")
        self.assertEqual(fake.calls, [])

    def test_stale_ref_through_the_tool(self) -> None:
        self.use_bridge(
            FakeBridge(
                [
                    {
                        "ok": True,
                        "result": {"tabId": 1, "epoch": 5, "url": "https://example.com/app",
                                   "elements": [{"ref": "e1@5", "role": "button", "name": "Save"}]},
                    }
                ]
            )
        )
        result = wait_state.browser_wait_state(
            self.cfg, {"element_enabled": {"ref": "e9@1"}}, timeout_ms=2000
        )
        self.assertFalse(result["ok"])
        self.assertEqual(result["reason"], "stale_ref")
        self.assertTrue(result.get("hint"))

    def test_bridge_failure_maps_to_bridge_unavailable(self) -> None:
        self.use_bridge(
            FakeBridge(
                [
                    {
                        "ok": False,
                        "error": {
                            "code": "browser_not_connected",
                            "message": "no extension connected",
                            "sent": False,
                            "may_have_run": False,
                        },
                    }
                ]
            )
        )
        result = wait_state.browser_wait_state(
            self.cfg, {"element_present": {"name": "Save"}}, timeout_ms=2000
        )
        self.assertFalse(result["ok"])
        self.assertEqual(result["reason"], "bridge_unavailable")

    def test_browser_records_use_disabled_not_enabled(self) -> None:
        self.use_bridge(
            FakeBridge(
                [
                    {
                        "ok": True,
                        "result": {
                            "tabId": 1,
                            "epoch": 3,
                            "url": "https://example.com/app",
                            "elements": [
                                {"ref": "e1@3", "role": "button", "name": "Save",
                                 "disabled": True}
                            ],
                        },
                    }
                ]
            )
        )
        result = wait_state.browser_wait_state(
            self.cfg, {"element_enabled": {"ref": "e1@3"}}, timeout_ms=wait_state.MIN_TIMEOUT_MS
        )
        # Not matched (the button is disabled) and the wait times out honestly.
        self.assertTrue(result["ok"])
        self.assertFalse(result["matched"])
        self.assertEqual(result["reason"], "wait_timeout")


# ---------------------------------------------------------------------------
# Tool-level behaviour (desktop)
# ---------------------------------------------------------------------------


class DesktopToolTests(_Base):
    def test_already_true_at_poll_0(self) -> None:
        provider = FakeProvider(elements=[_elem("OK", rid=(1, 1)), _elem("Cancel", rid=(1, 2))])
        self.use_desktop(provider)
        result = wait_state.desktop_wait_state(
            self.cfg, {"element_present": {"role": "button", "name": "OK"}}, timeout_ms=3000
        )
        self.assertTrue(result["ok"], result)
        self.assertTrue(result["matched"])
        self.assertIs(result["already"], True)
        self.assertEqual(result["polls"], 1)
        self.assertEqual(result["domain"], "desktop")
        self.assertEqual(result["epoch"], 1)

    def test_window_title_matches_on_desktop(self) -> None:
        self.use_desktop(FakeProvider())
        result = wait_state.desktop_wait_state(
            self.cfg,
            {"window_title_matches": "Notepad*"},
            timeout_ms=3000,
            include_observe=True,
        )
        self.assertTrue(result["matched"])
        self.assertEqual(result["observed"]["title"], "Notepad — untitled")

    def test_element_enabled_timeout_when_still_disabled(self) -> None:
        self.use_desktop(
            FakeProvider(elements=[_elem("Apply", rid=(2, 1), enabled=False, actions=())])
        )
        result = wait_state.desktop_wait_state(
            self.cfg,
            {"element_enabled": {"name": "Apply"}},
            timeout_ms=wait_state.MIN_TIMEOUT_MS,
            poll_ms=wait_state.MIN_POLL_MS,
        )
        self.assertTrue(result["ok"])
        self.assertFalse(result["matched"])
        self.assertEqual(result["reason"], "wait_timeout")

    def test_unsupported_predicate_url_matches_on_desktop(self) -> None:
        provider = FakeProvider()
        self.use_desktop(provider)
        result = wait_state.desktop_wait_state(
            self.cfg, {"url_matches": "https://x/**"}, timeout_ms=2000
        )
        self.assertFalse(result["ok"])
        self.assertEqual(result["reason"], "unsupported_predicate")
        self.assertEqual(result["key"], "url_matches")
        self.assertEqual(provider.calls, [])  # no observe happened

    def test_unknown_hwnd_is_refused_honestly(self) -> None:
        self.use_desktop(FakeProvider())
        result = wait_state.desktop_wait_state(
            self.cfg,
            {"element_present": {"name": "OK"}},
            timeout_ms=2000,
            hwnd=4242,
        )
        self.assertFalse(result["ok"])
        self.assertIn(result["reason"], {"hwnd_not_found", "window_not_found"})

    def test_non_integer_hwnd_is_rejected_before_observing(self) -> None:
        provider = FakeProvider()
        self.use_desktop(provider)
        result = wait_state.desktop_wait_state(
            self.cfg, {"element_present": {"name": "OK"}}, timeout_ms=2000, hwnd="not-a-number"
        )
        self.assertFalse(result["ok"])
        self.assertEqual(result["reason"], "hwnd_not_found")
        self.assertEqual(provider.calls, [])

    def test_dependency_missing_passes_through(self) -> None:
        class ExplodingObserver:
            def observe(self, **kwargs):
                raise observe.DependencyMissing("uiautomation is not installed")

        observe.set_observer_override(ExplodingObserver())  # type: ignore[arg-type]
        result = wait_state.desktop_wait_state(
            self.cfg, {"element_present": {"name": "OK"}}, timeout_ms=2000
        )
        self.assertFalse(result["ok"])
        self.assertEqual(result["reason"], "dependency_missing")


# ---------------------------------------------------------------------------
# Envelope shape
# ---------------------------------------------------------------------------


class EnvelopeShapeTests(_Base):
    def test_success_envelope_keys(self) -> None:
        self.use_bridge(
            FakeBridge(
                [
                    {
                        "ok": True,
                        "result": {"tabId": 1, "epoch": 4, "url": "https://example.com/app",
                                   "elements": [{"ref": "e1@4", "role": "button", "name": "Go"}]},
                    }
                ]
            )
        )
        result = wait_state.browser_wait_state(
            self.cfg, {"element_present": {"name": "Go"}}, timeout_ms=3000
        )
        for key in (
            "ok",
            "matched",
            "already",
            "elapsed_ms",
            "polls",
            "matched_at",
            "ref_refreshed",
            "ref_new",
            "epoch",
            "clamped",
        ):
            self.assertIn(key, result, key)
        self.assertNotIn("reason", result)
        self.assertEqual(result["predicate"], {"element_present": {"name": "Go"}})

    def test_timeout_envelope_keys(self) -> None:
        self.use_bridge(
            FakeBridge(
                [
                    {
                        "ok": True,
                        "result": {"tabId": 1, "epoch": 4, "url": "https://example.com/app",
                                   "elements": []},
                    }
                ]
            )
        )
        result = wait_state.browser_wait_state(
            self.cfg,
            {"element_present": {"name": "Never"}},
            timeout_ms=wait_state.MIN_TIMEOUT_MS,
            poll_ms=wait_state.MIN_POLL_MS,
        )
        self.assertTrue(result["ok"])
        self.assertEqual(result["reason"], "wait_timeout")
        self.assertIsNone(result["matched_at"])
        self.assertIs(result["ref_refreshed"], False)
        self.assertIsNone(result["ref_new"])
        self.assertIs(result["clamped"], False)

    def test_observe_budget_never_exceeds_three_seconds_on_the_wire(self) -> None:
        fake = self.use_bridge(
            FakeBridge(
                [
                    {
                        "ok": True,
                        "result": {"tabId": 1, "epoch": 1, "url": "https://example.com/app",
                                   "elements": []},
                    }
                ]
            )
        )
        wait_state.browser_wait_state(
            self.cfg,
            {"element_present": {"name": "Never"}},
            timeout_ms=wait_state.MIN_TIMEOUT_MS,
            poll_ms=wait_state.MIN_POLL_MS,
        )
        for method, params, timeout_s in fake.calls:
            self.assertEqual(method, "observe")
            self.assertLessEqual(int(params.get("wait_ms", 0)), MAX_OBSERVE_BUDGET_MS)
            # A per-iteration budget, never one long bridge call.
            self.assertLess(timeout_s, 12.0)


if __name__ == "__main__":
    unittest.main()
