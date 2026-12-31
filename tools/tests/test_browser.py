"""Read-only recovery tests for ``gerald_tools.browser``.

A read-only bridge method whose envelope is ``browser_disconnected`` with
``may_have_run: false`` (a newer extension session replaced the one that should
have answered, before the command was dispatched) may be replayed once.
Mutating methods, ``sent:"unknown"`` and ``may_have_run:true`` are never
replayed.  A fake bridge is injected through ``browser.set_bridge_override`` so
no socket is ever opened.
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

from gerald_tools import browser  # noqa: E402
from gerald_tools.policy import PolicyConfig  # noqa: E402

CONNECTED_STATUS = {
    "running": True,
    "host": "127.0.0.1",
    "port": 43839,
    "connected": True,
    "bridge_version": 1,
    "session": {
        "session_id": "s-2",
        "extension_version": "0.1.0",
        "browser": "chrome/157",
        "capabilities": ["tabs", "scripting", "debugger"],
        "connected_seconds": 1.0,
    },
    "inflight": 0,
    "max_inflight": 16,
    "token_file": "/secret/place/token.txt",
    "rejected_connections": 0,
}

DISCONNECTED_STATUS = {
    **CONNECTED_STATUS,
    "connected": False,
    "session": None,
}


class ScriptedBridge:
    """Replays scripted ``status()`` and envelope sequences."""

    def __init__(self, statuses=None, envelopes=None) -> None:
        self._statuses = [dict(s) for s in (statuses or [CONNECTED_STATUS])]
        self._envelopes = list(envelopes or [])
        self.calls: list[tuple[str, dict, float]] = []

    def status(self):
        if len(self._statuses) > 1:
            return dict(self._statuses.pop(0))
        return dict(self._statuses[0])

    def request_sync(self, method, params=None, *, timeout_s=20.0):
        self.calls.append((method, dict(params or {}), timeout_s))
        if self._envelopes:
            if len(self._envelopes) > 1:
                return self._envelopes.pop(0)
            return self._envelopes[0]
        return {"ok": True, "result": {}}


def _disconnected(may_have_run=False, sent="unknown"):
    return {
        "ok": False,
        "error": {
            "code": "browser_disconnected",
            "message": "a newer extension session replaced this one before it answered",
            "sent": sent,
            "may_have_run": may_have_run,
        },
    }


class PairingRecorder:
    """Stand-in for ``browser_pairing.ensure_paired``."""

    def __init__(self, result=None) -> None:
        self.result = result if result is not None else {"outcome": "paired", "auto_paired": True}
        self.calls: list[dict] = []

    def __call__(self, config, *, force_refresh=False, timeout_s=None):
        self.calls.append({"force_refresh": force_refresh, "timeout_s": timeout_s})
        return dict(self.result)


class _Base(unittest.TestCase):
    def setUp(self) -> None:
        self.root = tempfile.mkdtemp(prefix="gerald_browser_session_test_")
        self.outside = tempfile.mkdtemp(prefix="gerald_browser_session_outside_")
        self.cfg = PolicyConfig(
            allowed_roots=(self.root,),
            audit_enabled=False,
            screenshot_dir=os.path.join(self.root, "shots"),
            browser_enabled=True,
            browser_port=43839,
            browser_token_file=os.path.join(self.outside, "token.txt"),
            browser_max_text=1_000,
            context_dir=os.path.join(self.root, "ctx"),
        )
        browser.set_bridge_override(None)
        browser.set_pairing_override(None)

    def tearDown(self) -> None:
        browser.set_bridge_override(None)
        browser.set_pairing_override(None)
        shutil.rmtree(self.root, ignore_errors=True)
        shutil.rmtree(self.outside, ignore_errors=True)

    def use(self, fake: ScriptedBridge) -> ScriptedBridge:
        browser.set_bridge_override(fake)  # type: ignore[arg-type]
        return fake

    def pair_with(self, result=None) -> PairingRecorder:
        recorder = PairingRecorder(result=result)
        browser.set_pairing_override(recorder)
        return recorder


class ReadOnlyDisconnectRetryTests(_Base):
    def test_read_only_disconnect_retries_once_with_a_newer_session(self) -> None:
        # The session was replaced between the search and the read: the read
        # never ran (may_have_run false) and a newer session is connected.
        fake = self.use(
            ScriptedBridge(
                statuses=[CONNECTED_STATUS],
                envelopes=[_disconnected(), {"ok": True, "result": {"text": "page body"}}],
            )
        )
        recorder = self.pair_with()
        result = browser.browser_get_page_content(self.cfg)
        self.assertTrue(result["ok"], result)
        self.assertEqual(result["result"]["text"], "page body")
        self.assertEqual([c[0] for c in fake.calls], ["get_page_text", "get_page_text"])
        # A newer session was already connected: no auto-pair needed.
        self.assertEqual(recorder.calls, [])

    def test_read_only_disconnect_auto_pairs_when_nothing_is_connected(self) -> None:
        fake = self.use(
            ScriptedBridge(
                statuses=[DISCONNECTED_STATUS],
                envelopes=[_disconnected(), {"ok": True, "result": {"text": "fresh"}}],
            )
        )
        recorder = self.pair_with({"outcome": "paired", "auto_paired": True})
        result = browser.browser_get_page_content(self.cfg)
        self.assertTrue(result["ok"], result)
        self.assertEqual(result["result"]["text"], "fresh")
        self.assertEqual(len(fake.calls), 2)
        self.assertEqual(len(recorder.calls), 1)
        self.assertEqual(fake.calls[0][0], "get_page_text")

    def test_read_only_disconnect_is_not_retried_when_pairing_fails(self) -> None:
        fake = self.use(
            ScriptedBridge(
                statuses=[DISCONNECTED_STATUS],
                envelopes=[_disconnected(), {"ok": True, "result": {"text": "never"}}],
            )
        )
        recorder = self.pair_with({"outcome": "failed", "reason": "browser_not_found"})
        result = browser.browser_list_tabs(self.cfg)
        self.assertFalse(result["ok"], result)
        self.assertEqual(result["error"]["code"], "browser_disconnected")
        self.assertFalse(result["error"]["may_have_run"])
        self.assertEqual(len(fake.calls), 1)
        self.assertEqual(len(recorder.calls), 1)

    def test_read_only_disconnect_retries_only_once(self) -> None:
        fake = self.use(
            ScriptedBridge(
                statuses=[CONNECTED_STATUS],
                envelopes=[_disconnected(), _disconnected()],
            )
        )
        self.pair_with()
        result = browser.browser_find_elements(self.cfg, "#main")
        self.assertFalse(result["ok"], result)
        self.assertEqual(result["error"]["code"], "browser_disconnected")
        self.assertEqual(len(fake.calls), 2)

    def test_read_only_disconnect_with_may_have_run_is_not_retried(self) -> None:
        fake = self.use(
            ScriptedBridge(
                statuses=[CONNECTED_STATUS],
                envelopes=[_disconnected(may_have_run=True), {"ok": True, "result": {}}],
            )
        )
        recorder = self.pair_with()
        result = browser.browser_get_page_content(self.cfg)
        self.assertFalse(result["ok"], result)
        self.assertTrue(result["error"]["may_have_run"])
        self.assertEqual(len(fake.calls), 1)
        self.assertEqual(recorder.calls, [])

    def test_mutating_disconnect_is_never_retried(self) -> None:
        for method_call in (
            lambda: browser.browser_click(self.cfg, selector="#go"),
            lambda: browser.browser_navigate(self.cfg, "https://example.com"),
            lambda: browser.browser_search(self.cfg, "gerald"),
        ):
            fake = self.use(
                ScriptedBridge(
                    statuses=[CONNECTED_STATUS],
                    envelopes=[_disconnected(), {"ok": True, "result": {}}],
                )
            )
            recorder = self.pair_with()
            result = method_call()
            self.assertFalse(result["ok"], result)
            self.assertEqual(result["error"]["code"], "browser_disconnected")
            self.assertEqual(len(fake.calls), 1)
            self.assertEqual(recorder.calls, [])

    def test_unsent_not_connected_retry_is_unchanged(self) -> None:
        envelope = {
            "ok": False,
            "error": {
                "code": "browser_not_connected",
                "message": "no extension is connected",
                "sent": False,
                "may_have_run": False,
            },
        }
        fake = self.use(
            ScriptedBridge(
                statuses=[DISCONNECTED_STATUS],
                envelopes=[envelope, {"ok": True, "result": {"tabs": [{"id": 1}]}}],
            )
        )
        recorder = self.pair_with({"outcome": "paired", "auto_paired": True})
        result = browser.browser_list_tabs(self.cfg)
        self.assertTrue(result["ok"], result)
        self.assertEqual(len(fake.calls), 2)
        self.assertEqual(len(recorder.calls), 1)

    def test_retry_never_leaks_a_token(self) -> None:
        self.use(
            ScriptedBridge(
                statuses=[CONNECTED_STATUS],
                envelopes=[_disconnected(), {"ok": True, "result": {"text": "ok", "token": "SECRET"}}],
            )
        )
        self.pair_with({"outcome": "paired", "token": "TOKENVALUE123"})
        result = browser.browser_get_page_content(self.cfg)
        text = str(result)
        self.assertNotIn("SECRET", text)
        self.assertNotIn("TOKENVALUE123", text)


if __name__ == "__main__":
    unittest.main()
