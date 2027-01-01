"""Unit tests for real-time page observation (``browser_observe``).

Covers: catalog count/registration (83 -> 84), read-only bridge method,
schema defaults + clamps (``wait_ms`` <= 3000, element budget), the
``ref``/``trusted`` wire params on the input tools, honest passthrough of
``observe_unavailable`` / ``stale_ref`` / ``changed:false``, the silent
wire-gap fix and the no-value-leak privacy contract.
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

from gerald_tools import CANONICAL_TOOLS, browser, browser_bridge  # noqa: E402
from gerald_tools.policy import PolicyConfig, PolicyError  # noqa: E402


class FakeBridge:
    def __init__(self, envelope=None, status=None) -> None:
        self.calls: list[tuple[str, dict, float]] = []
        self.envelope = envelope or {"ok": True, "result": {}}
        self._status = status or {"connected": True, "running": True, "port": 43839}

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
        self.root = tempfile.mkdtemp(prefix="gerald_observe_test_")
        self.outside = tempfile.mkdtemp(prefix="gerald_observe_outside_")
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

    def tearDown(self) -> None:
        browser.set_bridge_override(None)
        browser.set_pairing_override(None)
        browser_bridge.set_session_silent_override(None)
        shutil.rmtree(self.root, ignore_errors=True)
        shutil.rmtree(self.outside, ignore_errors=True)

    def use(self, fake: FakeBridge) -> FakeBridge:
        browser.set_bridge_override(fake)  # type: ignore[arg-type]
        return fake


class ObserveRegistrationTests(_Base):
    def test_tool_is_registered_and_catalog_is_90(self) -> None:
        self.assertIn("browser_observe", CANONICAL_TOOLS)
        self.assertEqual(len(CANONICAL_TOOLS), 100)
        self.assertEqual(len(set(CANONICAL_TOOLS)), 100)
        # Wave C kept browser_wait_for and added browser_wait_state.
        self.assertIn("browser_wait_for", CANONICAL_TOOLS)
        self.assertIn("browser_wait_state", CANONICAL_TOOLS)
        self.assertEqual(browser.BROWSER_TOOL_METHODS["browser_observe"], "observe")
        self.assertTrue(callable(browser.browser_observe))

    def test_observe_is_a_read_only_bridge_method(self) -> None:
        self.assertIn("observe", browser_bridge.READ_ONLY_METHODS)
        self.assertNotIn("observe", browser_bridge.MUTATING_METHODS)
        self.assertIn("observe", browser_bridge.ALL_METHODS)
        # Read-only: an unsent disconnect may be replayed once.
        self.assertTrue(
            browser._should_read_only_retry(
                "observe",
                {
                    "ok": False,
                    "error": {
                        "code": "browser_disconnected",
                        "message": "x",
                        "sent": "unknown",
                        "may_have_run": False,
                    },
                },
            )
        )

    def test_descriptions_document_ref_and_trusted(self) -> None:
        import gerald_tools

        with open(gerald_tools.__file__, encoding="utf-8") as handle:
            source = handle.read()
        self.assertIn("browser_observe", source)
        self.assertIn("e<k>@<epoch>", source)
        self.assertIn("possibly_ignored", source)
        self.assertIn("trusted=true", source)
        self.assertIn("stale_ref", source)
        self.assertIn("observe_unavailable", source)


class ObserveSchemaTests(_Base):
    def test_defaults_and_wire_params(self) -> None:
        fake = self.use(FakeBridge({"ok": True, "result": {"tabId": 3, "epoch": 1}}))
        result = browser.browser_observe(self.cfg)
        self.assertTrue(result["ok"], result)
        method, params, timeout_s = fake.last
        self.assertEqual(method, "observe")
        self.assertEqual(params["scope"], "tab")
        self.assertIs(params["refresh"], True)
        self.assertNotIn("tab_id", params)
        self.assertNotIn("wait_ms", params)
        self.assertNotIn("since_epoch", params)
        self.assertGreaterEqual(timeout_s, 8.0)

    def test_scope_all_and_tab_id_and_cursor(self) -> None:
        fake = self.use(FakeBridge({"ok": True, "result": {"tabs": [{"tabId": 1}]}}))
        result = browser.browser_observe(
            self.cfg, tab_id=7, scope="all", since_epoch=4, refresh=False
        )
        self.assertTrue(result["ok"], result)
        params = fake.last[1]
        self.assertEqual(params["scope"], "all")
        self.assertEqual(params["tab_id"], 7)
        self.assertEqual(params["since_epoch"], 4)
        self.assertIs(params["refresh"], False)
        self.assertEqual(result["result"]["count"], 1)

    def test_wait_ms_is_capped_and_extends_the_bridge_budget(self) -> None:
        fake = self.use(FakeBridge({"ok": True, "result": {"tabId": 1}}))
        browser.browser_observe(self.cfg, wait_ms=99_999)
        method, params, timeout_s = fake.last
        self.assertEqual(params["wait_ms"], browser.MAX_OBSERVE_WAIT_MS)
        self.assertEqual(params["wait_ms"], 3000)
        self.assertGreaterEqual(timeout_s, browser._TIMEOUTS["observe"] + 3.0)
        browser.browser_observe(self.cfg, wait_ms=0)
        self.assertNotIn("wait_ms", fake.last[1])

    def test_invalid_arguments_are_refused_before_send(self) -> None:
        fake = self.use(FakeBridge({"ok": True, "result": {}}))
        with self.assertRaises(PolicyError):
            browser.browser_observe(self.cfg, scope="everything")
        with self.assertRaises(PolicyError):
            browser.browser_observe(self.cfg, tab_id="abc")
        with self.assertRaises(PolicyError):
            browser.browser_observe(self.cfg, wait_ms="soon")
        self.assertEqual(fake.calls, [])

    def test_elements_are_bounded_and_truncated_flag_is_honest(self) -> None:
        many = [{"ref": f"e{i}@1", "role": "button", "name": "b"} for i in range(600)]
        self.use(FakeBridge({"ok": True, "result": {"tabId": 1, "elements": many}}))
        result = browser.browser_observe(self.cfg)
        self.assertTrue(result["ok"])
        elements = result["result"]["elements"]
        self.assertEqual(len(elements), browser.MAX_OBSERVE_ELEMENTS)
        self.assertTrue(result["result"]["truncated"])
        self.assertLessEqual(len(elements[0]["name"]), browser.MAX_TITLES_CHARS)


class ObserveHonestFailureTests(_Base):
    def test_observe_unavailable_passes_through(self) -> None:
        self.use(
            FakeBridge(
                {
                    "ok": False,
                    "error": {
                        "code": "observe_unavailable",
                        "message": "chrome://settings cannot be observed",
                        "sent": True,
                        "may_have_run": False,
                    },
                }
            )
        )
        result = browser.browser_observe(self.cfg)
        self.assertFalse(result["ok"])
        self.assertEqual(result["error"]["code"], "observe_unavailable")
        self.assertIs(result["error"]["sent"], True)
        self.assertIs(result["error"]["may_have_run"], False)

    def test_stale_ref_is_not_retried(self) -> None:
        fake = self.use(
            FakeBridge(
                {
                    "ok": False,
                    "error": {
                        "code": "stale_ref",
                        "message": "ref e17@3 is stale: epoch_changed",
                        "sent": True,
                        "may_have_run": False,
                    },
                }
            )
        )
        result = browser.browser_click(self.cfg, ref="e17@3")
        self.assertFalse(result["ok"])
        self.assertEqual(result["error"]["code"], "stale_ref")
        self.assertEqual(len(fake.calls), 1)  # never replayed

    def test_changed_false_is_a_normal_answer(self) -> None:
        self.use(FakeBridge({"ok": True, "result": {"tabId": 1, "changed": False, "epoch": 2}}))
        result = browser.browser_observe(self.cfg, since_epoch=2)
        self.assertTrue(result["ok"])
        self.assertIs(result["result"]["changed"], False)


class ObservePrivacyTests(_Base):
    def test_no_value_field_or_secret_reaches_the_result(self) -> None:
        secret = "hunter2-do-not-leak"
        self.use(
            FakeBridge(
                {
                    "ok": True,
                    "result": {
                        "tabId": 2,
                        "url": "https://example.com/login?token=SEKRET",
                        "elements": [
                            {
                                "ref": "e1@1",
                                "role": "textbox",
                                "name": "Password",
                                "tag": "input",
                                "value": secret,
                                "sensitive": True,
                            }
                        ],
                    },
                }
            )
        )
        result = browser.browser_observe(self.cfg)
        text = str(result)
        self.assertNotIn(secret, text)
        self.assertNotIn("SEKRET", text)
        self.assertNotIn("'value'", text)
        self.assertNotIn('"value"', text)
        element = result["result"]["elements"][0]
        self.assertIs(element["sensitive"], True)
        self.assertNotIn("value", element)


class RefAndTrustedWireTests(_Base):
    def test_click_ref_is_forwarded_verbatim_and_untrusted_by_default(self) -> None:
        fake = self.use(FakeBridge({"ok": True, "result": {"clicked": True}}))
        browser.browser_click(self.cfg, ref="e17@3")
        method, params, _ = fake.last
        self.assertEqual(method, "click")
        self.assertEqual(params, {"ref": "e17@3"})
        browser.browser_click(self.cfg, ref="e17@3", trusted=True)
        self.assertEqual(fake.last[1], {"ref": "e17@3", "trusted": True})

    def test_type_text_ref_and_trusted(self) -> None:
        fake = self.use(FakeBridge({"ok": True, "result": {}}))
        browser.browser_type_text(self.cfg, "hello", ref="e4@1")
        params = fake.last[1]
        self.assertEqual(params["ref"], "e4@1")
        self.assertNotIn("trusted", params)
        browser.browser_type_text(self.cfg, "hello", ref="e4@1", trusted=True)
        self.assertIs(fake.last[1]["trusted"], True)
        self.assertEqual(fake.last[0], "type_text")

    def test_press_key_and_scroll_trusted(self) -> None:
        fake = self.use(FakeBridge({"ok": True, "result": {}}))
        browser.browser_press_key(self.cfg, "Enter")
        self.assertEqual(fake.last[1], {"key": "Enter", "modifiers": []})
        browser.browser_press_key(self.cfg, "Enter", trusted=True)
        self.assertIs(fake.last[1]["trusted"], True)
        browser.browser_scroll(self.cfg, "down", 300)
        self.assertEqual(fake.last[1], {"direction": "down", "amount": 300})
        browser.browser_scroll(self.cfg, ref="e9@2", trusted=True)
        self.assertEqual(fake.last[1], {"trusted": True, "ref": "e9@2"})

    def test_scroll_ref_and_selector_are_mutually_exclusive(self) -> None:
        fake = self.use(FakeBridge({"ok": True, "result": {}}))
        with self.assertRaises(PolicyError):
            browser.browser_scroll(self.cfg, selector="#a", ref="e1@1")
        self.assertEqual(fake.calls, [])

    def test_long_ref_is_refused(self) -> None:
        self.use(FakeBridge({"ok": True, "result": {}}))
        with self.assertRaises(PolicyError):
            browser.browser_click(self.cfg, ref="e" * 200)


class SilentWireGapTests(_Base):
    def test_newly_forwarding_methods_carry_silent_true(self) -> None:
        fake = self.use(FakeBridge({"ok": True, "result": {}}))
        browser.browser_navigate(self.cfg, "https://example.com", tab_id=2)
        self.assertEqual(fake.last[0], "navigate")
        self.assertIs(fake.last[1]["silent"], True)
        browser.browser_switch_tab(self.cfg, 4)
        self.assertEqual(fake.last[0], "switch_tab")
        self.assertIs(fake.last[1]["silent"], True)
        browser.browser_detach_tabs(self.cfg, tab_ids=[1])
        self.assertEqual(fake.last[0], "detach_tabs")
        self.assertIs(fake.last[1]["silent"], True)
        browser.browser_move_tab(self.cfg, 5, window_id=2)
        self.assertEqual(fake.last[0], "move_tab")
        self.assertIs(fake.last[1]["silent"], True)

    def test_per_call_silent_false_is_forwarded(self) -> None:
        fake = self.use(FakeBridge({"ok": True, "result": {}}))
        browser_bridge.set_session_silent_override(True)
        browser.browser_switch_tab(self.cfg, 4, silent=False)
        self.assertEqual(fake.last[0], "switch_tab")
        self.assertIs(fake.last[1]["silent"], False)
        browser.browser_navigate(self.cfg, "https://example.com", silent=False)
        self.assertIs(fake.last[1]["silent"], False)
        browser.browser_detach_tabs(self.cfg, silent=False)
        self.assertIs(fake.last[1]["silent"], False)
        browser.browser_move_tab(self.cfg, 5, silent=False)
        self.assertIs(fake.last[1]["silent"], False)

    def test_observed_methods_set(self) -> None:
        for method in ("navigate", "switch_tab", "detach_tabs", "move_tab"):
            self.assertIn(method, browser._SILENT_WIRE_METHODS, method)
        for method in ("list_tabs", "observe", "click", "type_text"):
            self.assertNotIn(method, browser._SILENT_WIRE_METHODS, method)


if __name__ == "__main__":
    unittest.main()
