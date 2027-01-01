"""Unit tests for ``gerald_tools.devin_bridge`` (registry + CLI delivery).

All subprocess use is mocked: no real ``devin`` run is ever started, and the
session registry is a throwaway SQLite fixture plus a temp ``session_locks``
folder wired through the documented environment overrides.

Run with::

    python -m unittest discover -s tools/tests
"""

from __future__ import annotations

import os
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import unittest

_TOOLS_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
if _TOOLS_DIR not in sys.path:
    sys.path.insert(0, _TOOLS_DIR)

from gerald_tools import devin_bridge as bridge  # noqa: E402
from gerald_tools.policy import PolicyConfig, PolicyError  # noqa: E402

_SESSIONS_DDL = """
CREATE TABLE sessions (
    id TEXT PRIMARY KEY,
    working_directory TEXT,
    backend_type TEXT,
    model TEXT,
    agent_mode TEXT,
    created_at INTEGER,
    last_activity_at INTEGER,
    title TEXT,
    hidden INTEGER
)
"""


class _FakeCompleted:
    def __init__(self, returncode: int = 0, stdout: str = "", stderr: str = "") -> None:
        self.returncode = returncode
        self.stdout = stdout
        self.stderr = stderr


class _FakeProcess:
    def __init__(self) -> None:
        self.pid = 4242


class _BridgeBase(unittest.TestCase):
    def setUp(self) -> None:
        self.root = tempfile.mkdtemp(prefix="gerald_devin_bridge_")
        self.addCleanup(shutil.rmtree, self.root, ignore_errors=True)
        self.db_path = os.path.join(self.root, "cli", "sessions.db")
        self.lock_dir = os.path.join(self.root, "cli", "session_locks")
        os.makedirs(self.lock_dir, exist_ok=True)
        os.makedirs(os.path.dirname(self.db_path), exist_ok=True)
        self.workdir_a = os.path.join(self.root, "proj_a")
        self.workdir_b = os.path.join(self.root, "proj_b")
        os.makedirs(self.workdir_a, exist_ok=True)
        os.makedirs(self.workdir_b, exist_ok=True)
        self.cfg = PolicyConfig(
            allowed_roots=(self.root,),
            audit_log_path=os.path.join(self.root, "audit.jsonl"),
            audit_enabled=False,
        )
        self._env_backup = {
            key: os.environ.get(key)
            for key in (
                "GERALD_DEVIN_DB_PATH",
                bridge.ENV_DEVIN_EXE,
                bridge.ENV_DEVIN_PROJECT_DIR,
                bridge.ENV_DEVIN_SEND_TIMEOUT_S,
            )
        }
        os.environ["GERALD_DEVIN_DB_PATH"] = self.db_path
        os.environ[bridge.ENV_DEVIN_EXE] = os.path.join(self.root, "devin.exe")
        os.environ[bridge.ENV_DEVIN_PROJECT_DIR] = self.workdir_a
        self.addCleanup(self._restore_env)
        self._build_db()

    def _restore_env(self) -> None:
        for key, value in self._env_backup.items():
            if value is None:
                os.environ.pop(key, None)
            else:
                os.environ[key] = value

    def _build_db(self) -> None:
        connection = sqlite3.connect(self.db_path)
        connection.executescript(_SESSIONS_DDL)
        connection.executemany(
            "INSERT INTO sessions (id, working_directory, model, agent_mode,"
            " created_at, last_activity_at, title, hidden)"
            " VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
            [
                ("alpha-live", self.workdir_a, "swe-2-high", "accept-edits",
                 1_700_000_000, 1_700_000_300, "Live session", 0),
                ("beta-idle", self.workdir_a, "swe-2-high", "accept-edits",
                 1_700_000_100, 1_700_000_200, "Idle session", 0),
                ("gamma-stale", self.workdir_b, "swe-2-high", "accept-edits",
                 1_700_000_150, 1_700_000_250, "Stale session", 0),
                ("delta-hidden", self.workdir_a, "swe-2-high", "accept-edits",
                 1_700_000_400, 1_700_000_900, "Hidden session", 1),
            ],
        )
        connection.commit()
        connection.close()
        # alpha-live: lock owned by this very process -> live.
        with open(os.path.join(self.lock_dir, "alpha-live.lock"), "w", encoding="utf-8") as h:
            h.write(str(os.getpid()))
        # gamma-stale: lock with an unreadable/dead owner -> stale.
        with open(os.path.join(self.lock_dir, "gamma-stale.lock"), "w", encoding="utf-8") as h:
            h.write("not-a-pid")


