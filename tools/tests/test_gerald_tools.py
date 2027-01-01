"""Unit tests for the Gerald computer-tool package.

Run with::

    python -m unittest discover -s tools/tests
"""

from __future__ import annotations

import json
import os
import shutil
import sys
import tempfile
import unittest

_TOOLS_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
if _TOOLS_DIR not in sys.path:
    sys.path.insert(0, _TOOLS_DIR)

from gerald_tools import CANONICAL_TOOLS, _files, _search, _processes, _terminal, audit as audit_mod  # noqa: E402
from gerald_tools.policy import PolicyConfig, PolicyError, redact_arguments, redact_text  # noqa: E402


class _Base(unittest.TestCase):
    def setUp(self) -> None:
        self.root = tempfile.mkdtemp(prefix="gerald_test_")
        self.outside = tempfile.mkdtemp(prefix="gerald_outside_")
        self.audit_path = os.path.join(self.root, "audit", "audit.jsonl")
        self.cfg = PolicyConfig(
            allowed_roots=(self.root,),
            audit_log_path=self.audit_path,
            audit_enabled=True,
            screenshot_dir=os.path.join(self.root, "shots"),
            shell_timeout_s=10,
        )

    def tearDown(self) -> None:
        shutil.rmtree(self.root, ignore_errors=True)
        shutil.rmtree(self.outside, ignore_errors=True)

    def path(self, *parts: str) -> str:
        return os.path.join(self.root, *parts)


_CORE_TOOLS = {
    "fs_list_directory", "fs_read_file", "fs_write_file", "fs_append_file",
    "fs_edit_file", "fs_create_directory", "fs_move_path", "fs_copy_path",
    "fs_delete_path", "fs_find_files", "fs_search_text", "fs_get_metadata",
    "shell_run_command",
            "shell_start",
            "shell_jobs",
            "shell_output",
            "shell_wait",
            "shell_kill",
            "app_open", "proc_list", "proc_kill", "sys_info",
    "clipboard_read", "clipboard_write", "screen_size", "screen_screenshot",
    "win_list", "win_focus", "win_close", "screen_work_area", "win_get",
    "win_move_resize", "win_show_state", "win_snap", "desktop_arrange",
    "win_move_to_monitor",
    "input_mouse_move",
    "input_mouse_click", "input_mouse_click_series", "input_mouse_click_parallel",
    "input_mouse_scroll", "input_type_text",
    "input_press_key", "input_hotkey", "ui_snapshot", "desktop_observe",
    # wave C: desktop wait + Set-of-Marks screenshot tool
    "desktop_wait_state", "screen_marks",
}

_BROWSER_TOOLS = {
    "browser_status", "browser_observe", "browser_list_tabs", "browser_get_active_tab",
    "browser_get_page_content", "browser_find_elements", "browser_screenshot",
    "browser_wait_for", "browser_wait_state", "browser_pair", "browser_setup", "browser_silent",
    "browser_open_tab",
    "browser_navigate", "browser_search", "browser_switch_tab", "browser_scroll",
    "browser_click", "browser_type_text", "browser_press_key", "browser_close_tab",
    "browser_evaluate_script",
    "browser_list_windows", "browser_get_window", "browser_get_tab_metrics",
    "browser_window_update", "browser_window_create", "browser_detach_tabs",
    "browser_move_tab", "browser_focus_window", "browser_restore_windows",
    "browser_window_close", "browser_workspace_arrange",
}

_MEMORY_TOOLS = {
    "memory_status", "memory_append_entry", "memory_read_recent",
    "memory_write_daily_summary", "memory_update_current",
}


_DEVIN_TOOLS = {
    "devin_status", "devin_list_sessions", "devin_read_session",
    "devin_task_progress", "devin_mailbox_status", "devin_send_message",
    "devin_sessions", "devin_send_to_session", "devin_spawn_session",
}


_VISION_TOOLS = {"view_image", "view_images"}


_TOOLFORGE_TOOLS = {
    "toolforge_create", "toolforge_remove", "toolforge_list",
    "toolforge_record", "toolforge_replay",
}


#: Wave-C tools (catalog 85 -> 90): state waits are reads, screen_marks writes
#: only into allowed roots (screenshot group), record is approval-gated and
#: replay is allow-by-default.
_WAVE_C_TOOLS = {
    "browser_wait_state", "desktop_wait_state", "screen_marks",
    "toolforge_record", "toolforge_replay",
}


