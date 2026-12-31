"""Unit tests for the daily memory/context tools (``gerald_tools.memory``)."""

from __future__ import annotations

import datetime as _dt
import os
import shutil
import sys
import tempfile
import unittest

_TOOLS_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
if _TOOLS_DIR not in sys.path:
    sys.path.insert(0, _TOOLS_DIR)

from gerald_tools import memory  # noqa: E402
from gerald_tools.policy import PolicyConfig, PolicyError  # noqa: E402


class FakeClock:
    """Deterministic clock for date-rollover tests."""

    def __init__(self, moment: _dt.datetime) -> None:
        self.moment = moment

    def now(self) -> _dt.datetime:
        return self.moment

    def advance(self, **delta) -> None:
        self.moment = self.moment + _dt.timedelta(**delta)


class _Base(unittest.TestCase):
    def setUp(self) -> None:
        self.root = tempfile.mkdtemp(prefix="gerald_memory_test_")
        self.outside = tempfile.mkdtemp(prefix="gerald_memory_outside_")
        self.context = os.path.join(self.root, "Gerald Context")
        self.cfg = PolicyConfig(
            allowed_roots=(self.root,),
            audit_enabled=False,
            context_dir=self.context,
        )
        self.clock = FakeClock(_dt.datetime(2026, 5, 15, 9, 30, 0))
        memory.set_clock(self.clock)

    def tearDown(self) -> None:
        memory.set_clock(None)
        shutil.rmtree(self.root, ignore_errors=True)
        shutil.rmtree(self.outside, ignore_errors=True)

    def daily(self, day: str) -> str:
        return os.path.join(self.context, f"{day}.md")

    def read(self, *parts: str) -> str:
        with open(os.path.join(self.context, *parts), encoding="utf-8") as handle:
            return handle.read()


