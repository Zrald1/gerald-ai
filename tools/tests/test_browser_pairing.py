"""Unit tests for automatic browser pairing (``gerald_tools.browser_pairing``).

Everything is faked through ``set_pairing_seams``: a fake CDP HTTP endpoint, a
fake CDP WebSocket client, a fake launcher and a fake listener owner.  A fake
bridge stands in for :class:`gerald_tools.browser_bridge.BrowserBridge`.  No
real Chrome, socket or subprocess is ever started.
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

from gerald_tools import browser_pairing as bp  # noqa: E402
from gerald_tools.policy import PolicyConfig  # noqa: E402

FAKE_TOKEN = "pairing-token-0123456789abcdef0123456789abcdef"
EXTENSION_ID = "abcdefghijklmnopabcdefghijklmnop"
PROFILE_DIR = os.path.join("C:", "Users", "tester", "AppData", "Local", "Gerald", "browser-profile")


def _make_extension_dir(root: str) -> str:
    ext = os.path.join(root, "browser_extension")
    os.makedirs(ext, exist_ok=True)
    with open(os.path.join(ext, "manifest.json"), "w", encoding="utf-8") as handle:
        json.dump({"manifest_version": 3, "name": "Gerald Browser Bridge"}, handle)
    return ext


class FakeBridge:
    """Minimal bridge double: status + session generation + token accessor."""

    def __init__(self, *, connected: bool = False, port: int = 43839) -> None:
        self.connected = connected
        self.port = port
        self.generation = 1 if connected else 0
        self.token_reads = 0
        self._lock = threading.Lock()
        self._changed = threading.Condition(self._lock)
        self.session = (
            {"session_id": "s-1", "browser": "chrome/157", "session_generation": self.generation}
            if connected
            else None
        )

    # -- bridge surface used by browser_pairing ---------------------------
    def status(self):
        return {
            "running": True,
            "host": "127.0.0.1",
            "port": self.port,
            "connected": self.connected,
            "session": self.session,
            "session_generation": self.generation,
        }

    def session_generation(self) -> int:
        return self.generation

    def _provisioning_token(self) -> str:
        self.token_reads += 1
        return FAKE_TOKEN

    def wait_for_session(self, *, after_generation: int = 0, timeout_s: float = 20.0) -> bool:
        deadline = time.monotonic() + max(0.0, float(timeout_s))
        with self._lock:
            while True:
                if self.connected and self.generation > after_generation:
                    return True
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    return False
                self._changed.wait(timeout=min(remaining, 0.05))

    # -- test helpers ------------------------------------------------------
    def connect_now(self) -> None:
        with self._lock:
            self.generation += 1
            self.connected = True
            self.session = {
                "session_id": f"s-{self.generation}",
                "browser": "chrome/157",
                "session_generation": self.generation,
            }
            self._changed.notify_all()


class PairingTestBase(unittest.TestCase):
    def setUp(self) -> None:
        self.root = tempfile.mkdtemp(prefix="gerald_pairing_")
        self.ext_dir = _make_extension_dir(self.root)
        # `browser_executable` is authoritative, so it must exist on disk; a stub
        # file is enough because the launcher seam never executes anything.
        self.browser_exe = os.path.join(self.root, "chrome.exe")
        with open(self.browser_exe, "wb") as handle:
            handle.write(b"stub")
        bp.reset_auto_pair_state()
        # Hermetic sentinel: a real `paired_once.json` written by a live pairing
        # on this machine must never leak into the unit tests.  The seam is set
        # *after* reset_auto_pair_state and points at this test's tempdir.
        self.sentinel_path = os.path.join(self.root, "paired_once.json")
        bp.set_paired_once_path(self.sentinel_path)
        self.config = PolicyConfig(
            allowed_roots=(self.root,),
            audit_enabled=False,
            browser_enabled=True,
            browser_auto_pair=True,
            browser_target="managed",
            browser_profile_dir=os.path.join(self.root, "profile"),
            browser_cdp_port=9333,
            browser_extension_dir=self.ext_dir,
            browser_executable=self.browser_exe,
            browser_auto_pair_timeout_s=5.0,
        )
        self.bridge = FakeBridge()
        self.launches: list[tuple[list[str], dict]] = []
        self.cdp_messages: list[dict] = []
        self.cdp_handlers: list = []
        self.probe_ports: set[int] = set()
        self.free_ports: set[int] = {9333, 9334, 9335}
        self.connected_extension: list[dict] = []
        self.listener_cmdline: dict[int, tuple[int, list[str]]] = {}
        # Live process list seen by `_managed_browser_running` (psutil seam).
        self.processes: list[tuple[int, list[str]]] = []
        self.seed_expression: str = ""
        self.evaluate_session_id: str | None = None
        self._last_message_session_id: str | None = None
        self.message_session_ids: list[str | None] = []
        # Attached-session seam bookkeeping: one entry per `_cdp_session_call`.
        self.session_calls: list[dict] = []
        # Replies for the attached-session evaluate (tests may override).
        self.session_evaluate_reply: dict | None = None
        self.session_attach_reply: dict | None = None
        # Flipped off by tests that assert seeding never happens.
        self.connect_on_seed: bool = True
        self._patch_bridge()
        bp.set_pairing_seams(
            launcher=self._fake_launch,
            http_getter=self._fake_http,
            cdp_call=self._fake_cdp,
            cdp_session_call=self._fake_cdp_session,
            listener_owner=self._fake_owner,
            port_free=self._fake_port_free,
            process_lister=self._fake_processes,
        )

    def tearDown(self) -> None:
        bp.set_pairing_seams(
            launcher=None,
            http_getter=None,
            cdp_call=None,
            cdp_session_call=None,
            listener_owner=None,
            port_free=None,
            process_lister=None,
        )
        bp.set_paired_once_path(None)
        bp.reset_auto_pair_state()
        self._unpatch_bridge()
        shutil.rmtree(self.root, ignore_errors=True)

    # -- seam patches ------------------------------------------------------
    # The bridge registry seams are patched on the module so `ensure_paired`
    # sees this test's fake bridge; tearDown restores the originals.
    _ORIG_RESOLVE = None
    _ORIG_LOOKUP = None

    @classmethod
    def _capture_originals(cls) -> None:
        if cls._ORIG_RESOLVE is None:
            cls._ORIG_RESOLVE = bp._resolve_bridge
            cls._ORIG_LOOKUP = bp._lookup_bridge

    def _patch_bridge(self) -> None:
        self._capture_originals()
        bridge = self.bridge
        bp._resolve_bridge = lambda config: bridge  # type: ignore[assignment]
        bp._lookup_bridge = lambda config: bridge  # type: ignore[assignment]

    def _unpatch_bridge(self) -> None:
        bp._resolve_bridge = self._ORIG_RESOLVE  # type: ignore[assignment]
        bp._lookup_bridge = self._ORIG_LOOKUP  # type: ignore[assignment]

    def _fake_launch(self, argv, env):
        self.launches.append((list(argv), dict(env)))
        # Launching the managed browser makes its CDP endpoint available.
        for arg in argv:
            if isinstance(arg, str) and arg.startswith("--remote-debugging-port="):
                self.probe_ports.add(int(arg.split("=", 1)[1]))
        return object()

    def _fake_http(self, url: str, timeout_s: float):
        # http://127.0.0.1:<port>/json/version
        rest = url.split("://", 1)[1]
        port = int(rest.split("/", 1)[0].split(":")[1])
        if port not in self.probe_ports:
            return None
        return (200, {"webSocketDebuggerUrl": f"ws://127.0.0.1:{port}/devtools/browser"})

    def _fake_cdp(self, ws_url: str, messages, timeout_s: float):
        replies: list[dict] = []
        for message in messages:
            method = message.get("method")
            params = dict(message.get("params") or {})
            self.cdp_messages.append(dict(message))
            self._last_message_session_id = message.get("sessionId")
            self.message_session_ids.append(message.get("sessionId"))
            reply = self._handle(method, params)
            reply["id"] = message.get("id")
            replies.append(reply)
        return replies

    def _fake_cdp_session(self, ws_url: str, target_id: str, messages, timeout_s: float):
        """Fake the attached-session seam: attach + route on ONE connection."""
        connection = f"conn-{len(self.session_calls) + 1}"
        self.session_calls.append(
            {
                "ws_url": ws_url,
                "target_id": target_id,
                "connection": connection,
                "messages": [],
            }
        )
        attach_message = {
            "id": 1,
            "method": "Target.attachToTarget",
            "params": {"targetId": target_id, "flatten": True},
            "connection": connection,
        }
        self.cdp_messages.append(attach_message)
        if self.session_attach_reply is not None:
            attach_reply = dict(self.session_attach_reply)
        else:
            attach_reply = self._handle(
                "Target.attachToTarget", {"targetId": target_id, "flatten": True}
            )
        error = attach_reply.get("error")
        result = attach_reply.get("result")
        session_id = ""
        if isinstance(result, dict):
            session_id = str(result.get("sessionId") or "")
        info: dict = {
            "attach_ok": bool(session_id) and not isinstance(error, dict),
            "session_id_present": bool(session_id),
            "attach_error_code": error.get("code") if isinstance(error, dict) else None,
            "attach_error_message": str(error.get("message") or "") if isinstance(error, dict) else "",
            "replies": [],
            "exception_details": False,
        }
        if not info["attach_ok"]:
            return info
        for index, message in enumerate(messages):
            routed = dict(message)
            routed["id"] = int(message.get("id", index + 2))
            # The attached-session helper stamps the sessionId and keeps the
            # command on the same connection as the attach.
            routed["sessionId"] = session_id
            routed["connection"] = connection
            self.cdp_messages.append(routed)
            self._last_message_session_id = session_id
            self.message_session_ids.append(session_id)
            self.session_calls[-1]["messages"].append(routed)
            if self.session_evaluate_reply is not None:
                reply = dict(self.session_evaluate_reply)
            else:
                reply = self._handle(message.get("method"), dict(message.get("params") or {}))
            reply = dict(reply)
            reply["id"] = routed["id"]
            payload = reply.get("result")
            if isinstance(payload, dict) and payload.get("exceptionDetails"):
                info["exception_details"] = True
            info["replies"].append(reply)
        return info

    def _handle(self, method: str, params: dict) -> dict:
        if method == "Extensions.getExtensions":
            return {"result": {"extensions": list(self.connected_extension)}}
        if method == "Extensions.uninstall":
            return {"result": {}}
        if method == "Extensions.loadUnpacked":
            self.connected_extension = [
                {
                    "id": EXTENSION_ID,
                    "name": "Gerald Browser Bridge",
                    "version": "0.1.0",
                    "path": params.get("path"),
                    "enabled": True,
                }
            ]
            return {"result": {"id": EXTENSION_ID}}
        if method == "Target.getTargets":
            return {
                "result": {
                    "targetInfos": [
                        {
                            "targetId": "sw-target-1",
                            "type": "service_worker",
                            "url": f"chrome-extension://{EXTENSION_ID}/background.js",
                        }
                    ]
                }
            }
        if method == "Target.attachToTarget":
            return {"result": {"sessionId": "session-1"}}
        if method == "Runtime.evaluate":
            # The seeding expression must never be answered with the token.
            expression = str(params.get("expression") or "")
            self.seed_expression = expression
            # After a flattened attach, the evaluate must carry the sessionId.
            self.evaluate_session_id = self._last_message_session_id
            if self.connect_on_seed:
                # Simulate the extension connecting after a successful seed.
                threading.Thread(
                    target=self.bridge.connect_now, daemon=True
                ).start()
            return {
                "result": {
                    "result": {
                        "type": "string",
                        "value": json.dumps(
                            {"port": 43839, "autoConnect": True, "hasToken": True}
                        ),
                    }
                }
            }
        return {"error": {"code": -32601, "message": f"unknown method {method}"}}

    def _fake_port_free(self, port: int) -> bool:
        # A port is "free" unless a fake CDP endpoint or foreign listener sits on it.
        return port in self.free_ports and port not in self.probe_ports

    def _fake_processes(self):
        return [(pid, list(cmd)) for pid, cmd in self.processes]

    def _managed_cmdline(self, port: int | None = None) -> list[str]:
        cmd = [
            self.config.browser_executable,
            f"--user-data-dir={os.path.abspath(self.config.browser_profile_dir)}",
        ]
        if port is not None:
            cmd.append(f"--remote-debugging-port={port}")
        return cmd

    def _fake_owner(self, port: int):
        entry = self.listener_cmdline.get(port)
        if not entry:
            return None
        pid, cmdline = entry
        return (pid, list(cmdline))


class HappyPathTests(PairingTestBase):
    def test_disabled_by_config_returns_disabled_without_launch(self) -> None:
        config = PolicyConfig(
            allowed_roots=(self.root,),
            audit_enabled=False,
            browser_enabled=True,
            browser_auto_pair=False,
            browser_extension_dir=self.ext_dir,
            browser_executable=self.config.browser_executable,
        )
        result = bp.ensure_paired(config)
        self.assertEqual(result["outcome"], "disabled")
        self.assertFalse(result["auto_paired"])
        self.assertEqual(result["reason"], "auto_pair_disabled")
        self.assertEqual(self.launches, [])

    def test_browser_disabled_outcome(self) -> None:
        config = PolicyConfig(
            allowed_roots=(self.root,), audit_enabled=False, browser_enabled=False
        )
        result = bp.ensure_paired(config)
        self.assertEqual(result["outcome"], "disabled")
        self.assertEqual(result["reason"], "browser_disabled")

    def test_already_connected_short_circuits(self) -> None:
        self.bridge.connect_now()
        result = bp.ensure_paired(self.config)
        self.assertEqual(result["outcome"], "already_connected")
        self.assertTrue(result["auto_paired"])
        self.assertEqual(self.launches, [])
        self.assertEqual(self.bridge.token_reads, 0)

    def test_full_auto_pair_flow(self) -> None:
        result = bp.ensure_paired(self.config)
        self.assertEqual(result["outcome"], "paired", result)
        self.assertTrue(result["auto_paired"])
        self.assertEqual(result["browser"], "chrome")
        self.assertEqual(result["extension_id"], EXTENSION_ID)
        self.assertEqual(result["cdp_port"], 9333)
        self.assertEqual(result["profile_dir"], os.path.abspath(self.config.browser_profile_dir))
        self.assertEqual(result["extension_dir"], os.path.abspath(self.ext_dir))
        self.assertIsInstance(result["elapsed_ms"], int)
        # The managed browser was launched exactly once with the safe flags.
        self.assertEqual(len(self.launches), 1)
        argv = self.launches[0][0]
        self.assertEqual(argv[0], self.config.browser_executable)
        self.assertIn(f"--user-data-dir={os.path.abspath(self.config.browser_profile_dir)}", argv)
        self.assertIn("--remote-debugging-port=9333", argv)
        self.assertIn("--enable-unsafe-extension-debugging", argv)
        self.assertIn("--remote-debugging-address=127.0.0.1", argv)
        # Extensions.loadUnpacked was called with the stable extension folder.
        loads = [m for m in self.cdp_messages if m.get("method") == "Extensions.loadUnpacked"]
        self.assertEqual(len(loads), 1)
        self.assertEqual(loads[0]["params"]["path"], os.path.abspath(self.ext_dir))
        # The seeding expression used charmingly named storage and never echoes
        # the token in a way the result would.
        self.assertIn("geraldSettings", self.seed_expression)
        self.assertEqual(self.bridge.token_reads, 1)
        # After a flattened attach, Runtime.evaluate MUST carry the sessionId.
        evaluate = [m for m in self.cdp_messages if m.get("method") == "Runtime.evaluate"]
        self.assertEqual(len(evaluate), 1)
        self.assertEqual(evaluate[0].get("sessionId"), "session-1")

    def test_result_never_contains_the_token(self) -> None:
        result = bp.ensure_paired(self.config)
        text = json.dumps(result)
        self.assertNotIn(FAKE_TOKEN, text)
        self.assertNotIn("token", text.lower())
        for key in ("reason", "hint"):
            if result.get(key):
                self.assertNotIn(FAKE_TOKEN, str(result[key]))

    def test_seed_expression_writes_local_settings_only(self) -> None:
        bp.ensure_paired(self.config)
        expression = self.seed_expression
        self.assertIn("chrome.storage.local.set", expression)
        self.assertIn("autoConnect", expression)
        self.assertNotIn("storage.session", expression)  # kill switch untouched
        self.assertIn(FAKE_TOKEN, expression)  # the token travels over CDP once

    def test_grace_existing_session_skips_seeding(self) -> None:
        # The managed profile keeps geraldSettings; after loadUnpacked the
        # extension reconnects on its own, so seeding must be skipped.
        self.connect_on_seed = False
        original = self._handle

        def handle(method: str, params: dict) -> dict:
            reply = original(method, params)
            if method == "Extensions.loadUnpacked":
                # The kept-profile extension reconnects during the grace window.
                self.bridge.connect_now()
            return reply

        self._handle = handle  # type: ignore[assignment]
        result = bp.ensure_paired(self.config)
        self.assertEqual(result["outcome"], "paired", result)
        evaluate = [m for m in self.cdp_messages if m.get("method") == "Runtime.evaluate"]
        self.assertEqual(evaluate, [])
        self.assertEqual(self.bridge.token_reads, 0)


class _FakeSessionSocket:
    """Scripted stand-in for a CDP WebSocket (one connection)."""

    def __init__(self, frames: list[dict]):
        self.frames = [dict(frame) for frame in frames]
        self.sent: list[dict] = []
        self.closed = False

    def __enter__(self) -> "_FakeSessionSocket":
        return self

    def __exit__(self, *exc_info) -> bool:
        self.closed = True
        return False

    def send(self, raw: str) -> None:
        self.sent.append(json.loads(raw))

    def recv(self, timeout: float = 0.0) -> str:
        if not self.frames:
            raise TimeoutError("no more frames")
        return json.dumps(self.frames.pop(0))


class SeedSessionTests(PairingTestBase):
    """The attach + evaluate must share one CDP connection."""

    def _direct_seed(self):
        """Call ``_seed_settings`` directly with a stubbed CDP ws URL."""
        original = bp._cdp_ws_url
        bp._cdp_ws_url = lambda port: f"ws://127.0.0.1:{port}/devtools/browser"  # type: ignore[assignment]
        try:
            return bp._seed_settings(9333, EXTENSION_ID, FAKE_TOKEN, 43839, timeout_s=1.0)
        finally:
            bp._cdp_ws_url = original  # type: ignore[assignment]

    def test_attach_and_evaluate_share_one_connection(self) -> None:
        result = bp.ensure_paired(self.config)
        self.assertEqual(result["outcome"], "paired", result)
        # Exactly one attached-session call: attach and evaluate rode one ws.
        self.assertEqual(len(self.session_calls), 1, self.session_calls)
        call = self.session_calls[0]
        self.assertEqual(call["target_id"], "sw-target-1")
        self.assertEqual(call["ws_url"], "ws://127.0.0.1:9333/devtools/browser")
        evaluate = [m for m in call["messages"] if m.get("method") == "Runtime.evaluate"]
        self.assertEqual(len(evaluate), 1)
        self.assertEqual(evaluate[0].get("sessionId"), "session-1")
        self.assertEqual(evaluate[0].get("connection"), call["connection"])
        # No second connection was used for the evaluate.
        self.assertEqual(self.evaluate_session_id, "session-1")

    def test_default_session_call_routes_on_one_socket(self) -> None:
        socket_frames = [
            {"id": 1, "result": {"sessionId": "sess-xyz"}},
            {
                "id": 2,
                "result": {
                    "result": {
                        "type": "string",
                        "value": json.dumps({"port": 43839, "hasToken": True}),
                    }
                },
            },
        ]
        opened: list[_FakeSessionSocket] = []

        def fake_open(ws_url: str, timeout_s: float):
            sock = _FakeSessionSocket(socket_frames)
            opened.append(sock)
            return sock

        original_open = bp._open_cdp_websocket
        bp._open_cdp_websocket = fake_open  # type: ignore[assignment]
        try:
            info = bp._default_cdp_session_call(
                "ws://127.0.0.1:9222/devtools/browser",
                "sw-target-1",
                [
                    {
                        "id": 2,
                        "method": "Runtime.evaluate",
                        "params": {"expression": "1+1"},
                    }
                ],
                1.0,
            )
        finally:
            bp._open_cdp_websocket = original_open  # type: ignore[assignment]
        self.assertEqual(len(opened), 1)  # one connection only
        self.assertTrue(info["attach_ok"])
        self.assertTrue(info["session_id_present"])
        self.assertEqual(len(info["replies"]), 1)
        self.assertNotIn("error", info["replies"][0])
        sent = opened[0].sent
        self.assertEqual([m["method"] for m in sent], ["Target.attachToTarget", "Runtime.evaluate"])
        self.assertEqual(sent[0]["params"]["flatten"], True)
        self.assertEqual(sent[1]["sessionId"], "sess-xyz")

    def test_session_not_found_error_maps_to_seed_failed(self) -> None:
        self.session_evaluate_reply = {
            "error": {
                "code": -32001,
                "message": "Session with given id not found.",
            }
        }
        result = bp.ensure_paired(self.config)
        self.assertEqual(result["outcome"], "failed")
        self.assertEqual(result["reason"], "seed_failed")

    def test_session_not_found_diagnostics_are_logged(self) -> None:
        self.log_path = os.path.join(self.root, "audit", "browser_autopair.jsonl")
        self.config.browser_pair_log_path = self.log_path
        self.session_evaluate_reply = {
            "error": {"code": -32001, "message": "Session with given id not found."}
        }
        result = bp.ensure_paired(self.config)
        self.assertEqual(result["reason"], "seed_failed")
        with open(self.log_path, encoding="utf-8") as handle:
            raw = handle.read()
        self.assertNotIn(FAKE_TOKEN, raw)
        records = [json.loads(line) for line in raw.splitlines() if line.strip()]
        seed = [r for r in records if r["event"] == "seed"][-1]
        self.assertFalse(seed["ok"])
        self.assertTrue(seed["target_found"])
        self.assertTrue(seed["attach_ok"])
        self.assertTrue(seed["session_id_present"])
        self.assertEqual(seed["evaluate_error_code"], -32001)
        self.assertIn("Session with given id not found", seed["evaluate_error_message"])

    def test_attach_without_session_id_maps_to_seed_failed(self) -> None:
        self.session_attach_reply = {"result": {}}
        self.log_path = os.path.join(self.root, "audit", "browser_autopair.jsonl")
        self.config.browser_pair_log_path = self.log_path
        result = bp.ensure_paired(self.config)
        self.assertEqual(result["reason"], "seed_failed")
        with open(self.log_path, encoding="utf-8") as handle:
            records = [json.loads(line) for line in handle if line.strip()]
        seed = [r for r in records if r["event"] == "seed"][-1]
        self.assertFalse(seed["attach_ok"])
        self.assertFalse(seed["session_id_present"])

    def test_successful_evaluate_with_has_token_reports_seed_ok(self) -> None:
        self.log_path = os.path.join(self.root, "audit", "browser_autopair.jsonl")
        self.config.browser_pair_log_path = self.log_path
        result = bp.ensure_paired(self.config)
        self.assertEqual(result["outcome"], "paired", result)
        with open(self.log_path, encoding="utf-8") as handle:
            raw = handle.read()
        self.assertNotIn(FAKE_TOKEN, raw)
        self.assertNotIn("geraldSettings", raw)
        records = [json.loads(line) for line in raw.splitlines() if line.strip()]
        seed = [r for r in records if r["event"] == "seed"][-1]
        self.assertTrue(seed["ok"])
        self.assertTrue(seed["target_found"])
        self.assertTrue(seed["attach_ok"])
        self.assertTrue(seed["session_id_present"])
        self.assertTrue(seed["has_token"])
        self.assertEqual(seed["remote_type"], "string")

    def test_seed_diagnostics_never_carry_the_token(self) -> None:
        self.session_evaluate_reply = {
            "error": {
                "code": -32000,
                "message": f"boom token={FAKE_TOKEN}",
            }
        }
        ok, reason, diag = self._direct_seed()
        self.assertFalse(ok)
        self.assertEqual(reason, "seed_failed")
        self.assertNotIn(FAKE_TOKEN, json.dumps(diag))

    def test_evaluate_exception_details_maps_to_seed_failed(self) -> None:
        self.session_evaluate_reply = {
            "result": {
                "result": {"type": "object"},
                "exceptionDetails": {
                    "text": "Uncaught",
                    "exception": {"description": "TypeError: chrome is not defined"},
                },
            }
        }
        ok, reason, diag = self._direct_seed()
        self.assertFalse(ok)
        self.assertEqual(reason, "seed_failed")
        self.assertTrue(diag["exception_details"])
        self.assertNotIn(FAKE_TOKEN, json.dumps(diag))

    def test_no_websocket_url_is_cdp_unreachable(self) -> None:
        original = bp._cdp_ws_url
        bp._cdp_ws_url = lambda port: None  # type: ignore[assignment]
        try:
            ok, reason, diag = bp._seed_settings(
                9333, EXTENSION_ID, FAKE_TOKEN, 43839, timeout_s=1.0
            )
        finally:
            bp._cdp_ws_url = original  # type: ignore[assignment]
        self.assertFalse(ok)
        self.assertEqual(reason, "cdp_unreachable")
        self.assertFalse(diag["target_found"])

    def test_missing_worker_target_is_extension_worker_not_found(self) -> None:
        original = bp._find_service_worker_target
        bp._find_service_worker_target = lambda port, ext, timeout_s: None  # type: ignore[assignment]
        try:
            ok, reason, diag = self._direct_seed()
        finally:
            bp._find_service_worker_target = original  # type: ignore[assignment]
        self.assertFalse(ok)
        self.assertEqual(reason, "extension_worker_not_found")
        self.assertFalse(diag["target_found"])

    def test_default_session_call_reports_missing_session_id(self) -> None:
        opened: list[_FakeSessionSocket] = []

        def fake_open(ws_url: str, timeout_s: float):
            sock = _FakeSessionSocket([{"id": 1, "error": {"code": -32601, "message": "no attach"}}])
            opened.append(sock)
            return sock

        original_open = bp._open_cdp_websocket
        bp._open_cdp_websocket = fake_open  # type: ignore[assignment]
        try:
            info = bp._default_cdp_session_call(
                "ws://127.0.0.1:9222/devtools/browser",
                "sw-target-1",
                [{"id": 2, "method": "Runtime.evaluate", "params": {}}],
                1.0,
            )
        finally:
            bp._open_cdp_websocket = original_open  # type: ignore[assignment]
        self.assertEqual(len(opened), 1)
        self.assertFalse(info["attach_ok"])
        self.assertFalse(info["session_id_present"])
        self.assertEqual(info["attach_error_code"], -32601)
        self.assertEqual(info["replies"], [])
        # Only the attach went out; no evaluate on a dead session.
        self.assertEqual([m["method"] for m in opened[0].sent], ["Target.attachToTarget"])


class ReuseTests(PairingTestBase):
    def test_reuses_managed_browser_when_cmdline_proves_profile(self) -> None:
        # A leftover managed browser is still listening on the CDP port.
        self.probe_ports.add(9333)
        self.connected_extension = [
            {
                "id": EXTENSION_ID,
                "name": "Gerald Browser Bridge",
                "version": "0.1.0",
                "path": os.path.abspath(self.ext_dir),
                "enabled": True,
            }
        ]
        self.listener_cmdline[9333] = (
            4242,
            [
                "chrome.exe",
                f"--user-data-dir={os.path.abspath(self.config.browser_profile_dir)}",
                "--remote-debugging-port=9333",
            ],
        )
        result = bp.ensure_paired(self.config)
        self.assertEqual(result["outcome"], "paired")
        self.assertEqual(self.launches, [])
        self.assertEqual(result["cdp_port"], 9333)

    def test_does_not_attach_to_foreign_listener_and_uses_next_port(self) -> None:
        # Port 9333 is used by the user's normal Chrome: not Gerald's profile.
        self.probe_ports.add(9333)
        self.listener_cmdline[9333] = (
            5151,
            ["chrome.exe", "--user-data-dir=C:\\Users\\tester\\AppData\\Local\\Google\\Chrome\\User Data"],
        )
        result = bp.ensure_paired(self.config)
        self.assertEqual(result["outcome"], "paired", result)
        self.assertEqual(result["cdp_port"], 9334)
        self.assertEqual(len(self.launches), 1)
        self.assertIn("--remote-debugging-port=9334", self.launches[0][0])

    def test_all_ports_occupied_is_an_honest_failure(self) -> None:
        for port in self.config.browser_cdp_ports(span=3):
            self.probe_ports.add(port)
            self.listener_cmdline[port] = (1, ["chrome.exe", "--user-data-dir=C:\\elsewhere"])
        result = bp.ensure_paired(self.config)
        self.assertEqual(result["outcome"], "failed")
        self.assertEqual(result["reason"], "cdp_port_in_use")
        self.assertEqual(self.launches, [])


class FailureTests(PairingTestBase):
    def test_missing_extension_folder(self) -> None:
        config = PolicyConfig(
            allowed_roots=(self.root,),
            audit_enabled=False,
            browser_target="managed",
            browser_extension_dir=os.path.join(self.root, "nope"),
            browser_executable=self.config.browser_executable,
            browser_profile_dir=self.config.browser_profile_dir,
            browser_cdp_port=9333,
        )
        result = bp.ensure_paired(config)
        self.assertEqual(result["outcome"], "failed")
        self.assertEqual(result["reason"], "extension_not_found")
        self.assertTrue(result["hint"])

    def test_missing_browser_executable(self) -> None:
        config = PolicyConfig(
            allowed_roots=(self.root,),
            audit_enabled=False,
            browser_target="managed",
            browser_extension_dir=self.ext_dir,
            browser_executable=os.path.join(self.root, "no-such-browser.exe"),
            browser_profile_dir=self.config.browser_profile_dir,
            browser_cdp_port=9333,
        )
        # Stub the candidate list so no real browser on the machine is found.
        original = bp._candidate_executables
        bp._candidate_executables = lambda cfg: [("chrome", cfg.browser_executable)]
        try:
            result = bp.ensure_paired(config)
        finally:
            bp._candidate_executables = original
        self.assertEqual(result["outcome"], "failed")
        self.assertEqual(result["reason"], "browser_not_found")

    def test_unsupported_chrome_reports_honest_reason(self) -> None:
        original = self._handle

        def handle(method: str, params: dict) -> dict:
            if method == "Extensions.loadUnpacked":
                return {
                    "error": {
                        "code": -32601,
                        "message": "'Extensions.loadUnpacked' wasn't found (domain not available)",
                    }
                }
            return original(method, params)

        self._handle = handle  # type: ignore[assignment]
        result = bp.ensure_paired(self.config)
        self.assertEqual(result["outcome"], "failed")
        self.assertEqual(result["reason"], "unsupported_chrome")

    def test_missing_service_worker_is_reported(self) -> None:
        original = self._handle

        def handle(method: str, params: dict) -> dict:
            if method == "Target.getTargets":
                return {"result": {"targetInfos": []}}
            return original(method, params)

        self._handle = handle  # type: ignore[assignment]
        result = bp.ensure_paired(self.config)
        self.assertEqual(result["outcome"], "failed")
        self.assertEqual(result["reason"], "extension_worker_not_found")

    def test_connect_timeout_is_reported(self) -> None:
        # The seed write succeeds, but the extension never says hello: the
        # honest reason is connect_timeout, not seed_failed.
        self.connect_on_seed = False
        original = self._handle

        def handle(method: str, params: dict) -> dict:
            if method == "Runtime.evaluate":
                self.seed_expression = str(params.get("expression") or "")
                return {
                    "result": {
                        "result": {
                            "type": "string",
                            "value": json.dumps(
                                {"port": 43839, "autoConnect": True, "hasToken": True}
                            ),
                        }
                    }
                }
            return original(method, params)

        self._handle = handle  # type: ignore[assignment]
        result = bp.ensure_paired(self.config, timeout_s=1.0)
        self.assertEqual(result["outcome"], "failed")
        self.assertEqual(result["reason"], "connect_timeout")

    def test_launch_failure_is_reported(self) -> None:
        def boom(argv, env):
            raise OSError("no such file")

        bp.set_pairing_seams(
            launcher=boom,
            http_getter=self._fake_http,
            cdp_call=self._fake_cdp,
            cdp_session_call=self._fake_cdp_session,
            listener_owner=self._fake_owner,
            port_free=self._fake_port_free,
        )
        result = bp.ensure_paired(self.config)
        self.assertEqual(result["outcome"], "failed")
        self.assertEqual(result["reason"], "launch_failed")


class StateTests(PairingTestBase):
    def test_failure_cooldown_prevents_repeated_launches(self) -> None:
        def boom(argv, env):
            raise OSError("no such file")

        bp.set_pairing_seams(
            launcher=boom,
            http_getter=self._fake_http,
            cdp_call=self._fake_cdp,
            cdp_session_call=self._fake_cdp_session,
            listener_owner=self._fake_owner,
            port_free=self._fake_port_free,
        )
        first = bp.ensure_paired(self.config)
        self.assertEqual(first["outcome"], "failed")
        second = bp.ensure_paired(self.config)
        self.assertEqual(second["outcome"], "failed")
        self.assertEqual(second["reason"], "launch_failed")

    def test_force_refresh_reprovisions_instead_of_short_circuiting(self) -> None:
        self.bridge.connect_now()
        # With force_refresh the connected bridge does not short-circuit: the
        # managed browser is (re)launched because no CDP listener is up yet.
        result = bp.ensure_paired(self.config, force_refresh=True)
        self.assertEqual(result["outcome"], "paired", result)
        self.assertEqual(len(self.launches), 1)

    def test_force_refresh_uninstalls_before_reloading(self) -> None:
        self.bridge.connect_now()
        self.probe_ports.add(9333)
        self.connected_extension = [
            {
                "id": EXTENSION_ID,
                "name": "Gerald Browser Bridge",
                "version": "0.1.0",
                "path": os.path.abspath(self.ext_dir),
                "enabled": True,
            }
        ]
        self.listener_cmdline[9333] = (
            777,
            [
                "chrome.exe",
                f"--user-data-dir={os.path.abspath(self.config.browser_profile_dir)}",
            ],
        )
        result = bp.ensure_paired(self.config, force_refresh=True)
        self.assertEqual(result["outcome"], "paired", result)
        methods = [m.get("method") for m in self.cdp_messages]
        self.assertIn("Extensions.uninstall", methods)
        self.assertIn("Extensions.loadUnpacked", methods)
        self.assertLess(
            methods.index("Extensions.uninstall"), methods.index("Extensions.loadUnpacked")
        )

    def test_concurrent_calls_launch_browsers_once(self) -> None:
        results: list[dict] = []
        lock = threading.Lock()

        def worker() -> None:
            out = bp.ensure_paired(self.config)
            with lock:
                results.append(out)

        threads = [threading.Thread(target=worker) for _ in range(6)]
        for thread in threads:
            thread.start()
        for thread in threads:
            thread.join(timeout=20)

        self.assertEqual(len(results), 6)
        self.assertEqual(len(self.launches), 1, results)
        outcomes = [r["outcome"] for r in results]
        self.assertTrue(all(o in {"paired", "already_connected"} for o in outcomes), outcomes)

    def test_reset_auto_pair_state_clears_cooldown(self) -> None:
        bp._set_failure("launch_failed")
        self.assertEqual(bp.ensure_paired(self.config)["reason"], "launch_failed")
        bp.reset_auto_pair_state()
        result = bp.ensure_paired(self.config)
        self.assertEqual(result["outcome"], "paired")


class DiagnosticLogTests(PairingTestBase):
    def setUp(self) -> None:
        super().setUp()
        self.log_path = os.path.join(self.root, "audit", "browser_autopair.jsonl")
        self.config.browser_pair_log_path = self.log_path

    def _events(self) -> list[dict]:
        with open(self.log_path, encoding="utf-8") as handle:
            return [json.loads(line) for line in handle if line.strip()]

    def test_full_flow_writes_token_safe_stage_log(self) -> None:
        result = bp.ensure_paired(self.config)
        self.assertEqual(result["outcome"], "paired", result)
        self.assertEqual(result["pair_log_path"], os.path.abspath(self.log_path))
        with open(self.log_path, encoding="utf-8") as handle:
            text = handle.read()
        self.assertNotIn(FAKE_TOKEN, text)
        self.assertNotIn("geraldSettings", text)
        self.assertNotIn("hasToken", text)
        events = [record["event"] for record in self._events()]
        for stage in (
            "attempt_start",
            "bridge_state",
            "executable",
            "ports_scanned",
            "launch",
            "cdp_ready",
            "extension_load",
            "seed",
            "session",
            "outcome",
        ):
            self.assertIn(stage, events, events)
        # Launch argv is logged sanitized (it contains no token by construction).
        launch = next(r for r in self._events() if r["event"] == "launch")
        self.assertIn("--enable-unsafe-extension-debugging", launch["argv"])
        self.assertTrue(launch["ok"])
        self.assertIsInstance(launch.get("pid", 0), int)

    def test_log_write_failure_does_not_break_pairing(self) -> None:
        # A directory where the log file should be: every append fails.
        os.makedirs(self.log_path, exist_ok=True)
        result = bp.ensure_paired(self.config)
        self.assertEqual(result["outcome"], "paired", result)
        self.assertEqual(result["pair_log_path"], os.path.abspath(self.log_path))

    def test_log_disabled_omits_path_and_never_writes(self) -> None:
        self.config.browser_pair_log_path = None
        result = bp.ensure_paired(self.config)
        self.assertEqual(result["outcome"], "paired", result)
        self.assertNotIn("pair_log_path", result)
        self.assertFalse(os.path.exists(self.log_path))

    def test_failure_outcome_is_logged(self) -> None:
        def boom(argv, env):
            raise OSError("no such file")

        bp.set_pairing_seams(
            launcher=boom,
            http_getter=self._fake_http,
            cdp_call=self._fake_cdp,
            cdp_session_call=self._fake_cdp_session,
            listener_owner=self._fake_owner,
            port_free=self._fake_port_free,
            process_lister=self._fake_processes,
        )
        result = bp.ensure_paired(self.config)
        self.assertEqual(result["reason"], "launch_failed")
        self.assertEqual(result["pair_log_path"], os.path.abspath(self.log_path))
        records = self._events()
        self.assertIn("launch", [r["event"] for r in records])
        outcome = [r for r in records if r["event"] == "outcome"][-1]
        self.assertEqual(outcome["reason"], "launch_failed")

    def test_env_config_defaults_log_path_and_audit_disable_turns_it_off(self) -> None:
        env = {"LOCALAPPDATA": r"C:\Users\z\AppData\Local"}
        config = PolicyConfig.from_env(env)
        self.assertEqual(
            config.browser_pair_log_path,
            os.path.join(r"C:\Users\z\AppData\Local", "Gerald", "audit", "browser_autopair.jsonl"),
        )
        self.assertEqual(config.browser_pair_log(), os.path.abspath(config.browser_pair_log_path))
        disabled = PolicyConfig.from_env({**env, "GERALD_AUDIT_DISABLE": "1"})
        self.assertIsNone(disabled.browser_pair_log_path)
        override = PolicyConfig.from_env(
            {**env, "GERALD_BROWSER_PAIR_LOG": r"D:\logs\pair.jsonl"}
        )
        self.assertEqual(override.browser_pair_log(), os.path.abspath(r"D:\logs\pair.jsonl"))


class CooldownRecoveryTests(PairingTestBase):
    def _fail_once(self) -> None:
        bp._set_failure("cdp_unreachable")

    def test_cooldown_bypassed_when_managed_process_appears(self) -> None:
        self._fail_once()
        # The managed browser appeared after the failure and answers CDP now.
        self.processes.append((4242, self._managed_cmdline(9333)))
        self.probe_ports.add(9333)
        self.listener_cmdline[9333] = (4242, self._managed_cmdline(9333))
        result = bp.ensure_paired(self.config)
        self.assertEqual(result["outcome"], "paired", result)
        self.assertEqual(self.launches, [])
        self.assertEqual(result["cdp_port"], 9333)

    def test_cooldown_still_applies_without_managed_process(self) -> None:
        self._fail_once()
        result = bp.ensure_paired(self.config)
        self.assertEqual(result["reason"], "cdp_unreachable")
        self.assertEqual(self.launches, [])

    def test_no_second_launch_while_managed_process_is_starting(self) -> None:
        # The managed browser is starting: process alive, CDP not answering yet.
        self.processes.append((4242, self._managed_cmdline(9333)))
        self.probe_ports.add(9333)  # appears once the wait polls it
        result = bp.ensure_paired(self.config, timeout_s=10.0)
        self.assertEqual(result["outcome"], "paired", result)
        self.assertEqual(self.launches, [])

    def test_managed_process_without_cdp_reports_unreachable(self) -> None:
        self.processes.append((4242, self._managed_cmdline(9333)))
        result = bp.ensure_paired(self.config, timeout_s=5.0)
        self.assertEqual(result["outcome"], "failed")
        self.assertEqual(result["reason"], "cdp_unreachable")
        self.assertEqual(self.launches, [])


PACKAGED_EXTENSION_ID = "zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz"
UNRELATED_EXTENSION_ID = "yyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyy"


class DuplicateExtensionPruneTests(PairingTestBase):
    """The managed profile must never hold two Gerald unpacked copies."""

    def setUp(self) -> None:
        super().setUp()
        self.log_path = os.path.join(self.root, "audit", "browser_autopair.jsonl")
        self.config.browser_pair_log_path = self.log_path
        self.uninstalled: list[str] = []

    def _log_events(self) -> list[dict]:
        if not os.path.exists(self.log_path):
            return []
        with open(self.log_path, encoding="utf-8") as handle:
            return [json.loads(line) for line in handle if line.strip()]

    def _configured_entry(self) -> dict:
        return {
            "id": EXTENSION_ID,
            "name": "Gerald Browser Bridge",
            "version": "0.1.0",
            "path": os.path.abspath(self.ext_dir),
            "enabled": True,
        }

    def _packaged_entry(self) -> dict:
        return {
            "id": PACKAGED_EXTENSION_ID,
            "name": "Gerald Browser Bridge",
            "version": "0.1.0",
            "path": os.path.join(self.root, "build", "data", "browser_extension"),
            "enabled": True,
        }

    def _unrelated_entry(self) -> dict:
        return {
            "id": UNRELATED_EXTENSION_ID,
            "name": "Some Other Developer Extension",
            "version": "1.2.3",
            "path": os.path.join(self.root, "elsewhere", "other_extension"),
            "enabled": True,
        }

    def _install_uninstall_aware_handle(self) -> None:
        """Make the fake profile actually forget uninstalled extensions."""
        original = self._handle

        def handle(method: str, params: dict) -> dict:
            if method == "Extensions.uninstall":
                ext_id = str(params.get("id") or "")
                self.uninstalled.append(ext_id)
                self.connected_extension = [
                    entry
                    for entry in self.connected_extension
                    if str(entry.get("id") or "") != ext_id
                ]
                return {"result": {}}
            return original(method, params)

        self._handle = handle  # type: ignore[assignment]

    def _reuse_managed_browser(self) -> None:
        """Prove a running managed profile so no launch is needed."""
        self.probe_ports.add(9333)
        self.listener_cmdline[9333] = (
            4242,
            [
                "chrome.exe",
                f"--user-data-dir={os.path.abspath(self.config.browser_profile_dir)}",
                "--remote-debugging-port=9333",
            ],
        )

    def _uninstall_ids(self) -> list[str]:
        return [
            str(m.get("params", {}).get("id") or "")
            for m in self.cdp_messages
            if m.get("method") == "Extensions.uninstall"
        ]

    def test_prunes_packaged_copy_even_when_configured_copy_is_loaded(self) -> None:
        self._install_uninstall_aware_handle()
        self._reuse_managed_browser()
        self.connected_extension = [
            self._configured_entry(),
            self._packaged_entry(),
            self._unrelated_entry(),
        ]
        result = bp.ensure_paired(self.config)  # force_refresh=False
        self.assertEqual(result["outcome"], "paired", result)
        self.assertEqual(result["extension_id"], EXTENSION_ID)
        # The competing packaged copy was uninstalled in the same session.
        self.assertEqual(self._uninstall_ids(), [PACKAGED_EXTENSION_ID])
        self.assertEqual(self.uninstalled, [PACKAGED_EXTENSION_ID])
        # The configured copy was kept: no reload, no second install.
        self.assertEqual(
            [m for m in self.cdp_messages if m.get("method") == "Extensions.loadUnpacked"],
            [],
        )
        remaining = [entry["id"] for entry in self.connected_extension]
        self.assertIn(EXTENSION_ID, remaining)
        self.assertNotIn(PACKAGED_EXTENSION_ID, remaining)

    def test_unrelated_extension_is_never_uninstalled(self) -> None:
        self._install_uninstall_aware_handle()
        self._reuse_managed_browser()
        self.connected_extension = [
            self._configured_entry(),
            self._packaged_entry(),
            self._unrelated_entry(),
        ]
        result = bp.ensure_paired(self.config)
        self.assertEqual(result["outcome"], "paired", result)
        self.assertNotIn(UNRELATED_EXTENSION_ID, self.uninstalled)
        remaining = [entry["id"] for entry in self.connected_extension]
        self.assertIn(UNRELATED_EXTENSION_ID, remaining)

    def test_prunes_packaged_copy_then_loads_configured_extension(self) -> None:
        # A profile that only holds the packaged copy: prune it, then load the
        # configured folder and report the new id.
        self._install_uninstall_aware_handle()
        self._reuse_managed_browser()
        self.connected_extension = [self._packaged_entry(), self._unrelated_entry()]
        result = bp.ensure_paired(self.config)
        self.assertEqual(result["outcome"], "paired", result)
        self.assertEqual(result["extension_id"], EXTENSION_ID)
        self.assertEqual(self._uninstall_ids(), [PACKAGED_EXTENSION_ID])
        methods = [m.get("method") for m in self.cdp_messages]
        self.assertLess(
            methods.index("Extensions.uninstall"), methods.index("Extensions.loadUnpacked")
        )
        loads = [m for m in self.cdp_messages if m.get("method") == "Extensions.loadUnpacked"]
        self.assertEqual(loads[0]["params"]["path"], os.path.abspath(self.ext_dir))
        self.assertNotIn(UNRELATED_EXTENSION_ID, self.uninstalled)

    def test_force_refresh_uninstalls_configured_and_duplicates(self) -> None:
        self._install_uninstall_aware_handle()
        self._reuse_managed_browser()
        self.connected_extension = [self._configured_entry(), self._packaged_entry()]
        result = bp.ensure_paired(self.config, force_refresh=True)
        self.assertEqual(result["outcome"], "paired", result)
        self.assertEqual(
            sorted(self._uninstall_ids()), sorted([EXTENSION_ID, PACKAGED_EXTENSION_ID])
        )
        self.assertEqual(result["extension_id"], EXTENSION_ID)

    def test_failed_duplicate_uninstall_fails_honestly(self) -> None:
        original = self._handle

        def handle(method: str, params: dict) -> dict:
            if method == "Extensions.uninstall":
                return {"error": {"code": -32000, "message": "cannot uninstall"}}
            return original(method, params)

        self._handle = handle  # type: ignore[assignment]
        self._reuse_managed_browser()
        self.connected_extension = [self._configured_entry(), self._packaged_entry()]
        result = bp.ensure_paired(self.config)
        self.assertEqual(result["outcome"], "failed", result)
        self.assertEqual(result["reason"], "load_failed")
        # No second copy may be loaded while the competing one survived.
        self.assertEqual(
            [m for m in self.cdp_messages if m.get("method") == "Extensions.loadUnpacked"],
            [],
        )

    def test_prune_stage_is_logged_and_token_safe(self) -> None:
        self._install_uninstall_aware_handle()
        self._reuse_managed_browser()
        self.connected_extension = [self._configured_entry(), self._packaged_entry()]
        result = bp.ensure_paired(self.config)
        self.assertEqual(result["outcome"], "paired", result)
        with open(self.log_path, encoding="utf-8") as handle:
            raw = handle.read()
        self.assertNotIn(FAKE_TOKEN, raw)
        self.assertNotIn("geraldSettings", raw)
        stages = [record for record in self._log_events() if record["event"] == "extensions_pruned"]
        self.assertTrue(stages, self._log_events())
        stage = stages[-1]
        self.assertEqual(stage["kept_id"], EXTENSION_ID)
        self.assertEqual(stage["pruned_count"], 1)
        self.assertEqual(stage["pruned_ids"], [PACKAGED_EXTENSION_ID])
        self.assertTrue(stage["ok"])
        self.assertEqual(stage["uninstalled_count"], 1)
        self.assertEqual(stage["failed_count"], 0)


class BoundedPortScanTests(PairingTestBase):
    def test_foreign_listeners_use_short_ownership_timeout(self) -> None:
        # Port 9333 is a foreign listener with no owner info: the ownership
        # proof must use the short timeout, not the 6s CDP budget.
        self.probe_ports.add(9333)
        self.cdp_handlers.append(9333)
        seen_timeouts: list[float] = []
        original_call = self._fake_cdp

        def cdp_call(ws_url, messages, timeout_s):
            if any(m.get("method") == "Extensions.getExtensions" for m in messages):
                seen_timeouts.append(timeout_s)
                return [{"id": 1, "error": {"code": -32601, "message": "nope"}}]
            return original_call(ws_url, messages, timeout_s)

        bp.set_pairing_seams(
            launcher=self._fake_launch,
            http_getter=self._fake_http,
            cdp_call=cdp_call,
            cdp_session_call=self._fake_cdp_session,
            listener_owner=self._fake_owner,
            port_free=self._fake_port_free,
            process_lister=self._fake_processes,
        )
        result = bp.ensure_paired(self.config)
        self.assertEqual(result["outcome"], "paired", result)
        self.assertTrue(seen_timeouts)
        # The first ownership probe (foreign listener) used the short timeout;
        # the later, proven-Gerald load call may use the full CDP budget.
        self.assertLessEqual(seen_timeouts[0], bp._OWNERSHIP_CDP_TIMEOUT_S)

    def test_post_launch_wait_is_bounded_by_attempt_deadline(self) -> None:
        started = 100.0
        # 30s budget: post-launch window capped at 20s but reserving 6s.
        self.assertAlmostEqual(bp._cdp_wait_deadline(started, started + 30.0), started + 20.0)
        # A tight budget: the post-launch window shrinks with the budget.
        self.assertAlmostEqual(bp._cdp_wait_deadline(started, started + 5.0), started + 5.0)
        # A tiny budget never exceeds the attempt deadline itself.
        self.assertLessEqual(bp._cdp_wait_deadline(started, started + 2.0), started + 2.0)
        self.assertLessEqual(bp._PORT_SCAN_BUDGET_S, 10.0)


class CurrentBrowserModeTests(PairingTestBase):
    """Current-browser mode: no executable discovery, no CDP, no launch."""

    def setUp(self) -> None:
        super().setUp()
        # Default target: the user's own browser (not the managed profile).
        self.config.browser_target = "current"
        self.config.browser_auto_pair_timeout_s = 5.0
        # Never open real windows/guides from the pairing tests: the setup
        # assistant is exercised explicitly in its own tests below.
        self.config.browser_setup_assist = False

    def _assert_no_managed_work(self) -> None:
        self.assertEqual(self.launches, [])
        self.assertEqual(self.cdp_messages, [])
        self.assertEqual(self.session_calls, [])
        self.assertEqual(self.bridge.token_reads, 0)

    def test_no_session_reports_current_browser_not_paired(self) -> None:
        import gerald_tools.browser_pairing as bp_mod

        def forbidden(*_args, **_kwargs):
            raise AssertionError("current mode must not touch executables/CDP")

        originals = (
            bp_mod._locate_browser,
            bp_mod._candidate_executables,
            bp_mod._cdp_probe,
            bp_mod._probe_port_free,
        )
        bp_mod._locate_browser = forbidden  # type: ignore[assignment]
        bp_mod._candidate_executables = forbidden  # type: ignore[assignment]
        bp_mod._cdp_probe = forbidden  # type: ignore[assignment]
        bp_mod._probe_port_free = forbidden  # type: ignore[assignment]
        try:
            result = bp.ensure_paired(self.config, timeout_s=1.0)
        finally:
            (
                bp_mod._locate_browser,
                bp_mod._candidate_executables,
                bp_mod._cdp_probe,
                bp_mod._probe_port_free,
            ) = originals
        self.assertEqual(result["outcome"], "failed", result)
        self.assertEqual(result["reason"], "current_browser_not_paired")
        self.assertFalse(result["auto_paired"])
        self.assertIn("current/default browser", result["hint"])
        self.assertIn("not create a separate browser profile", result["hint"])
        self.assertEqual(result["extension_dir"], os.path.abspath(self.ext_dir))
        self.assertIsInstance(result["elapsed_ms"], int)
        self._assert_no_managed_work()
        self.assertNotIn(FAKE_TOKEN, json.dumps(result))

    def test_new_session_during_wait_reports_paired(self) -> None:
        def connect_soon() -> None:
            time.sleep(0.15)
            self.bridge.connect_now()

        thread = threading.Thread(target=connect_soon)
        thread.start()
        try:
            result = bp.ensure_paired(self.config, timeout_s=5.0)
        finally:
            thread.join(timeout=5)
        self.assertEqual(result["outcome"], "paired", result)
        self.assertTrue(result["auto_paired"])
        self.assertIsInstance(result["elapsed_ms"], int)
        self._assert_no_managed_work()
        self.assertNotIn(FAKE_TOKEN, json.dumps(result))

    def test_force_refresh_does_not_launch_or_manage(self) -> None:
        result = bp.ensure_paired(self.config, force_refresh=True, timeout_s=1.0)
        self.assertEqual(result["outcome"], "failed", result)
        self.assertEqual(result["reason"], "current_browser_not_paired")
        self._assert_no_managed_work()

    def test_current_mode_logs_safe_stages(self) -> None:
        log_path = os.path.join(self.root, "audit", "browser_autopair.jsonl")
        self.config.browser_pair_log_path = log_path
        result = bp.ensure_paired(self.config, timeout_s=1.0)
        self.assertEqual(result["outcome"], "failed")
        self.assertEqual(result["pair_log_path"], os.path.abspath(log_path))
        with open(log_path, encoding="utf-8") as handle:
            raw = handle.read()
        self.assertNotIn(FAKE_TOKEN, raw)
        events = [json.loads(line)["event"] for line in raw.splitlines() if line.strip()]
        for stage in ("attempt_start", "target", "current_browser_wait", "session", "outcome"):
            self.assertIn(stage, events, events)
        self.assertNotIn("launch", events)
        self.assertNotIn("seed", events)
        records = [json.loads(line) for line in raw.splitlines() if line.strip()]
        target = next(r for r in records if r["event"] == "target")
        self.assertEqual(target["target"], "current")
        self.assertFalse(target["managed_profile"])

    def test_failure_cooldown_does_not_mask_later_connection(self) -> None:
        first = bp.ensure_paired(self.config, timeout_s=1.0)
        self.assertEqual(first["reason"], "current_browser_not_paired")
        # No cooldown was recorded in current mode.
        self.assertIsNone(bp._get_failure())
        # The user loads/connects the extension in their own browser.
        self.bridge.connect_now()
        second = bp.ensure_paired(self.config, timeout_s=1.0)
        # The extension is already connected when the call starts, so the
        # existing contract applies: `already_connected`, auto_paired true.
        self.assertEqual(second["outcome"], "already_connected", second)
        self.assertTrue(second["auto_paired"])
        self.assertNotIn("reason", second)
        self._assert_no_managed_work()

    def test_stale_managed_cooldown_does_not_mask_current_connection(self) -> None:
        bp._set_failure("launch_failed")
        self.bridge.connect_now()
        result = bp.ensure_paired(self.config, timeout_s=1.0)
        # No stale cooldown was served: the connected extension short-circuits
        # to already_connected instead of replaying the launch_failed failure.
        self.assertEqual(result["outcome"], "already_connected", result)
        self.assertTrue(result["auto_paired"])
        self.assertNotEqual(result.get("reason"), "launch_failed")
        self._assert_no_managed_work()

    def test_auto_pair_disabled_still_wins_in_current_mode(self) -> None:
        self.config.browser_auto_pair = False
        result = bp.ensure_paired(self.config)
        self.assertEqual(result["outcome"], "disabled")
        self.assertEqual(result["reason"], "auto_pair_disabled")
        self._assert_no_managed_work()


class _SetupRecorder:
    """Stand-in for the setup assistant's openers (no desktop is touched)."""

    def __init__(self, *, opened: bool = True, ok: bool = True) -> None:
        self.urls: list[str] = []
        self.paths: list[str] = []
        self.copied: list[str] = []
        self.opened = opened
        self.ok = ok
        self.calls = 0

    def open_url(self, url: str) -> bool:
        self.urls.append(url)
        return self.opened

    def open_path(self, path: str) -> bool:
        self.paths.append(path)
        return self.opened

    def copy_text(self, text: str) -> bool:
        self.copied.append(text)
        return True


