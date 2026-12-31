"""Unit tests for the loopback browser bridge (``gerald_tools.browser_bridge``).

The bridge starts a real ``websockets`` server on 127.0.0.1 with an ephemeral
port; the "extension" is a real WebSocket client in the test.  No browser is
involved.  Tests that need the ``websockets`` package skip when it is absent.
"""

from __future__ import annotations

import asyncio
import json
import os
import shutil
import sys
import tempfile
import unittest

_TOOLS_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
if _TOOLS_DIR not in sys.path:
    sys.path.insert(0, _TOOLS_DIR)

from gerald_tools import browser_bridge as bb  # noqa: E402
from gerald_tools.policy import (  # noqa: E402
    DEFAULT_BROWSER_PORT,
    PolicyConfig,
    default_browser_token_file,
)

try:  # the bridge itself requires websockets
    import websockets  # type: ignore  # noqa: F401

    HAVE_WEBSOCKETS = True
except Exception:  # pragma: no cover - environment dependent
    HAVE_WEBSOCKETS = False

TEST_TOKEN = "test-token-0123456789abcdef0123456789abcdef"


def _client_connect():
    """Return ``(connect_coro_factory, extra_kwargs)`` for the installed version."""
    try:
        from websockets.asyncio.client import connect  # type: ignore

        return connect, {"proxy": None}
    except Exception:  # pragma: no cover - websockets 12 legacy client
        from websockets import connect  # type: ignore

        return connect, {}


