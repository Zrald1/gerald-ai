"""Replay executor tests for toolforge macros (wave C, ws_c_macros)."""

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

ELEMENTS = [
    {"ref": "e1@9", "role": "button", "name": "Sign in", "tag": "button", "enabled": True},
    {"ref": "e2@9", "role": "textbox", "name": "Email", "tag": "input", "enabled": True},
]


class _Fake:
    """Fake tool surface: records calls, can be told to fail/regress."""

    def __init__(self) -> None:
        self.calls: list[tuple[str, dict]] = []
        self.elements = list(ELEMENTS)
        self.fail_tool: str | None = None
        self.regress_post_check = False
        self.raise_tool: str | None = None
        self.text = ""

    def execute(self, tool: str, args):
        args = dict(args)
        self.calls.append((tool, args))
        if tool.endswith("_observe"):
            return {"ok": True, "elements": list(self.elements), "url": "https://x.test/home"}
        if tool == self.raise_tool:
            raise RuntimeError("boom")
        if tool == self.fail_tool:
            return {"ok": False, "reason": "step_error", "error": {"code": "step_error", "message": "nope"}}
        result = {"ok": True}
        if tool == "browser_click":
            result["post_check"] = (
                {"href": "/other"} if self.regress_post_check else {"href": "/home"}
            )
        return result

    def observe(self, scope, params):
        return {"ok": True, "elements": list(self.elements), "url": "https://x.test/home"}


