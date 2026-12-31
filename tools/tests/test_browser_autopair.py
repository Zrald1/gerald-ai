"""Unit tests for auto-pair healing (sentinel + reconnect wait + zombie evict).

Covers: the token-free ``paired_once.json`` sentinel lifecycle (mark / clear /
rotation), the bounded reconnect wait (budget clamp, elapsed accounting,
no pairing lock, no setup helper), the current-browser decision tree (only a
never-paired or invalidated install opens the one-time guide) and zombie
session eviction in the bridge registry.
"""

from __future__ import annotations

import json
import os
import shutil
import sys
import tempfile
import threading
import time
import unittest

_TOOLS_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
if _TOOLS_DIR not in sys.path:
    sys.path.insert(0, _TOOLS_DIR)

from gerald_tools import browser, browser_bridge as bb, browser_pairing as bp  # noqa: E402
from gerald_tools.policy import PolicyConfig  # noqa: E402

SECRET_TOKEN = "token-value-must-never-be-persisted-0123456789"


class FakeConn:
    """Minimal websocket double exposing only the state attributes probed."""

    def __init__(self, *, state_name: str = "OPEN", close_code=None) -> None:
        self.close_code = close_code

        class _State:
            name = state_name

        self.state = _State() if state_name else None

    async def send(self, payload):  # pragma: no cover - never awaited here
        return None


class _Base(unittest.TestCase):
    def setUp(self) -> None:
        self.root = tempfile.mkdtemp(prefix="gerald_autopair_")
        self.token_file = os.path.join(self.root, "token.txt")
        self.sentinel = os.path.join(self.root, bb.PAIRED_ONCE_FILENAME)
        bp.reset_auto_pair_state()
        bp.reset_setup_assist_state()
        bp.set_paired_once_path(None)
        self.config = PolicyConfig(
            allowed_roots=(self.root,),
            audit_enabled=False,
            browser_enabled=True,
            browser_auto_pair=True,
            browser_token_file=self.token_file,
            browser_auto_pair_timeout_s=30.0,
        )
        self.setup_calls: list[str] = []
        self._orig_setup = bp.browser_setup.perform_setup
        bp.browser_setup.perform_setup = self._fake_setup  # type: ignore[assignment]

    def tearDown(self) -> None:
        bp.browser_setup.perform_setup = self._orig_setup  # type: ignore[assignment]
        bp.set_paired_once_path(None)
        bp.reset_auto_pair_state()
        bp.reset_setup_assist_state()
        shutil.rmtree(self.root, ignore_errors=True)

    def _fake_setup(self, config):
        self.setup_calls.append("perform_setup")
        return {
            "ok": True,
            "result": {"opened": True, "guide_path": os.path.join(self.root, "setup.html")},
        }


class SentinelLifecycleTests(_Base):
    def test_mark_then_has_ever_paired_and_no_token_inside(self) -> None:
        self.assertFalse(bp.has_ever_paired(self.config))
        bp.mark_paired_once(self.config)
        self.assertTrue(bp.has_ever_paired(self.config))
        self.assertEqual(bp.paired_once_path(self.config), self.sentinel)
        self.assertTrue(os.path.isfile(self.sentinel))
        with open(self.sentinel, encoding="utf-8") as handle:
            raw = handle.read()
        payload = json.loads(raw)
        self.assertIn("first_hello_at", payload)
        self.assertIn("last_hello_at", payload)
        self.assertEqual(sorted(payload), ["first_hello_at", "last_hello_at"])
        self.assertNotIn(SECRET_TOKEN, raw)
        # No token-shaped key anywhere in the sentinel.
        self.assertNotIn("token", raw.lower())

    def test_mark_is_idempotent_and_preserves_first_hello(self) -> None:
        bp.mark_paired_once(self.config)
        with open(self.sentinel, encoding="utf-8") as handle:
            first = json.load(handle)["first_hello_at"]
        time.sleep(0.01)
        bp.mark_paired_once(self.config)
        with open(self.sentinel, encoding="utf-8") as handle:
            again = json.load(handle)
        self.assertEqual(again["first_hello_at"], first)
        self.assertGreaterEqual(again["last_hello_at"], first)

    def test_clear_forgets_the_sentinel(self) -> None:
        bp.mark_paired_once(self.config)
        self.assertTrue(bp.has_ever_paired(self.config))
        bp.clear_paired_once(self.config)
        self.assertFalse(bp.has_ever_paired(self.config))
        self.assertFalse(os.path.exists(self.sentinel))
        # Clearing twice is harmless.
        bp.clear_paired_once(self.config)

    def test_token_rotation_clears_the_sentinel(self) -> None:
        token = bb.PairingToken(self.token_file)
        token.value()  # creates the token file
        bp.mark_paired_once(self.config)
        self.assertTrue(bp.has_ever_paired(self.config))
        # Rotate: a freshly written token invalidates the previous pairing.
        os.remove(self.token_file)
        fresh = bb.PairingToken(self.token_file)
        fresh._write_new_file()
        self.assertFalse(os.path.exists(self.sentinel))
        self.assertFalse(bp.has_ever_paired(self.config))

    def test_bridge_marks_paired_once_on_accepted_hello_surface(self) -> None:
        bridge = bb.BrowserBridge(token_file=self.token_file)
        self.assertFalse(bridge.has_ever_paired())
        bridge._mark_paired_once()
        self.assertTrue(bridge.has_ever_paired())
        bridge._clear_paired_once()
        self.assertFalse(bridge.has_ever_paired())

    def test_rejected_hello_clears_the_sentinel_in_source(self) -> None:
        # Doc-drift guard: both rejected-hello branches must clear the sentinel
        # so an installed-but-stale extension re-runs the one-time guide.
        with open(bb.__file__, encoding="utf-8") as handle:
            source = handle.read()
        self.assertEqual(source.count("self._clear_paired_once()"), 2)
        self.assertIn("self._mark_paired_once()", source)