class CanonicalToolTests(unittest.TestCase):
    def test_canonical_names_exact(self) -> None:
        expected = (
            _CORE_TOOLS
            | _BROWSER_TOOLS
            | _MEMORY_TOOLS
            | _DEVIN_TOOLS
            | _VISION_TOOLS
            | _TOOLFORGE_TOOLS
        )
        self.assertEqual(set(CANONICAL_TOOLS), expected)
        self.assertEqual(len(CANONICAL_TOOLS), len(expected))
        self.assertEqual(len(CANONICAL_TOOLS), 102)
        self.assertEqual(len(_CORE_TOOLS), 48)
        self.assertEqual(len(_BROWSER_TOOLS), 33)
        self.assertEqual(len(_MEMORY_TOOLS), 5)
        self.assertEqual(len(_DEVIN_TOOLS), 9)
        self.assertEqual(len(_VISION_TOOLS), 2)
        self.assertEqual(len(_TOOLFORGE_TOOLS), 5)
        # Wave C landed as one contiguous block of 5 names.
        from gerald_tools import WAVE_C_TOOLS

        self.assertEqual(set(WAVE_C_TOOLS), _WAVE_C_TOOLS)
        for name in _WAVE_C_TOOLS:
            self.assertIn(name, CANONICAL_TOOLS, name)
        # No bare provider web-search tool and no duplicate names.
        self.assertFalse(any("web" in n or n == "search_web" for n in CANONICAL_TOOLS))
        self.assertEqual(len(set(CANONICAL_TOOLS)), len(CANONICAL_TOOLS))


class PolicyTests(_Base):
    def test_outside_root_rejected(self) -> None:
        target = os.path.join(self.outside, "evil.txt")
        with self.assertRaises(PolicyError) as cm:
            self.cfg.resolve_path(target, allow_missing_leaf=True)
        self.assertEqual(cm.exception.code, "path_not_allowed")

    def test_relative_path_rejected(self) -> None:
        with self.assertRaises(PolicyError) as cm:
            self.cfg.resolve_path("relative.txt", allow_missing_leaf=True)
        self.assertEqual(cm.exception.code, "path_not_absolute")

    def test_inside_root_allowed(self) -> None:
        resolved = self.cfg.resolve_path(self.path("a", "b.txt"), allow_missing_leaf=True)
        self.assertTrue(resolved.lower().startswith(os.path.realpath(self.root).lower()))

    def test_case_insensitive_allowed(self) -> None:
        upper = self.path("Sub", "File.TXT").upper()
        resolved = self.cfg.resolve_path(upper, allow_missing_leaf=True)
        self.assertIn("FILE.TXT", resolved.upper())

    def test_symlink_escape_rejected(self) -> None:
        link = self.path("escape")
        try:
            os.symlink(self.outside, link, target_is_directory=True)
        except (OSError, NotImplementedError):
            self.skipTest("symlinks unavailable")
        with self.assertRaises(PolicyError) as cm:
            self.cfg.resolve_path(os.path.join(link, "x.txt"), allow_missing_leaf=True)
        self.assertIn(cm.exception.code, {"path_not_allowed", "path_protected"})

    def test_protected_git_rejected(self) -> None:
        with self.assertRaises(PolicyError) as cm:
            self.cfg.resolve_path(self.path("repo", ".git", "config"), allow_missing_leaf=True)
        self.assertEqual(cm.exception.code, "path_protected")

    def test_protected_system_paths_rejected(self) -> None:
        with self.assertRaises(PolicyError) as cm:
            self.cfg.resolve_path(r"C:\Windows\System32\drivers\etc\hosts")
        self.assertIn(cm.exception.code, {"path_not_allowed", "path_protected", "path_not_found"})

    def test_protected_credential_filename(self) -> None:
        with self.assertRaises(PolicyError) as cm:
            self.cfg.resolve_path(self.path("id_rsa"), allow_missing_leaf=True)
        self.assertEqual(cm.exception.code, "path_protected")

    def test_redaction(self) -> None:
        redacted = redact_text("api_key=sk-abcdefgh12345")
        self.assertIn("***", redacted)
        self.assertNotIn("sk-abcdefgh12345", redacted)
        self.assertNotIn("hunter2", json.dumps(redact_arguments({"password": "hunter2", "path": "x"})))
        self.assertEqual(redact_arguments({"path": "x", "token": "abc"})["token"], "***")

    def test_env_filter(self) -> None:
        env = {"PATH": "C:/x", "API_TOKEN": "secret", "MY_KEY": "k", "USERPROFILE": "C:/u"}
        clean = PolicyConfig.scrub_env(env)
        self.assertIn("PATH", clean)
        self.assertIn("USERPROFILE", clean)
        self.assertNotIn("API_TOKEN", clean)
        self.assertNotIn("MY_KEY", clean)