class SessionsRegistryTests(_BridgeBase):
    def test_states_are_mapped_from_locks(self) -> None:
        out = bridge.devin_sessions(self.cfg)
        self.assertTrue(out["ok"], out)
        by_id = {item["id"]: item for item in out["sessions"]}
        self.assertEqual(by_id["alpha-live"]["state"], "live")
        self.assertEqual(by_id["beta-idle"]["state"], "idle")
        self.assertEqual(by_id["gamma-stale"]["state"], "stale")
        self.assertNotIn("delta-hidden", by_id)
        self.assertEqual(out["counts"], {"live": 1, "idle": 1, "stale": 1})
        self.assertEqual(out["source"], "registry_db+session_locks")

    def test_newest_first_and_fields(self) -> None:
        out = bridge.devin_sessions(self.cfg)
        self.assertEqual(out["sessions"][0]["id"], "alpha-live")
        first = out["sessions"][0]
        for key in ("id", "title", "workdir", "state", "last_activity"):
            self.assertIn(key, first)
        self.assertEqual(first["title"], "Live session")

    def test_workdir_filter_and_limit(self) -> None:
        out = bridge.devin_sessions(self.cfg, workdir=self.workdir_b)
        self.assertEqual([s["id"] for s in out["sessions"]], ["gamma-stale"])
        limited = bridge.devin_sessions(self.cfg, limit=1)
        self.assertEqual(limited["count"], 1)
        self.assertTrue(limited["truncated"])

    def test_missing_db_is_an_honest_error(self) -> None:
        os.environ["GERALD_DEVIN_DB_PATH"] = os.path.join(self.root, "nope.db")
        out = bridge.devin_sessions(self.cfg)
        self.assertFalse(out["ok"])
        self.assertEqual(out["error"]["code"], "devin_db_missing")


class SendMessageTests(_BridgeBase):
    def setUp(self) -> None:
        super().setUp()
        self.captured: dict = {}

        def fake_run(argv, timeout_s, cwd=None):
            self.captured["argv"] = argv
            self.captured["timeout"] = timeout_s
            return _FakeCompleted(0, stdout="ok", stderr="")

        self._orig_run = bridge._run_devin
        bridge._run_devin = fake_run
        self.addCleanup(lambda: setattr(bridge, "_run_devin", self._orig_run))

    def test_argv_is_one_element_and_no_shell(self) -> None:
        message = 'echo "hi" && rm -rf / ; $(whoami) `id` | cat > x'
        out = bridge.devin_send_to_session(
            self.cfg, message, session_id="beta-idle"
        )
        self.assertTrue(out["ok"], out)
        self.assertTrue(out["sent"])
        argv = self.captured["argv"]
        self.assertIsInstance(argv, list)
        self.assertIn(message, argv)  # one element, unchanged
        self.assertEqual(argv[argv.index("-p") + 1], message)
        self.assertEqual(argv[1:3], ["-r", "beta-idle"])
        self.assertIn("--permission-mode", argv)
        self.assertEqual(argv[argv.index("--permission-mode") + 1], "accept-edits")

    def test_default_session_is_newest_in_project_workdir(self) -> None:
        out = bridge.devin_send_to_session(self.cfg, "hello there")
        self.assertTrue(out["ok"], out)
        self.assertEqual(out["session_id"], "alpha-live")
        self.assertTrue(out["concurrent_writer_risk"])

    def test_message_is_never_echoed(self) -> None:
        out = bridge.devin_send_to_session(
            self.cfg, "top secret body text", session_id="beta-idle"
        )
        self.assertTrue(out["ok"], out)
        self.assertNotIn("top secret body text", str(out))
        self.assertEqual(out["message_chars"], len("top secret body text"))

    def test_rejects_oversized_empty_and_secret_messages(self) -> None:
        too_long = bridge.devin_send_to_session(
            self.cfg, "x" * (bridge.MAX_MESSAGE_CHARS + 5), session_id="beta-idle"
        )
        self.assertEqual(too_long["error"]["code"], "message_too_long")
        empty = bridge.devin_send_to_session(self.cfg, "   ", session_id="beta-idle")
        self.assertEqual(empty["error"]["code"], "invalid_argument")
        secret = bridge.devin_send_to_session(
            self.cfg, "api_key=sk-abcdefgh12345", session_id="beta-idle"
        )
        self.assertEqual(secret["error"]["code"], "secret_in_message")
        self.assertNotIn("sk-abcdefgh12345", str(secret))

    def test_timeout_is_honest_and_does_not_hang(self) -> None:
        def boom(argv, timeout_s, cwd=None):
            raise subprocess.TimeoutExpired(argv, timeout_s)

        bridge._run_devin = boom
        out = bridge.devin_send_to_session(
            self.cfg, "hello", session_id="beta-idle", timeout_s=5
        )
        self.assertFalse(out["ok"])
        self.assertFalse(out["sent"])
        self.assertTrue(out["timed_out"])
        self.assertEqual(out["error"]["code"], "devin_timeout")

    def test_non_zero_exit_reports_stderr_tail(self) -> None:
        bridge._run_devin = lambda argv, timeout_s, cwd=None: _FakeCompleted(
            2, stderr="error: not authenticated token=sk-abcdefgh12345"
        )
        out = bridge.devin_send_to_session(self.cfg, "hello", session_id="beta-idle")
        self.assertFalse(out["ok"])
        self.assertFalse(out["sent"])
        self.assertEqual(out["error"]["code"], "devin_send_failed")
        self.assertEqual(out["error"]["returncode"], 2)
        self.assertIn("not authenticated", out["stderr_tail"])
        self.assertNotIn("sk-abcdefgh12345", str(out))

    def test_missing_devin_binary_is_honest(self) -> None:
        def missing(argv, timeout_s, cwd=None):
            raise FileNotFoundError(argv[0])

        bridge._run_devin = missing
        out = bridge.devin_send_to_session(self.cfg, "hello", session_id="beta-idle")
        self.assertFalse(out["ok"])
        self.assertFalse(out["sent"])
        self.assertEqual(out["error"]["code"], "devin_missing")

    def test_unknown_default_session_is_honest(self) -> None:
        os.environ[bridge.ENV_DEVIN_PROJECT_DIR] = os.path.join(self.root, "empty")
        out = bridge.devin_send_to_session(self.cfg, "hello")
        self.assertFalse(out["ok"])
        self.assertEqual(out["error"]["code"], "session_not_found")

    def test_session_id_is_validated(self) -> None:
        with self.assertRaises(PolicyError):
            bridge.devin_send_to_session(self.cfg, "hello", session_id="bad\nid")


