"""Record/compile tests for toolforge macros (wave C, ws_c_macros)."""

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

from gerald_tools import macros  # noqa: E402
from gerald_tools import toolforge as _toolforge  # noqa: E402


class _TempMacroDir(unittest.TestCase):
    """Redirect the macro directory into a throwaway folder."""

    def setUp(self) -> None:
        self.tmp = tempfile.mkdtemp(prefix="gerald-macros-")
        self._old = os.environ.get(macros.ENV_MACRO_DIR)
        os.environ[macros.ENV_MACRO_DIR] = self.tmp
        self.addCleanup(self._restore)

    def _restore(self) -> None:
        if self._old is None:
            os.environ.pop(macros.ENV_MACRO_DIR, None)
        else:
            os.environ[macros.ENV_MACRO_DIR] = self._old
        shutil.rmtree(self.tmp, ignore_errors=True)


BROWSER_ELEMENTS = [
    {"ref": "e1@7", "role": "button", "name": "Sign in", "tag": "button"},
    {"ref": "e2@7", "role": "textbox", "name": "Email", "tag": "input"},
    {"ref": "e3@7", "role": "password", "name": "Password", "tag": "input"},
]


class RedactionTests(unittest.TestCase):
    def test_regex_backstop_on_sensitive_keys(self) -> None:
        for key in ("password", "passwd", "pass", "secret", "token", "apiKey",
                    "api_key", "otp", "pin", "code", "cvv", "PASSWORD"):
            args, var_keys = macros.redact_args("browser_navigate", {key: "hunter2"}, step_index=2)
            self.assertEqual(args[key], "{{var:2.%s}}" % key, key)
            self.assertEqual(var_keys, [f"2.{key}"])

    def test_tool_sensitive_arguments_redacted(self) -> None:
        # ``browser_type_text.text`` is in the package's sensitive list.
        args, _ = macros.redact_args(
            "browser_type_text", {"ref": "e1@7", "text": "hunter2"}, step_index=0
        )
        self.assertEqual(args["text"], "{{var:0.text}}")

    def test_one_level_nested_dict_and_list(self) -> None:
        args, _ = macros.redact_args(
            "browser_navigate",
            {"form": {"password": "hunter2", "user": "me"}, "rows": [{"token": "abc"}]},
        )
        self.assertEqual(args["form"]["password"], "***")
        self.assertEqual(args["form"]["user"], "me")
        self.assertEqual(args["rows"][0]["token"], "***")

    def test_password_target_field_text_redacted(self) -> None:
        # The live observe table marks the target field as a password field.
        args, var_keys = macros.redact_args(
            "desktop_type_text", {"text": "hunter2"}, step_index=1, password_target=True
        )
        self.assertEqual(args["text"], "{{var:1.text}}")
        self.assertEqual(var_keys, ["1.text"])

    def test_non_sensitive_text_kept(self) -> None:
        args, var_keys = macros.redact_args("desktop_type_text", {"text": "hello"}, step_index=1)
        self.assertEqual(args["text"], "hello")
        self.assertEqual(var_keys, [])


class SelectorCaptureTests(unittest.TestCase):
    def test_ref_becomes_symbolic_selector(self) -> None:
        recorder = macros.Recorder("login", max_steps=10)
        recorder.note_observe(
            BROWSER_ELEMENTS,
            generation=7,
        )
        step = recorder.record(
            "browser_click", {"ref": "e1@7"}, {"ok": True, "elements": BROWSER_ELEMENTS}
        )
        assert step is not None
        self.assertEqual(step["selector"], {"role": "button", "name": "Sign in", "tag": "button"})
        self.assertEqual(step["recorded_ref"], "e1@7")
        self.assertNotIn("ref", step["args"])
        self.assertFalse(step["fragile"])

    def test_mark_derived_step_is_fragile(self) -> None:
        recorder = macros.Recorder("marks", max_steps=10)
        step = recorder.record("browser_click", {"mark": 3}, {"ok": True})
        assert step is not None
        self.assertTrue(step["fragile"])
        self.assertEqual(step["selector"], {"mark": 3})

    def test_ocr_ref_is_fragile_and_flagged_ocr(self) -> None:
        recorder = macros.Recorder("ocr", max_steps=10)
        elements = [{"ref": "o4", "role": "button", "name": "Save", "source": "ocr"}]
        recorder.note_observe(elements)
        step = recorder.record("browser_click", {"ref": "o4"}, {"ok": True})
        assert step is not None
        self.assertTrue(step["fragile"])
        self.assertEqual(step["selector"]["source"], "ocr")

    def test_password_target_redacts_typed_text(self) -> None:
        recorder = macros.Recorder("login", max_steps=10)
        elements = [{"ref": "e3@7", "role": "password", "name": "Password"}]
        recorder.note_observe(elements)
        step = recorder.record(
            "browser_type_text", {"ref": "e3@7", "text": "hunter2"}, {"ok": True, "elements": elements}
        )
        assert step is not None
        self.assertEqual(step["args"]["text"], "{{var:0.text}}")
        self.assertEqual(step["recorded_ref"], "e3@7")
        json.dumps(step)  # serialisable


