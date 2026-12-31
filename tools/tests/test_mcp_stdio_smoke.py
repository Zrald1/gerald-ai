"""Raw MCP stdio smoke test (skipped unless smoke flag / env enabled).

Exercises the real transport:

    initialize -> notifications/initialized -> tools/list -> tools/call

against a scratch allowed root set via ``GERALD_ALLOWED_ROOTS``.

Run explicitly with::

    python tools/tests/test_mcp_stdio_smoke.py
    GERALD_RUN_MCP_SMOKE=1 python -m unittest discover -s tools/tests
"""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import queue
import unittest

_TOOLS_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
_SERVER = os.path.join(_TOOLS_DIR, "gerald_mcp_server.py")
if _TOOLS_DIR not in sys.path:
    sys.path.insert(0, _TOOLS_DIR)


def _read_line(proc: subprocess.Popen, timeout: float = 90.0) -> str:
    box: "queue.Queue[str]" = queue.Queue()

    def _reader() -> None:
        box.put(proc.stdout.readline())  # type: ignore[union-attr]

    threading.Thread(target=_reader, daemon=True).start()
    return box.get(timeout=timeout)


@unittest.skipUnless(
    os.environ.get("GERALD_RUN_MCP_SMOKE", "").strip().lower() in {"1", "true", "yes"},
    "set GERALD_RUN_MCP_SMOKE=1 to run the stdio smoke test",
)
class McpStdioSmokeTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.root = tempfile.mkdtemp(prefix="gerald_stdio_smoke_")
        env = os.environ.copy()
        env["GERALD_ALLOWED_ROOTS"] = cls.root
        env["GERALD_AUDIT_DISABLE"] = "1"
        cls.proc = subprocess.Popen(
            [sys.executable, _SERVER],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=env,
            text=True,
            encoding="utf-8",
            bufsize=1,
        )

    @classmethod
    def tearDownClass(cls) -> None:
        try:
            cls.proc.stdin.close()  # type: ignore[union-attr]
            cls.proc.wait(timeout=10)
        except Exception:
            cls.proc.kill()
        shutil.rmtree(cls.root, ignore_errors=True)

    def _send(self, payload: dict) -> None:
        self.proc.stdin.write(json.dumps(payload) + "\n")  # type: ignore[union-attr]
        self.proc.stdin.flush()  # type: ignore[union-attr]

    def _call(self, msg_id: int, method: str, params: dict | None = None) -> dict:
        self._send({"jsonrpc": "2.0", "id": msg_id, "method": method, "params": params or {}})
        line = _read_line(self.proc)
        self.assertTrue(line.strip(), "server closed stdout unexpectedly")
        return json.loads(line)

    def test_01_full_handshake_and_file_roundtrip(self) -> None:
        init = self._call(
            1,
            "initialize",
            {
                "protocolVersion": "2025-06-18",
                "capabilities": {},
                "clientInfo": {"name": "gerald-smoke", "version": "1.0"},
            },
        )
        self.assertEqual(init["result"]["serverInfo"]["name"], "gerald-tools")

        self._send({"jsonrpc": "2.0", "method": "notifications/initialized"})

        listed = self._call(2, "tools/list")
        names = {tool["name"] for tool in listed["result"]["tools"]}
        from gerald_tools import CANONICAL_TOOLS

        self.assertEqual(names, set(CANONICAL_TOOLS))

        target = os.path.join(self.root, "smoke.txt")
        written = self._call(
            3,
            "tools/call",
            {"name": "fs_write_file", "arguments": {"path": target, "content": "hello smoke"}},
        )
        payload = json.loads(written["result"]["content"][0]["text"])
        self.assertTrue(payload["ok"], payload)
        with open(target, encoding="utf-8") as handle:
            self.assertEqual(handle.read(), "hello smoke")

        read = self._call(4, "tools/call", {"name": "fs_read_file", "arguments": {"path": target}})
        payload = json.loads(read["result"]["content"][0]["text"])
        self.assertEqual(payload["text"], "hello smoke")

        denied = self._call(
            5,
            "tools/call",
            {"name": "fs_write_file", "arguments": {"path": r"C:\Windows\evil.txt", "content": "x"}},
        )
        payload = json.loads(denied["result"]["content"][0]["text"])
        self.assertFalse(payload["ok"])
        self.assertIn(payload["error"]["code"], {"path_not_allowed", "path_protected"})


if __name__ == "__main__":
    os.environ["GERALD_RUN_MCP_SMOKE"] = "1"
    unittest.main(verbosity=2)