@unittest.skipUnless(HAVE_WEBSOCKETS, "websockets is not installed")
class BridgeTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self) -> None:
        self.tmp = tempfile.mkdtemp(prefix="gerald_bridge_")
        self.token_file = os.path.join(self.tmp, "token.txt")
        # An injected token keeps the pairing handshake deterministic; file
        # based pairing is covered separately in TokenFileTests.
        self.bridge = bb.BrowserBridge(
            token=TEST_TOKEN, port=0, hello_timeout_s=0.6, max_inflight=4
        )
        self.bridge.start(timeout_s=10.0)
        self.url = f"ws://127.0.0.1:{self.bridge.port}"
        self._sockets: list = []

    async def asyncTearDown(self) -> None:
        for ws in self._sockets:
            try:
                await ws.close()
            except Exception:
                pass
        self.bridge.stop(timeout_s=5.0)
        shutil.rmtree(self.tmp, ignore_errors=True)

    # ------------------------------------------------------------- helpers
    async def _hello(self, token: str = TEST_TOKEN, **extra):
        connect, kwargs = _client_connect()
        ws = await connect(self.url, **kwargs)
        self._sockets.append(ws)
        frame = {
            "type": "hello",
            "token": token,
            "extensionVersion": "0.1.0",
            "browser": "chrome/131",
            "capabilities": ["tabs", "scripting", "debugger"],
        }
        frame.update(extra)
        await ws.send(json.dumps(frame))
        return ws

    async def _connected(self):
        ws = await self._hello()
        reply = json.loads(await asyncio.wait_for(ws.recv(), timeout=5))
        self.assertEqual(reply["type"], "hello_ok")
        self.assertEqual(reply["bridgeVersion"], bb.BRIDGE_VERSION)
        return ws, reply

    # ---------------------------------------------------------- binding/auth
    def test_binds_loopback_only(self) -> None:
        self.assertEqual(self.bridge.host, "127.0.0.1")
        self.assertEqual(bb.BROWSER_HOST, "127.0.0.1")
        self.assertEqual(DEFAULT_BROWSER_PORT, 43839)
        self.assertGreater(self.bridge.port, 0)
        status = self.bridge.status()
        self.assertEqual(status["host"], "127.0.0.1")
        self.assertTrue(status["running"])

    def test_refuses_non_loopback_bind(self) -> None:
        with self.assertRaises(bb.BrowserBridgeError) as cm:
            bb.BrowserBridge(token=TEST_TOKEN, host="0.0.0.0", port=0)
        self.assertEqual(cm.exception.code, "browser_bind_rejected")

    async def test_bad_token_rejected(self) -> None:
        ws = await self._hello(token="wrong-token")
        reply = json.loads(await asyncio.wait_for(ws.recv(), timeout=5))
        self.assertEqual(reply["type"], "hello_error")
        self.assertEqual(reply["code"], "bad_token")
        # The connection is closed and no session was accepted.
        with self.assertRaises(Exception):
            await asyncio.wait_for(ws.recv(), timeout=5)
        self.assertFalse(self.bridge.connected)
        self.assertEqual(self.bridge.status()["rejected_connections"], 1)

    async def test_missing_hello_frame_rejected(self) -> None:
        connect, kwargs = _client_connect()
        ws = await connect(self.url, **kwargs)
        self._sockets.append(ws)
        await ws.send(json.dumps({"method": "list_tabs", "params": {}}))
        with self.assertRaises(Exception):
            await asyncio.wait_for(ws.recv(), timeout=5)
        self.assertFalse(self.bridge.connected)

    async def test_hello_timeout_rejected(self) -> None:
        connect, kwargs = _client_connect()
        ws = await connect(self.url, **kwargs)
        self._sockets.append(ws)
        # Say nothing: the bridge must give up within hello_timeout_s.
        with self.assertRaises(Exception):
            await asyncio.wait_for(ws.recv(), timeout=5)
        self.assertFalse(self.bridge.connected)

    async def test_hello_does_not_echo_token(self) -> None:
        ws, reply = await self._connected()
        self.assertNotIn(TEST_TOKEN, json.dumps(reply))
        status_json = json.dumps(self.bridge.status())
        self.assertNotIn(TEST_TOKEN, status_json)
        self.assertIn("token_file", self.bridge.status())

    # ------------------------------------------------------------- requests
    async def test_request_correlation(self) -> None:
        ws, reply = await self._connected()
        session_id = reply["sessionId"]

        async def extension() -> None:
            raw = await asyncio.wait_for(ws.recv(), timeout=5)
            command = json.loads(raw)
            self.assertEqual(command["method"], "list_tabs")
            self.assertEqual(command["tool"], "browser_list_tabs")
            self.assertEqual(command["id"], f"{session_id}-1")
            self.assertGreater(command["deadlineMs"], 0)
            await ws.send(
                json.dumps({"id": command["id"], "ok": True, "result": {"tabs": [{"id": 1}]}})
            )

        task = asyncio.create_task(extension())
        envelope = await asyncio.to_thread(
            self.bridge.request_sync, "list_tabs", {}, timeout_s=5.0
        )
        await task
        self.assertTrue(envelope["ok"], envelope)
        self.assertEqual(envelope["result"]["tabs"], [{"id": 1}])

    async def test_unknown_reply_id_ignored(self) -> None:
        ws, _ = await self._connected()
        await ws.send(json.dumps({"id": "not-a-real-id", "ok": True, "result": {}}))

        async def extension() -> None:
            command = json.loads(await asyncio.wait_for(ws.recv(), timeout=5))
            await ws.send(
                json.dumps({"id": command["id"], "ok": True, "result": {"tabs": []}})
            )

        task = asyncio.create_task(extension())
        envelope = await asyncio.to_thread(
            self.bridge.request_sync, "list_tabs", {}, timeout_s=5.0
        )
        await task
        self.assertTrue(envelope["ok"], envelope)

    async def test_extension_error_reply_preserves_sent(self) -> None:
        ws, _ = await self._connected()

        async def extension() -> None:
            command = json.loads(await asyncio.wait_for(ws.recv(), timeout=5))
            await ws.send(
                json.dumps(
                    {
                        "id": command["id"],
                        "ok": False,
                        "error": {"code": "covered", "message": "the target is covered"},
                    }
                )
            )

        task = asyncio.create_task(extension())
        envelope = await asyncio.to_thread(
            self.bridge.request_sync, "click", {"selector": "#a"}, timeout_s=5.0
        )
        await task
        self.assertFalse(envelope["ok"])
        self.assertEqual(envelope["error"]["code"], "covered")
        self.assertEqual(envelope["error"]["sent"], True)
        self.assertTrue(envelope["error"]["may_have_run"])

    # -------------------------------------------------- sent / failure states
    async def test_timeout_reports_unknown_sent_for_mutation(self) -> None:
        ws, _ = await self._connected()

        async def extension() -> None:
            # Read the command and deliberately never answer.
            await asyncio.wait_for(ws.recv(), timeout=5)

        task = asyncio.create_task(extension())
        envelope = await asyncio.to_thread(
            self.bridge.request_sync, "click", {"selector": "#a"}, timeout_s=0.3
        )
        await task
        self.assertFalse(envelope["ok"])
        self.assertEqual(envelope["error"]["code"], "browser_timeout")
        self.assertEqual(envelope["error"]["sent"], "unknown")
        self.assertTrue(envelope["error"]["may_have_run"])

    async def test_timeout_read_only_is_not_may_have_run(self) -> None:
        ws, _ = await self._connected()

        async def extension() -> None:
            await asyncio.wait_for(ws.recv(), timeout=5)

        task = asyncio.create_task(extension())
        envelope = await asyncio.to_thread(
            self.bridge.request_sync, "list_tabs", {}, timeout_s=0.3
        )
        await task
        self.assertEqual(envelope["error"]["code"], "browser_timeout")
        self.assertEqual(envelope["error"]["sent"], "unknown")
        self.assertFalse(envelope["error"]["may_have_run"])

    async def test_disconnect_after_dispatch_is_unknown(self) -> None:
        ws, _ = await self._connected()

        async def extension() -> None:
            await asyncio.wait_for(ws.recv(), timeout=5)
            await ws.close()

        task = asyncio.create_task(extension())
        envelope = await asyncio.to_thread(
            self.bridge.request_sync, "navigate", {"url": "https://example.com"}, timeout_s=5.0
        )
        await task
        self.assertFalse(envelope["ok"])
        self.assertIn(envelope["error"]["code"], {"browser_disconnected", "browser_timeout"})
        self.assertEqual(envelope["error"]["sent"], "unknown")
        self.assertTrue(envelope["error"]["may_have_run"])
        self.assertFalse(self.bridge.connected)

    # ----------------------------------------------------- bridge-down state
    def test_request_without_extension(self) -> None:
        envelope = self.bridge.request_sync("list_tabs", {}, timeout_s=1.0)
        self.assertFalse(envelope["ok"])
        self.assertEqual(envelope["error"]["code"], "browser_not_connected")
        self.assertEqual(envelope["error"]["sent"], False)
        self.assertFalse(envelope["error"]["may_have_run"])

    def test_request_when_bridge_not_started(self) -> None:
        bridge = bb.BrowserBridge(token=TEST_TOKEN, port=0)
        envelope = bridge.request_sync("list_tabs", {}, timeout_s=1.0)
        self.assertFalse(envelope["ok"])
        self.assertEqual(envelope["error"]["code"], "browser_not_connected")
        self.assertEqual(envelope["error"]["sent"], False)

    def test_unknown_method_refused(self) -> None:
        envelope = self.bridge.request_sync("drop_database", {}, timeout_s=1.0)
        self.assertEqual(envelope["error"]["code"], "invalid_argument")
        self.assertEqual(envelope["error"]["sent"], False)

    # ----------------------------------------------------- sessions/inflight
    async def test_new_session_replaces_old(self) -> None:
        first_ws, first_reply = await self._connected()
        second_ws, second_reply = await self._connected()
        self.assertNotEqual(first_reply["sessionId"], second_reply["sessionId"])
        self.assertEqual(
            self.bridge.status()["session"]["session_id"], second_reply["sessionId"]
        )
        # The old socket was closed by the bridge.
        with self.assertRaises(Exception):
            await asyncio.wait_for(first_ws.recv(), timeout=5)

    async def test_pending_call_of_replaced_session_fails_honestly(self) -> None:
        ws, _ = await self._connected()

        async def extension() -> None:
            await asyncio.wait_for(ws.recv(), timeout=5)
            await self._connected()  # a new extension replaces the first

        task = asyncio.create_task(extension())
        envelope = await asyncio.to_thread(
            self.bridge.request_sync, "click", {"selector": "#a"}, timeout_s=5.0
        )
        await task
        self.assertFalse(envelope["ok"])
        self.assertEqual(envelope["error"]["code"], "browser_disconnected")
        self.assertEqual(envelope["error"]["sent"], "unknown")
        self.assertTrue(envelope["error"]["may_have_run"])

    async def test_inflight_commands_are_bounded(self) -> None:
        ws, _ = await self._connected()
        received: list[dict] = []

        async def extension() -> None:
            for _ in range(2):
                received.append(json.loads(await asyncio.wait_for(ws.recv(), timeout=5)))

        first = asyncio.create_task(
            asyncio.to_thread(self.bridge.request_sync, "click", {"selector": "#a"}, timeout_s=5.0)
        )
        ext = asyncio.create_task(extension())
        await asyncio.sleep(0.2)
        # Occupy every remaining slot with a second in-flight command.
        second = asyncio.create_task(
            asyncio.to_thread(self.bridge.request_sync, "click", {"selector": "#b"}, timeout_s=5.0)
        )
        await asyncio.sleep(0.2)
        self.assertGreaterEqual(len(received), 1)
        # max_inflight=4 -> a burst beyond it must report browser_busy, not queue.
        burst = [
            asyncio.create_task(
                asyncio.to_thread(
                    self.bridge.request_sync, "click", {"selector": f"#{i}"}, timeout_s=5.0
                )
            )
            for i in range(8)
        ]
        results = await asyncio.gather(*burst)
        codes = {r.get("error", {}).get("code") for r in results if not r.get("ok")}
        self.assertIn("browser_busy", codes)

        # Let the first two finish so tearDown is clean.
        for command in received:
            await ws.send(json.dumps({"id": command["id"], "ok": True, "result": {}}))
        await ext
        await asyncio.gather(first, second)
        self.assertEqual(self.bridge.status()["inflight"], 0)

    # ------------------------------------------------------------ lifecycle
    async def test_shutdown_resolves_pending_honestly(self) -> None:
        ws, _ = await self._connected()

        async def extension() -> None:
            await asyncio.wait_for(ws.recv(), timeout=5)

        ext = asyncio.create_task(extension())
        pending = asyncio.create_task(
            asyncio.to_thread(
                self.bridge.request_sync, "click", {"selector": "#a"}, timeout_s=5.0
            )
        )
        await asyncio.sleep(0.3)
        await asyncio.to_thread(self.bridge.stop, 5.0)
        envelope = await pending
        await ext
        self.assertFalse(envelope["ok"])
        self.assertIn(envelope["error"]["code"], {"browser_disconnected", "browser_cancelled"})
        self.assertEqual(envelope["error"]["sent"], "unknown")
        self.assertTrue(envelope["error"]["may_have_run"])
        self.assertFalse(self.bridge.is_running)

    async def test_shutdown_never_reveals_token(self) -> None:
        await self._connected()
        await asyncio.to_thread(self.bridge.stop, 5.0)
        self.assertNotIn(TEST_TOKEN, json.dumps(self.bridge.status()))

    def test_stop_is_idempotent(self) -> None:
        self.bridge.stop(timeout_s=5.0)
        self.bridge.stop(timeout_s=5.0)
        self.assertFalse(self.bridge.is_running)