class _ReplayBase(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.mkdtemp(prefix="gerald-macros-replay-")
        self._old = os.environ.get(macros.ENV_MACRO_DIR)
        os.environ[macros.ENV_MACRO_DIR] = self.tmp
        self.addCleanup(self._restore)
        self.fake = _Fake()

    def _restore(self) -> None:
        if self._old is None:
            os.environ.pop(macros.ENV_MACRO_DIR, None)
        else:
            os.environ[macros.ENV_MACRO_DIR] = self._old
        shutil.rmtree(self.tmp, ignore_errors=True)

    def _record(self, name: str = "demo_macro") -> None:
        """Record a standard 3-step macro (navigate, type, click)."""
        recorder = macros.start_recording(name, max_steps=10)
        macros.record_step(
            "browser_observe", {}, {"ok": True, "elements": ELEMENTS, "observe_generation": 9}
        )
        macros.record_step(
            "browser_navigate",
            {"url": "https://x.test/home"},
            {"ok": True, "duration_ms": 10.0, "observe_generation": 9},
        )
        macros.record_step(
            "browser_type_text",
            {"ref": "e2@9", "text": "user@example.com"},
            {"ok": True, "duration_ms": 4.0, "observe_generation": 9},
        )
        macros.record_step(
            "browser_click",
            {"ref": "e1@9"},
            {"ok": True, "duration_ms": 6.0, "post_check": {"href": "/home"}},
        )
        macros.stop_recording()
        macro = macros.compile_macro(recorder, name)
        macros.save_macro(macro)

    #: The demo macro records observe(0), navigate(1), type_text(2), click(3);
    #: the typing step's redacted `text` is the `{{var:2.text}}` placeholder.
    _DEMO_VARS = {"2.text": "user@example.com"}

    def _replay(self, **kwargs):
        kwargs.setdefault("vars", dict(self._DEMO_VARS))
        return macros.replay_macro(
            kwargs.pop("name", "demo_macro"),
            execute=self.fake.execute,
            observe_fn=self.fake.observe,
            **kwargs,
        )


class HappyPathTests(_ReplayBase):
    def test_happy_path_resolves_fresh_refs(self) -> None:
        self._record()
        result = self._replay()
        self.assertTrue(result["ok"], result)
        self.assertTrue(result["executed"])
        self.assertEqual(result["steps_executed"], 3)
        self.assertTrue(result["side_effects_possible"])
        tools = [tool for tool, _ in self.fake.calls]
        self.assertEqual(tools, ["browser_navigate", "browser_type_text", "browser_click"])
        # Fresh refs from the observe table, never the recorded epoch refs.
        typed = self.fake.calls[1][1]
        clicked = self.fake.calls[2][1]
        self.assertEqual(typed["ref"], "e2@9")
        self.assertEqual(clicked["ref"], "e1@9")
        self.assertNotIn("e1@9", json.dumps([c[1] for c in self.fake.calls][0]))

    def test_fresh_ref_is_used_even_when_epoch_changed(self) -> None:
        self._record()
        self.fake.elements = [
            {"ref": "e1@42", "role": "button", "name": "Sign in", "tag": "button", "enabled": True},
            {"ref": "e2@42", "role": "textbox", "name": "Email", "tag": "input", "enabled": True},
        ]
        result = self._replay()
        self.assertTrue(result["ok"], result)
        self.assertEqual(self.fake.calls[2][1]["ref"], "e1@42")


class HaltMatrixTests(_ReplayBase):
    def test_selector_not_found_halts_at_step_index(self) -> None:
        self._record()
        self.fake.elements = [ELEMENTS[1]]  # the button disappeared
        result = self._replay()
        self.assertFalse(result["ok"])
        self.assertEqual(result["reason"], "replay_failed")
        self.assertEqual(result["sub_reason"], "selector_not_found")
        self.assertEqual(result["step_index"], 2)
        self.assertEqual(result["step_tool"], "browser_click")
        self.assertEqual(result["steps_executed"], 2)
        self.assertTrue(result["side_effects_possible"])

    def test_selector_ambiguous_halts(self) -> None:
        self._record()
        self.fake.elements = ELEMENTS + [
            {"ref": "e9@9", "role": "button", "name": "Sign in", "tag": "button", "enabled": True}
        ]
        result = self._replay()
        self.assertFalse(result["ok"])
        self.assertEqual(result["sub_reason"], "selector_ambiguous")
        self.assertEqual(result["step_index"], 2)
        self.assertEqual(result["detail"]["matches"], 2)

    def test_step_error_on_ok_false(self) -> None:
        self._record()
        self.fake.fail_tool = "browser_type_text"
        result = self._replay()
        self.assertFalse(result["ok"])
        self.assertEqual(result["sub_reason"], "step_error")
        self.assertEqual(result["step_index"], 1)
        self.assertEqual(result["step_tool"], "browser_type_text")

    def test_step_error_on_exception(self) -> None:
        self._record()
        self.fake.raise_tool = "browser_navigate"
        result = self._replay()
        self.assertFalse(result["ok"])
        self.assertEqual(result["sub_reason"], "step_error")
        self.assertEqual(result["step_index"], 0)
        self.assertIn("boom", result["error"]["message"])

    def test_post_check_regressed(self) -> None:
        self._record()
        self.fake.regress_post_check = True
        result = self._replay()
        self.assertFalse(result["ok"])
        self.assertEqual(result["sub_reason"], "post_check_regressed")
        self.assertEqual(result["step_index"], 2)
        self.assertEqual(result["detail"]["field"], "href")
        self.assertEqual(result["detail"]["expected"], "/home")
        self.assertEqual(result["detail"]["actual"], "/other")

    def test_verify_failed(self) -> None:
        # A macro whose step carries an explicit `verify` kind.
        recorder = macros.Recorder("verify_macro", max_steps=5)
        recorder.record("browser_navigate", {"url": "https://x.test/home"}, {"ok": True})
        macro = macros.compile_macro(recorder, "verify_macro")
        macro["steps"][0]["verify"] = {"kind": "verify"}
        macros.save_macro(macro)
        self._record  # noqa: B018 - keep the helper referenced
        result = macros.replay_macro(
            "verify_macro",
            execute=lambda tool, args: {"ok": True, "verified": False},
            observe_fn=self.fake.observe,
        )
        self.assertFalse(result["ok"])
        self.assertEqual(result["sub_reason"], "verify_failed")
        self.assertEqual(result["step_index"], 0)

    def test_macro_missing(self) -> None:
        result = self._replay(name="no_such_macro")
        self.assertFalse(result["ok"])
        self.assertEqual(result["reason"], "macro_missing")

    def test_macro_stale_dead_tools(self) -> None:
        self._record()
        result = self._replay(available_tools=["browser_navigate"])
        self.assertFalse(result["ok"])
        self.assertEqual(result["reason"], "macro_stale")
        self.assertEqual(result["dead_tools"], ["browser_click", "browser_type_text"])
        self.assertEqual(self.fake.calls, [])

    def test_approval_required_without_grant(self) -> None:
        self._record()
        result = self._replay(approval_granted=False)
        self.assertFalse(result["ok"])
        self.assertEqual(result["reason"], "approval_required")
        self.assertTrue(result["approval_required"])
        self.assertEqual(self.fake.calls, [])


class PreconditionTests(_ReplayBase):
    def _record_with_precondition(self) -> None:
        recorder = macros.start_recording("pre_macro", max_steps=10)
        macros.record_step("browser_navigate", {"url": "https://x.test/home"}, {"ok": True})
        macros.stop_recording()
        macro = macros.compile_macro(
            recorder,
            "pre_macro",
            preconditions=[
                {"predicate": {"url_matches": "https://x.test/**"}, "timeout_ms": 0}
            ],
        )
        macros.save_macro(macro)

    def test_precondition_failed_has_zero_side_effects(self) -> None:
        self._record_with_precondition()
        self.fake.observe = lambda scope, params: {"ok": True, "elements": [], "url": "https://y.test/"}
        result = macros.replay_macro(
            "pre_macro", execute=self.fake.execute, observe_fn=self.fake.observe
        )
        self.assertFalse(result["ok"])
        self.assertEqual(result["reason"], "precondition_failed")
        self.assertEqual(result["steps_executed"], 0)
        self.assertEqual(result["step_index"], -1)
        self.assertFalse(result["side_effects_possible"])
        self.assertEqual(self.fake.calls, [])

    def test_precondition_passes_then_runs(self) -> None:
        self._record_with_precondition()
        result = macros.replay_macro(
            "pre_macro", execute=self.fake.execute, observe_fn=self.fake.observe
        )
        self.assertTrue(result["ok"], result)
        self.assertEqual(result["steps_executed"], 1)


class VarsTests(_ReplayBase):
    def _record_with_secret(self) -> None:
        recorder = macros.start_recording("secret_macro", max_steps=10)
        macros.record_step(
            "browser_observe", {}, {"ok": True, "elements": ELEMENTS}
        )
        macros.record_step(
            "browser_type_text",
            {"ref": "e2@9", "text": "hunter2-secret"},
            {"ok": True},
        )
        macros.stop_recording()
        macro = macros.compile_macro(recorder, "secret_macro")
        macros.save_macro(macro)

    def test_missing_redacted_arg_blocks_every_step(self) -> None:
        self._record_with_secret()
        result = self._replay(name="secret_macro")
        self.assertFalse(result["ok"])
        self.assertEqual(result["reason"], "missing_redacted_arg")
        self.assertEqual(result["missing"], ["1.text"])
        self.assertEqual(result["steps_executed"] if "steps_executed" in result else 0, 0)
        self.assertEqual(self.fake.calls, [])

    def test_vars_are_injected_at_replay_and_never_persisted(self) -> None:
        self._record_with_secret()
        raw = open(macros.macro_path("secret_macro"), "r", encoding="utf-8").read()
        self.assertNotIn("hunter2-secret", raw)
        result = self._replay(name="secret_macro", vars={"1.text": "live-secret"})
        self.assertTrue(result["ok"], result)
        self.assertEqual(self.fake.calls[0][1]["text"], "live-secret")
        # The artifact still holds only the placeholder.
        self.assertNotIn("live-secret", open(macros.macro_path("secret_macro"), "r", encoding="utf-8").read())


class DryRunTests(_ReplayBase):
    def test_dry_run_executes_nothing(self) -> None:
        self._record()
        result = self._replay(dry_run=True)
        self.assertTrue(result["ok"])
        self.assertTrue(result["dry_run"])
        self.assertFalse(result["executed"])
        self.assertEqual(result["steps_executed"], 0)
        self.assertFalse(result["side_effects_possible"])
        self.assertEqual(len(result["plan"]), 3)
        self.assertEqual(result["plan"][0]["tool"], "browser_navigate")
        self.assertEqual(result["plan"][2]["selector"]["name"], "Sign in")
        self.assertTrue(self.fake.calls == [], self.fake.calls)


class CheckpointTests(_ReplayBase):
    def test_checkpoint_after_step_matches(self) -> None:
        recorder = macros.start_recording("cp_macro", max_steps=10)
        macros.record_step("browser_navigate", {"url": "https://x.test/home"}, {"ok": True})
        macros.stop_recording()
        macro = macros.compile_macro(
            recorder,
            "cp_macro",
            checkpoints=[
                {"after_step": 0, "predicate": {"text_present": {"text": "home"}}, "timeout_ms": 0}
            ],
        )
        macros.save_macro(macro)
        self.fake.observe = lambda scope, params: {
            "ok": True,
            "elements": [{"name": "home"}],
            "url": "https://x.test/home",
        }
        result = macros.replay_macro(
            "cp_macro", execute=self.fake.execute, observe_fn=self.fake.observe
        )
        self.assertTrue(result["ok"], result)

    def test_checkpoint_timeout_halts_as_wait_timeout(self) -> None:
        recorder = macros.start_recording("cp_fail", max_steps=10)
        macros.record_step("browser_navigate", {"url": "https://x.test/home"}, {"ok": True})
        macros.stop_recording()
        macro = macros.compile_macro(
            recorder,
            "cp_fail",
            checkpoints=[
                {"after_step": 0, "predicate": {"text_present": {"text": "never"}}, "timeout_ms": 60}
            ],
        )
        macros.save_macro(macro)
        result = macros.replay_macro(
            "cp_fail", execute=self.fake.execute, observe_fn=self.fake.observe
        )
        self.assertFalse(result["ok"])
        self.assertEqual(result["sub_reason"], "wait_timeout")
        self.assertEqual(result["step_index"], 0)


class FragileAndSideEffectTests(_ReplayBase):
    def test_mark_step_is_flagged_fragile_and_resolves_via_observe(self) -> None:
        recorder = macros.start_recording("mark_macro", max_steps=10)
        macros.record_step(
            "browser_observe", {}, {"ok": True, "elements": ELEMENTS, "observe_generation": 2}
        )
        macros.record_step("browser_click", {"mark": 1}, {"ok": True})
        macros.stop_recording()
        macro = macros.compile_macro(recorder, "mark_macro")
        macros.save_macro(macro)
        result = macros.replay_macro(
            "mark_macro", execute=self.fake.execute, observe_fn=self.fake.observe
        )
        self.assertIn(result["fragile_steps"], ([0], [1]))
        self.assertEqual(result["fragile_steps"], [0])
        self.assertFalse(result["ok"])

    def test_read_only_macro_reports_no_side_effects(self) -> None:
        recorder = macros.start_recording("read_macro", max_steps=10)
        macros.record_step("browser_get_page_content", {"format": "text"}, {"ok": True})
        macros.stop_recording()
        macros.save_macro(macros.compile_macro(recorder, "read_macro"))
        result = macros.replay_macro(
            "read_macro", execute=self.fake.execute, observe_fn=self.fake.observe
        )
        self.assertTrue(result["ok"], result)
        self.assertFalse(result["side_effects_possible"])


if __name__ == "__main__":
    unittest.main()