class FilesTests(_Base):
    def test_write_refuses_overwrite(self) -> None:
        target = self.path("a.txt")
        r1 = _files.fs_write_file(self.cfg, target, "one")
        self.assertEqual(r1["bytes_written"], 3)
        with self.assertRaises(PolicyError) as cm:
            _files.fs_write_file(self.cfg, target, "two")
        self.assertEqual(cm.exception.code, "file_exists")
        r2 = _files.fs_write_file(self.cfg, target, "two", overwrite=True)
        self.assertEqual(r2["bytes_written"], 3)
        self.assertEqual(_files.fs_read_file(self.cfg, target)["text"], "two")

    def test_append_and_edit(self) -> None:
        target = self.path("b.txt")
        _files.fs_write_file(self.cfg, target, "alpha\n")
        _files.fs_append_file(self.cfg, target, "beta\n")
        self.assertEqual(_files.fs_read_file(self.cfg, target)["text"], "alpha\nbeta\n")
        _files.fs_edit_file(self.cfg, target, "beta", "gamma")
        self.assertEqual(_files.fs_read_file(self.cfg, target)["text"], "alpha\ngamma\n")
        with self.assertRaises(PolicyError) as cm:
            _files.fs_edit_file(self.cfg, target, "missing", "x")
        self.assertEqual(cm.exception.code, "text_not_found")

    def test_edit_ambiguous(self) -> None:
        target = self.path("c.txt")
        _files.fs_write_file(self.cfg, target, "x x x")
        with self.assertRaises(PolicyError) as cm:
            _files.fs_edit_file(self.cfg, target, "x", "y")
        self.assertEqual(cm.exception.code, "ambiguous_edit")
        _files.fs_edit_file(self.cfg, target, "x", "y", replace_all=True)
        self.assertEqual(_files.fs_read_file(self.cfg, target)["text"], "y y y")

    def test_read_bounds(self) -> None:
        target = self.path("big.txt")
        _files.fs_write_file(self.cfg, target, "a" * 5000)
        r = _files.fs_read_file(self.cfg, target, max_bytes=100)
        self.assertTrue(r["truncated"])
        self.assertEqual(len(r["text"]), 100)

    def test_list_and_metadata(self) -> None:
        os.makedirs(self.path("sub"))
        _files.fs_write_file(self.cfg, self.path("sub", "f.txt"), "hi")
        listing = _files.fs_list_directory(self.cfg, self.root)
        names = [e["name"] for e in listing["entries"]]
        self.assertIn("sub", names)
        meta = _files.fs_get_metadata(self.cfg, self.path("sub", "f.txt"))
        self.assertEqual(meta["kind"], "file")
        self.assertEqual(meta["size"], 2)

    def test_create_move_copy_delete(self) -> None:
        _files.fs_create_directory(self.cfg, self.path("d1"))
        _files.fs_write_file(self.cfg, self.path("d1", "f.txt"), "data")
        _files.fs_move_path(self.cfg, self.path("d1", "f.txt"), self.path("d1", "g.txt"))
        self.assertTrue(os.path.exists(self.path("d1", "g.txt")))
        _files.fs_copy_path(self.cfg, self.path("d1", "g.txt"), self.path("d1", "h.txt"))
        self.assertEqual(_files.fs_read_file(self.cfg, self.path("d1", "h.txt"))["text"], "data")
        _files.fs_delete_path(self.cfg, self.path("d1", "h.txt"))
        self.assertFalse(os.path.exists(self.path("d1", "h.txt")))
        with self.assertRaises(PolicyError):
            _files.fs_delete_path(self.cfg, self.root, recursive=True)

    def test_move_refuses_existing_destination(self) -> None:
        _files.fs_write_file(self.cfg, self.path("s.txt"), "s")
        _files.fs_write_file(self.cfg, self.path("d.txt"), "d")
        with self.assertRaises(PolicyError) as cm:
            _files.fs_move_path(self.cfg, self.path("s.txt"), self.path("d.txt"))
        self.assertEqual(cm.exception.code, "destination_exists")