class ReconnectWaitTests(_Base):
    def test_budget_is_clamped_by_the_auto_pair_timeout(self) -> None:
        self.assertEqual(bp._reconnect_wait_budget(self.config), 15.0)
        tight = PolicyConfig(
            allowed_roots=(self.root,),
            audit_enabled=False,
            browser_token_file=self.token_file,
            browser_auto_pair_timeout_s=8.0,
        )
        self.assertEqual(bp._reconnect_wait_budget(tight), 3.0)
        minimal = PolicyConfig(
            allowed_roots=(self.root,),
            audit_enabled=False,
            browser_token_file=self.token_file,
            browser_auto_pair_timeout_s=5.0,
        )
        self.assertEqual(bp._reconnect_wait_budget(minimal), 0.0)

    def test_wait_returns_fast_when_the_bridge_reports_connected(self) -> None:
        class ReconnectingBridge:
            def __init__(self) -> None:
                self.calls: list[tuple[float, int]] = []

            def status(self):
                return {"connected": False, "running": True, "port": 43839}

            def wait_for_connected(self, timeout_s, *, poll_ms=500):
                self.calls.append((timeout_s, poll_ms))
                return True, 12

        bridge = ReconnectingBridge()
        started = time.monotonic()
        result = bp.wait_for_bridge_connected(self.config, bridge)
        elapsed = time.monotonic() - started
        self.assertTrue(result["connected"])
        self.assertTrue(result["waited"])
        self.assertEqual(result["polls"], 1)
        self.assertLess(elapsed, 1.0)  # fast path, not the whole budget
        self.assertEqual(bridge.calls[0][1], bp.RECONNECT_POLL_MS)

    def test_wait_times_out_and_reports_elapsed(self) -> None:
        class SilentBridge:
            def status(self):
                return {"connected": False, "running": True, "port": 43839}

        result = bp.wait_for_bridge_connected(self.config, SilentBridge(), timeout_s=0.25)
        self.assertFalse(result["connected"])
        self.assertTrue(result["waited"])
        self.assertGreaterEqual(result["elapsed_ms"], 200)
        self.assertGreaterEqual(result["polls"], 2)

    def test_zero_budget_does_not_wait(self) -> None:
        class SilentBridge:
            def __init__(self) -> None:
                self.calls = 0

            def status(self):
                self.calls += 1
                return {"connected": False, "running": True, "port": 43839}

            def wait_for_connected(self, timeout_s, *, poll_ms=500):
                raise AssertionError("must not wait with a zero budget")

        started = time.monotonic()
        result = bp.wait_for_bridge_connected(self.config, SilentBridge(), timeout_s=0.0)
        self.assertFalse(result["connected"])
        self.assertFalse(result["waited"])
        self.assertLess(time.monotonic() - started, 0.5)

    def test_wait_never_holds_the_pairing_lock_or_opens_setup(self) -> None:
        class ReconnectingBridge:
            def status(self):
                return {"connected": False, "running": True, "port": 43839}

            def wait_for_connected(self, timeout_s, *, poll_ms=500):
                # The pairing lock must be free *while* the wait is running.
                acquired = bp._PAIR_LOCK.acquire(blocking=False)
                if acquired:
                    bp._PAIR_LOCK.release()
                return acquired, 5

        result = bp.wait_for_bridge_connected(self.config, ReconnectingBridge(), timeout_s=1.0)
        self.assertTrue(result["connected"])
        self.assertFalse(bb._read_paired_once(self.sentinel))
        self.assertEqual(self.setup_calls, [])

    def test_budget_used_by_default(self) -> None:
        class Recorder:
            def __init__(self) -> None:
                self.timeouts: list[float] = []

            def status(self):
                return {"connected": False, "running": True, "port": 43839}

            def wait_for_connected(self, timeout_s, *, poll_ms=500):
                self.timeouts.append(timeout_s)
                return False, int(timeout_s * 1000)

        bridge = Recorder()
        bp.wait_for_bridge_connected(self.config, bridge)
        self.assertEqual(bridge.timeouts, [15.0])