class TokenFileTests(unittest.TestCase):
    def setUp(self) -> None:
        self.root = tempfile.mkdtemp(prefix="gerald_token_")
        self.token_file = os.path.join(self.root, "deep", "token.txt")

    def tearDown(self) -> None:
        shutil.rmtree(self.root, ignore_errors=True)

    def test_token_file_created_lazily_and_reused(self) -> None:
        self.assertFalse(os.path.exists(self.token_file))
        token = bb.PairingToken(self.token_file)
        value = token.value()
        self.assertTrue(os.path.isfile(self.token_file))
        self.assertGreaterEqual(len(value), 32)
        # A second instance reads the same value back (stable pairing).
        self.assertEqual(bb.PairingToken(self.token_file).value(), value)
        self.assertEqual(token.path, os.path.abspath(self.token_file))

    def test_token_matching_is_strict_and_does_not_leak(self) -> None:
        token = bb.PairingToken(self.token_file)
        value = token.value()
        self.assertTrue(token.matches(value))
        self.assertFalse(token.matches(""))
        self.assertFalse(token.matches(None))
        self.assertFalse(token.matches(123))
        self.assertFalse(token.matches(value + "x"))
        self.assertFalse(token.matches(value[:-1]))
        self.assertNotIn(value, repr(token))

    def test_missing_token_file_reports_error_without_creating(self) -> None:
        token = bb.PairingToken(self.token_file, create=False)
        with self.assertRaises(bb.BrowserBridgeError) as cm:
            token.value()
        self.assertEqual(cm.exception.code, "browser_token_missing")
        self.assertFalse(token.matches("anything"))
        self.assertFalse(os.path.exists(self.token_file))

    @unittest.skipUnless(HAVE_WEBSOCKETS, "websockets is not installed")
    def test_bridge_start_creates_token_file_once(self) -> None:
        bridge = bb.BrowserBridge(token_file=self.token_file, port=0)
        bridge.start(timeout_s=10.0)
        try:
            self.assertTrue(os.path.isfile(self.token_file))
            stored = open(self.token_file, encoding="utf-8").read().strip()
            self.assertTrue(bridge._token.matches(stored))
            # The token never appears in the exposed status.
            self.assertNotIn(stored, json.dumps(bridge.status()))
        finally:
            bridge.stop(timeout_s=5.0)

    def test_default_token_file_is_outside_allowed_roots(self) -> None:
        env = {"LOCALAPPDATA": r"C:\Users\Zrald\AppData\Local"}
        path = default_browser_token_file(env)
        self.assertIn("browser_bridge", path)
        self.assertNotIn(os.sep + "Documents", path)

    def test_token_file_is_not_reachable_through_policy(self) -> None:
        work = os.path.join(self.root, "work")
        os.makedirs(work, exist_ok=True)
        config = PolicyConfig(
            allowed_roots=(work,),
            audit_enabled=False,
            browser_token_file=self.token_file,
            context_dir=os.path.join(work, "ctx"),
        )
        with self.assertRaises(Exception):
            config.resolve_path(self.token_file)
        self.assertEqual(config.browser_token_path(), os.path.abspath(self.token_file))