class LayoutTests(_Base):
    def test_status_before_any_write(self) -> None:
        status = memory.memory_status(self.cfg)
        self.assertTrue(status["ok"])
        self.assertEqual(status["today"], "2026-05-15")
        self.assertFalse(status["exists"])
        self.assertFalse(status["today_exists"])
        self.assertEqual(status["daily_files"], [])
        self.assertTrue(status["today_file"].endswith(os.path.join("Gerald Context", "2026-05-15.md")))
        # Reading before anything exists is honest, not an error.
        recent = memory.memory_read_recent(self.cfg)
        self.assertTrue(recent["ok"])
        self.assertIsNone(recent["current"])
        self.assertEqual(recent["daily"], [])
        # Nothing was created just by reading.
        self.assertFalse(os.path.isdir(self.context))

    def test_append_creates_folder_and_daily_file(self) -> None:
        self.assertFalse(os.path.isdir(self.context))
        result = memory.memory_append_entry(
            self.cfg, "user_request", "Open the Gerald docs and summarise them", tags=["browser", "docs"]
        )
        self.assertTrue(result["ok"])
        self.assertTrue(result["created"])
        self.assertEqual(result["date"], "2026-05-15")
        self.assertIn("2026-05-15.md", result["path"])
        text = self.read("2026-05-15.md")
        self.assertIn("# Gerald daily context — 2026-05-15", text)
        self.assertIn("2026-05-15T09:30:00", text)
        self.assertIn("[user_request]", text)
        self.assertIn("tags: browser, docs", text)
        self.assertIn("Open the Gerald docs and summarise them", text)

    def test_append_is_additive(self) -> None:
        memory.memory_append_entry(self.cfg, "user_request", "first entry")
        self.clock.advance(minutes=5)
        second = memory.memory_append_entry(self.cfg, "assistant_reply", "second entry")
        self.assertFalse(second["created"])
        text = self.read("2026-05-15.md")
        self.assertIn("first entry", text)
        self.assertIn("second entry", text)
        self.assertLess(text.index("first entry"), text.index("second entry"))
        self.assertEqual(text.count("# Gerald daily context — 2026-05-15"), 1)

    def test_date_rollover_creates_new_file(self) -> None:
        memory.memory_append_entry(self.cfg, "user_request", "day one work")
        self.clock.advance(days=1)
        result = memory.memory_append_entry(self.cfg, "user_request", "day two work")
        self.assertTrue(result["created"])
        self.assertTrue(result["path"].endswith("2026-05-16.md"))
        self.assertIn("day one work", self.read("2026-05-15.md"))
        self.assertNotIn("day two work", self.read("2026-05-15.md"))
        self.assertIn("day two work", self.read("2026-05-16.md"))
        self.assertIn("# Gerald daily context — 2026-05-16", self.read("2026-05-16.md"))

    def test_explicit_date_and_validation(self) -> None:
        result = memory.memory_append_entry(self.cfg, "note", "backfilled", date="2026-05-01")
        self.assertTrue(result["path"].endswith("2026-05-01.md"))
        with self.assertRaises(PolicyError):
            memory.memory_append_entry(self.cfg, "note", "x", date="2026-13-40")
        with self.assertRaises(PolicyError):
            memory.memory_append_entry(self.cfg, "note", "x", date="not-a-date")
        with self.assertRaises(PolicyError):
            memory.memory_append_entry(self.cfg, "Bad Kind!", "x")
        with self.assertRaises(PolicyError):
            memory.memory_append_entry(self.cfg, "note", "   ")

    def test_context_dir_must_stay_inside_allowed_roots(self) -> None:
        cfg = PolicyConfig(
            allowed_roots=(self.root,),
            audit_enabled=False,
            context_dir=os.path.join(self.outside, "Gerald Context"),
        )
        with self.assertRaises(PolicyError) as cm:
            memory.memory_append_entry(cfg, "note", "escape attempt")
        self.assertEqual(cm.exception.code, "path_not_allowed")
        with self.assertRaises(PolicyError):
            memory.memory_status(cfg)

    def test_status_lists_recent_daily_files(self) -> None:
        for day in ("2026-05-13", "2026-05-14", "2026-05-15"):
            memory.memory_append_entry(self.cfg, "note", f"work on {day}", date=day)
        status = memory.memory_status(self.cfg)
        self.assertEqual(status["daily_files"], ["2026-05-13", "2026-05-14", "2026-05-15"])
        self.assertEqual(status["daily_file_count"], 3)
        self.assertEqual(status["latest_date"], "2026-05-15")