class CurrentBrowserGateTests(_Base):
    def _patch_bridge(self, bridge) -> None:
        self._orig_lookup = bp._lookup_bridge
        self._orig_resolve = bp._resolve_bridge
        bp._lookup_bridge = lambda config: bridge  # type: ignore[assignment]
        bp._resolve_bridge = lambda config: bridge  # type: ignore[assignment]
        self.addCleanup(self._restore_bridge)

    def _restore_bridge(self) -> None:
        bp._lookup_bridge = self._orig_lookup  # type: ignore[assignment]
        bp._resolve_bridge = self._orig_resolve  # type: ignore[assignment]

    def test_never_paired_opens_the_guide(self) -> None:
        class SilentBridge:
            def status(self):
                return {"connected": False, "running": True, "port": 43839}

            def wait_for_connected(self, timeout_s, *, poll_ms=500):
                raise AssertionError("a never-paired install must not wait")

        self._patch_bridge(SilentBridge())
        orig_wait = bp._wait_for_new_session
        bp._wait_for_new_session = lambda bridge, generation, wait_s: False
        try:
            result = bp.ensure_paired(self.config)
        finally:
            bp._wait_for_new_session = orig_wait
        self.assertEqual(result["outcome"], "failed")
        self.assertEqual(result["reason"], bp.REASON_CURRENT_BROWSER_NOT_PAIRED)
        self.assertEqual(self.setup_calls, ["perform_setup"])
        self.assertTrue(result.get("setup_opened"))

    def test_previously_paired_timeout_is_not_not_paired_and_opens_no_guide(self) -> None:
        class SilentBridge:
            def __init__(self) -> None:
                self.waited: list[float] = []

            def status(self):
                return {"connected": False, "running": True, "port": 43839}

            def wait_for_connected(self, timeout_s, *, poll_ms=500):
                self.waited.append(timeout_s)
                return False, int(timeout_s * 1000)

        bp.mark_paired_once(self.config)
        bridge = SilentBridge()
        self._patch_bridge(bridge)
        result = bp.ensure_paired(self.config)
        self.assertEqual(result["outcome"], "failed")
        self.assertEqual(result["reason"], bp.REASON_BROWSER_RECONNECTING)
        self.assertIs(result["setup_opened"], False)
        self.assertEqual(self.setup_calls, [])
        self.assertTrue(bridge.waited)
        self.assertEqual(bridge.waited[0], 15.0)
        self.assertIn("reconnecting", result["hint"])
        self.assertNotIn(SECRET_TOKEN, json.dumps(result))

    def test_previously_paired_reconnect_succeeds(self) -> None:
        class ReconnectingBridge:
            def status(self):
                return {"connected": False, "running": True, "port": 43839}

            def wait_for_connected(self, timeout_s, *, poll_ms=500):
                return True, 40

        bp.mark_paired_once(self.config)
        self._patch_bridge(ReconnectingBridge())
        result = bp.ensure_paired(self.config)
        self.assertEqual(result["outcome"], bp.OUTCOME_PAIRED)
        self.assertTrue(result["auto_paired"])
        self.assertTrue(result.get("reconnected"))
        self.assertEqual(self.setup_calls, [])

    def test_cleared_sentinel_returns_to_the_guide_path(self) -> None:
        class SilentBridge:
            def status(self):
                return {"connected": False, "running": True, "port": 43839}

            def wait_for_connected(self, timeout_s, *, poll_ms=500):
                raise AssertionError("must not wait once the sentinel is gone")

        bp.mark_paired_once(self.config)
        bp.clear_paired_once(self.config)
        self._patch_bridge(SilentBridge())
        orig_wait = bp._wait_for_new_session
        bp._wait_for_new_session = lambda bridge, generation, wait_s: False
        try:
            result = bp.ensure_paired(self.config)
        finally:
            bp._wait_for_new_session = orig_wait
        self.assertEqual(result["reason"], bp.REASON_CURRENT_BROWSER_NOT_PAIRED)
        self.assertEqual(self.setup_calls, ["perform_setup"])

    def test_reconnect_wait_does_not_hold_the_pairing_lock(self) -> None:
        """The long wait must never hold the pairing lock."""
        release = threading.Event()

        class BlockingBridge:
            def __init__(self) -> None:
                self.entered = threading.Event()

            def status(self):
                return {"connected": False, "running": True, "port": 43839}

            def wait_for_connected(self, timeout_s, *, poll_ms=500):
                self.entered.set()
                release.wait(timeout=2.0)
                return False, 10

        bridge = BlockingBridge()
        out: list[dict] = []
        worker = threading.Thread(
            target=lambda: out.append(
                bp.wait_for_bridge_connected(self.config, bridge, timeout_s=1.0)
            ),
            daemon=True,
        )
        worker.start()
        self.assertTrue(bridge.entered.wait(timeout=2.0))
        # While the wait runs, the pairing lock is free for browser_setup/pair.
        acquired = bp._PAIR_LOCK.acquire(blocking=False)
        self.assertTrue(acquired, "reconnect wait must not hold the pairing lock")
        if acquired:
            bp._PAIR_LOCK.release()
        release.set()
        worker.join(timeout=5.0)
        self.assertFalse(out[0]["connected"])
        self.assertEqual(self.setup_calls, [])