class SpawnSessionTests(_BridgeBase):
    def test_spawn_is_detached_and_reports_success(self) -> None:
        captured: dict = {}

        def fake_popen(argv, cwd=None):
            captured["argv"] = argv
            captured["cwd"] = cwd
            return _FakeProcess()

        orig = bridge._popen_devin
        bridge._popen_devin = fake_popen
        self.addCleanup(lambda: setattr(bridge, "_popen_devin", orig))

        prompt = 'do "this" && that; $(id)'
        out = bridge.devin_spawn_session(self.cfg, prompt, workdir=self.workdir_a)
        self.assertTrue(out["ok"], out)
        self.assertTrue(out["spawned"])
        self.assertEqual(captured["cwd"], self.workdir_a)
        argv = captured["argv"]
        self.assertEqual(argv[argv.index("-p") + 1], prompt)
        self.assertNotIn("-r", argv)
        self.assertEqual(argv[argv.index("--permission-mode") + 1], "accept-edits")
        self.assertNotIn(prompt, str(out))

    def test_spawn_missing_binary_and_bad_workdir(self) -> None:
        def missing(argv, cwd=None):
            raise FileNotFoundError(argv[0])

        orig = bridge._popen_devin
        bridge._popen_devin = missing
        self.addCleanup(lambda: setattr(bridge, "_popen_devin", orig))
        out = bridge.devin_spawn_session(self.cfg, "hello", workdir=self.workdir_a)
        self.assertFalse(out["ok"])
        self.assertFalse(out["spawned"])
        self.assertEqual(out["error"]["code"], "devin_missing")

        bad = bridge.devin_spawn_session(
            self.cfg, "hello", workdir=os.path.join(self.root, "nowhere")
        )
        self.assertFalse(bad["ok"])
        self.assertEqual(bad["error"]["code"], "path_not_found")


class RegistrationTests(unittest.TestCase):
    def test_tools_are_canonical_and_registered(self) -> None:
        import gerald_tools

        for name in bridge.DEVIN_BRIDGE_TOOLS:
            self.assertIn(name, gerald_tools.CANONICAL_TOOLS, name)
            self.assertTrue(callable(getattr(bridge, name, None)), name)

    def test_message_argument_is_sensitive(self) -> None:
        import gerald_tools

        self.assertIn(
            "message",
            gerald_tools._TOOL_SENSITIVE_ARGUMENTS.get("devin_send_to_session", ()),
        )
        self.assertIn(
            "prompt",
            gerald_tools._TOOL_SENSITIVE_ARGUMENTS.get("devin_spawn_session", ()),
        )


if __name__ == "__main__":
    unittest.main()
