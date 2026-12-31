"""Unit tests for the canonical ``browser_*`` tools (``gerald_tools.browser``).

A fake bridge is injected through ``browser.set_bridge_override`` so the tests
never open a socket and every request is deterministic.
"""

from __future__ import annotations

import base64
import os
import shutil
import sys
import tempfile
import unittest

_TOOLS_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
if _TOOLS_DIR not in sys.path:
    sys.path.insert(0, _TOOLS_DIR)

from gerald_tools import browser  # noqa: E402
from gerald_tools.policy import PolicyConfig, PolicyError  # noqa: E402

PNG_BYTES = b"\x89PNG\r\n\x1a\n" + b"\x00" * 32


class FakeBridge:
    """Records requests and replays canned envelopes."""

    def __init__(self, envelope=None, status=None) -> None:
        self.calls: list[tuple[str, dict, float]] = []
        self.envelope = envelope or {"ok": True, "result": {}}
        self._status = status or {
            "running": True,
            "host": "127.0.0.1",
            "port": 43839,
            "connected": True,
            "bridge_version": 1,
            "session": {
                "session_id": "s-1",
                "extension_version": "0.1.0",
                "browser": "chrome/131",
                "capabilities": ["tabs", "scripting", "debugger"],
                "connected_seconds": 12.0,
            },
            "inflight": 0,
            "max_inflight": 16,
            "token_file": "/secret/place/token.txt",
            "rejected_connections": 0,
        }

    def status(self):
        return dict(self._status)

    def request_sync(self, method, params=None, *, timeout_s=20.0):
        self.calls.append((method, dict(params or {}), timeout_s))
        envelope = self.envelope
        if isinstance(envelope, dict) and "by_method" in envelope:
            envelope = envelope["by_method"].get(method, {"ok": True, "result": {}})
        return envelope

    @property
    def last(self):
        return self.calls[-1] if self.calls else None


DISCONNECTED_STATUS = {
    "running": True,
    "host": "127.0.0.1",
    "port": 43839,
    "connected": False,
    "bridge_version": 1,
    "session": None,
    "inflight": 0,
    "max_inflight": 16,
    "token_file": "/secret/place/token.txt",
    "rejected_connections": 0,
}


class ScriptedBridge(FakeBridge):
    """FakeBridge that replays scripted ``status()`` and envelope sequences."""

    def __init__(self, statuses=None, envelopes=None) -> None:
        super().__init__({"ok": True, "result": {}})
        self._statuses = [dict(s) for s in (statuses or [DISCONNECTED_STATUS])]
        self._envelopes = list(envelopes or [])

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


def _not_connected(sent=False, may_have_run=False):
    return {
        "ok": False,
        "error": {
            "code": "browser_not_connected",
            "message": "no extension is connected",
            "sent": sent,
            "may_have_run": may_have_run,
        },
    }


class PairingRecorder:
    """Stand-in for ``browser_pairing.ensure_paired``."""

    def __init__(self, result=None, raises=None) -> None:
        self.result = result if result is not None else {"outcome": "paired", "auto_paired": True}
        self.raises = raises
        self.calls: list[dict] = []

    def __call__(self, config, *, force_refresh=False, timeout_s=None):
        self.calls.append({"force_refresh": force_refresh, "timeout_s": timeout_s})
        if self.raises is not None:
            raise self.raises
        return dict(self.result)


def _pair_disabled(config, *, force_refresh=False, timeout_s=None):
    """Default test stub: auto-pair is disabled, so no browser is launched."""
    return {"auto_paired": False, "outcome": "disabled", "reason": "auto_pair_disabled"}


class _Base(unittest.TestCase):
    def setUp(self) -> None:
        self.root = tempfile.mkdtemp(prefix="gerald_browser_test_")
        self.outside = tempfile.mkdtemp(prefix="gerald_browser_outside_")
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
        # Auto-pair is stubbed out by default so unit tests never touch Chrome.
        browser.set_pairing_override(_pair_disabled)

    def tearDown(self) -> None:
        browser.set_bridge_override(None)
        browser.set_pairing_override(None)
        shutil.rmtree(self.root, ignore_errors=True)
        shutil.rmtree(self.outside, ignore_errors=True)

    def use(self, fake: FakeBridge) -> FakeBridge:
        browser.set_bridge_override(fake)  # type: ignore[arg-type]
        return fake

    def pair_with(self, result=None, raises=None) -> PairingRecorder:
        recorder = PairingRecorder(result=result, raises=raises)
        browser.set_pairing_override(recorder)
        return recorder