class SetupAssistTests(PairingTestBase):
    """Current-browser mode + one-time setup assistant."""

    def setUp(self) -> None:
        super().setUp()
        self.config.browser_target = "current"
        self.config.browser_auto_pair_timeout_s = 5.0
        self.config.browser_setup_assist = True
        self.state_dir = os.path.join(self.root, "Gerald", "browser_bridge")
        os.makedirs(self.state_dir, exist_ok=True)
        self.token_file = os.path.join(self.state_dir, "token.txt")
        with open(self.token_file, "w", encoding="utf-8") as handle:
            handle.write(FAKE_TOKEN + "\n")
        self.config.browser_token_file = self.token_file
        self.log_path = os.path.join(self.root, "audit", "browser_autopair.jsonl")
        self.config.browser_pair_log_path = self.log_path
        self.guide_path = os.path.join(self.state_dir, "setup.html")
        self.recorder = _SetupRecorder()
        from gerald_tools import browser_setup as bs

        bs.set_setup_seams(
            open_url=self.recorder.open_url,
            open_path=self.recorder.open_path,
            copy_text=self.recorder.copy_text,
        )
        bp.reset_setup_assist_state()

    def tearDown(self) -> None:
        from gerald_tools import browser_setup as bs

        bs.set_setup_seams(open_url=None, open_path=None, copy_text=None)
        bp.reset_setup_assist_state()
        super().tearDown()

    def test_not_paired_includes_setup_metadata_and_opens_helper(self) -> None:
        result = bp.ensure_paired(self.config, timeout_s=1.0)
        self.assertEqual(result["outcome"], "failed")
        self.assertEqual(result["reason"], "current_browser_not_paired")
        self.assertTrue(result["setup_opened"])
        self.assertEqual(result["setup_guide_path"], os.path.abspath(self.guide_path))
        self.assertNotIn("setup_error", result)
        self.assertEqual(result["setup"]["opened"], True)
        # Guide written, token-free, with the extension dir and token file path.
        with open(self.guide_path, encoding="utf-8") as handle:
            guide = handle.read()
        self.assertNotIn(FAKE_TOKEN, guide)
        self.assertIn(os.path.abspath(self.ext_dir), guide)
        self.assertIn(os.path.abspath(self.token_file), guide)
        # Openers: guide URI + extensions page; token file; clipboard = dir only.
        self.assertEqual(
            [u for u in self.recorder.urls if u == "chrome://extensions"],
            ["chrome://extensions"],
        )
        self.assertEqual(self.recorder.paths, [os.path.abspath(self.token_file)])
        self.assertEqual(self.recorder.copied, [os.path.abspath(self.ext_dir)])
        # No managed work and no token anywhere in the result or log.
        self.assertEqual(self.launches, [])
        self.assertNotIn(FAKE_TOKEN, json.dumps(result))
        with open(self.log_path, encoding="utf-8") as handle:
            raw = handle.read()
        self.assertNotIn(FAKE_TOKEN, raw)
        records = [json.loads(line) for line in raw.splitlines() if line.strip()]
        setup = [r for r in records if r["event"] == "setup_assist"]
        self.assertTrue(setup)
        self.assertTrue(setup[-1]["attempted"])
        self.assertTrue(setup[-1]["setup_opened"])
        self.assertEqual(setup[-1]["guide_path"], os.path.abspath(self.guide_path))

    def test_auto_open_is_bounded_by_cooldown(self) -> None:
        first = bp.ensure_paired(self.config, timeout_s=1.0)
        self.assertTrue(first["setup_opened"])
        calls_after_first = len(self.recorder.urls)
        second = bp.ensure_paired(self.config, timeout_s=1.0)
        self.assertEqual(second["reason"], "current_browser_not_paired")
        self.assertFalse(second["setup_opened"])
        self.assertEqual(second["setup"]["skipped"], "cooldown")
        self.assertGreater(second["setup"]["cooldown_remaining_s"], 0.0)
        # No further openers ran: the helper is opened once per cooldown.
        self.assertEqual(len(self.recorder.urls), calls_after_first)
        self.assertEqual(self.recorder.paths, [os.path.abspath(self.token_file)])

    def test_disabled_assist_suppresses_auto_open(self) -> None:
        self.config.browser_setup_assist = False
        result = bp.ensure_paired(self.config, timeout_s=1.0)
        self.assertEqual(result["reason"], "current_browser_not_paired")
        self.assertFalse(result["setup_opened"])
        self.assertEqual(result["setup"]["skipped"], "disabled")
        self.assertEqual(result["setup_error"], "setup_assist_disabled")
        self.assertEqual(self.recorder.urls, [])
        self.assertEqual(self.recorder.paths, [])
        self.assertEqual(self.recorder.copied, [])
        self.assertFalse(os.path.exists(self.guide_path))

    def test_open_failure_keeps_reason_and_reports_setup_error(self) -> None:
        self.config.browser_extension_dir = os.path.join(self.root, "missing_ext")
        result = bp.ensure_paired(self.config, timeout_s=1.0)
        self.assertEqual(result["outcome"], "failed")
        self.assertEqual(result["reason"], "current_browser_not_paired")
        self.assertEqual(result["setup_error"], "extension_not_found")
        self.assertEqual(result["setup"]["error"], "extension_not_found")
        # The folder path was not copied (it does not exist).
        self.assertEqual(self.recorder.copied, [])

    def test_disabled_env_token_in_config(self) -> None:
        from gerald_tools.policy import PolicyConfig as _PC

        for token in ("0", "false", "FALSE", "no", "off"):
            cfg = _PC.from_env({"GERALD_BROWSER_SETUP_ASSIST": token})
            self.assertFalse(cfg.browser_setup_assist, token)
        for token in ("", "1", "true", "yes", "on"):
            cfg = _PC.from_env({"GERALD_BROWSER_SETUP_ASSIST": token})
            self.assertTrue(cfg.browser_setup_assist, token)