class BoundsAndRedactionTests(_Base):
    def test_secret_values_are_redacted(self) -> None:
        memory.memory_append_entry(
            self.cfg,
            "note",
            "api_key=sk-abcdefgh12345678 and password: hunter2 and Bearer abc.def.ghi",
        )
        text = self.read("2026-05-15.md")
        self.assertNotIn("sk-abcdefgh12345678", text)
        self.assertNotIn("hunter2", text)
        self.assertNotIn("abc.def.ghi", text)
        self.assertIn("***", text)

    def test_base64_and_data_uri_blobs_are_stripped(self) -> None:
        # "Zq"*250 is valid base64 alphabet but not hex, so it is the blob rule
        # (not the generic hex secret rule) that has to catch it.
        blob = "Zq" * 250
        data_uri = "data:image/png;base64," + ("Q" * 200)
        memory.memory_append_entry(
            self.cfg, "note", f"screenshot payload {blob} and {data_uri}"
        )
        text = self.read("2026-05-15.md")
        self.assertNotIn(blob, text)
        self.assertNotIn("Q" * 200, text)
        self.assertIn("[blob-omitted]", text)
        self.assertIn("[binary-data-omitted]", text)
        self.assertIn("screenshot payload", text)

    def test_entry_length_bounded(self) -> None:
        result = memory.memory_append_entry(self.cfg, "note", "word " * 4_000)
        self.assertTrue(result["ok"])
        self.assertLessEqual(result["chars_written"], memory.MAX_ENTRY_CHARS + 200)
        text = self.read("2026-05-15.md")
        self.assertLess(len(text), memory.MAX_ENTRY_CHARS + 300)

    def test_daily_file_growth_capped(self) -> None:
        # Fill the daily file past the cap.
        os.makedirs(self.context, exist_ok=True)
        with open(self.daily("2026-05-15"), "w", encoding="utf-8") as handle:
            handle.write("# big\n" + ("x" * (memory.MAX_DAILY_FILE_BYTES + 10)))
        with self.assertRaises(PolicyError) as cm:
            memory.memory_append_entry(self.cfg, "note", "one more entry")
        self.assertEqual(cm.exception.code, "daily_file_full")

    def test_read_recent_is_bounded_and_redacts(self) -> None:
        # Words separated by spaces: a single long run would be blob-stripped
        # rather than exercised as ordinary text.
        memory.memory_append_entry(
            self.cfg, "note", "token=supersecretvalue " + ("lorem ipsum " * 400)
        )
        recent = memory.memory_read_recent(self.cfg, days=1, max_chars=800)
        self.assertTrue(recent["ok"])
        self.assertLessEqual(len(recent["daily"][0]["text"]), 800)
        self.assertTrue(recent["daily"][0]["truncated"])
        self.assertNotIn("supersecretvalue", str(recent))

    def test_read_recent_reads_current_and_multiple_days(self) -> None:
        memory.memory_append_entry(self.cfg, "note", "older work", date="2026-05-13")
        memory.memory_append_entry(self.cfg, "note", "newer work", date="2026-05-14")
        memory.memory_append_entry(self.cfg, "note", "latest work", date="2026-05-15")
        memory.memory_update_current(self.cfg, "Gerald is helping with the browser tools.")
        recent = memory.memory_read_recent(self.cfg, days=2)
        self.assertIn("browser tools", recent["current"]["text"])
        dates = [entry["date"] for entry in recent["daily"]]
        self.assertEqual(dates, ["2026-05-14", "2026-05-15"])
        self.assertIn("newer work", recent["daily"][0]["text"])
        self.assertIn("latest work", recent["daily"][1]["text"])

    def test_read_recent_days_are_capped(self) -> None:
        for day in range(1, 25):
            memory.memory_append_entry(
                self.cfg, "note", f"work {day}", date=f"2026-04-{day:02d}"
            )
        recent = memory.memory_read_recent(self.cfg, days=999)
        self.assertLessEqual(len(recent["daily"]), memory.MAX_READ_DAYS)
        with self.assertRaises(PolicyError):
            memory.memory_read_recent(self.cfg, days="many")  # type: ignore[arg-type]


class SummaryAndCurrentTests(_Base):
    def test_write_daily_summary(self) -> None:
        result = memory.memory_write_daily_summary(
            self.cfg,
            "Gerald searched the web and summarised three pages.",
            highlights=["browser_search ran", "no errors"],
        )
        self.assertTrue(result["ok"])
        self.assertIn(os.path.join("summaries", "2026-05-15.md"), result["path"])
        text = self.read("summaries", "2026-05-15.md")
        self.assertIn("# Gerald daily summary — 2026-05-15", text)
        self.assertIn("## Highlights", text)
        self.assertIn("- browser_search ran", text)
        # Re-writing the summary replaces it (atomic), it is not appended.
        memory.memory_write_daily_summary(self.cfg, "Updated summary.")
        text = self.read("summaries", "2026-05-15.md")
        self.assertIn("Updated summary.", text)
        self.assertNotIn("summarised three pages", text)

    def test_summary_redacts_and_validates(self) -> None:
        memory.memory_write_daily_summary(self.cfg, "leaked token=abcdef123456 here")
        self.assertNotIn("abcdef123456", self.read("summaries", "2026-05-15.md"))
        with self.assertRaises(PolicyError):
            memory.memory_write_daily_summary(self.cfg, "  ")

    def test_update_current_replace_and_append(self) -> None:
        first = memory.memory_update_current(self.cfg, "Today: browser work.")
        self.assertTrue(first["ok"])
        self.assertEqual(first["mode"], "replace")
        self.assertIn("Today: browser work.", self.read("CURRENT.md"))
        second = memory.memory_update_current(self.cfg, "Later: memory work.", mode="append")
        self.assertEqual(second["mode"], "append")
        text = self.read("CURRENT.md")
        self.assertIn("Today: browser work.", text)
        self.assertIn("Later: memory work.", text)
        memory.memory_update_current(self.cfg, "Only this now.")
        text = self.read("CURRENT.md")
        self.assertIn("Only this now.", text)
        self.assertNotIn("Later: memory work.", text)

    def test_update_current_is_bounded(self) -> None:
        result = memory.memory_update_current(self.cfg, "context note " * 2_000)
        self.assertTrue(result["ok"])
        self.assertTrue(result["bounded"])
        text = self.read("CURRENT.md")
        self.assertLessEqual(len(text), memory.MAX_CURRENT_CHARS)
        self.assertIn("context note", text)

    def test_update_current_mode_validation(self) -> None:
        with self.assertRaises(PolicyError):
            memory.memory_update_current(self.cfg, "x", mode="prepend")
        with self.assertRaises(PolicyError):
            memory.memory_update_current(self.cfg, "   ")