class RecorderHookTests(unittest.TestCase):
    def test_record_step_is_noop_without_a_recorder(self) -> None:
        # Zero overhead / no side effects when the ContextVar is unset.
        self.assertIsNone(macros.current_recorder())
        macros.record_step("browser_click", {"ref": "e1@7"}, {"ok": True})
        self.assertIsNone(macros.current_recorder())

    def test_observe_meta_populates_the_table(self) -> None:
        recorder = macros.start_recording("obs", max_steps=5)
        try:
            macros.record_step(
                "browser_observe", {}, {"ok": True, "elements": BROWSER_ELEMENTS, "observe_generation": 4}
            )
        finally:
            macros.stop_recording()
        self.assertEqual(recorder.observe_generation, 4)
        self.assertIn("e1@7", recorder.elements)
        self.assertEqual(len(recorder.steps), 0)

    def test_contextvar_is_reset_after_stop(self) -> None:
        macros.start_recording("x", max_steps=3)
        self.assertIsNotNone(macros.current_recorder())
        macros.stop_recording()
        self.assertIsNone(macros.current_recorder())

    def test_record_step_hook_is_exported(self) -> None:
        # The registration lane wires the chokepoint to this one symbol.
        self.assertTrue(callable(macros.record_step))
        self.assertTrue(callable(macros.install_recorder_hook))
        self.assertIn("record_step", macros.__all__)
        self.assertIn("install_recorder_hook", macros.__all__)