class SearchTests(_Base):
    def setUp(self) -> None:
        super().setUp()
        os.makedirs(self.path("proj"))
        _files.fs_write_file(self.cfg, self.path("proj", "alpha.py"), "def foo():\n    return 1\n")
        _files.fs_write_file(self.cfg, self.path("proj", "beta.txt"), "foo bar\nFOO baz\n")

    def test_find_files(self) -> None:
        r = _search.fs_find_files(self.cfg, self.root, pattern="*.py")
        names = [os.path.basename(x["path"]) for x in r["results"]]
        self.assertEqual(names, ["alpha.py"])

    def test_search_text_case_insensitive(self) -> None:
        r = _search.fs_search_text(self.cfg, self.root, query="foo")
        paths = {os.path.basename(m["path"]) for m in r["results"]}
        self.assertEqual(paths, {"alpha.py", "beta.txt"})

    def test_search_text_regex_and_case(self) -> None:
        r = _search.fs_search_text(self.cfg, self.root, query="FOO", case_sensitive=True)
        lines = [m["line"] for m in r["results"]]
        self.assertEqual(lines, [2])

    def test_search_outside_root_rejected(self) -> None:
        with self.assertRaises(PolicyError):
            _search.fs_search_text(self.cfg, self.outside, query="x")


class TerminalTests(_Base):
    def test_denied_commands(self) -> None:
        for cmd in ("rm -rf /", "format c:", "reg delete HKLM\\x", "shutdown /s", "del /s /q *"):
            with self.assertRaises(PolicyError) as cm:
                _terminal.shell_run_command(self.cfg, command=cmd)
            self.assertEqual(cm.exception.code, "command_denied", cmd)

    def test_argv_denied_executable(self) -> None:
        with self.assertRaises(PolicyError) as cm:
            _terminal.shell_run_command(self.cfg, argv=["format.com", "c:"])
        self.assertEqual(cm.exception.code, "command_denied")

    def test_cwd_outside_root_rejected(self) -> None:
        with self.assertRaises(PolicyError) as cm:
            _terminal.shell_run_command(self.cfg, argv=["cmd", "/c", "echo", "x"], cwd=self.outside)
        self.assertEqual(cm.exception.code, "path_not_allowed")

    def test_argv_execution(self) -> None:
        r = _terminal.shell_run_command(self.cfg, argv=[sys.executable, "-c", "print('hello-gerald')"])
        self.assertEqual(r["returncode"], 0)
        self.assertFalse(r["timed_out"])
        self.assertIn("hello-gerald", r["stdout"])

    def test_timeout(self) -> None:
        r = _terminal.shell_run_command(
            self.cfg,
            argv=[sys.executable, "-c", "import time; time.sleep(10)"],
            timeout_s=1,
        )
        self.assertTrue(r["timed_out"])


class ProcessAndAuditTests(_Base):
    def test_sys_info(self) -> None:
        info = _processes.sys_info(self.cfg)
        self.assertIn("platform", info)
        self.assertEqual(info["allowed_roots"], [os.path.realpath(self.root)])

    def test_proc_list(self) -> None:
        r = _processes.proc_list(self.cfg, max_results=20)
        self.assertGreater(r["count"], 0)
        self.assertLessEqual(r["count"], 20)

    def test_proc_kill_protected_pid(self) -> None:
        with self.assertRaises(PolicyError):
            _processes.proc_kill(self.cfg, os.getpid())

    def test_audit_logged_redacted(self) -> None:
        logger = audit_mod.AuditLogger(self.cfg)
        logger.log("fs_read_file", {"path": self.path("x"), "token": "abc123"}, success=False,
                   error_code="path_not_found", error_message="nope")
        with open(self.audit_path, encoding="utf-8") as handle:
            line = handle.readline()
        record = json.loads(line)
        self.assertEqual(record["tool"], "fs_read_file")
        self.assertFalse(record["success"])
        self.assertEqual(record["error_code"], "path_not_found")
        self.assertEqual(record["arguments"]["token"], "***")
        self.assertNotIn("abc123", line)
        self.assertIn("ts", record)