class SentinelSeamIsolationTests(PairingTestBase):
    """The tests — not the developer machine — decide if a sentinel exists.

    ``self.config`` resolves a real token file inside the test tempdir, so a
    ``paired_once_path`` that preferred the config over the test seam would
    pick up the token dir of THIS machine (``%LOCALAPPDATA%\\Gerald\\
    browser_bridge\\paired_once.json``) and leak a live pairing into every
    current-browser assertion.
    """

    def setUp(self) -> None:
        super().setUp()
        self.config.browser_target = "current"
        self.config.browser_auto_pair_timeout_s = 5.0
        self.config.browser_setup_assist = True
        self.config.browser_pair_log_path = os.path.join(
            self.root, "audit", "browser_autopair.jsonl"
        )
        # A real-looking token file inside the tempdir: the config therefore
        # resolves a non-empty token path (the leak trigger).
        self.token_file = os.path.join(self.root, "Gerald", "browser_bridge", "token.txt")
        os.makedirs(os.path.dirname(self.token_file), exist_ok=True)
        with open(self.token_file, "w", encoding="utf-8") as handle:
            handle.write(FAKE_TOKEN + "\n")
        self.config.browser_token_file = self.token_file
        # The guide follows the token file, so it stays inside the tempdir.
        self.guide_path = self.config.browser_setup_guide()
        self.recorder = _SetupRecorder()
        from gerald_tools import browser_setup as bs

        bs.set_setup_seams(
            open_url=self.recorder.open_url,
            open_path=self.recorder.open_path,
            copy_text=self.recorder.copy_text,
        )
        bp.reset_setup_assist_state()

    def tearDown(self) -> None:
        from gerald_tools import browser_setup as bs

        bs.set_setup_seams(open_url=None, open_path=None, copy_text=None)
        bp.reset_setup_assist_state()
        super().tearDown()

    def _populate_sentinel(self) -> None:
        now = time.time()
        with open(self.sentinel_path, "w", encoding="utf-8") as handle:
            json.dump({"first_hello_at": now - 3600.0, "last_hello_at": now}, handle)

    def test_absent_sentinel_returns_current_browser_not_paired(self) -> None:
        # The config resolves a real token path, yet the seam keeps this
        # machine's own sentinel out of the decision.
        self.assertTrue(self.config.browser_token_path())
        self.assertFalse(os.path.exists(self.sentinel_path))
        self.assertEqual(bp.paired_once_path(self.config), self.sentinel_path)
        self.assertFalse(bp.has_ever_paired(self.config))
        result = bp.ensure_paired(self.config, timeout_s=1.0)
        self.assertEqual(result["outcome"], "failed", result)
        self.assertEqual(result["reason"], "current_browser_not_paired", result)
        self.assertEqual(self.launches, [])
        self.assertEqual(self.cdp_messages, [])
        self.assertNotIn(FAKE_TOKEN, json.dumps(result))

    def test_populated_sentinel_is_honored_as_reconnecting(self) -> None:
        self._populate_sentinel()
        self.assertEqual(bp.paired_once_path(self.config), self.sentinel_path)
        self.assertTrue(bp.has_ever_paired(self.config))
        result = bp.ensure_paired(self.config, timeout_s=1.0)
        self.assertEqual(result["outcome"], "failed", result)
        self.assertEqual(result["reason"], "browser_reconnecting", result)
        self.assertIs(result["setup_opened"], False)
        # A previously-paired install is never sent back through setup.
        self.assertFalse(os.path.exists(self.guide_path))
        self.assertEqual(self.recorder.urls, [])
        self.assertEqual(self.recorder.paths, [])
        self.assertEqual(self.recorder.copied, [])
        self.assertEqual(self.launches, [])
        self.assertEqual(self.cdp_messages, [])
        self.assertNotIn(FAKE_TOKEN, json.dumps(result))


