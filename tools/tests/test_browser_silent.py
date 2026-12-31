"""Unit tests for silent browser operation (``GERALD_BROWSER_SILENT``).

Covers: env parsing, silent precedence (per-call > session > env),
``managed_launch_args`` (exactly ``--headless=new`` added), wire injection of
the resolved boolean, managed+silent refusals, the ``browser_silent`` tool
(get / set / restart / pairing_locked) and the ``silent`` block on
``browser_status`` / ``browser_pair``.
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

from gerald_tools import browser, browser_bridge, browser_pairing  # noqa: E402
from gerald_tools.policy import PolicyConfig  # noqa: E402

CONNECTED_STATUS = {
    "running": True,
    "host": "127.0.0.1",
    "port": 43839,
    "connected": True,
    "bridge_version": 1,
    "session": {
        "session_id": "s-1",
        "extension_version": "0.1.0",
        "browser": "chrome/150",
        "capabilities": ["tabs", "scripting"],
        "connected_seconds": 1.0,
    },
    "inflight": 0,
    "max_inflight": 16,
    "token_file": "/secret/place/token.txt",
    "rejected_connections": 0,
}


class FakeBridge:
    """Records requests and replays one canned success envelope."""

    def __init__(self, envelope=None, status=None) -> None:
        self.calls: list[tuple[str, dict, float]] = []
        self.envelope = envelope or {"ok": True, "result": {}}
        self._status = status or CONNECTED_STATUS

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


class _Base(unittest.TestCase):
    def setUp(self) -> None:
        self.root = tempfile.mkdtemp(prefix="gerald_silent_test_")
        self.outside = tempfile.mkdtemp(prefix="gerald_silent_outside_")
        self.cfg = self._cfg()
        browser.set_bridge_override(None)
        browser.set_pairing_override(_pair_disabled)
        browser_bridge.set_session_silent_override(None)

    def tearDown(self) -> None:
        browser.set_bridge_override(None)
        browser.set_pairing_override(None)
        browser_bridge.set_session_silent_override(None)
        shutil.rmtree(self.root, ignore_errors=True)
        shutil.rmtree(self.outside, ignore_errors=True)

    def _cfg(self, **overrides) -> PolicyConfig:
        kwargs = dict(
            allowed_roots=(self.root,),
            audit_enabled=False,
            screenshot_dir=os.path.join(self.root, "shots"),
            browser_enabled=True,
            browser_port=43839,
            browser_token_file=os.path.join(self.outside, "token.txt"),
            browser_max_text=1_000,
            context_dir=os.path.join(self.root, "ctx"),
        )
        kwargs.update(overrides)
        return PolicyConfig(**kwargs)

    def managed_cfg(self, **overrides) -> PolicyConfig:
        return self._cfg(
            browser_target="managed",
            browser_profile_dir=os.path.join(self.root, "profile"),
            browser_extension_dir=self.root,
            browser_executable=os.path.join(self.root, "chrome.exe"),
            **overrides,
        )

    def use(self, fake: FakeBridge) -> FakeBridge:
        browser.set_bridge_override(fake)  # type: ignore[arg-type]
        return fake

    def headless(self, flag: bool):
        """Patch the managed-headless seam so no process table is consulted."""
        import unittest.mock as mock

        return mock.patch.object(browser, "_managed_headless_probe", return_value=flag)


class EnvParsingTests(unittest.TestCase):
    def test_default_is_on(self) -> None:
        self.assertTrue(PolicyConfig.from_env({}).browser_silent)

    def test_falsey_tokens_disable(self) -> None:
        for raw in ("0", "false", "FALSE", "no", "off", " off "):
            cfg = PolicyConfig.from_env({"GERALD_BROWSER_SILENT": raw})
            self.assertFalse(cfg.browser_silent, raw)

    def test_truthy_and_unknown_tokens_keep_it_on(self) -> None:
        for raw in ("1", "true", "yes", "on", "", "maybe"):
            cfg = PolicyConfig.from_env({"GERALD_BROWSER_SILENT": raw})
            self.assertTrue(cfg.browser_silent, raw)


class PrecedenceTests(unittest.TestCase):
    def test_call_beats_session_beats_env(self) -> None:
        r = browser_bridge.resolve_browser_silent_with_source
        self.assertEqual(r(None, None, True), (True, "env"))
        self.assertEqual(r(None, None, False), (False, "env"))
        self.assertEqual(r(None, False, True), (False, "session"))
        self.assertEqual(r(None, True, False), (True, "session"))
        self.assertEqual(r(True, False, False), (True, "call"))
        self.assertEqual(r(False, True, True), (False, "call"))
        # Non-boolean layers never win.
        self.assertEqual(r(None, None, False), (False, "env"))

    def test_resolve_browser_silent_boolean(self) -> None:
        self.assertTrue(browser_bridge.resolve_browser_silent(None, None, True))
        self.assertFalse(browser_bridge.resolve_browser_silent(False, True, True))
        self.assertTrue(browser_bridge.resolve_browser_silent(True, False, False))
        self.assertFalse(browser_bridge.resolve_browser_silent(None, False, True))

    def test_session_override_roundtrip(self) -> None:
        browser_bridge.set_session_silent_override(False)
        self.assertIs(browser_bridge.get_session_silent_override(), False)
        browser_bridge.set_session_silent_override(None)
        self.assertIsNone(browser_bridge.get_session_silent_override())


class ManagedLaunchArgsTests(unittest.TestCase):
    def _config(self) -> PolicyConfig:
        root = tempfile.mkdtemp(prefix="gerald_silent_args_")
        self.addCleanup(shutil.rmtree, root, True)
        return PolicyConfig(
            allowed_roots=(root,),
            audit_enabled=False,
            browser_target="managed",
            browser_profile_dir=os.path.join(root, "profile"),
            browser_extension_dir=root,
            browser_executable=os.path.join(root, "chrome.exe"),
            browser_cdp_port=9333,
        )

    def test_headless_flag_is_the_only_difference(self) -> None:
        cfg = self._config()
        plain = browser_pairing.managed_launch_args(cfg, silent=False)
        silent = browser_pairing.managed_launch_args(cfg, silent=True)
        self.assertEqual(len(silent), len(plain) + 1)
        self.assertEqual(silent[1], "--headless=new")
        self.assertEqual([a for a in silent if a != "--headless=new"], plain)

    def test_historical_flags_are_preserved(self) -> None:
        cfg = self._config()
        argv = browser_pairing.managed_launch_args(cfg, silent=True)
        self.assertIn("--enable-unsafe-extension-debugging", argv)
        self.assertIn("--no-startup-window", argv)
        self.assertIn("about:blank", argv)
        self.assertIn(f"--remote-debugging-port={cfg.browser_cdp_port}", argv)
        self.assertIn(f"--user-data-dir={cfg.browser_profile_path()}", argv)
        self.assertEqual(argv[0], cfg.browser_executable)

    def test_silent_false_keeps_no_headless_flag(self) -> None:
        cfg = self._config()
        self.assertNotIn("--headless=new", browser_pairing.managed_launch_args(cfg, silent=False))


class WireInjectionTests(_Base):
    def test_open_tab_sends_resolved_silent_true(self) -> None:
        fake = self.use(FakeBridge())
        browser.browser_open_tab(self.cfg, "https://example.com/a")
        method, params, _ = fake.last
        self.assertEqual(method, "open_tab")
        self.assertIs(params["silent"], True)
        self.assertIs(params["active"], True)

    def test_env_default_off_is_sent(self) -> None:
        fake = self.use(FakeBridge())
        browser.browser_open_tab(self._cfg(browser_silent=False), "https://example.com/a")
        self.assertIs(fake.last[1]["silent"], False)

    def test_session_override_beats_env(self) -> None:
        fake = self.use(FakeBridge())
        browser_bridge.set_session_silent_override(False)
        browser.browser_open_tab(self._cfg(browser_silent=True), "https://example.com/a")
        self.assertIs(fake.last[1]["silent"], False)

    def test_per_call_param_beats_session(self) -> None:
        fake = self.use(FakeBridge())
        browser_bridge.set_session_silent_override(True)
        browser.browser_open_tab(self.cfg, "https://example.com/a", silent=False)
        self.assertIs(fake.last[1]["silent"], False)
        browser.browser_search(self.cfg, "gerald", silent=False)
        self.assertEqual(fake.last[0], "search")
        self.assertIs(fake.last[1]["silent"], False)

    def test_restore_windows_carries_silent(self) -> None:
        fake = self.use(FakeBridge())
        browser.browser_restore_windows(self.cfg)
        self.assertEqual(fake.last[0], "restore_windows")
        self.assertIs(fake.last[1]["silent"], True)


class ManagedSilentRefusalTests(_Base):
    def test_headless_refuses_window_mutations(self) -> None:
        fake = self.use(FakeBridge())
        cfg = self.managed_cfg()
        with self.headless(True):
            calls = (
                lambda: browser.browser_window_create(cfg, url="https://example.com/a"),
                lambda: browser.browser_focus_window(cfg, window_id=4),
                lambda: browser.browser_window_update(cfg, 9, left=1, top=2),
                lambda: browser.browser_window_close(cfg, 9),
                lambda: browser.browser_workspace_arrange(cfg, work_left=0, work_top=0,
                                                          work_width=1000, work_height=700),
            )
            for call in calls:
                result = call()
                self.assertFalse(result["ok"], result)
                self.assertEqual(result["reason"], "silent_unsupported")
                self.assertEqual(result["error"]["code"], "silent_unsupported")
                self.assertIs(result["error"]["sent"], False)
                self.assertIs(result["error"]["may_have_run"], False)
        self.assertEqual(fake.calls, [])  # nothing left the daemon

    def test_headless_still_allows_open_tab(self) -> None:
        fake = self.use(FakeBridge())
        with self.headless(True):
            result = browser.browser_open_tab(self.managed_cfg(), "https://example.com/a")
        self.assertTrue(result["ok"], result)
        self.assertEqual(fake.last[0], "open_tab")

    def test_explicit_silent_false_while_headless_is_refused(self) -> None:
        fake = self.use(FakeBridge())
        with self.headless(True):
            result = browser.browser_focus_window(
                self.managed_cfg(), window_id=2, silent=False
            )
        self.assertFalse(result["ok"])
        self.assertEqual(result["reason"], "silent_unsupported")
        self.assertEqual(fake.calls, [])

    def test_visible_managed_browser_is_unaffected(self) -> None:
        fake = self.use(FakeBridge())
        with self.headless(False):
            result = browser.browser_window_create(
                self.managed_cfg(), url="https://example.com/a"
            )
        self.assertTrue(result["ok"], result)
        self.assertEqual(fake.last[0], "window_create")


class SilentToolTests(_Base):
    def test_get_reports_env_default(self) -> None:
        result = browser.browser_silent(self.cfg)
        self.assertTrue(result["ok"])
        self.assertIs(result["silent"], True)
        self.assertEqual(result["source"], "env")
        self.assertEqual(result["target"], "current")
        self.assertIsNone(result["override"])

    def test_get_reports_env_off(self) -> None:
        result = browser.browser_silent(self._cfg(browser_silent=False))
        self.assertIs(result["silent"], False)
        self.assertEqual(result["source"], "env")

    def test_set_is_live_in_current_mode(self) -> None:
        result = browser.browser_silent(self.cfg, silent=False)
        self.assertTrue(result["ok"])
        self.assertIs(result["silent"], False)
        self.assertEqual(result["source"], "session")
        self.assertEqual(result["applied"], "live")
        self.assertIs(browser_bridge.get_session_silent_override(), False)
        self.assertFalse(browser.browser_silent(self.cfg)["silent"])

    def test_set_reports_restart_required_while_managed_running(self) -> None:
        import unittest.mock as mock

        cfg = self.managed_cfg()
        with mock.patch.object(browser, "_managed_process_running", return_value=True):
            result = browser.browser_silent(cfg, silent=False)
        self.assertTrue(result["ok"])
        self.assertEqual(result["applied"], "restart_required")
        self.assertIn("restart_managed", result["note"])

    def test_set_is_live_managed_when_nothing_runs(self) -> None:
        import unittest.mock as mock

        cfg = self.managed_cfg()
        with mock.patch.object(browser, "_managed_process_running", return_value=False):
            result = browser.browser_silent(cfg, silent=True)
        self.assertEqual(result["applied"], "live")

    def test_restart_managed_applies_and_reports_restarted(self) -> None:
        import unittest.mock as mock

        cfg = self.managed_cfg()
        with mock.patch.object(
            browser_pairing,
            "restart_managed_browser",
            return_value={"ok": True, "stopped": 2, "silent": True},
        ) as restarter:
            result = browser.browser_silent(cfg, silent=True, restart_managed=True)
        self.assertTrue(result["ok"], result)
        self.assertEqual(result["applied"], "restarted")
        self.assertEqual(result["stopped_processes"], 2)
        self.assertEqual(restarter.call_count, 1)

    def test_restart_managed_reports_pairing_locked(self) -> None:
        import unittest.mock as mock

        cfg = self.managed_cfg()
        with mock.patch.object(
            browser_pairing,
            "restart_managed_browser",
            return_value={"ok": False, "reason": "pairing_locked"},
        ):
            result = browser.browser_silent(cfg, silent=True, restart_managed=True)
        self.assertFalse(result["ok"])
        self.assertEqual(result["reason"], "pairing_locked")
        self.assertEqual(result["error"]["code"], "pairing_locked")

    def test_pairing_lock_blocks_a_concurrent_restart(self) -> None:
        cfg = self.managed_cfg()
        self.assertTrue(browser_pairing._PAIR_LOCK.acquire(blocking=False))
        try:
            outcome = browser_pairing.restart_managed_browser(cfg)
        finally:
            browser_pairing._PAIR_LOCK.release()
        self.assertFalse(outcome["ok"])
        self.assertEqual(outcome["reason"], "pairing_locked")

    def test_restart_managed_is_noop_in_current_mode(self) -> None:
        result = browser.browser_silent(self.cfg, restart_managed=True)
        self.assertTrue(result["ok"])
        self.assertEqual(result["applied"], "live")


class SilentStatusBlockTests(_Base):
    def test_browser_status_reports_silent_block(self) -> None:
        self.use(FakeBridge({"ok": True, "result": {}}))
        result = browser.browser_status(self.cfg)
        block = result["silent"]
        self.assertTrue(block["enabled"])
        self.assertEqual(block["source"], "env")
        self.assertFalse(block["managed_headless"])
        self.assertEqual(block["target"], "current")

    def test_browser_status_reflects_session_override(self) -> None:
        self.use(FakeBridge({"ok": True, "result": {}}))
        browser_bridge.set_session_silent_override(False)
        block = browser.browser_status(self.cfg)["silent"]
        self.assertFalse(block["enabled"])
        self.assertEqual(block["source"], "session")

    def test_browser_pair_reports_silent_block(self) -> None:
        browser.set_pairing_override(lambda config, *, force_refresh=False, timeout_s=None: {
            "outcome": "paired",
            "auto_paired": True,
        })
        result = browser.browser_pair(self.cfg)
        self.assertTrue(result["ok"], result)
        self.assertTrue(result["silent"]["enabled"])

    def test_browser_pair_failure_also_reports_silent_block(self) -> None:
        browser.set_pairing_override(lambda config, *, force_refresh=False, timeout_s=None: {
            "outcome": "failed",
            "reason": "current_browser_not_paired",
        })
        result = browser.browser_pair(self.cfg)
        self.assertFalse(result["ok"])
        self.assertTrue(result["silent"]["enabled"])

    def test_managed_headless_is_reported_for_managed_target_only(self) -> None:
        self.use(FakeBridge({"ok": True, "result": {}}))
        with self.headless(True):
            current = browser.silent_block(self._cfg())
            managed = browser.silent_block(self.managed_cfg())
        self.assertFalse(current["managed_headless"])
        self.assertTrue(managed["managed_headless"])


class RegistryTests(unittest.TestCase):
    def test_browser_silent_is_canonical_and_local(self) -> None:
        from gerald_tools import CANONICAL_TOOLS

        self.assertIn("browser_silent", CANONICAL_TOOLS)
        self.assertEqual(len(set(CANONICAL_TOOLS)), len(CANONICAL_TOOLS))
        self.assertIn("browser_silent", browser.LOCAL_BROWSER_TOOLS)
        self.assertNotIn("browser_silent", browser.BROWSER_TOOL_METHODS)
        self.assertIn("browser_silent", browser.BROWSER_TOOLS)


if __name__ == "__main__":
    unittest.main()