class BrowserContractWordingTests(unittest.TestCase):
    """MCP-facing wording must describe current-browser mode + managed fallback."""

    def _init_source(self) -> str:
        import gerald_tools

        with open(gerald_tools.__file__, encoding="utf-8") as handle:
            return handle.read()

    def test_descriptions_describe_current_browser_and_managed_fallback(self) -> None:
        source = self._init_source()
        self.assertIn("current/default browser", source)
        self.assertIn("GERALD_BROWSER_TARGET=managed", source)
        self.assertIn("current_browser_not_paired", source)
        # The old default-managed wording must be gone.
        self.assertNotIn("auto-pairs its own managed browser", source)
        self.assertNotIn("Ensure Gerald's managed browser profile is running", source)

    def test_setup_helper_is_registered_and_described(self) -> None:
        source = self._init_source()
        self.assertIn('"browser_setup"', source)
        self.assertIn("browser_setup", source)
        # Registered with the guarded-write description mentioning the guide
        # and the fact that the token is never copied/returned.
        self.assertIn("one-time browser extension setup helper", source)
        self.assertIn("never the token", source)
        # Server instructions mention the setup helper and browser_setup.
        self.assertIn("one-time setup helper", source)
        self.assertIn("call browser_setup", source)
        from gerald_tools import browser

        self.assertIn("browser_setup", browser.LOCAL_BROWSER_TOOLS)
        self.assertTrue(callable(browser.browser_setup))

    def test_policy_setup_assist_default_and_env(self) -> None:
        from gerald_tools.policy import PolicyConfig, default_browser_setup_guide_path

        self.assertTrue(PolicyConfig.from_env({}).browser_setup_assist)
        self.assertFalse(
            PolicyConfig.from_env({"GERALD_BROWSER_SETUP_ASSIST": "0"}).browser_setup_assist
        )
        # The guide lives next to the token file, deterministically (setup.html).
        state_dir = os.path.join(tempfile.mkdtemp(prefix="gerald_setup_guide_"), "browser_bridge")
        try:
            token_file = os.path.join(state_dir, "token.txt")
            cfg = PolicyConfig(browser_token_file=token_file)
            self.assertEqual(
                cfg.browser_setup_guide(),
                os.path.join(state_dir, "setup.html"),
            )
            explicit = default_browser_setup_guide_path(token_file=token_file)
            self.assertEqual(explicit, os.path.join(state_dir, "setup.html"))
        finally:
            shutil.rmtree(os.path.dirname(state_dir), ignore_errors=True)
        self.assertEqual(
            default_browser_setup_guide_path({"LOCALAPPDATA": r"C:\Users\z\AppData\Local"}),
            os.path.join(r"C:\Users\z\AppData\Local", "Gerald", "browser_bridge", "setup.html"),
        )

    def test_current_hint_fits_the_auto_pair_clip_and_ends_complete(self) -> None:
        from gerald_tools import browser, browser_pairing as bp

        hint = bp._HINTS[bp.REASON_CURRENT_BROWSER_NOT_PAIRED]
        self.assertLess(len(hint), 300)
        pair = {
            "outcome": "failed",
            "reason": bp.REASON_CURRENT_BROWSER_NOT_PAIRED,
            "hint": hint,
        }
        view = browser._auto_pair_view(pair)
        # Not clipped mid-word: the whole short hint reaches the model.
        self.assertEqual(view["hint"], hint)
        self.assertTrue(view["hint"].rstrip().endswith("separate browser profile"))
        self.assertIn("current/default browser", view["hint"])
        self.assertIn("load it there once", view["hint"])


class DesktopDegradationTests(_Base):
    def test_ui_snapshot_without_pywinauto(self) -> None:
        try:
            import pywinauto  # type: ignore  # noqa: F401
            self.skipTest("pywinauto installed")
        except Exception:
            pass
        from gerald_tools import desktop as _desktop

        if os.name != "nt":
            self.skipTest("windows only")
        with self.assertRaises(PolicyError) as cm:
            _desktop.ui_snapshot(self.cfg)
        self.assertEqual(cm.exception.code, "dependency_missing")


if __name__ == "__main__":
    unittest.main()