class BrowserSearchDefaultTests(unittest.TestCase):
    def test_default_search_url_is_browser_default_sentinel(self) -> None:
        from gerald_tools import policy

        self.assertEqual(policy.DEFAULT_BROWSER_SEARCH_URL, "browser-default")
        config = PolicyConfig.from_env({})
        self.assertEqual(config.browser_search_url, "browser-default")
        for alias in ("browser-default", "default", "chrome-default", "browser_default"):
            self.assertTrue(policy.is_default_browser_search_url(alias), alias)
        self.assertFalse(policy.is_default_browser_search_url("https://duckduckgo.com/?q={q}"))


class ConfigTests(unittest.TestCase):
    def test_browser_target_default_and_env(self) -> None:
        config = PolicyConfig.from_env({})
        self.assertEqual(config.browser_target, "current")
        self.assertEqual(config.effective_browser_target(), "current")
        self.assertTrue(config.uses_current_browser())
        managed = PolicyConfig.from_env({"GERALD_BROWSER_TARGET": "managed"})
        self.assertEqual(managed.browser_target, "managed")
        self.assertFalse(managed.uses_current_browser())
        upper = PolicyConfig.from_env({"GERALD_BROWSER_TARGET": " Managed "})
        self.assertEqual(upper.browser_target, "managed")
        unknown = PolicyConfig.from_env({"GERALD_BROWSER_TARGET": "nonsense"})
        self.assertEqual(unknown.browser_target, "current")

    def test_env_parsing_defaults(self) -> None:
        config = PolicyConfig.from_env({"LOCALAPPDATA": r"C:\Users\z\AppData\Local"})
        self.assertTrue(config.browser_auto_pair)
        self.assertEqual(
            config.browser_profile_dir,
            os.path.join(r"C:\Users\z\AppData\Local", "Gerald", "browser-profile"),
        )
        self.assertEqual(config.browser_cdp_port, 9222)
        self.assertEqual(config.browser_auto_pair_timeout_s, 30.0)

    def test_env_parsing_overrides_and_clamps(self) -> None:
        env = {
            "GERALD_BROWSER_AUTO_PAIR": "0",
            "GERALD_BROWSER_PROFILE_DIR": r"D:\gerald\profile",
            "GERALD_BROWSER_CDP_PORT": "9400",
            "GERALD_BROWSER_EXTENSION_DIR": r"D:\gerald\ext",
            "GERALD_BROWSER_EXECUTABLE": r"D:\browsers\chrome.exe",
            "GERALD_BROWSER_AUTO_PAIR_TIMEOUT_S": "99",
        }
        config = PolicyConfig.from_env(env)
        self.assertFalse(config.browser_auto_pair)
        self.assertEqual(config.browser_profile_dir, r"D:\gerald\profile")
        self.assertEqual(config.browser_cdp_port, 9400)
        self.assertEqual(config.browser_extension_dir, r"D:\gerald\ext")
        self.assertEqual(config.browser_executable, r"D:\browsers\chrome.exe")
        self.assertEqual(config.browser_auto_pair_timeout_s, 30.0)

    def test_timeout_and_port_invalid_values_fall_back(self) -> None:
        config = PolicyConfig.from_env({"GERALD_BROWSER_AUTO_PAIR_TIMEOUT_S": "abc",
                                        "GERALD_BROWSER_CDP_PORT": "not-a-port"})
        self.assertEqual(config.browser_auto_pair_timeout_s, 30.0)
        self.assertEqual(config.browser_cdp_port, 9222)

    def test_cdp_ports_span_is_bounded(self) -> None:
        config = PolicyConfig.from_env({"GERALD_BROWSER_CDP_PORT": "65530"})
        ports = config.browser_cdp_ports(span=16)
        self.assertEqual(ports[0], 65530)
        self.assertTrue(all(p <= 65535 for p in ports))

    def test_auto_pair_env_tokens(self) -> None:
        for token in ("0", "false", "FALSE", "no", "off"):
            config = PolicyConfig.from_env({"GERALD_BROWSER_AUTO_PAIR": token})
            self.assertFalse(config.browser_auto_pair, token)
        for token in ("", "1", "true", "yes", "on"):
            config = PolicyConfig.from_env({"GERALD_BROWSER_AUTO_PAIR": token})
            self.assertTrue(config.browser_auto_pair, token)


if __name__ == "__main__":
    unittest.main()