class CompileTests(_TempMacroDir):
    def _record_standard(self) -> macros.Recorder:
        recorder = macros.start_recording("login_flow", max_steps=10)
        macros.record_step(
            "browser_observe",
            {},
            {"ok": True, "elements": BROWSER_ELEMENTS, "observe_generation": 7},
        )
        macros.record_step(
            "browser_navigate",
            {"url": "https://example.com/login"},
            {"ok": True, "duration_ms": 22.0, "observe_generation": 7},
        )
        macros.record_step(
            "browser_type_text",
            {"ref": "e3@7", "text": "hunter2-secret"},
            {"ok": True, "duration_ms": 5.0, "observe_generation": 7},
        )
        macros.record_step(
            "browser_click",
            {"ref": "e1@7"},
            {"ok": True, "duration_ms": 9.0, "post_check": {"href": "/dashboard"}},
        )
        macros.stop_recording()
        return recorder

    def test_compile_writes_artifact_without_plaintext_secret(self) -> None:
        recorder = self._record_standard()
        macro = macros.compile_macro(recorder, "login_flow")
        path = macros.save_macro(macro)
        self.assertTrue(os.path.isfile(path))
        self.assertTrue(path.endswith("login_flow.macro.json"))

        raw = open(path, "r", encoding="utf-8").read()
        self.assertNotIn("hunter2-secret", raw)
        self.assertIn("{{var:", raw)
        stored = json.loads(raw)

        # Shape: data only, no generated Python.
        self.assertEqual(stored["version"], macros.MACRO_VERSION)
        self.assertEqual(stored["name"], "login_flow")
        self.assertEqual(stored["step_count"], 3)
        self.assertTrue(stored["requires_approval"])
        self.assertIsInstance(stored["steps"], list)
        for step in stored["steps"]:
            self.assertIn("verify", step)
            self.assertIn("i", step)
            self.assertIn("tool", step)
            self.assertNotIn("ok", step)
        click_step = stored["steps"][2]
        self.assertEqual(click_step["tool"], "browser_click")
        self.assertEqual(click_step["verify"]["kind"], "post_check")
        self.assertEqual(click_step["verify"]["post_check"], {"href": "/dashboard"})
        self.assertEqual(
            click_step["selector"], {"role": "button", "name": "Sign in", "tag": "button"}
        )
        self.assertEqual(click_step["recorded_ref"], "e1@7")
        self.assertNotIn("ref", click_step["args"])

    def test_refs_are_not_stored_verbatim_in_args(self) -> None:
        recorder = self._record_standard()
        stored = macros.compile_macro(recorder, "login_flow")
        for step in stored["steps"]:
            self.assertNotIn("ref", step["args"])
            self.assertNotIn("mark", step["args"])

    def test_no_verify_is_macro_invalid(self) -> None:
        recorder = macros.Recorder("bad", max_steps=5)
        recorder.record("browser_navigate", {"url": "https://example.com"}, {"ok": True})
        recorder.steps[0]["verify"] = {}
        with self.assertRaises(macros.MacroError) as ctx:
            macros.compile_macro(recorder, "bad_macro")
        self.assertEqual(ctx.exception.code, "macro_invalid")

    def test_empty_recording_rejected(self) -> None:
        recorder = macros.Recorder("empty", max_steps=5)
        with self.assertRaises(macros.MacroError) as ctx:
            macros.compile_macro(recorder, "empty_macro")
        self.assertEqual(ctx.exception.code, "macro_empty")

    def test_approval_inherits_from_the_shared_group_constant(self) -> None:
        recorder = macros.Recorder("safe", max_steps=5)
        recorder.record("browser_navigate", {"url": "https://example.com"}, {"ok": True})
        macro = macros.compile_macro(recorder, "safe_macro")
        self.assertFalse(macro["requires_approval"])

        recorder2 = macros.Recorder("risky", max_steps=5)
        recorder2.record("browser_navigate", {"url": "https://example.com"}, {"ok": True})
        recorder2.record("browser_click", {}, {"ok": True})
        macro2 = macros.compile_macro(recorder2, "risky_macro")
        self.assertTrue(macro2["requires_approval"])
        self.assertIn("browser_click", macros.APPROVAL_GATED_TOOLS)
        # toolforge_create / toolforge_record share the same group constant.
        self.assertIn("toolforge_create", macros.APPROVAL_GATED_TOOLS)
        self.assertIn("toolforge_record", macros.APPROVAL_GATED_TOOLS)

    def test_fragile_steps_recorded(self) -> None:
        recorder = macros.Recorder("fragile", max_steps=5)
        recorder.record("browser_click", {"mark": 2}, {"ok": True})
        recorder.record("browser_navigate", {"url": "https://example.com"}, {"ok": True})
        macro = macros.compile_macro(recorder, "fragile_macro")
        self.assertEqual(macro["fragile_steps"], [0])

    def test_macro_stale_when_tool_unknown(self) -> None:
        recorder = macros.Recorder("stale", max_steps=5)
        recorder.record("browser_removed_tool", {}, {"ok": True})
        with self.assertRaises(macros.MacroError) as ctx:
            macros.compile_macro(
                recorder, "stale_macro", available_tools=["browser_click", "browser_navigate"]
            )
        self.assertEqual(ctx.exception.code, "macro_stale")

    def test_name_validation(self) -> None:
        for bad in ("ab", "bad name", "UPPER", "x" * 41, ""):
            with self.assertRaises(macros.MacroError) as ctx:
                macros.validate_name(bad)
            self.assertEqual(ctx.exception.code, "invalid_name")
        self.assertEqual(macros.validate_name("login_flow_2"), "login_flow_2")

    def test_load_macro_roundtrip_and_missing(self) -> None:
        recorder = self._record_standard()
        macro = macros.compile_macro(recorder, "login_flow")
        macros.save_macro(macro)
        loaded = macros.load_macro("login_flow")
        self.assertEqual(loaded["name"], "login_flow")
        self.assertEqual(len(loaded["steps"]), 3)
        listed = macros.list_macros()
        self.assertEqual([entry["name"] for entry in listed], ["login_flow"])
        with self.assertRaises(macros.MacroError) as ctx:
            macros.load_macro("nope_macro")
        self.assertEqual(ctx.exception.code, "macro_missing")


class RecordLimitTests(unittest.TestCase):
    def test_record_limit_reported(self) -> None:
        recorder = macros.Recorder("limited", max_steps=2)
        self.assertIsNotNone(recorder.record("browser_click", {}, {"ok": True}))
        self.assertIsNotNone(recorder.record("browser_click", {}, {"ok": True}))
        self.assertIsNone(recorder.record("browser_click", {}, {"ok": True}))
        self.assertTrue(recorder.limit_hit)


