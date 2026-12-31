"""Unit tests for the Devin bridge tools (``gerald_tools.devin``).

Everything here runs against throwaway temp fixtures: a SQLite DB with the
verified Devin schema, a task-loop JSON file and a mailbox folder.  No real
``%APPDATA%\\devin`` file, task-loop or mailbox is ever touched — every path is
redirected with the documented environment overrides.

Run with::

    python -m unittest discover -s tools/tests
"""

from __future__ import annotations

import datetime as _dt
import json
import os
import shutil
import sqlite3
import sys
import tempfile
import unittest

_TOOLS_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
if _TOOLS_DIR not in sys.path:
    sys.path.insert(0, _TOOLS_DIR)

import gerald_tools  # noqa: E402
from gerald_tools import audit as audit_mod  # noqa: E402
from gerald_tools import devin  # noqa: E402
from gerald_tools.policy import PolicyConfig, PolicyError  # noqa: E402


#: The verified ``sessions`` / ``message_nodes`` column sets.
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
    main_chain_id TEXT,
    shell_last_seen_index INTEGER,
    cogs_json TEXT,
    workspace_dirs TEXT,
    hidden INTEGER,
    metadata TEXT
)
"""

_MESSAGE_NODES_DDL = """
CREATE TABLE message_nodes (
    row_id INTEGER PRIMARY KEY,
    session_id TEXT,
    node_id INTEGER,
    parent_node_id INTEGER,
    chat_message TEXT,
    created_at INTEGER,
    metadata TEXT
)
"""


def _chat(role: str, content: str, tool_calls: list[dict] | None = None) -> str:
    payload: dict = {"message_id": "m", "role": role, "content": content}
    if tool_calls is not None:
        payload["tool_calls"] = tool_calls
    return json.dumps(payload)


def _read_text(path: str) -> str:
    with open(path, encoding="utf-8") as handle:
        return handle.read()


class _DevinBase(unittest.TestCase):
    """Temp DB + task-loop + mailbox, wired through env overrides."""

    def setUp(self) -> None:
        self.root = tempfile.mkdtemp(prefix="gerald_devin_")
        self.addCleanup(shutil.rmtree, self.root, ignore_errors=True)

        self.db_path = os.path.join(self.root, "devin", "cli", "sessions.db")
        os.makedirs(os.path.dirname(self.db_path), exist_ok=True)
        self.mailbox_dir = os.path.join(self.root, "mailbox")
        os.makedirs(self.mailbox_dir, exist_ok=True)
        self.task_loop_path = os.path.join(self.root, "task-loop.json")
        self.audit_path = os.path.join(self.root, "audit", "audit.jsonl")

        self.cfg = PolicyConfig(
            allowed_roots=(self.root,),
            audit_log_path=self.audit_path,
            audit_enabled=True,
        )

        self._env_backup = {
            key: os.environ.get(key)
            for key in (
                devin.ENV_DEVIN_DB_PATH,
                devin.ENV_DEVIN_MAILBOX_DIR,
                devin.ENV_TASK_LOOP_PATH,
            )
        }
        os.environ[devin.ENV_DEVIN_DB_PATH] = self.db_path
        os.environ[devin.ENV_DEVIN_MAILBOX_DIR] = self.mailbox_dir
        os.environ[devin.ENV_TASK_LOOP_PATH] = self.task_loop_path
        self.addCleanup(self._restore_env)

        self.workdir_a = r"C:\Users\Zrald\mycall"
        self.workdir_b = r"C:\Users\Zrald\Gerald-ai"
        self._build_db()

    def _restore_env(self) -> None:
        for key, value in self._env_backup.items():
            if value is None:
                os.environ.pop(key, None)
            else:
                os.environ[key] = value

    # ------------------------------------------------------------------ db
    def _open_fixture_db(self) -> sqlite3.Connection:
        connection = sqlite3.connect(self.db_path)
        connection.row_factory = sqlite3.Row
        return connection

    def _build_db(self) -> None:
        connection = self._open_fixture_db()
        connection.executescript(_SESSIONS_DDL)
        connection.executescript(_MESSAGE_NODES_DDL)
        # Tables the bridge must never read; the sentinel proves it.
        connection.executescript(
            "CREATE TABLE prompt_history (id INTEGER, body TEXT);"
            "CREATE TABLE metadata (key TEXT, value TEXT);"
            "CREATE TABLE tool_call_state (session_id TEXT, state TEXT);"
            "CREATE TABLE subagent_heads (id TEXT, payload TEXT);"
        )
        connection.execute(
            "INSERT INTO prompt_history VALUES (1, 'PROMPT-HISTORY-SENTINEL')"
        )
        connection.execute(
            "INSERT INTO metadata VALUES ('secret', 'METADATA-SENTINEL')"
        )
        connection.execute(
            "INSERT INTO tool_call_state VALUES ('old-session', 'TOOL-CALL-SENTINEL')"
        )
        connection.execute(
            "INSERT INTO subagent_heads VALUES ('h', 'SUBAGENT-SENTINEL')"
        )

        sessions = [
            ("session-new", self.workdir_a, "Live Devin window", 2000, 0),
            ("session-mid", self.workdir_b, "Gerald bridge work", 1500, 0),
            ("session-old", self.workdir_a, "Older session", 1000, 0),
            ("session-hidden", self.workdir_a, "Hidden session", 3000, 1),
        ]
        for sid, workdir, title, activity, hidden in sessions:
            connection.execute(
                "INSERT INTO sessions (id, working_directory, backend_type, model,"
                " agent_mode, created_at, last_activity_at, title, hidden)"
                " VALUES (?,?,?,?,?,?,?,?,?)",
                (
                    sid,
                    workdir,
                    "cli",
                    "swe-2-max",
                    "bypass",
                    activity - 100,
                    activity,
                    title,
                    hidden,
                ),
            )

        nodes = [
            ("session-new", 1, _chat("user", "first question"), 1900),
            ("session-new", 2, _chat("assistant", "second answer"), 1901),
            ("session-new", 3, _chat("assistant", "third answer"), 1902),
            ("session-mid", 1, _chat("user", "mid session question"), 1500),
        ]
        for index, (sid, node_id, message, created) in enumerate(nodes, start=1):
            connection.execute(
                "INSERT INTO message_nodes (row_id, session_id, node_id,"
                " parent_node_id, chat_message, created_at, metadata)"
                " VALUES (?,?,?,?,?,?,?)",
                (index, sid, node_id, node_id - 1, message, created, "null"),
            )
        connection.commit()
        connection.close()

    # --------------------------------------------------------------- paths
    def mailbox_file(self, slug: str, content: str = "") -> str:
        path = os.path.join(self.mailbox_dir, slug + ".md")
        with open(path, "w", encoding="utf-8") as handle:
            handle.write(content)
        return path

    def write_task_loop(self, payload: dict) -> None:
        with open(self.task_loop_path, "w", encoding="utf-8") as handle:
            json.dump(payload, handle)


class PathAndSlugTests(_DevinBase):
    def test_defaults_and_overrides(self) -> None:
        saved = {
            key: os.environ.pop(key, None)
            for key in (
                devin.ENV_DEVIN_DB_PATH,
                devin.ENV_DEVIN_MAILBOX_DIR,
                devin.ENV_TASK_LOOP_PATH,
            )
        }
        try:
            self.assertTrue(devin.devin_db_path().lower().endswith("devin\\cli\\sessions.db")
                            or devin.devin_db_path().lower().endswith("devin/cli/sessions.db"))
            self.assertEqual(devin.mailbox_dir(), devin.DEFAULT_MAILBOX_DIR)
            self.assertEqual(devin.task_loop_path(), devin.DEFAULT_TASK_LOOP_PATH)
        finally:
            for key, value in saved.items():
                if value is not None:
                    os.environ[key] = value
        # Overrides win.
        self.assertEqual(devin.devin_db_path(), os.path.abspath(self.db_path))
        self.assertEqual(devin.mailbox_dir(), os.path.abspath(self.mailbox_dir))
        self.assertEqual(devin.task_loop_path(), os.path.abspath(self.task_loop_path))

    def test_mailbox_slug_matches_governor_spelling(self) -> None:
        # Non-alphanumeric runs become one dash each — the spelling the real
        # mailbox file uses (``c--users-zrald-mycall.md``).
        self.assertEqual(devin.mailbox_slug(r"C:\Users\Zrald\mycall"), "c--users-zrald-mycall")
        self.assertEqual(devin.mailbox_slug(self.workdir_a), "c--users-zrald-mycall")
        self.assertEqual(devin.mailbox_slug(self.workdir_b), "c--users-zrald-gerald-ai")
        self.assertEqual(devin.mailbox_slug("C:/A B/c.d"), "c--a-b-c-d")
        self.assertEqual(devin.mailbox_slug(""), "")
        # A long workdir never produces an unbounded slug.
        self.assertLessEqual(len(devin.mailbox_slug("x" * 5000)), devin.MAX_SLUG_CHARS)


class DatabaseAccessTests(_DevinBase):
    def test_readonly_uri_and_query_only(self) -> None:
        uri = devin.sqlite_readonly_uri(self.db_path)
        self.assertTrue(uri.startswith("file:"), uri)
        self.assertIn("mode=ro", uri)
        connection = devin.open_devin_db()
        try:
            # query_only is enabled on the connection ...
            self.assertEqual(connection.execute("PRAGMA query_only").fetchone()[0], 1)
            # ... and the read-only URI refuses every write regardless.
            with self.assertRaises(sqlite3.OperationalError):
                connection.execute("INSERT INTO sessions (id) VALUES ('x')")
            with self.assertRaises(sqlite3.OperationalError):
                connection.execute("DELETE FROM sessions")
            with self.assertRaises(sqlite3.OperationalError):
                connection.execute("DROP TABLE message_nodes")
        finally:
            connection.close()
        verify = self._open_fixture_db()
        try:
            count = verify.execute("SELECT COUNT(*) FROM sessions").fetchone()[0]
        finally:
            verify.close()
        self.assertEqual(count, 4)

    def test_db_file_is_not_modified_by_reads(self) -> None:
        before = os.path.getmtime(self.db_path)
        size_before = os.path.getsize(self.db_path)
        devin.devin_list_sessions(self.cfg)
        devin.devin_read_session(self.cfg, "session-new")
        devin.devin_status(self.cfg)
        self.assertEqual(os.path.getmtime(self.db_path), before)
        self.assertEqual(os.path.getsize(self.db_path), size_before)

    def test_missing_db_is_reported_honestly(self) -> None:
        os.environ[devin.ENV_DEVIN_DB_PATH] = os.path.join(self.root, "nope.db")
        out = devin.devin_list_sessions(self.cfg)
        self.assertFalse(out["ok"])
        self.assertEqual(out["error"]["code"], "devin_db_missing")
        status = devin.devin_status(self.cfg)
        self.assertTrue(status["ok"])
        self.assertFalse(status["database"]["exists"])
        self.assertIsNone(status["database"]["error"])

    def test_schema_mismatch_when_table_missing(self) -> None:
        with open(self.db_path, "ab"):
            pass
        connection = self._open_fixture_db()
        connection.execute("DROP TABLE message_nodes")
        connection.commit()
        connection.close()
        out = devin.devin_read_session(self.cfg, "session-new")
        self.assertFalse(out["ok"])
        self.assertEqual(out["error"]["code"], "devin_schema_mismatch")

    def test_schema_mismatch_when_column_missing(self) -> None:
        connection = self._open_fixture_db()
        connection.executescript(
            "CREATE TABLE sessions_min (id TEXT);"
            "DROP TABLE sessions;"
            "ALTER TABLE sessions_min RENAME TO sessions;"
        )
        connection.commit()
        connection.close()
        out = devin.devin_list_sessions(self.cfg)
        self.assertFalse(out["ok"])
        self.assertEqual(out["error"]["code"], "devin_schema_mismatch")
        self.assertIn("working_directory", out["error"]["message"])

    def test_other_devin_tables_are_never_exposed(self) -> None:
        payload = json.dumps(
            {
                "status": devin.devin_status(self.cfg),
                "sessions": devin.devin_list_sessions(self.cfg),
                "transcript": devin.devin_read_session(self.cfg, "session-new", tail=50),
            }
        )
        for sentinel in (
            "PROMPT-HISTORY-SENTINEL",
            "METADATA-SENTINEL",
            "TOOL-CALL-SENTINEL",
            "SUBAGENT-SENTINEL",
        ):
            self.assertNotIn(sentinel, payload)


class ListSessionsTests(_DevinBase):
    def test_hidden_excluded_and_order_is_newest_first(self) -> None:
        out = devin.devin_list_sessions(self.cfg)
        self.assertTrue(out["ok"], out)
        ids = [s["id"] for s in out["sessions"]]
        self.assertEqual(ids, ["session-new", "session-mid", "session-old"])
        self.assertNotIn("session-hidden", ids)
        self.assertEqual(out["count"], 3)
        self.assertFalse(out["truncated"])
        # Timestamps are readable ISO-8601 UTC, not raw epochs.
        first = out["sessions"][0]
        self.assertEqual(first["title"], "Live Devin window")
        self.assertEqual(first["model"], "swe-2-max")
        self.assertEqual(first["agent_mode"], "bypass")
        self.assertEqual(first["working_directory"], self.workdir_a)
        self.assertTrue(first["last_activity_at"].startswith("1970-01-01T"))
        self.assertTrue(first["last_activity_at"].endswith("+00:00"))

    def test_limit_is_bounded_and_reported(self) -> None:
        out = devin.devin_list_sessions(self.cfg, limit=1)
        self.assertEqual(len(out["sessions"]), 1)
        self.assertTrue(out["truncated"])
        self.assertEqual(out["sessions"][0]["id"], "session-new")
        for bad in (0, -1, devin.MAX_SESSION_LIMIT + 1, "many", None, True):
            with self.assertRaises(PolicyError) as cm:
                devin.devin_list_sessions(self.cfg, limit=bad)  # type: ignore[arg-type]
            self.assertEqual(cm.exception.code, "invalid_argument")

    def test_workdir_filter_includes_subdirectories(self) -> None:
        connection = self._open_fixture_db()
        connection.execute(
            "INSERT INTO sessions (id, working_directory, title, last_activity_at, hidden)"
            " VALUES (?,?,?,?,0)",
            ("session-sub", self.workdir_a + r"\sub\proj", "Nested project", 1200),
        )
        connection.commit()
        connection.close()
        out = devin.devin_list_sessions(self.cfg, workdir=self.workdir_a)
        ids = {s["id"] for s in out["sessions"]}
        self.assertEqual(ids, {"session-new", "session-old", "session-sub"})
        other = devin.devin_list_sessions(self.cfg, workdir=self.workdir_b)
        self.assertEqual([s["id"] for s in other["sessions"]], ["session-mid"])

    def test_workdir_traversal_rejected(self) -> None:
        with self.assertRaises(PolicyError) as cm:
            devin.devin_list_sessions(self.cfg, workdir=r"C:\Users\Zrald\..\Windows")
        self.assertEqual(cm.exception.code, "path_traversal")

    def test_status_reports_counts(self) -> None:
        self.write_task_loop(
            {
                "enabled": True,
                "goal": "Bridge goal",
                "pending": ["a", "b"],
                "done": ["c"],
                "checkpoint": {"task": "T", "phase": "P"},
            }
        )
        status = devin.devin_status(self.cfg)
        self.assertTrue(status["ok"])
        self.assertTrue(status["database"]["exists"])
        self.assertTrue(status["database"]["readable"])
        self.assertEqual(status["database"]["visible_sessions"], 3)
        self.assertEqual(status["database"]["hidden_sessions"], 1)
        self.assertTrue(status["mailbox"]["exists"])
        self.assertTrue(status["task_loop"]["exists"])
        self.assertEqual(status["task_loop"]["pending"], 2)
        self.assertEqual(status["task_loop"]["done"], 1)
        self.assertEqual(status["task_loop"]["phase"], "P")
        self.assertTrue(status["available"])

    def test_status_survives_missing_everything(self) -> None:
        os.environ[devin.ENV_DEVIN_DB_PATH] = os.path.join(self.root, "missing.db")
        os.environ[devin.ENV_DEVIN_MAILBOX_DIR] = os.path.join(self.root, "no-mailbox")
        status = devin.devin_status(self.cfg)
        self.assertTrue(status["ok"])
        self.assertFalse(status["available"])
        self.assertIsNone(status["task_loop"]["phase"])


class ReadSessionTests(_DevinBase):
    def test_tail_is_bounded_and_ordered(self) -> None:
        out = devin.devin_read_session(self.cfg, "session-new", tail=2)
        self.assertTrue(out["ok"], out)
        self.assertEqual(out["message_count"], 2)
        # Chronological order, newest tail only.
        self.assertEqual(
            [m["text"] for m in out["messages"]],
            ["second answer", "third answer"],
        )
        self.assertEqual(
            [m["role"] for m in out["messages"]], ["assistant", "assistant"]
        )
        self.assertEqual([m["node_id"] for m in out["messages"]], [2, 3])
        self.assertEqual(out["session"]["id"], "session-new")
        self.assertFalse(out["session"]["hidden"])

    def test_tail_and_session_id_are_validated(self) -> None:
        for bad in (0, -1, devin.MAX_TRANSCRIPT_TAIL + 1, None, "many"):
            with self.assertRaises(PolicyError) as cm:
                devin.devin_read_session(self.cfg, "session-new", tail=bad)  # type: ignore[arg-type]
            self.assertEqual(cm.exception.code, "invalid_argument")
        for bad in ("", "   ", "a\x00b", "a\nb", None, "x" * 500):
            with self.assertRaises(PolicyError) as cm:
                devin.devin_read_session(self.cfg, bad)  # type: ignore[arg-type]
            self.assertEqual(cm.exception.code, "invalid_argument")

    def test_unknown_session_is_an_honest_error(self) -> None:
        out = devin.devin_read_session(self.cfg, "does-not-exist")
        self.assertFalse(out["ok"])
        self.assertEqual(out["error"]["code"], "session_not_found")

    def test_escapes_and_secrets_are_redacted(self) -> None:
        secret_text = (
            "line with \x1b[31mcolour\x1b[0m and \x1b]0;title\x07osc done; "
            "key sk-abcdefgh12345 and github ghp_ABCDEFGHIJKLMNOPQRSTU and "
            "aws AKIAABCDEFGHIJKLMNOP and Bearer abcdefghijklmnop and "
            "password=hunter2 token=abc123 api_key=xyz789 and "
            "hex 0123456789abcdef0123456789abcdef0123456789 and "
            "blob " + "A" * 130
        )
        connection = self._open_fixture_db()
        connection.execute(
            "INSERT INTO message_nodes (row_id, session_id, node_id, parent_node_id,"
            " chat_message, created_at, metadata) VALUES (?,?,?,?,?,?,?)",
            (999, "session-new", 99, 98, _chat("assistant", secret_text), 2000, "null"),
        )
        connection.commit()
        connection.close()

        out = devin.devin_read_session(self.cfg, "session-new", tail=1)
        self.assertTrue(out["ok"], out)
        text = out["messages"][0]["text"]
        for leaked in (
            "sk-abcdefgh12345",
            "ghp_ABCDEFGHIJKLMNOPQRSTU",
            "AKIAABCDEFGHIJKLMNOP",
            "Bearer abcdefghijklmnop",
            "hunter2",
            "abc123",
            "xyz789",
            "0123456789abcdef0123456789abcdef0123456789",
            "A" * 130,
            "\x1b",
        ):
            self.assertNotIn(leaked, text, leaked)
        # The readable words survive.
        self.assertIn("colour", text)
        self.assertIn("osc done", text)

    def test_tool_call_names_only_never_arguments(self) -> None:
        message = _chat(
            "assistant",
            "running a command",
            tool_calls=[
                {
                    "id": "call-1",
                    "name": "shell_exec",
                    "arguments": {"cmd": "echo SUPER-SECRET-ARG"},
                }
            ],
        )
        connection = self._open_fixture_db()
        connection.execute(
            "INSERT INTO message_nodes (row_id, session_id, node_id, parent_node_id,"
            " chat_message, created_at, metadata) VALUES (?,?,?,?,?,?,?)",
            (1000, "session-new", 100, 99, message, 2100, "null"),
        )
        connection.commit()
        connection.close()

        out = devin.devin_read_session(self.cfg, "session-new", tail=1)
        entry = out["messages"][0]
        self.assertEqual(entry["tool_names"], ["shell_exec"])
        self.assertEqual(entry["tool_call_count"], 1)
        self.assertNotIn("SUPER-SECRET-ARG", json.dumps(out))

    def test_long_transcript_is_bounded(self) -> None:
        connection = self._open_fixture_db()
        for index in range(60):
            connection.execute(
                "INSERT INTO message_nodes (row_id, session_id, node_id,"
                " parent_node_id, chat_message, created_at, metadata)"
                " VALUES (?,?,?,?,?,?,?)",
                (
                    2000 + index,
                    "session-new",
                    200 + index,
                    199 + index,
                    # Prose (not one long blob) so only the char budget bites.
                    _chat("user", ("word " * 300).strip()),
                    2200 + index,
                    "null",
                ),
            )
        connection.commit()
        connection.close()

        out = devin.devin_read_session(self.cfg, "session-new", tail=devin.MAX_TRANSCRIPT_TAIL)
        self.assertTrue(out["truncated"])
        self.assertLessEqual(out["total_chars"], devin.MAX_TRANSCRIPT_CHARS)
        self.assertLess(out["message_count"], devin.MAX_TRANSCRIPT_TAIL)
        for message in out["messages"]:
            self.assertLessEqual(len(message["text"]), devin.MAX_MESSAGE_TEXT_CHARS)

    def test_plain_text_rows_are_tolerated(self) -> None:
        connection = self._open_fixture_db()
        connection.execute(
            "INSERT INTO message_nodes (row_id, session_id, node_id, parent_node_id,"
            " chat_message, created_at, metadata) VALUES (?,?,?,?,?,?,?)",
            (3000, "session-new", 500, 499, "not json at all", 2300, "null"),
        )
        connection.commit()
        connection.close()
        out = devin.devin_read_session(self.cfg, "session-new", tail=1)
        self.assertEqual(out["messages"][0]["text"], "not json at all")
        self.assertIsNone(out["messages"][0]["role"])


class TaskProgressTests(_DevinBase):
    def _payload(self) -> dict:
        return {
            "enabled": True,
            "goal": "Finish the Devin bridge",
            "pending": [f"pending-{i}" for i in range(30)],
            "done": [f"done-{i}" for i in range(30)],
            "checkpoint": {
                "task": "Bridge task",
                "phase": "implementation",
                "progress": "halfway",
                "nextActions": [f"next-{i}" for i in range(25)],
                "artifacts": [f"artifact-{i}.md" for i in range(25)],
                "extra": "never returned",
            },
            "ignored": "never returned",
        }

    def test_progress_is_bounded(self) -> None:
        self.write_task_loop(self._payload())
        out = devin.devin_task_progress(self.cfg, limit=5)
        self.assertTrue(out["ok"], out)
        self.assertTrue(out["enabled"])
        self.assertEqual(out["goal"], "Finish the Devin bridge")
        self.assertEqual(out["checkpoint"]["task"], "Bridge task")
        self.assertEqual(out["checkpoint"]["phase"], "implementation")
        self.assertEqual(out["checkpoint"]["progress"], "halfway")
        # pending/nextActions keep the head of the queue, done/artifacts the tail.
        self.assertEqual(out["pending"], [f"pending-{i}" for i in range(5)])
        self.assertEqual(out["pending_total"], 30)
        self.assertTrue(out["pending_truncated"])
        self.assertEqual(out["done"], [f"done-{i}" for i in range(25, 30)])
        self.assertEqual(out["done_total"], 30)
        self.assertTrue(out["done_truncated"])
        self.assertEqual(out["checkpoint"]["nextActions"], [f"next-{i}" for i in range(5)])
        self.assertEqual(out["checkpoint"]["artifacts"], [f"artifact-{i}.md" for i in range(20, 25)])
        # Unknown keys never leave the file.
        dumped = json.dumps(out)
        self.assertNotIn("never returned", dumped)
        self.assertNotIn("ignored", dumped)

    def test_limit_is_validated(self) -> None:
        self.write_task_loop(self._payload())
        for bad in (0, -2, devin.MAX_TASK_LIMIT + 1, "many"):
            with self.assertRaises(PolicyError) as cm:
                devin.devin_task_progress(self.cfg, limit=bad)  # type: ignore[arg-type]
            self.assertEqual(cm.exception.code, "invalid_argument")

    def test_missing_and_invalid_task_loop(self) -> None:
        out = devin.devin_task_progress(self.cfg)
        self.assertFalse(out["ok"])
        self.assertEqual(out["error"]["code"], "task_loop_not_found")

        with open(self.task_loop_path, "w", encoding="utf-8") as handle:
            handle.write("{not json")
        out = devin.devin_task_progress(self.cfg)
        self.assertFalse(out["ok"])
        self.assertEqual(out["error"]["code"], "task_loop_invalid")

        with open(self.task_loop_path, "w", encoding="utf-8") as handle:
            handle.write("[1, 2, 3]")
        out = devin.devin_task_progress(self.cfg)
        self.assertFalse(out["ok"])
        self.assertEqual(out["error"]["code"], "task_loop_invalid")

    def test_secrets_in_task_loop_are_redacted(self) -> None:
        self.write_task_loop(
            {
                "goal": "ship sk-abcdefgh12345 now",
                "pending": ["use token=abc123 to login"],
                "done": [],
                "checkpoint": {"phase": "Bearer abcdefghijklmnop"},
            }
        )
        out = devin.devin_task_progress(self.cfg)
        dumped = json.dumps(out)
        self.assertNotIn("sk-abcdefgh12345", dumped)
        self.assertNotIn("abc123", dumped)
        self.assertNotIn("Bearer abcdefghijklmnop", dumped)


class MailboxStatusTests(_DevinBase):
    def test_existing_mailbox_is_resolved_and_summarised(self) -> None:
        self.mailbox_file(
            "c--users-zrald-mycall",
            "\n---\n## Governor message — 23:54:24 2026-09-28\n\nDo the thing.\n\n"
            "## Worker reply — 23:55:00 2026-09-28\n\nDone.\n",
        )
        out = devin.devin_mailbox_status(self.cfg, workdir=self.workdir_a)
        self.assertTrue(out["ok"], out)
        self.assertTrue(out["exists"])
        self.assertEqual(out["slug"], "c--users-zrald-mycall")
        self.assertEqual(out["governor_message_count"], 1)
        self.assertEqual(out["worker_reply_count"], 1)
        newest = out["newest_governor"]
        self.assertIn("Governor message", newest["heading"])
        self.assertEqual(newest["text"], "Do the thing.")
        self.assertTrue(newest["handled"])
        self.assertEqual(newest["worker_replies_after"], 1)

    def test_unhandled_newest_message(self) -> None:
        self.mailbox_file(
            "c--users-zrald-mycall",
            "## Governor message — t1\n\nfirst\n\n"
            "## Governor message — t2\n\nsecond unhandled\n",
        )
        out = devin.devin_mailbox_status(self.cfg, workdir=self.workdir_a)
        newest = out["newest_governor"]
        self.assertEqual(newest["text"], "second unhandled")
        self.assertFalse(newest["handled"])
        self.assertEqual(out["governor_message_count"], 2)

    def test_summary_is_bounded_and_redacted(self) -> None:
        self.mailbox_file(
            "c--users-zrald-mycall",
            "## Governor message — t\n\n"
            + ("word " * 400)
            + " token=abc123 "
            + "\x1b[31m",
        )
        out = devin.devin_mailbox_status(self.cfg, workdir=self.workdir_a)
        text = out["newest_governor"]["text"]
        self.assertLessEqual(len(text), devin.MAX_MAILBOX_SUMMARY_CHARS + 1)
        self.assertNotIn("abc123", text)
        self.assertNotIn("\x1b", text)

    def test_missing_mailbox_file_is_not_fabricated(self) -> None:
        out = devin.devin_mailbox_status(self.cfg, workdir=self.workdir_b)
        self.assertTrue(out["ok"], out)
        self.assertFalse(out["exists"])
        self.assertIsNone(out["newest_governor"])
        self.assertEqual(out["path"], os.path.join(self.mailbox_dir, "c--users-zrald-gerald-ai.md"))
        self.assertFalse(os.path.exists(out["path"]))

    def test_missing_mailbox_dir_is_an_error(self) -> None:
        os.environ[devin.ENV_DEVIN_MAILBOX_DIR] = os.path.join(self.root, "no-such-dir")
        out = devin.devin_mailbox_status(self.cfg, workdir=self.workdir_a)
        self.assertFalse(out["ok"])
        self.assertEqual(out["error"]["code"], "mailbox_dir_missing")

    def test_session_id_resolves_through_the_db(self) -> None:
        self.mailbox_file("c--users-zrald-gerald-ai", "## Governor message — t\n\nhi\n")
        out = devin.devin_mailbox_status(self.cfg, session_id="session-mid")
        self.assertTrue(out["ok"], out)
        self.assertTrue(out["exists"])
        self.assertEqual(out["slug"], "c--users-zrald-gerald-ai")
        self.assertEqual(out["target_source"], "session")

    def test_unknown_session_id_is_reported(self) -> None:
        out = devin.devin_mailbox_status(self.cfg, session_id="nope")
        self.assertFalse(out["ok"])
        self.assertEqual(out["error"]["code"], "session_not_found")

    def test_ambiguity_between_two_spellings_is_reported(self) -> None:
        self.mailbox_file("c-a-b", "")
        self.mailbox_file("c---a-b", "")
        out = devin.devin_mailbox_status(self.cfg, workdir=r"C:\A\B")
        self.assertFalse(out["ok"])
        self.assertEqual(out["error"]["code"], "ambiguous_mailbox")
        self.assertEqual(len(out["error"]["candidates"]), 2)

    def test_no_target_and_no_cwd_match_fails_honestly(self) -> None:
        out = devin.devin_mailbox_status(self.cfg)
        self.assertFalse(out["ok"])
        self.assertEqual(out["error"]["code"], "mailbox_target_required")

    def test_loose_slug_match_resolves_existing_file(self) -> None:
        # The file on disk may have been written with single dashes.
        self.mailbox_file("c-users-zrald-mycall", "## Governor message — t\n\nhi\n")
        out = devin.devin_mailbox_status(self.cfg, workdir=self.workdir_a)
        self.assertTrue(out["ok"], out)
        self.assertTrue(out["exists"])
        self.assertTrue(out["path"].endswith("c-users-zrald-mycall.md"))

    def test_traversal_workdir_is_rejected(self) -> None:
        for bad in (r"C:\Users\..\secret", "..\\..", "../etc"):
            with self.assertRaises(PolicyError) as cm:
                devin.devin_mailbox_status(self.cfg, workdir=bad)
            self.assertEqual(cm.exception.code, "path_traversal", bad)


class SendMessageTests(_DevinBase):
    def test_appends_one_governor_message_entry(self) -> None:
        path = self.mailbox_file("c--users-zrald-mycall", "# Mailbox\n")
        out = devin.devin_send_message(self.cfg, "please run the checks", workdir=self.workdir_a)
        self.assertTrue(out["ok"], out)
        self.assertEqual(out["path"], path)
        self.assertFalse(out["created"])
        self.assertEqual(out["message_chars"], len("please run the checks"))
        # The message body is never echoed back.
        self.assertNotIn("please run the checks", json.dumps(out))

        text = _read_text(path)
        self.assertEqual(text.count("## Governor message — "), 1)
        self.assertIn("---\n## Governor message — ", text)
        self.assertTrue(text.endswith("please run the checks\n"))
        stamp_line = [line for line in text.splitlines() if line.startswith("## Governor message")][0]
        stamp = stamp_line.split("— ", 1)[1]
        _dt.datetime.fromisoformat(stamp)  # parses as ISO local time

    def test_creates_the_mailbox_file_when_target_is_explicit(self) -> None:
        out = devin.devin_send_message(self.cfg, "hello devin", workdir=self.workdir_b)
        self.assertTrue(out["ok"], out)
        self.assertTrue(out["created"])
        self.assertEqual(
            out["path"], os.path.join(self.mailbox_dir, "c--users-zrald-gerald-ai.md")
        )
        text = _read_text(out["path"])
        self.assertTrue(text.startswith("---\n## Governor message — "))

    def test_session_id_target(self) -> None:
        self.mailbox_file("c--users-zrald-mycall", "")
        out = devin.devin_send_message(self.cfg, "hi", session_id="session-new")
        self.assertTrue(out["ok"], out)
        self.assertEqual(out["target_source"], "session")
        self.assertEqual(out["slug"], "c--users-zrald-mycall")

    def test_two_messages_stay_separate(self) -> None:
        self.mailbox_file("c--users-zrald-mycall", "")
        devin.devin_send_message(self.cfg, "one", workdir=self.workdir_a)
        devin.devin_send_message(self.cfg, "two", workdir=self.workdir_a)
        text = _read_text(os.path.join(self.mailbox_dir, "c--users-zrald-mycall.md"))
        self.assertEqual(text.count("## Governor message — "), 2)
        self.assertIn("one\n", text)
        self.assertIn("two\n", text)
        status = devin.devin_mailbox_status(self.cfg, workdir=self.workdir_a)
        self.assertEqual(status["governor_message_count"], 2)
        self.assertEqual(status["newest_governor"]["text"], "two")

    def test_rejects_empty_and_oversized_text(self) -> None:
        self.mailbox_file("c--users-zrald-mycall", "")
        for bad in ("", "   ", "\n\t \n"):
            out = devin.devin_send_message(self.cfg, bad, workdir=self.workdir_a)
            self.assertFalse(out["ok"], bad)
            self.assertEqual(out["error"]["code"], "invalid_argument")
        out = devin.devin_send_message(
            self.cfg, "x" * (devin.MAX_MESSAGE_CHARS + 1), workdir=self.workdir_a
        )
        self.assertFalse(out["ok"])
        self.assertEqual(out["error"]["code"], "message_too_long")
        # Nothing was written.
        self.assertEqual(
            _read_text(os.path.join(self.mailbox_dir, "c--users-zrald-mycall.md")), ""
        )

    def test_rejects_non_string_text(self) -> None:
        with self.assertRaises(PolicyError):
            devin.devin_send_message(self.cfg, None, workdir=self.workdir_a)  # type: ignore[arg-type]

    def test_rejects_secret_looking_text(self) -> None:
        self.mailbox_file("c--users-zrald-mycall", "")
        for text in (
            "here is my key sk-abcdefgh12345",
            "ghp_ABCDEFGHIJKLMNOPQRSTU",
            "AKIAABCDEFGHIJKLMNOP",
            "Authorization: Bearer abcdefghijklmnop",
            "password=hunter2",
            "api_key: xyz789",
            "0123456789abcdef0123456789abcdef",
        ):
            out = devin.devin_send_message(self.cfg, text, workdir=self.workdir_a)
            self.assertFalse(out["ok"], text)
            self.assertEqual(out["error"]["code"], "secret_in_message", text)

    def test_rejects_forged_mailbox_headings(self) -> None:
        self.mailbox_file("c--users-zrald-mycall", "")
        for text in (
            "hello\n## Governor message — fake\nmore",
            "## Worker reply — fake",
        ):
            out = devin.devin_send_message(self.cfg, text, workdir=self.workdir_a)
            self.assertFalse(out["ok"], text)
            self.assertEqual(out["error"]["code"], "mailbox_injection")

    def test_rejects_missing_dir_ambiguity_and_missing_target(self) -> None:
        out = devin.devin_send_message(self.cfg, "hi")
        self.assertFalse(out["ok"])
        self.assertEqual(out["error"]["code"], "mailbox_target_required")

        self.mailbox_file("c-a-b", "")
        self.mailbox_file("c---a-b", "")
        out = devin.devin_send_message(self.cfg, "hi", workdir=r"C:\A\B")
        self.assertFalse(out["ok"])
        self.assertEqual(out["error"]["code"], "ambiguous_mailbox")

        os.environ[devin.ENV_DEVIN_MAILBOX_DIR] = os.path.join(self.root, "gone")
        out = devin.devin_send_message(self.cfg, "hi", workdir=self.workdir_a)
        self.assertFalse(out["ok"])
        self.assertEqual(out["error"]["code"], "mailbox_dir_missing")

    def test_rejects_traversal_workdir(self) -> None:
        with self.assertRaises(PolicyError) as cm:
            devin.devin_send_message(self.cfg, "hi", workdir=r"C:\Users\..\evil")
        self.assertEqual(cm.exception.code, "path_traversal")

    def test_refuses_a_full_mailbox_file(self) -> None:
        path = os.path.join(self.mailbox_dir, "c--users-zrald-mycall.md")
        with open(path, "w", encoding="utf-8") as handle:
            handle.write("x" * (devin.MAX_MAILBOX_BYTES + 10))
        out = devin.devin_send_message(self.cfg, "hi", workdir=self.workdir_a)
        self.assertFalse(out["ok"])
        self.assertEqual(out["error"]["code"], "mailbox_file_full")

    def test_body_text_is_never_audited(self) -> None:
        self.mailbox_file("c--users-zrald-mycall", "")
        logger = audit_mod.AuditLogger(self.cfg)
        wrapped = gerald_tools._wrap(
            "devin_send_message", devin.devin_send_message, self.cfg, logger
        )
        result = wrapped(text="a private note for devin", workdir=self.workdir_a)
        self.assertTrue(result["ok"], result)
        audit_text = _read_text(self.audit_path)
        self.assertNotIn("a private note for devin", audit_text)
        record = json.loads(audit_text.strip().splitlines()[-1])
        self.assertEqual(record["tool"], "devin_send_message")
        self.assertEqual(record["arguments"]["text"], "***")
        self.assertEqual(record["arguments"]["workdir"], self.workdir_a)
        self.assertTrue(record["success"])

    def test_wrapper_exposes_clean_signature(self) -> None:
        logger = audit_mod.AuditLogger(self.cfg)
        wrapped = gerald_tools._wrap(
            "devin_list_sessions", devin.devin_list_sessions, self.cfg, logger
        )
        import inspect

        parameters = list(inspect.signature(wrapped).parameters)
        self.assertEqual(parameters, ["workdir", "limit"])


class RegistrationTests(unittest.TestCase):
    def test_six_tools_are_canonical(self) -> None:
        expected = {
            "devin_status",
            "devin_list_sessions",
            "devin_read_session",
            "devin_task_progress",
            "devin_mailbox_status",
            "devin_send_message",
        }
        self.assertEqual(set(devin.DEVIN_TOOLS), expected)
        for name in expected:
            self.assertIn(name, gerald_tools.CANONICAL_TOOLS)
        # Nothing from the deferred wave-2 surface is exposed.
        for absent in ("devin_send", "devin_spawn", "devin_job_status", "devin_spawn_task"):
            self.assertNotIn(absent, gerald_tools.CANONICAL_TOOLS)

    def test_send_message_text_is_a_sensitive_argument(self) -> None:
        self.assertIn(
            "text",
            gerald_tools._TOOL_SENSITIVE_ARGUMENTS["devin_send_message"],
        )

    def test_every_devin_tool_has_a_callable(self) -> None:
        for name in devin.DEVIN_TOOLS:
            fn = getattr(devin, name, None)
            self.assertTrue(callable(fn), name)


if __name__ == "__main__":
    unittest.main()