class ProvisioningTokenTests(unittest.TestCase):
    """The narrow in-package token accessor used by auto-pair provisioning.

    Needs no WebSocket server: the accessor reads the token only.
    """

    def setUp(self) -> None:
        self.root = tempfile.mkdtemp(prefix="gerald_provision_")
        self.token_file = os.path.join(self.root, "token.txt")

    def tearDown(self) -> None:
        shutil.rmtree(self.root, ignore_errors=True)

    def test_provisioning_token_returns_persisted_token(self) -> None:
        bridge = bb.BrowserBridge(token_file=self.token_file, port=0)
        try:
            token = bridge._provisioning_token()  # noqa: SLF001 - documented seam
            self.assertIsInstance(token, str)
            self.assertGreaterEqual(len(token), 32)
            # It is the same token the file holds and the bridge matches against.
            stored = open(self.token_file, encoding="utf-8").read().strip()
            self.assertEqual(token, stored)
            self.assertTrue(bridge._token.matches(token))  # noqa: SLF001
        finally:
            bridge.stop(timeout_s=5.0)

    def test_provisioning_token_matches_injected_token(self) -> None:
        bridge = bb.BrowserBridge(token=TEST_TOKEN, port=0)
        self.assertEqual(bridge._provisioning_token(), TEST_TOKEN)  # noqa: SLF001

    def test_provisioning_token_never_enters_status_repr_or_error(self) -> None:
        bridge = bb.BrowserBridge(token=TEST_TOKEN, port=0)
        token = bridge._provisioning_token()  # noqa: SLF001
        self.assertNotIn(token, json.dumps(bridge.status()))
        self.assertNotIn(token, repr(bridge))
        self.assertNotIn(token, repr(bridge._token))  # noqa: SLF001
        self.assertNotIn("provisioning", json.dumps(bridge.status()).lower())

    def test_provisioning_token_refuses_missing_token_file(self) -> None:
        bridge = bb.BrowserBridge(token_file=self.token_file, port=0)
        # Remove the file another bridge would have created, then forbid creation.
        bridge._token = bb.PairingToken(self.token_file, create=False)  # noqa: SLF001
        with self.assertRaises(bb.BrowserBridgeError) as cm:
            bridge._provisioning_token()  # noqa: SLF001
        self.assertEqual(cm.exception.code, "browser_token_missing")
        self.assertNotIn(TEST_TOKEN, str(cm.exception))
        self.assertFalse(os.path.exists(self.token_file))

    def test_provisioning_token_refuses_empty_token(self) -> None:
        bridge = bb.BrowserBridge(token="", port=0)
        with self.assertRaises(bb.BrowserBridgeError) as cm:
            bridge._provisioning_token()  # noqa: SLF001
        self.assertEqual(cm.exception.code, "browser_token_missing")