class PredicateGlobTests(unittest.TestCase):
    """The local fallback must use Gerald glob semantics, not regex."""

    def test_single_star_does_not_cross_slash(self) -> None:
        snapshot = {"url": "https://example.com/a/b"}
        ok, _ = macros._evaluate_predicate({"url_matches": "https://example.com/*"}, snapshot)
        self.assertFalse(ok)
        ok, _ = macros._evaluate_predicate({"url_matches": "https://example.com/a/*"}, snapshot)
        self.assertTrue(ok)

    def test_double_star_crosses_slashes(self) -> None:
        snapshot = {"url": "https://example.com/a/b/c"}
        ok, _ = macros._evaluate_predicate({"url_matches": "https://example.com/**"}, snapshot)
        self.assertTrue(ok)

    def test_window_title_glob(self) -> None:
        snapshot = {"title": "Save As - Notepad"}
        ok, _ = macros._evaluate_predicate({"window_title_matches": "Save *"}, snapshot)
        self.assertTrue(ok)
        ok, _ = macros._evaluate_predicate({"window_title_matches": "Open *"}, snapshot)
        self.assertFalse(ok)

    def test_element_atoms_and_all_of(self) -> None:
        snapshot = {
            "url": "https://example.com/login",
            "elements": [
                {"ref": "e1", "role": "button", "name": "Sign in", "enabled": True},
                {"ref": "e2", "role": "textbox", "name": "Email", "enabled": False},
            ],
        }
        self.assertTrue(
            macros._evaluate_predicate({"element_present": {"role": "button", "name": "Sign in"}}, snapshot)[0]
        )
        self.assertTrue(
            macros._evaluate_predicate({"element_absent": {"role": "button", "name": "Ghost"}}, snapshot)[0]
        )
        self.assertTrue(
            macros._evaluate_predicate({"element_enabled": {"role": "button", "name": "Sign in"}}, snapshot)[0]
        )
        self.assertFalse(
            macros._evaluate_predicate({"element_enabled": {"role": "textbox", "name": "Email"}}, snapshot)[0]
        )
        predicate = {
            "all_of": [
                {"url_matches": "https://example.com/**"},
                {"element_present": {"role": "textbox", "name": "Email"}},
            ]
        }
        self.assertTrue(macros._evaluate_predicate(predicate, snapshot)[0])
        bad = {
            "all_of": [
                {"url_matches": "https://other.test/**"},
                {"element_present": {"role": "textbox", "name": "Email"}},
            ]
        }
        self.assertFalse(macros._evaluate_predicate(bad, snapshot)[0])

    def test_text_present(self) -> None:
        snapshot = {"elements": [{"name": "Welcome back"}], "text": ""}
        self.assertTrue(macros._evaluate_predicate({"text_present": "Welcome"}, snapshot)[0])
        self.assertFalse(macros._evaluate_predicate({"text_present": "Nope"}, snapshot)[0])

    def test_empty_predicate_is_invalid(self) -> None:
        ok, reason = macros._evaluate_predicate({}, {})
        self.assertFalse(ok)
        self.assertEqual(reason, "invalid_predicate")


class ToolforgeRecordTests(_TempMacroDir):
    def test_start_status_stop_save(self) -> None:
        cfg = _toolforge.PolicyConfig() if hasattr(_toolforge, "PolicyConfig") else None
        from gerald_tools.policy import PolicyConfig

        cfg = PolicyConfig.from_env()
        started = _toolforge.toolforge_record(cfg, action="start", name="round_trip", max_steps=5)
        self.assertTrue(started["ok"])
        self.assertTrue(started["recording"])
        status = _toolforge.toolforge_record(cfg, action="status")
        self.assertTrue(status["recording"])
        macros.record_step(
            "browser_observe", {}, {"ok": True, "elements": BROWSER_ELEMENTS, "observe_generation": 3}
        )
        macros.record_step("browser_navigate", {"url": "https://example.com/x"}, {"ok": True})
        stopped = _toolforge.toolforge_record(cfg, action="stop", save=True, name="round_trip")
        self.assertTrue(stopped["ok"], stopped)
        self.assertTrue(stopped["saved"])
        self.assertEqual(stopped["step_count"], 1)
        self.assertFalse(stopped["requires_approval"])
        self.assertTrue(os.path.isfile(stopped["file"]))
        # A second start with the same name is refused (already exists).
        again = _toolforge.toolforge_record(cfg, action="start", name="round_trip")
        self.assertFalse(again["ok"])
        self.assertEqual(again["reason"], "name_taken")

    def test_stop_without_recording(self) -> None:
        from gerald_tools.policy import PolicyConfig

        cfg = PolicyConfig.from_env()
        result = _toolforge.toolforge_record(cfg, action="stop", save=True, name="nothing_here")
        self.assertFalse(result["ok"])
        self.assertEqual(result["reason"], "not_recording")

    def test_invalid_action(self) -> None:
        from gerald_tools.policy import PolicyConfig

        cfg = PolicyConfig.from_env()
        result = _toolforge.toolforge_record(cfg, action="bogus")
        self.assertFalse(result["ok"])
        self.assertEqual(result["reason"], "invalid_argument")

    def test_record_limit_envelope(self) -> None:
        from gerald_tools.policy import PolicyConfig

        cfg = PolicyConfig.from_env()
        started = _toolforge.toolforge_record(cfg, action="start", name="tiny_macro", max_steps=1)
        self.assertTrue(started["ok"])
        macros.record_step("browser_navigate", {"url": "https://example.com"}, {"ok": True})
        macros.record_step("browser_navigate", {"url": "https://example.com/2"}, {"ok": True})
        stopped = _toolforge.toolforge_record(cfg, action="stop", save=True, name="tiny_macro")
        self.assertFalse(stopped["ok"])
        self.assertEqual(stopped["reason"], "record_limit")


if __name__ == "__main__":
    unittest.main()