class RetryOnceRuleTests(unittest.TestCase):
    def _env(self, **error):
        payload = {
            "code": "browser_not_connected",
            "message": "no extension",
            "sent": False,
            "may_have_run": False,
        }
        payload.update(error)
        return {"ok": False, "error": payload}

    def test_retry_only_when_sent_false(self) -> None:
        self.assertTrue(browser._should_auto_pair_retry(self._env()))
        self.assertFalse(browser._should_auto_pair_retry(self._env(sent="unknown")))
        self.assertFalse(browser._should_auto_pair_retry(self._env(sent=True)))
        self.assertFalse(browser._should_auto_pair_retry(self._env(may_have_run=True)))
        self.assertFalse(
            browser._should_auto_pair_retry(self._env(code="browser_timeout"))
        )


class ZombieSessionTests(unittest.TestCase):
    def _session(self, ws):
        return bb.ExtensionSession(session_id="s1", ws=ws)

    def test_closed_socket_is_evicted(self) -> None:
        bridge = bb.BrowserBridge(token="t")
        bridge._session = self._session(FakeConn(state_name="CLOSED", close_code=1006))
        self.assertTrue(bridge.connected)
        self.assertTrue(bridge.evict_zombie_sessions())
        self.assertFalse(bridge.connected)
        # Idempotent once evicted.
        self.assertFalse(bridge.evict_zombie_sessions())

    def test_open_socket_is_kept(self) -> None:
        bridge = bb.BrowserBridge(token="t")
        bridge._session = self._session(FakeConn(state_name="OPEN"))
        self.assertFalse(bridge.evict_zombie_sessions())
        self.assertTrue(bridge.connected)

    def test_wait_for_connected_ignores_zombies(self) -> None:
        bridge = bb.BrowserBridge(token="t")
        bridge._session = self._session(FakeConn(state_name="CLOSED", close_code=1006))
        started = time.monotonic()
        connected, _ = bridge.wait_for_connected(0.15, poll_ms=50)
        self.assertFalse(connected)
        self.assertFalse(bridge.connected)
        self.assertGreaterEqual(time.monotonic() - started, 0.05)

    def test_wait_for_connected_returns_true_when_a_session_is_live(self) -> None:
        bridge = bb.BrowserBridge(token="t")
        bridge._session = self._session(FakeConn(state_name="OPEN"))
        started = time.monotonic()
        connected, _ = bridge.wait_for_connected(1.0, poll_ms=50)
        self.assertTrue(connected)
        self.assertLess(time.monotonic() - started, 0.5)


if __name__ == "__main__":
    unittest.main()