class SessionGenerationTests(unittest.TestCase):
    """`session_generation` and `wait_for_session` without any socket.

    A stub session is poked into the bridge's state under its own lock so the
    happy timeout path needs no real WebSocket server.
    """

    class _FakeWs:
        async def close(self, *_args, **_kwargs):
            return None

    def setUp(self) -> None:
        self.bridge = bb.BrowserBridge(token=TEST_TOKEN, port=0)

    def tearDown(self) -> None:
        self.bridge.stop(timeout_s=1.0)

    def _install_session(self) -> int:
        session = bb.ExtensionSession(session_id="s-fake", ws=self._FakeWs())
        with self.bridge._state_lock:  # noqa: SLF001
            self.bridge._generation += 1  # noqa: SLF001
            self.bridge._session = session  # noqa: SLF001
            self.bridge._session_changed.notify_all()  # noqa: SLF001
            return self.bridge._generation  # noqa: SLF001

    def _drop_session(self) -> None:
        with self.bridge._state_lock:  # noqa: SLF001
            self.bridge._session = None  # noqa: SLF001
            self.bridge._session_changed.notify_all()  # noqa: SLF001

    def test_generation_starts_at_zero(self) -> None:
        self.assertEqual(self.bridge.session_generation(), 0)
        self.assertEqual(self.bridge.status()["session_generation"], 0)
        self.assertTrue(self.bridge.status()["running"] is False)

    def test_generation_advances_when_a_session_is_installed(self) -> None:
        generation = self._install_session()
        self.assertEqual(generation, 1)
        self.assertEqual(self.bridge.session_generation(), 1)
        self.assertEqual(self.bridge.status()["session_generation"], 1)

    def test_wait_for_session_succeeds_after_install(self) -> None:
        import threading

        timer = threading.Timer(0.15, self._install_session)
        timer.start()
        try:
            ok = self.bridge.wait_for_session(after_generation=0, timeout_s=5.0)
        finally:
            timer.cancel()
        self.assertTrue(ok)
        self.assertGreaterEqual(self.bridge.session_generation(), 1)

    def test_wait_for_session_times_out_without_a_session(self) -> None:
        started = __import__("time").monotonic()
        ok = self.bridge.wait_for_session(after_generation=0, timeout_s=0.3)
        elapsed = __import__("time").monotonic() - started
        self.assertFalse(ok)
        self.assertLess(elapsed, 3.0)

    def test_wait_for_session_requires_a_newer_generation(self) -> None:
        generation = self._install_session()
        # The existing session is not newer than the recorded generation.
        self.assertFalse(self.bridge.wait_for_session(after_generation=generation, timeout_s=0.25))
        # A newer generation satisfies the wait.
        import threading

        timer = threading.Timer(0.1, self._install_session)
        timer.start()
        try:
            self.assertTrue(
                self.bridge.wait_for_session(after_generation=generation, timeout_s=5.0)
            )
        finally:
            timer.cancel()

    def test_wait_for_session_false_after_drop(self) -> None:
        self._install_session()
        self._drop_session()
        self.assertFalse(self.bridge.wait_for_session(after_generation=0, timeout_s=0.2))
        self.assertFalse(self.bridge.connected)


@unittest.skipUnless(HAVE_WEBSOCKETS, "websockets is not installed")
class RegistryTests(unittest.TestCase):
    def setUp(self) -> None:
        self.root = tempfile.mkdtemp(prefix="gerald_bridge_reg_")
        self.token_file = os.path.join(self.root, "token.txt")
        self.config = PolicyConfig(
            allowed_roots=(self.root,),
            audit_enabled=False,
            browser_port=0,
            browser_token_file=self.token_file,
            context_dir=os.path.join(self.root, "ctx"),
        )

    def tearDown(self) -> None:
        bb.stop_all_bridges()
        shutil.rmtree(self.root, ignore_errors=True)

    def test_disabled_bridge_refused(self) -> None:
        config = PolicyConfig(
            allowed_roots=(self.root,),
            audit_enabled=False,
            browser_enabled=False,
            browser_token_file=self.token_file,
        )
        with self.assertRaises(bb.BrowserBridgeError) as cm:
            bb.get_bridge(config)
        self.assertEqual(cm.exception.code, "browser_disabled")

    def test_lookup_before_start_is_none(self) -> None:
        self.assertIsNone(bb.lookup_bridge(self.config))


if __name__ == "__main__":
    unittest.main()