class FailureTests(_Base):
    def test_unwritable_context_dir_returns_os_error(self) -> None:
        # Point the context dir at a *file* so makedirs/resolve fails.
        blocker = os.path.join(self.root, "blocked")
        with open(blocker, "w", encoding="utf-8") as handle:
            handle.write("i am a file")
        cfg = PolicyConfig(
            allowed_roots=(self.root,),
            audit_enabled=False,
            context_dir=os.path.join(blocker, "Gerald Context"),
        )
        with self.assertRaises(PolicyError) as cm:
            memory.memory_append_entry(cfg, "note", "will not work")
        self.assertIn(cm.exception.code, {"os_error", "not_a_directory", "path_not_allowed"})

    def test_write_failure_does_not_leave_partial_current(self) -> None:
        memory.memory_update_current(self.cfg, "stable content")
        original = memory._atomic_write

        def boom(path, content):  # noqa: ANN001
            raise OSError("disk full")

        memory._atomic_write = boom  # type: ignore[assignment]
        try:
            with self.assertRaises(PolicyError) as cm:
                memory.memory_update_current(self.cfg, "new content")
            self.assertEqual(cm.exception.code, "os_error")
        finally:
            memory._atomic_write = original  # type: ignore[assignment]
        # The previous digest is untouched.
        self.assertIn("stable content", self.read("CURRENT.md"))

    def test_status_on_unusable_folder_reports_without_crashing(self) -> None:
        blocker = os.path.join(self.root, "blocked2")
        with open(blocker, "w", encoding="utf-8") as handle:
            handle.write("file")
        cfg = PolicyConfig(
            allowed_roots=(self.root,),
            audit_enabled=False,
            context_dir=os.path.join(blocker, "ctx"),
        )
        # Status is read-only: it reports the folder as missing instead of
        # raising, while an actual write fails with a structured envelope.
        status = memory.memory_status(cfg)
        self.assertTrue(status["ok"])
        self.assertFalse(status["exists"])
        self.assertFalse(status["today_exists"])
        with self.assertRaises(PolicyError) as cm:
            memory.memory_append_entry(cfg, "note", "cannot be written")
        self.assertIn(cm.exception.code, {"os_error", "not_a_directory"})


class ToolTableTests(unittest.TestCase):
    def test_every_canonical_memory_tool_exists(self) -> None:
        from gerald_tools import CANONICAL_TOOLS

        names = {n for n in CANONICAL_TOOLS if n.startswith("memory_")}
        self.assertEqual(names, set(memory.MEMORY_TOOLS))
        for name in names:
            self.assertTrue(callable(getattr(memory, name, None)), name)


if __name__ == "__main__":
    unittest.main()
