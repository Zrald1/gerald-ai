"""Unit tests for Gerald's self-serve dynamic tool creation (``toolforge_*``).

Run with::

    python -m unittest discover -s tools/tests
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

from gerald_tools import CANONICAL_TOOLS, _TOOL_SENSITIVE_ARGUMENTS, _toolforge  # noqa: E402
from gerald_tools.policy import PolicyConfig  # noqa: E402

ECHO_CODE = """
def run(**kwargs):
    return {"ok": True, "echo": kwargs.get("text"), "count": kwargs.get("count", 1)}
"""

ECHO_SCHEMA = {
    "type": "object",
    "properties": {
        "text": {"type": "string", "description": "what to echo"},
        "count": {"type": "integer", "default": 1},
    },
    "required": ["text"],
}


class _Base(unittest.TestCase):
    def setUp(self) -> None:
        self.root = tempfile.mkdtemp(prefix="gerald_toolforge_")
        self.dynamic_dir = os.path.join(self.root, "dynamic")
        self.audit_path = os.path.join(self.root, "audit", "audit.jsonl")
        self.cfg = PolicyConfig(
            allowed_roots=(self.root,),
            audit_log_path=self.audit_path,
            audit_enabled=True,
            screenshot_dir=os.path.join(self.root, "shots"),
            shell_timeout_s=10,
        )
        self._prev_dir = _toolforge.DYNAMIC_DIR
        self._prev_env = os.environ.get(_toolforge.ENV_DYNAMIC_DIR)
        _toolforge.DYNAMIC_DIR = self.dynamic_dir
        os.environ[_toolforge.ENV_DYNAMIC_DIR] = self.dynamic_dir
        self.mcp = self._build_server()
        self.manager = self.mcp._tool_manager

    def tearDown(self) -> None:
        _toolforge.DYNAMIC_DIR = self._prev_dir
        if self._prev_env is None:
            os.environ.pop(_toolforge.ENV_DYNAMIC_DIR, None)
        else:
            os.environ[_toolforge.ENV_DYNAMIC_DIR] = self._prev_env
        _toolforge._RUNTIME.update({"mcp": None, "config": None, "logger": None, "wrap": None})
        shutil.rmtree(self.root, ignore_errors=True)

    def _build_server(self):
        from gerald_tools import build_mcp_server

        return build_mcp_server(self.cfg)

    def create(self, name: str = "dyn_echo", **overrides):
        kwargs = {
            "name": name,
            "description": "Echo text back.",
            "parameters_schema": ECHO_SCHEMA,
            "python_code": ECHO_CODE,
        }
        kwargs.update(overrides)
        return _toolforge.toolforge_create(self.cfg, **kwargs)

    def audit_text(self) -> str:
        if not os.path.isfile(self.audit_path):
            return ""
        with open(self.audit_path, "r", encoding="utf-8") as handle:
            return handle.read()


class ToolforgeCreateTests(_Base):
    def test_create_registers_live_and_is_callable(self) -> None:
        result = self.create()
        self.assertTrue(result["ok"], result)
        self.assertEqual(result["name"], "dyn_echo")
        self.assertTrue(result["registered"])
        self.assertIn("dyn_echo", self.manager._tools)
        tool = self.manager._tools["dyn_echo"]
        self.assertEqual(tool.parameters, ECHO_SCHEMA, "caller schema must be published verbatim")
        self.assertNotIn("kwargs", json.dumps(tool.parameters))
        self.assertTrue(os.path.isfile(os.path.join(self.dynamic_dir, "dyn_echo.py")))

        output = asyncio.run(self.mcp.call_tool("dyn_echo", {"text": "hello", "count": 3}))
        payload = json.loads(output[0].text)
        self.assertTrue(payload["ok"], payload)
        self.assertEqual(payload["echo"], "hello")
        self.assertEqual(payload["count"], 3)

    def test_manifest_written(self) -> None:
        self.create()
        with open(os.path.join(self.dynamic_dir, "manifest.json"), encoding="utf-8") as handle:
            manifest = json.load(handle)
        entry = manifest["tools"]["dyn_echo"]
        self.assertEqual(entry["name"], "dyn_echo")
        self.assertEqual(entry["description"], "Echo text back.")
        self.assertEqual(entry["parameters_schema"], ECHO_SCHEMA)
        self.assertEqual(entry["file"], "dyn_echo.py")
        self.assertEqual(entry["source"], "toolforge")
        self.assertEqual(len(entry["sha256"]), 64)
        self.assertTrue(entry["created_at"].endswith("Z"))

    def test_list_includes_dynamic_tool(self) -> None:
        self.create()
        listed = _toolforge.toolforge_list(self.cfg)
        self.assertTrue(listed["ok"])
        self.assertEqual(listed["count"], 1)
        entry = listed["tools"][0]
        self.assertEqual(entry["name"], "dyn_echo")
        self.assertEqual(entry["parameters_schema"], ECHO_SCHEMA)
        self.assertTrue(entry["registered"])
        self.assertTrue(entry["created_at"])

    def test_second_server_reloads_persisted_tool(self) -> None:
        self.create()
        reloaded = self._build_server()
        self.assertIn("dyn_echo", reloaded._tool_manager._tools)
        tool = reloaded._tool_manager._tools["dyn_echo"]
        self.assertEqual(tool.parameters, ECHO_SCHEMA)
        output = asyncio.run(reloaded.call_tool("dyn_echo", {"text": "second"}))
        payload = json.loads(output[0].text)
        self.assertEqual(payload["echo"], "second")

    def test_rejections(self) -> None:
        cases = [
            ("Bad-Name!", ECHO_CODE, ECHO_SCHEMA, "invalid_name"),
            ("ab", ECHO_CODE, ECHO_SCHEMA, "invalid_name"),
            ("fs_read_file", ECHO_CODE, ECHO_SCHEMA, "name_taken"),
            ("dyn_ok", "def run(**kwargs):\n    return 1\n", "not a dict", "invalid_schema"),
            (
                "dyn_ok",
                "def run(**kwargs):\n    return 1\n",
                {"type": "array", "items": {}},
                "invalid_schema",
            ),
            ("dyn_ok", "def run(:\n", ECHO_SCHEMA, "code_syntax_error"),
            ("dyn_ok", "x = 1\n", ECHO_SCHEMA, "missing_run"),
        ]
        for name, code, schema, expected in cases:
            with self.subTest(expected=expected, name=name):
                result = self.create(name=name, python_code=code, parameters_schema=schema)
                self.assertFalse(result["ok"], result)
                self.assertEqual(result["reason"], expected, result)
        self.assertFalse(os.path.exists(os.path.join(self.dynamic_dir, "dyn_ok.py")))

    def test_duplicate_dynamic_name_rejected(self) -> None:
        self.assertTrue(self.create()["ok"])
        duplicate = self.create(description="again")
        self.assertFalse(duplicate["ok"])
        self.assertEqual(duplicate["reason"], "name_taken")

    def test_import_failure_rolls_back_file(self) -> None:
        result = self.create(
            name="dyn_boom",
            python_code="import module_that_does_not_exist_xyz\n\ndef run(**kwargs):\n    return {}\n",
        )
        self.assertFalse(result["ok"])
        self.assertEqual(result["reason"], "import_failed")
        self.assertFalse(os.path.exists(os.path.join(self.dynamic_dir, "dyn_boom.py")))
        self.assertNotIn("dyn_boom", self.manager._tools)

    def test_schema_may_be_a_json_string(self) -> None:
        result = self.create(name="dyn_str", parameters_schema=json.dumps(ECHO_SCHEMA))
        self.assertTrue(result["ok"], result)
        tool = self.manager._tools["dyn_str"]
        self.assertEqual(tool.parameters, ECHO_SCHEMA)

    def test_python_code_never_reaches_the_audit_log(self) -> None:
        self.assertEqual(
            _TOOL_SENSITIVE_ARGUMENTS.get("toolforge_create"), frozenset({"python_code"})
        )
        secret_marker = "SENTINEL_CODE_MARKER_9f13"
        code = f"# {secret_marker}\ndef run(**kwargs):\n    return {{'ok': True}}\n"
        result = self.create(name="dyn_audit", python_code=code)
        self.assertTrue(result["ok"], result)
        # the test server's own audit sink (the ToolforgeCreate registration
        # above runs outside a request, so the registered wrapper cannot log).
        from gerald_tools import _wrap, audit as audit_mod

        logger = audit_mod.AuditLogger(self.cfg)
        wrapped = _wrap(
            "toolforge_create",
            _toolforge.toolforge_create,
            self.cfg,
            logger,
        )
        wrapped(
            name="dyn_audit2",
            description="audit probe",
            parameters_schema=ECHO_SCHEMA,
            python_code=code,
        )
        text = self.audit_text()
        self.assertIn("toolforge_create", text)
        self.assertNotIn(secret_marker, text)
        self.assertIn("***", text)
        self.assertNotIn(secret_marker, json.dumps(result))


class ToolforgeRemoveTests(_Base):
    def test_remove_unregisters_backs_up_and_drops_manifest(self) -> None:
        self.assertTrue(self.create()["ok"])
        result = _toolforge.toolforge_remove(self.cfg, "dyn_echo")
        self.assertTrue(result["ok"], result)
        self.assertEqual(result["removed"], "dyn_echo")
        self.assertTrue(result["was_registered"])
        self.assertNotIn("dyn_echo", self.manager._tools)
        source = os.path.join(self.dynamic_dir, "dyn_echo.py")
        self.assertFalse(os.path.exists(source))
        self.assertTrue(os.path.isfile(source + ".bak"))
        listed = _toolforge.toolforge_list(self.cfg)
        self.assertEqual(listed["count"], 0)

    def test_second_remove_is_not_dynamic(self) -> None:
        self.assertTrue(self.create()["ok"])
        self.assertTrue(_toolforge.toolforge_remove(self.cfg, "dyn_echo")["ok"])
        again = _toolforge.toolforge_remove(self.cfg, "dyn_echo")
        self.assertFalse(again["ok"])
        self.assertEqual(again["reason"], "not_dynamic")

    def test_canonical_tool_cannot_be_removed(self) -> None:
        result = _toolforge.toolforge_remove(self.cfg, "fs_read_file")
        self.assertFalse(result["ok"])
        self.assertEqual(result["reason"], "not_dynamic")

    def test_removed_tool_is_gone_after_reload(self) -> None:
        self.assertTrue(self.create()["ok"])
        self.assertTrue(_toolforge.toolforge_remove(self.cfg, "dyn_echo")["ok"])
        reloaded = self._build_server()
        self.assertNotIn("dyn_echo", reloaded._tool_manager._tools)

    def test_broken_module_is_skipped_at_startup(self) -> None:
        self.assertTrue(self.create()["ok"])
        target = os.path.join(self.dynamic_dir, "dyn_echo.py")
        with open(target, "w", encoding="utf-8") as handle:
            handle.write("def run(:\n")
        reloaded = self._build_server()
        self.assertNotIn("dyn_echo", reloaded._tool_manager._tools)
        # the canonical tools are still there
        self.assertIn("fs_read_file", reloaded._tool_manager._tools)
        self.assertIn("view_image", reloaded._tool_manager._tools)


class ToolforgeCatalogTests(unittest.TestCase):
    def test_canonical_tools_include_toolforge_and_vision(self) -> None:
        for name in (
            "view_image",
            "view_images",
            "toolforge_create",
            "toolforge_remove",
            "toolforge_list",
            "toolforge_record",
            "toolforge_replay",
        ):
            self.assertIn(name, CANONICAL_TOOLS)
        # 91 + the 3 Devin session-bridge tools.
        self.assertEqual(len(CANONICAL_TOOLS), 100)
        self.assertEqual(
            {n for n in CANONICAL_TOOLS if n.startswith("toolforge_")},
            {
                "toolforge_create",
                "toolforge_remove",
                "toolforge_list",
                "toolforge_record",
                "toolforge_replay",
            },
        )

    def test_missing_manifest_is_tolerated(self) -> None:
        empty = tempfile.mkdtemp(prefix="gerald_toolforge_empty_")
        prev_dir = _toolforge.DYNAMIC_DIR
        prev_env = os.environ.get(_toolforge.ENV_DYNAMIC_DIR)
        try:
            _toolforge.DYNAMIC_DIR = empty
            os.environ[_toolforge.ENV_DYNAMIC_DIR] = empty
            manifest = _toolforge._read_manifest()
            self.assertEqual(manifest["tools"], {})
        finally:
            _toolforge.DYNAMIC_DIR = prev_dir
            if prev_env is None:
                os.environ.pop(_toolforge.ENV_DYNAMIC_DIR, None)
            else:
                os.environ[_toolforge.ENV_DYNAMIC_DIR] = prev_env
            shutil.rmtree(empty, ignore_errors=True)


if __name__ == "__main__":
    unittest.main()
