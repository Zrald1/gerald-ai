"""Unit tests for the one-time browser setup assistant.

Everything is deterministic: opening URLs/files and writing the clipboard go
through ``browser_setup.set_setup_seams`` so no browser, Notepad or clipboard
is ever touched.  The pairing token value must never appear in the guide HTML,
the tool result or the pair log — only its *file path*.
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

from gerald_tools import browser_setup as bs  # noqa: E402
from gerald_tools.policy import PolicyConfig  # noqa: E402

TOKEN_VALUE = "PAIRING-TOKEN-SECRET-0123456789abcdef0123456789abcdef"


def _make_extension_dir(root: str) -> str:
    ext = os.path.join(root, "browser_extension")
    os.makedirs(ext, exist_ok=True)
    with open(os.path.join(ext, "manifest.json"), "w", encoding="utf-8") as handle:
        json.dump({"manifest_version": 3, "name": "Gerald Browser Bridge"}, handle)
    return ext


class _Seams:
    """Records opener/copier calls instead of touching the desktop."""

    def __init__(self, *, open_url_ok: bool = True, open_path_ok: bool = True, copy_ok: bool = True):
        self.urls: list[str] = []
        self.paths: list[str] = []
        self.copied: list[str] = []
        self._open_url_ok = open_url_ok
        self._open_path_ok = open_path_ok
        self._copy_ok = copy_ok

    def open_url(self, url: str) -> bool:
        self.urls.append(url)
        return self._open_url_ok

    def open_path(self, path: str) -> bool:
        self.paths.append(path)
        return self._open_path_ok

    def copy_text(self, text: str) -> bool:
        self.copied.append(text)
        return self._copy_ok


class SetupTestBase(unittest.TestCase):
    def setUp(self) -> None:
        self.root = tempfile.mkdtemp(prefix="gerald_setup_")
        self.state_dir = os.path.join(self.root, "Gerald", "browser_bridge")
        os.makedirs(self.state_dir, exist_ok=True)
        self.token_file = os.path.join(self.state_dir, "token.txt")
        with open(self.token_file, "w", encoding="utf-8") as handle:
            handle.write(TOKEN_VALUE + "\n")
        self.ext_dir = _make_extension_dir(self.root)
        self.guide_path = os.path.join(self.state_dir, "setup.html")
        self.cfg = PolicyConfig(
            allowed_roots=(self.root,),
            audit_enabled=False,
            browser_enabled=True,
            browser_extension_dir=self.ext_dir,
            browser_token_file=self.token_file,
            browser_setup_assist=True,
        )
        self.seams = _Seams()
        bs.set_setup_seams(
            open_url=self.seams.open_url,
            open_path=self.seams.open_path,
            copy_text=self.seams.copy_text,
        )

    def tearDown(self) -> None:
        bs.set_setup_seams(open_url=None, open_path=None, copy_text=None)
        shutil.rmtree(self.root, ignore_errors=True)


class GuideHtmlTests(unittest.TestCase):
    def test_guide_is_token_free_and_contains_the_required_steps(self) -> None:
        page = bs.build_setup_guide_html(
            extension_dir=r"C:\repo\browser_extension",
            token_file=r"C:\Users\z\AppData\Local\Gerald\browser_bridge\token.txt",
            guide_path=r"C:\Users\z\AppData\Local\Gerald\browser_bridge\setup.html",
        )
        lowered = page.lower()
        # 1. no silent extension installation
        self.assertIn("not</strong> allow silent extension installation", page)
        # 2. Developer mode -> Load unpacked -> extension folder path
        self.assertIn("Developer mode", page)
        self.assertIn("Load unpacked", page)
        self.assertIn(r"C:\repo\browser_extension", page)
        # 3. popup -> paste token from the token file -> Save & connect
        self.assertIn("Gerald Browser Bridge", page)
        self.assertIn("Save &amp; connect", page)
        self.assertIn("token.txt", page.replace("token.txt&", "token.txt"))
        # 4. afterwards Gerald uses the current/default browser
        self.assertIn("current/default browser", page)
        # Edge users are told about edge://extensions
        self.assertIn("edge://extensions", page)
        self.assertIn("chrome://extensions", page)
        # No token value anywhere.
        self.assertNotIn(TOKEN_VALUE, page)
        self.assertIn("html", lowered)

    def test_guide_escapes_html_in_paths(self) -> None:
        page = bs.build_setup_guide_html(
            extension_dir=r"C:\evil\<script>alert(1)</script>",
            token_file=r"C:\x\token.txt",
            guide_path=r"C:\x\setup.html",
        )
        self.assertNotIn("<script>", page)
        self.assertIn("&lt;script&gt;", page)

    def test_guide_without_extension_dir_is_honest(self) -> None:
        page = bs.build_setup_guide_html(
            extension_dir=None, token_file=r"C:\x\token.txt", guide_path=r"C:\x\setup.html"
        )
        self.assertIn("not found", page)
        self.assertIn("GERALD_BROWSER_EXTENSION_DIR", page)


class PerformSetupTests(SetupTestBase):
    def test_result_metadata_is_safe_and_openers_called_once(self) -> None:
        result = bs.perform_setup(self.cfg)
        self.assertTrue(result["ok"], result)
        body = result["result"]
        self.assertTrue(body["opened"])
        self.assertEqual(body["guide_path"], os.path.abspath(self.guide_path))
        self.assertEqual(body["extensions_url"], "chrome://extensions")
        self.assertEqual(body["extension_dir"], os.path.abspath(self.ext_dir))
        self.assertEqual(body["token_file"], os.path.abspath(self.token_file))
        self.assertTrue(body["copied_extension_dir"])
        self.assertTrue(body["opened_extensions"])
        self.assertTrue(body["opened_token_file"])
        self.assertIn("note", body)
        # The guide was written, token-free.
        self.assertTrue(os.path.isfile(self.guide_path))
        with open(self.guide_path, encoding="utf-8") as handle:
            guide = handle.read()
        self.assertNotIn(TOKEN_VALUE, guide)
        self.assertIn(os.path.abspath(self.ext_dir), guide)
        self.assertIn(os.path.abspath(self.token_file), guide)
        # Exactly one clipboard copy: the extension folder path, never a token.
        self.assertEqual(len(self.seams.copied), 1)
        self.assertEqual(self.seams.copied[0], os.path.abspath(self.ext_dir))
        self.assertNotIn(TOKEN_VALUE, self.seams.copied[0])
        # Extensions page opened once; token file opened once.
        url_hits = [u for u in self.seams.urls if u == "chrome://extensions"]
        self.assertEqual(len(url_hits), 1)
        token_hits = [p for p in self.seams.paths if p == os.path.abspath(self.token_file)]
        self.assertEqual(len(token_hits), 1)
        # Guide URL opened exactly once (the file:// URI of setup.html).
        guide_hits = [u for u in self.seams.urls if u.endswith("setup.html")]
        self.assertEqual(len(guide_hits), 1)
        # No token value anywhere in the result.
        self.assertNotIn(TOKEN_VALUE, json.dumps(result))

    def test_missing_extension_folder_is_honest_extension_not_found(self) -> None:
        cfg = PolicyConfig(
            allowed_roots=(self.root,),
            audit_enabled=False,
            browser_extension_dir=os.path.join(self.root, "missing_ext"),
            browser_token_file=self.token_file,
        )
        result = bs.perform_setup(cfg)
        self.assertFalse(result["ok"])
        self.assertEqual(result["error"]["code"], "extension_not_found")
        body = result["result"]
        # Safe paths that do exist are still included.
        self.assertEqual(body["guide_path"], os.path.abspath(self.guide_path))
        self.assertEqual(body["token_file"], os.path.abspath(self.token_file))
        self.assertEqual(body["extension_dir"], os.path.join(self.root, "missing_ext"))
        self.assertFalse(body["copied_extension_dir"])
        # The guide was still written and the token file path is safe.
        self.assertTrue(os.path.isfile(self.guide_path))
        self.assertNotIn(TOKEN_VALUE, json.dumps(result))

    def test_missing_token_file_is_reported_not_opened(self) -> None:
        os.remove(self.token_file)
        result = bs.perform_setup(self.cfg)
        self.assertTrue(result["ok"], result)
        self.assertFalse(result["result"]["opened_token_file"])
        self.assertIn("token file does not exist yet", result["result"]["note"])
        self.assertEqual(self.seams.paths, [])

    def test_failed_openers_are_reported_not_raised(self) -> None:
        self.seams = _Seams(open_url_ok=False, open_path_ok=False, copy_ok=False)
        bs.set_setup_seams(
            open_url=self.seams.open_url,
            open_path=self.seams.open_path,
            copy_text=self.seams.copy_text,
        )
        result = bs.perform_setup(self.cfg)
        self.assertTrue(result["ok"], result)
        body = result["result"]
        self.assertFalse(body["opened"])
        self.assertFalse(body["opened_extensions"])
        self.assertFalse(body["opened_token_file"])
        self.assertFalse(body["copied_extension_dir"])
        self.assertIn("could not be copied", body["note"])
        self.assertIn("could not be opened automatically", body["note"])

    def test_setup_summary_is_token_free(self) -> None:
        result = bs.perform_setup(self.cfg)
        summary = bs.setup_summary(result)
        self.assertTrue(summary["setup_opened"])
        self.assertEqual(summary["setup_guide_path"], os.path.abspath(self.guide_path))
        self.assertNotIn("setup_error", summary)
        self.assertNotIn(TOKEN_VALUE, json.dumps(summary))

    def test_setup_summary_reports_failure_code_only(self) -> None:
        self.assertFalse(bs.setup_summary(None)["setup_opened"])
        self.assertEqual(bs.setup_summary(None)["setup_error"], "setup_unavailable")
        summary = bs.setup_summary(
            {"ok": False, "error": {"code": "extension_not_found", "message": "boom " + TOKEN_VALUE}}
        )
        self.assertEqual(summary["setup_error"], "extension_not_found")
        self.assertNotIn(TOKEN_VALUE, json.dumps(summary))


if __name__ == "__main__":
    unittest.main()