class UrlAllowlistTests(unittest.TestCase):
    def test_accepts_http_https_and_blank(self) -> None:
        self.assertEqual(
            browser.validate_browser_url("https://example.com/a?b=1"),
            "https://example.com/a?b=1",
        )
        self.assertEqual(browser.validate_browser_url("http://localhost:8080/x"), "http://localhost:8080/x")
        self.assertEqual(browser.validate_browser_url("about:blank"), "about:blank")

    def test_rejects_dangerous_schemes(self) -> None:
        for url in (
            "javascript:alert(1)",
            "data:text/html,<h1>x</h1>",
            "file:///C:/Windows/System32/cmd.exe",
            "chrome://settings",
            "chrome-extension://abc/popup.html",
            "vbscript:msgbox(1)",
            "ftp://example.com/x",
        ):
            with self.assertRaises(PolicyError) as cm:
                browser.validate_browser_url(url)
            self.assertIn(cm.exception.code, {"url_scheme_not_allowed", "invalid_argument"}, url)

    def test_rejects_blank_when_not_allowed(self) -> None:
        with self.assertRaises(PolicyError):
            browser.validate_browser_url("about:blank", allow_blank=False)

    def test_rejects_embedded_credentials_and_garbage(self) -> None:
        with self.assertRaises(PolicyError) as cm:
            browser.validate_browser_url("https://user:pass@example.com/")
        self.assertEqual(cm.exception.code, "invalid_argument")
        with self.assertRaises(PolicyError):
            browser.validate_browser_url("")
        with self.assertRaises(PolicyError):
            browser.validate_browser_url("https://")
        with self.assertRaises(PolicyError):
            browser.validate_browser_url("https://example.com/\nnext")


class BridgeDownTests(_Base):
    def test_status_is_ok_true_when_disconnected(self) -> None:
        result = browser.browser_status(self.cfg)
        self.assertTrue(result["ok"])
        self.assertFalse(result["connected"])
        # No token *value* is ever present: the only mention is the word in the
        # pairing hint, and no key exposes a token field.
        self.assertNotIn("token_value", str(result).lower())
        self.assertNotIn("pairing_token", str(result).lower())
        self.assertNotIn("token:", str(result).lower())

    def test_status_reports_session_without_token(self) -> None:
        fake = self.use(
            FakeBridge(
                {"ok": True, "result": {"version": "0.1.0", "tabs": 2, "token": "leak-me"}}
            )
        )
        result = browser.browser_status(self.cfg)
        self.assertTrue(result["ok"])
        self.assertTrue(result["connected"])
        self.assertEqual(result["bridge"]["port"], 43839)
        self.assertEqual(fake.calls[0][0], "status")
        self.assertNotIn("leak-me", str(result))
        # The token file path is a path, never its contents.
        self.assertIn("token.txt", str(result["bridge"]).lower() + str(result))

    def test_disabled_config(self) -> None:
        cfg = PolicyConfig(
            allowed_roots=(self.root,),
            audit_enabled=False,
            browser_enabled=False,
        )
        result = browser.browser_status(cfg)
        self.assertTrue(result["ok"])
        self.assertFalse(result["connected"])
        self.assertFalse(result["enabled"])
        call = browser.browser_list_tabs(cfg)
        self.assertFalse(call["ok"])
        self.assertEqual(call["error"]["code"], "browser_disabled")
        self.assertFalse(call["error"]["sent"])

    def test_bridge_down_envelope(self) -> None:
        self.use(
            FakeBridge(
                {
                    "ok": False,
                    "error": {
                        "code": "browser_not_connected",
                        "message": "no extension",
                        "sent": False,
                        "may_have_run": False,
                    },
                }
            )
        )
        result = browser.browser_list_tabs(self.cfg)
        self.assertFalse(result["ok"])
        self.assertEqual(result["error"]["code"], "browser_not_connected")
        self.assertFalse(result["error"]["sent"])
        self.assertFalse(result["error"]["may_have_run"])
        # Auto-pair was disabled: an actionable, token-free fallback is appended.
        self.assertIn("GERALD_BROWSER_AUTO_PAIR", result["error"]["message"])
        self.assertNotIn("token_value", str(result))

    def test_status_disconnected_reports_disabled_auto_pair(self) -> None:
        self.use(FakeBridge(status=DISCONNECTED_STATUS))
        result = browser.browser_status(self.cfg)
        self.assertTrue(result["ok"])
        self.assertFalse(result["connected"])
        self.assertEqual(result["auto_pair"]["outcome"], "disabled")
        self.assertFalse(result["auto_pair"]["auto_paired"])
        self.assertIn("GERALD_BROWSER_AUTO_PAIR", result["note"])

    def test_sent_unknown_preserved(self) -> None:
        self.use(
            FakeBridge(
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
        )
        result = browser.browser_click(self.cfg, selector="#go")
        self.assertFalse(result["ok"])
        self.assertEqual(result["error"]["sent"], "unknown")
        self.assertTrue(result["error"]["may_have_run"])


class BoundedOutputTests(_Base):
    def test_page_text_bounded(self) -> None:
        fake = self.use(
            FakeBridge({"ok": True, "result": {"text": "x" * 5000, "url": "https://example.com"}})
        )
        result = browser.browser_get_page_content(self.cfg, max_chars=600)
        self.assertTrue(result["ok"])
        self.assertLessEqual(len(result["result"]["text"]), 600)
        self.assertTrue(result["result"]["truncated"])
        self.assertEqual(fake.calls[0][0], "get_page_text")
        self.assertEqual(fake.calls[0][1]["max_chars"], 600)

    def test_page_text_never_exceeds_configured_max(self) -> None:
        self.use(FakeBridge({"ok": True, "result": {"text": "y" * 9000}}))
        result = browser.browser_get_page_content(self.cfg, max_chars=999_999)
        self.assertLessEqual(len(result["result"]["text"]), self.cfg.browser_max_text)

    def test_invalid_format_and_selector(self) -> None:
        with self.assertRaises(PolicyError):
            browser.browser_get_page_content(self.cfg, format="pdf")
        with self.assertRaises(PolicyError):
            browser.browser_get_page_content(self.cfg, selector="x" * 900)

    def test_tabs_bounded_and_scrubbed(self) -> None:
        tabs = [
            {
                "id": i,
                "title": "T" * 900,
                "url": "https://example.com/p?token=SECRET&ok=1",
                "active": i == 0,
                "pinned": False,
                "windowId": 1,
                "groupId": -1,
            }
            for i in range(150)
        ]
        self.use(FakeBridge({"ok": True, "result": {"tabs": tabs}}))
        result = browser.browser_list_tabs(self.cfg)
        self.assertTrue(result["ok"])
        self.assertEqual(result["result"]["count"], 100)
        self.assertTrue(result["result"]["truncated"])
        first = result["result"]["tabs"][0]
        self.assertLessEqual(len(first["title"]), 300)
        self.assertNotIn("SECRET", first["url"])
        self.assertIn("***", first["url"])
        self.assertEqual(set(first), {"id", "title", "url", "active", "pinned", "windowId", "groupId"})

    def test_secret_result_keys_dropped(self) -> None:
        self.use(
            FakeBridge(
                {
                    "ok": True,
                    "result": {
                        "text": "visible",
                        "cookies": "session=abc",
                        "token": "abc",
                        "authorization": "Bearer x",
                        "password": "hunter2",
                        "localStorage": {"k": "v"},
                    },
                }
            )
        )
        result = browser.browser_get_page_content(self.cfg)
        text = str(result)
        for secret in ("session=abc", "Bearer x", "hunter2", "abc", "localStorage"):
            self.assertNotIn(secret, text)

    def test_elements_bounded(self) -> None:
        elements = [
            {"ref": "e" * 200, "text": "something " * 100, "tag": "button", "box": {"x": 1}}
            for _ in range(400)
        ]
        self.use(FakeBridge({"ok": True, "result": {"elements": elements}}))
        result = browser.browser_find_elements(self.cfg, "Submit", by="text")
        self.assertEqual(result["result"]["count"], 100)
        self.assertTrue(result["result"]["truncated"])
        self.assertLessEqual(len(result["result"]["elements"][0]["ref"]), 80)
        self.assertLessEqual(len(result["result"]["elements"][0]["text"]), 300)

    def test_find_elements_validates_mode(self) -> None:
        with self.assertRaises(PolicyError):
            browser.browser_find_elements(self.cfg, "x", by="magic")
        with self.assertRaises(PolicyError):
            browser.browser_find_elements(self.cfg, "")

    def test_search_bounds_and_url_template(self) -> None:
        fake = self.use(
            FakeBridge(
                {
                    "ok": True,
                    "result": {
                        "text": "r" * 4000,
                        "results": "s" * 4000,
                        "url": "https://duckduckgo.com/?q=gerald",
                    },
                }
            )
        )
        result = browser.browser_search(self.cfg, "gerald browser tools")
        self.assertTrue(result["ok"])
        self.assertLessEqual(len(result["result"]["text"]), self.cfg.browser_max_text)
        self.assertLessEqual(len(result["result"]["results"]), self.cfg.browser_max_text)
        method, params, timeout_s = fake.last
        self.assertEqual(method, "search")
        # Default search: no `url` param (browser's own default provider via
        # chrome.search.query); `site` carries the sentinel.
        self.assertNotIn("url", params)
        self.assertEqual(params["site"], "browser-default")
        self.assertEqual(params["query"], "gerald browser tools")
        self.assertTrue(result["result"]["truncated"])
        self.assertGreater(timeout_s, 0)

    def test_search_rejects_empty_and_custom_template(self) -> None:
        with self.assertRaises(PolicyError):
            browser.browser_search(self.cfg, "   ")
        cfg = PolicyConfig(
            allowed_roots=(self.root,),
            audit_enabled=False,
            browser_search_url="https://search.marcia.example/find?q={q}",
        )
        fake = self.use(FakeBridge({"ok": True, "result": {"text": "ok"}}))
        result = browser.browser_search(cfg, "hello world")
        self.assertEqual(
            fake.last[1]["url"], "https://search.marcia.example/find?q=hello%20world"
        )
        self.assertEqual(fake.last[1]["site"], "search.marcia.example")
        # The result contract is unchanged (query is echoed, text/tab kept).
        self.assertTrue(result["ok"])
        self.assertEqual(result["result"]["query"], "hello world")

    def test_search_template_with_non_http_scheme_refused(self) -> None:
        cfg = PolicyConfig(
            allowed_roots=(self.root,),
            audit_enabled=False,
            browser_search_url="javascript:alert({q})",
        )
        self.use(FakeBridge({"ok": True, "result": {}}))
        with self.assertRaises(PolicyError) as cm:
            browser.browser_search(cfg, "x")
        self.assertEqual(cm.exception.code, "url_scheme_not_allowed")


class NavigationTests(_Base):
    def test_open_tab_validates_url(self) -> None:
        fake = self.use(FakeBridge({"ok": True, "result": {"tab_id": 7}}))
        result = browser.browser_open_tab(self.cfg, "https://example.com")
        self.assertTrue(result["ok"])
        self.assertEqual(fake.last[0], "open_tab")
        self.assertEqual(fake.last[1]["url"], "https://example.com")
        with self.assertRaises(PolicyError):
            browser.browser_open_tab(self.cfg, "javascript:alert(1)")
        self.assertEqual(len(fake.calls), 1)

    def test_navigate_actions(self) -> None:
        fake = self.use(FakeBridge({"ok": True, "result": {"ok": True}}))
        browser.browser_navigate(self.cfg, "https://example.com", tab_id=3)
        self.assertEqual(fake.last[0], "navigate")
        # `silent` is forwarded on the wire (resolved true by default).
        self.assertEqual(
            fake.last[1], {"url": "https://example.com", "tab_id": 3, "silent": True}
        )
        browser.browser_navigate(self.cfg, action="back")
        self.assertEqual(fake.last[0], "go_back")
        browser.browser_navigate(self.cfg, action="forward")
        self.assertEqual(fake.last[0], "go_forward")
        browser.browser_navigate(self.cfg, action="reload")
        self.assertEqual(fake.last[0], "reload")

    def test_navigate_requires_url_and_valid_action(self) -> None:
        self.use(FakeBridge({"ok": True, "result": {}}))
        with self.assertRaises(PolicyError):
            browser.browser_navigate(self.cfg, action="navigate")
        with self.assertRaises(PolicyError):
            browser.browser_navigate(self.cfg, "https://example.com", action="teleport")

    def test_switch_and_close_tab_ids(self) -> None:
        fake = self.use(FakeBridge({"ok": True, "result": {"switched": True}}))
        browser.browser_switch_tab(self.cfg, 5)
        self.assertEqual(
            fake.last, ("switch_tab", {"tab_id": 5, "silent": True}, fake.last[2])
        )
        browser.browser_close_tab(self.cfg, 6)
        self.assertEqual(fake.last[0], "close_tab")
        with self.assertRaises(PolicyError):
            browser.browser_switch_tab(self.cfg, "abc")  # type: ignore[arg-type]

    def test_scroll_validation(self) -> None:
        fake = self.use(FakeBridge({"ok": True, "result": {"scrolled": 500}}))
        browser.browser_scroll(self.cfg, "down", 99999)
        self.assertEqual(fake.last[1]["amount"], 5000)
        browser.browser_scroll(self.cfg, "up", 200)
        self.assertEqual(fake.last[1]["amount"], -200)
        browser.browser_scroll(self.cfg, selector="#footer")
        self.assertEqual(fake.last[1], {"selector": "#footer"})
        with self.assertRaises(PolicyError):
            browser.browser_scroll(self.cfg, "sideways")

    def test_wait_for_bounds_timeout(self) -> None:
        fake = self.use(FakeBridge({"ok": True, "result": {"found": True}}))
        browser.browser_wait_for(self.cfg, "text=Done", timeout_ms=999_999)
        method, params, timeout_s = fake.last
        self.assertEqual(method, "wait_for")
        self.assertEqual(params["timeout"], 55_000)
        self.assertEqual(params["state"], "visible")
        self.assertLessEqual(timeout_s, 65.0)
        with self.assertRaises(PolicyError):
            browser.browser_wait_for(self.cfg, "x", state="nonsense")


class InputToolTests(_Base):
    def test_click_variants(self) -> None:
        fake = self.use(FakeBridge({"ok": True, "result": {"clicked": True}}))
        browser.browser_click(self.cfg, selector="#go")
        self.assertEqual(fake.last[1], {"selector": "#go"})
        browser.browser_click(self.cfg, ref="e12")
        self.assertEqual(fake.last[1], {"ref": "e12"})
        browser.browser_click(self.cfg, x=10, y=20)
        self.assertEqual(fake.last[1], {"x": 10, "y": 20})
        with self.assertRaises(PolicyError):
            browser.browser_click(self.cfg)
        with self.assertRaises(PolicyError):
            browser.browser_click(self.cfg, x=10)

    def test_type_text_never_echoes_typed_text(self) -> None:
        fake = self.use(FakeBridge({"ok": True, "result": {"landed": True}}))
        secret = "hunter2-super-secret"
        result = browser.browser_type_text(self.cfg, secret, selector="#password")
        self.assertTrue(result["ok"])
        self.assertEqual(result["result"]["typed_chars"], len(secret))
        self.assertNotIn(secret, str(result))
        self.assertEqual(fake.last[1]["text"], secret)  # forwarded, not returned

    def test_type_text_validation(self) -> None:
        self.use(FakeBridge({"ok": True, "result": {}}))
        with self.assertRaises(PolicyError):
            browser.browser_type_text(self.cfg, "x" * 5000)
        with self.assertRaises(PolicyError):
            browser.browser_type_text(self.cfg, 5)  # type: ignore[arg-type]

    def test_press_key_modifiers(self) -> None:
        fake = self.use(FakeBridge({"ok": True, "result": {"landed": True}}))
        browser.browser_press_key(self.cfg, "Enter")
        self.assertEqual(fake.last[1], {"key": "Enter", "modifiers": []})
        browser.browser_press_key(self.cfg, "a", ["Ctrl", "shift"])
        self.assertEqual(fake.last[1]["modifiers"], ["ctrl", "shift"])
        with self.assertRaises(PolicyError):
            browser.browser_press_key(self.cfg, "a", ["hyper"])
        with self.assertRaises(PolicyError):
            browser.browser_press_key(self.cfg, "")


class EvalTests(_Base):
    def test_eval_disabled_by_default(self) -> None:
        fake = self.use(FakeBridge({"ok": True, "result": {"value": 1}}))
        result = browser.browser_evaluate_script(self.cfg, "1+1")
        self.assertFalse(result["ok"])
        self.assertEqual(result["error"]["code"], "browser_eval_disabled")
        self.assertFalse(result["error"]["sent"])
        self.assertEqual(fake.calls, [])

    def test_eval_enabled_with_env_flag(self) -> None:
        cfg = PolicyConfig(
            allowed_roots=(self.root,),
            audit_enabled=False,
            browser_allow_eval=True,
            browser_token_file=os.path.join(self.outside, "token.txt"),
        )
        fake = self.use(FakeBridge({"ok": True, "result": {"value": 2}}))
        result = browser.browser_evaluate_script(cfg, "1+1")
        self.assertTrue(result["ok"])
        self.assertEqual(fake.last[0], "evaluate")
        self.assertEqual(fake.last[1], {"code": "1+1"})
        with self.assertRaises(PolicyError):
            browser.browser_evaluate_script(cfg, "  ")
        with self.assertRaises(PolicyError):
            browser.browser_evaluate_script(cfg, "x" * 9000)


class ScreenshotTests(_Base):
    def test_screenshot_writes_confined_png_and_hides_base64(self) -> None:
        payload = base64.b64encode(PNG_BYTES).decode()
        self.use(
            FakeBridge(
                {
                    "ok": True,
                    "result": {
                        "data": payload,
                        "width": 1280,
                        "height": 720,
                        "url": "https://example.com/?token=SECRET",
                    },
                }
            )
        )
        result = browser.browser_screenshot(self.cfg)
        self.assertTrue(result["ok"])
        path = result["result"]["path"]
        self.assertTrue(os.path.isfile(path))
        self.assertTrue(path.lower().startswith(os.path.realpath(self.root).lower()))
        with open(path, "rb") as handle:
            self.assertEqual(handle.read(), PNG_BYTES)
        text = str(result)
        self.assertNotIn(payload[:24], text)
        self.assertNotIn("base64", text.lower())
        self.assertNotIn("SECRET", text)
        self.assertEqual(result["result"]["bytes"], len(PNG_BYTES))
        self.assertEqual(result["result"]["width"], 1280)

    def test_screenshot_explicit_path_confined(self) -> None:
        payload = base64.b64encode(PNG_BYTES).decode()
        self.use(FakeBridge({"ok": True, "result": {"data": payload}}))
        result = browser.browser_screenshot(self.cfg, os.path.join(self.root, "a", "shot"))
        self.assertTrue(result["ok"])
        self.assertTrue(result["result"]["path"].endswith("shot.png"))

    def test_screenshot_outside_root_rejected_before_request(self) -> None:
        fake = self.use(
            FakeBridge({"ok": True, "result": {"data": base64.b64encode(PNG_BYTES).decode()}})
        )
        with self.assertRaises(PolicyError) as cm:
            browser.browser_screenshot(self.cfg, os.path.join(self.outside, "evil.png"))
        self.assertEqual(cm.exception.code, "path_not_allowed")
        self.assertEqual(fake.calls, [])

    def test_screenshot_rejects_non_png_and_bad_base64(self) -> None:
        self.use(FakeBridge({"ok": True, "result": {"data": base64.b64encode(b"not a png").decode()}}))
        result = browser.browser_screenshot(self.cfg)
        self.assertFalse(result["ok"])
        self.assertEqual(result["error"]["code"], "browser_screenshot_invalid")

        self.use(FakeBridge({"ok": True, "result": {"data": "!!!not base64!!!"}}))
        result = browser.browser_screenshot(self.cfg)
        self.assertFalse(result["ok"])
        self.assertEqual(result["error"]["code"], "browser_screenshot_invalid")

        self.use(FakeBridge({"ok": True, "result": {}}))
        result = browser.browser_screenshot(self.cfg)
        self.assertEqual(result["error"]["code"], "browser_screenshot_empty")

    def test_screenshot_accepts_data_uri_prefix(self) -> None:
        data = "data:image/png;base64," + base64.b64encode(PNG_BYTES).decode()
        self.use(FakeBridge({"ok": True, "result": {"data": data}}))
        result = browser.browser_screenshot(self.cfg)
        self.assertTrue(result["ok"], result)
        self.assertTrue(os.path.isfile(result["result"]["path"]))


class AutoPairRetryTests(_Base):
    def test_retries_once_when_auto_pair_succeeds(self) -> None:
        fake = self.use(
            ScriptedBridge(
                envelopes=[_not_connected(), {"ok": True, "result": {"tabs": [{"id": 1}]}}]
            )
        )
        recorder = self.pair_with({"outcome": "paired", "auto_paired": True, "browser": "chrome"})
        result = browser.browser_list_tabs(self.cfg)
        self.assertTrue(result["ok"], result)
        self.assertEqual([c[0] for c in fake.calls], ["list_tabs", "list_tabs"])
        self.assertEqual(len(recorder.calls), 1)
        self.assertEqual(result["result"]["count"], 1)
        self.assertEqual(result["result"]["tabs"][0]["id"], 1)

    def test_already_connected_outcome_also_retries_once(self) -> None:
        fake = self.use(
            ScriptedBridge(envelopes=[_not_connected(), {"ok": True, "result": {"ok": True}}])
        )
        recorder = self.pair_with({"outcome": "already_connected", "auto_paired": False})
        result = browser.browser_open_tab(self.cfg, "https://example.com")
        self.assertTrue(result["ok"], result)
        self.assertEqual(len(fake.calls), 2)
        self.assertEqual(len(recorder.calls), 1)

    def test_no_retry_when_pairing_fails(self) -> None:
        fake = self.use(ScriptedBridge(envelopes=[_not_connected()]))
        recorder = self.pair_with(
            {"outcome": "failed", "reason": "browser_not_found", "hint": "install Chrome"}
        )
        result = browser.browser_list_tabs(self.cfg)
        self.assertFalse(result["ok"])
        self.assertEqual(result["error"]["code"], "browser_not_connected")
        self.assertFalse(result["error"]["sent"])
        self.assertFalse(result["error"]["may_have_run"])
        self.assertEqual(len(fake.calls), 1)  # never retried
        self.assertEqual(len(recorder.calls), 1)
        self.assertIn("browser_not_found", result["error"]["message"])

    def test_no_retry_when_pairing_disabled(self) -> None:
        fake = self.use(ScriptedBridge(envelopes=[_not_connected()]))
        browser.set_pairing_override(_pair_disabled)
        result = browser.browser_list_tabs(self.cfg)
        self.assertFalse(result["ok"])
        self.assertEqual(len(fake.calls), 1)
        self.assertIn("GERALD_BROWSER_AUTO_PAIR", result["error"]["message"])

    def test_no_retry_on_may_have_run(self) -> None:
        envelope = {
            "ok": False,
            "error": {
                "code": "browser_not_connected",
                "message": "socket died after dispatch",
                "sent": "unknown",
                "may_have_run": True,
            },
        }
        fake = self.use(ScriptedBridge(envelopes=[envelope]))
        recorder = self.pair_with({"outcome": "paired", "auto_paired": True})
        result = browser.browser_click(self.cfg, selector="#go")
        self.assertFalse(result["ok"])
        self.assertEqual(result["error"]["sent"], "unknown")
        self.assertTrue(result["error"]["may_have_run"])
        self.assertEqual(len(fake.calls), 1)
        self.assertEqual(recorder.calls, [])

    def test_no_retry_on_timeout_send_failed_or_disconnect(self) -> None:
        for code in ("browser_timeout", "browser_send_failed", "browser_disconnected"):
            envelope = {
                "ok": False,
                "error": {
                    "code": code,
                    "message": "transport problem",
                    "sent": "unknown",
                    "may_have_run": True,
                },
            }
            fake = self.use(ScriptedBridge(envelopes=[envelope]))
            recorder = self.pair_with({"outcome": "paired", "auto_paired": True})
            result = browser.browser_open_tab(self.cfg, "https://example.com")
            self.assertFalse(result["ok"])
            self.assertEqual(len(fake.calls), 1, code)
            self.assertEqual(recorder.calls, [], code)

    def test_retry_failure_is_reported_honestly(self) -> None:
        timeout = {
            "ok": False,
            "error": {
                "code": "browser_timeout",
                "message": "no answer",
                "sent": "unknown",
                "may_have_run": True,
            },
        }
        fake = self.use(ScriptedBridge(envelopes=[_not_connected(), timeout]))
        self.pair_with({"outcome": "paired", "auto_paired": True})
        result = browser.browser_click(self.cfg, selector="#go")
        self.assertFalse(result["ok"])
        self.assertEqual(result["error"]["code"], "browser_timeout")
        self.assertEqual(result["error"]["sent"], "unknown")
        self.assertTrue(result["error"]["may_have_run"])
        self.assertEqual(len(fake.calls), 2)

    def test_pairing_helper_exception_is_token_free_and_does_not_retry(self) -> None:
        fake = self.use(ScriptedBridge(envelopes=[_not_connected()]))
        self.pair_with(raises=RuntimeError("boom token=SUPERSECRETVALUE"))
        result = browser.browser_list_tabs(self.cfg)
        self.assertFalse(result["ok"])
        self.assertEqual(len(fake.calls), 1)
        text = str(result)
        self.assertNotIn("SUPERSECRETVALUE", text)
        self.assertIn("RuntimeError", text)


class BrowserPairStatusTests(_Base):
    def test_status_auto_pairs_and_reports(self) -> None:
        fake = self.use(
            ScriptedBridge(
                statuses=[DISCONNECTED_STATUS, {**DISCONNECTED_STATUS, "connected": True, "session": {"session_id": "s-9"}}],
                envelopes=[{"ok": True, "result": {"version": "0.2.0", "token": "leak-me"}}],
            )
        )
        self.pair_with(
            {
                "auto_paired": True,
                "outcome": "paired",
                "browser": "chrome",
                "profile_dir": "/managed/profile",
                "extension_dir": "/src/browser_extension",
                "cdp_port": 9222,
                "extension_id": "abcdef",
                "elapsed_ms": 1234,
            }
        )
        result = browser.browser_status(self.cfg)
        self.assertTrue(result["ok"])
        self.assertTrue(result["connected"])
        self.assertEqual(result["auto_pair"]["outcome"], "paired")
        self.assertEqual(result["auto_pair"]["cdp_port"], 9222)
        self.assertEqual(result["auto_pair"]["elapsed_ms"], 1234)
        self.assertTrue(result["auto_pair"]["auto_paired"])
        self.assertEqual(result["extension"]["version"], "0.2.0")
        self.assertEqual(fake.calls[0][0], "status")
        self.assertNotIn("leak-me", str(result))

    def test_status_keeps_disconnected_on_pair_failure(self) -> None:
        self.use(FakeBridge(status=DISCONNECTED_STATUS))
        self.pair_with(
            {"auto_paired": False, "outcome": "failed", "reason": "browser_not_found", "hint": "install Chrome"}
        )
        result = browser.browser_status(self.cfg)
        self.assertTrue(result["ok"])
        self.assertFalse(result["connected"])
        self.assertEqual(result["auto_pair"]["outcome"], "failed")
        self.assertEqual(result["auto_pair"]["reason"], "browser_not_found")
        self.assertIn("browser_not_found", result["note"])
        self.assertNotIn("leak-me", str(result))

    def test_status_never_exposes_token_from_pairing_result(self) -> None:
        self.use(
            ScriptedBridge(
                statuses=[DISCONNECTED_STATUS, {**DISCONNECTED_STATUS, "connected": True}],
                envelopes=[{"ok": True, "result": {}}],
            )
        )
        self.pair_with(
            {
                "outcome": "paired",
                "auto_paired": True,
                "token": "TOKENVALUE123",
                "pairing_token": "TOKENVALUE123",
                "username": "x",
            }
        )
        result = browser.browser_status(self.cfg)
        text = str(result)
        self.assertNotIn("TOKENVALUE123", text)
        self.assertNotIn("tokenvalue123", text.lower())
        self.assertNotIn("username", text)

    def test_browser_pair_local_only(self) -> None:
        fake = self.use(FakeBridge({"ok": True, "result": {"unexpected": True}}))
        recorder = self.pair_with({"outcome": "paired", "auto_paired": True, "browser": "chrome"})
        result = browser.browser_pair(self.cfg)
        self.assertTrue(result["ok"])
        self.assertTrue(result["connected"])
        self.assertEqual(result["auto_pair"]["outcome"], "paired")
        self.assertEqual(fake.calls, [])  # never dispatched through the bridge
        self.assertEqual(recorder.calls, [{"force_refresh": False, "timeout_s": None}])

    def test_browser_pair_force_flag(self) -> None:
        self.use(FakeBridge({"ok": True, "result": {}}))
        recorder = self.pair_with({"outcome": "already_connected", "auto_paired": False})
        result = browser.browser_pair(self.cfg, force=True)
        self.assertTrue(result["ok"])
        self.assertEqual(recorder.calls, [{"force_refresh": True, "timeout_s": None}])

    def test_browser_pair_disabled_and_failed(self) -> None:
        self.use(FakeBridge({"ok": True, "result": {}}))
        browser.set_pairing_override(_pair_disabled)
        result = browser.browser_pair(self.cfg)
        self.assertFalse(result["ok"])
        self.assertEqual(result["error"]["code"], "auto_pair_disabled")
        self.assertFalse(result["error"]["sent"])
        self.assertEqual(result["auto_pair"]["outcome"], "disabled")

        self.pair_with({"outcome": "failed", "reason": "load_failed"})
        result = browser.browser_pair(self.cfg)
        self.assertFalse(result["ok"])
        self.assertEqual(result["error"]["code"], "auto_pair_failed")
        self.assertIn("load_failed", result["error"]["message"])
        self.assertEqual(result["auto_pair"]["reason"], "load_failed")

    def test_browser_pair_disabled_browser_tools(self) -> None:
        cfg = PolicyConfig(
            allowed_roots=(self.root,),
            audit_enabled=False,
            browser_enabled=False,
        )
        result = browser.browser_pair(cfg)
        self.assertFalse(result["ok"])
        self.assertEqual(result["error"]["code"], "browser_disabled")

    def test_browser_pair_when_helper_missing_or_bad(self) -> None:
        self.use(FakeBridge({"ok": True, "result": {}}))
        browser.set_pairing_override(None)  # no helper available in this tree/stub
        browser.set_pairing_override(object())  # type: ignore[arg-type]
        result = browser.browser_pair(self.cfg)
        self.assertFalse(result["ok"])
        self.assertEqual(result["error"]["code"], "auto_pair_unavailable")
        self.assertEqual(result["auto_pair"]["reason"], "auto_pair_unavailable")
        def _bad_result(config, *, force_refresh=False, timeout_s=None):
            return ["not", "a", "mapping"]

        browser.set_pairing_override(_bad_result)
        result = browser.browser_pair(self.cfg)
        self.assertFalse(result["ok"])
        self.assertEqual(result["auto_pair"]["reason"], "auto_pair_bad_result")

    def test_pair_log_path_is_reported_in_auto_pair(self) -> None:
        self.use(FakeBridge(status=DISCONNECTED_STATUS))
        self.pair_with(
            {
                "auto_paired": False,
                "outcome": "failed",
                "reason": "cdp_unreachable",
                "pair_log_path": r"C:\Users\z\AppData\Local\Gerald\audit\browser_autopair.jsonl",
            }
        )
        result = browser.browser_status(self.cfg)
        log_path = result["auto_pair"]["pair_log_path"]
        self.assertTrue(log_path.endswith("browser_autopair.jsonl"), log_path)
        # The diagnostics path is also surfaced in the human-readable hint.
        self.assertIn("browser_autopair.jsonl", result["auto_pair"]["pair_log_path"])
        self.assertIn("diagnostics", result["note"])

        # A 'paired' answer carries it too, and other unknown keys are dropped.
        self.pair_with(
            {
                "outcome": "paired",
                "auto_paired": True,
                "pair_log_path": r"C:\logs\pair.jsonl",
                "token": "SECRETTOKENVALUE",
            }
        )
        paired = browser.browser_pair(self.cfg)
        self.assertTrue(paired["ok"])
        self.assertEqual(paired["auto_pair"]["pair_log_path"], r"C:\logs\pair.jsonl")
        self.assertNotIn("SECRETTOKENVALUE", str(paired))
        self.assertNotIn("token", str(paired["auto_pair"]).lower())

    def test_setup_fields_are_projected_and_bounded(self) -> None:
        self.use(FakeBridge(status=DISCONNECTED_STATUS))
        self.pair_with(
            {
                "outcome": "failed",
                "reason": "current_browser_not_paired",
                "setup_opened": True,
                "setup_guide_path": r"C:\Users\z\AppData\Local\Gerald\browser_bridge\setup.html",
                "setup": {
                    "opened": True,
                    "guide_path": r"C:\Users\z\AppData\Local\Gerald\browser_bridge\setup.html",
                    "error": "x",
                    "token": "SECRETTOKENVALUE",
                    "cookies": "a=b",
                },
                "token": "SECRETTOKENVALUE",
            }
        )
        result = browser.browser_status(self.cfg)
        pair = result["auto_pair"]
        self.assertTrue(pair["setup_opened"])
        self.assertTrue(pair["setup_guide_path"].endswith("setup.html"))
        self.assertEqual(pair["setup"]["opened"], True)
        # Only the fixed setup keys survive; no token/cookie keys or values.
        self.assertEqual(
            set(pair["setup"]),
            {"opened", "guide_path", "error"},
        )
        text = str(result)
        self.assertNotIn("SECRETTOKENVALUE", text)
        self.assertNotIn("cookies", text)
        # The hint mentions the opened setup helper.
        self.assertIn("setup helper was opened", result["note"])

    def test_setup_fields_default_to_false_and_skip_missing(self) -> None:
        self.use(FakeBridge(status=DISCONNECTED_STATUS))
        self.pair_with(
            {
                "outcome": "failed",
                "reason": "current_browser_not_paired",
                "setup_opened": False,
                "setup": {"opened": False, "skipped": "cooldown", "cooldown_remaining_s": 119.5},
                "setup_error": "extension_not_found",
            }
        )
        result = browser.browser_status(self.cfg)
        pair = result["auto_pair"]
        self.assertFalse(pair["setup_opened"])
        self.assertEqual(pair["setup_error"], "extension_not_found")
        self.assertEqual(pair["setup"]["skipped"], "cooldown")
        self.assertAlmostEqual(pair["setup"]["cooldown_remaining_s"], 119.5)
        self.assertNotIn("setup_guide_path", pair)

    def test_browser_pair_never_leaks_token(self) -> None:
        self.use(FakeBridge({"ok": True, "result": {}}))
        self.pair_with(
            {
                "outcome": "paired",
                "auto_paired": True,
                "token": "SECRETTOKENVALUE",
                "hint": "token=SECRETTOKENVALUE",
            }
        )
        result = browser.browser_pair(self.cfg)
        self.assertTrue(result["ok"])
        self.assertNotIn("SECRETTOKENVALUE", str(result))


class ToolTableTests(unittest.TestCase):
    def test_every_canonical_browser_tool_has_an_implementation(self) -> None:
        from gerald_tools import CANONICAL_TOOLS

        browser_names = {
            name for name in CANONICAL_TOOLS if name.startswith("browser_")
        }
        self.assertEqual(browser_names, set(browser.BROWSER_TOOLS))
        for name in browser_names:
            self.assertTrue(callable(getattr(browser, name, None)), name)
        # Local-only tools answer in-process and have no bridge method.
        self.assertEqual(
            set(browser.BROWSER_TOOLS) - set(browser.BROWSER_TOOL_METHODS),
            set(browser.LOCAL_BROWSER_TOOLS),
        )
        self.assertNotIn("browser_pair", browser.BROWSER_TOOL_METHODS)
        # Every bridge method used by a tool is a real bridge method.
        from gerald_tools import browser_bridge as bb

        for method in browser.BROWSER_TOOL_METHODS.values():
            self.assertIn(method, bb.ALL_METHODS, method)


if __name__ == "__main__":
    unittest.main()
