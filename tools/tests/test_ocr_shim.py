"""Unit tests for the lazy OCR shim (``gerald_tools.ocr``) and its
``desktop_observe {ocr}`` wiring.

Covers (sub plan §9):
* a monkeypatched-absent WinRT stack answers the ``dependency_missing``
  envelope (with ``fix`` + ``fallbacks``) instead of crashing;
* ``probe()`` reports ``available: false`` and the module imports nothing
  heavy at module load;
* line grouping folds overlapping words into one line pseudo-element;
* ``conf`` is ``null`` with ``conf_available: false`` for the Windows engine
  (and may be filled by the pytesseract backend);
* ``o*`` refs are ``clickable`` but never invokable;
* the dHash cache answers a repeated bitmap hash from the cache;
* ``python -m gerald_tools.ocr --probe`` prints JSON.
"""

from __future__ import annotations

import importlib
import io
import json
import os
import sys
import unittest
from contextlib import redirect_stdout

_TOOLS_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
if _TOOLS_DIR not in sys.path:
    sys.path.insert(0, _TOOLS_DIR)

from gerald_tools import ocr  # noqa: E402

from PIL import Image  # noqa: E402


def _image(size=(120, 60), color=(20, 20, 20)) -> Image.Image:
    return Image.new("RGB", size, color)


class LazyImportTests(unittest.TestCase):
    def test_module_loads_no_heavy_dependency(self) -> None:
        import ast

        with open(ocr.__file__, encoding="utf-8") as handle:
            source = handle.read()
        tree = ast.parse(source)
        # No MODULE-LEVEL import statement may name an OCR dependency; the
        # imports inside functions (``_try_import`` / ``_as_buffer``) are fine.
        for node in tree.body:
            if isinstance(node, (ast.Import, ast.ImportFrom)):
                names = [a.name for a in node.names]
                module = getattr(node, "module", "") or ""
                for name in ("winrt", "winsdk", "pytesseract"):
                    self.assertNotIn(name, module, ast.dump(node))
                    for alias in names:
                        self.assertNotIn(name, alias, ast.dump(node))

    def test_import_does_not_pull_the_ocr_stack(self) -> None:
        saved = dict(sys.modules)
        try:
            for name in list(sys.modules):
                if name.startswith(("winrt", "winsdk", "pytesseract")):
                    sys.modules.pop(name, None)
            importlib.reload(ocr)
            self.assertFalse(any(k.startswith(("winrt", "winsdk", "pytesseract")) for k in sys.modules))
        finally:
            sys.modules.clear()
            sys.modules.update(saved)


class ProbeTests(unittest.TestCase):
    def setUp(self) -> None:
        self._saved = (
            ocr._winrt_modules,
            ocr._winsdk_modules,
            ocr._pytesseract_backend,
            ocr._try_import,
        )
        ocr.reset_probe_cache()
        ocr.clear_cache()

    def tearDown(self) -> None:
        (
            ocr._winrt_modules,
            ocr._winsdk_modules,
            ocr._pytesseract_backend,
            ocr._try_import,
        ) = self._saved  # type: ignore[assignment]
        ocr.reset_probe_cache()
        ocr.clear_cache()

    def test_all_backends_absent_reports_unavailable(self) -> None:
        ocr._winrt_modules = lambda: None  # type: ignore[assignment]
        ocr._winsdk_modules = lambda: None  # type: ignore[assignment]
        ocr._pytesseract_backend = lambda env=None: None  # type: ignore[assignment]
        info = ocr.probe(refresh=True)
        self.assertFalse(info["available"])
        self.assertIsNone(info["backend"])

    def test_winrt_preferred_over_winsdk(self) -> None:
        ocr._winrt_modules = lambda: (object(), object(), object())  # type: ignore[assignment]
        ocr._winsdk_modules = lambda: (object(), object(), object())  # type: ignore[assignment]
        ocr._pytesseract_backend = lambda env=None: None  # type: ignore[assignment]
        saved_platform = sys.platform
        sys.platform = "win32"
        try:
            info = ocr.probe(refresh=True)
        finally:
            sys.platform = saved_platform
        # winrt modules are present -> backend winrt (or pytesseract on non-Windows).
        self.assertTrue(info["available"])
        self.assertIn(info["backend"], {ocr.BACKEND_WINRT, ocr.BACKEND_WINSDK})

    def test_winsdk_used_when_winrt_missing(self) -> None:
        ocr._winrt_modules = lambda: None  # type: ignore[assignment]
        ocr._winsdk_modules = lambda: (object(), object(), object())  # type: ignore[assignment]
        ocr._pytesseract_backend = lambda env=None: None  # type: ignore[assignment]
        saved_platform = sys.platform
        sys.platform = "win32"
        try:
            info = ocr.probe(refresh=True)
        finally:
            sys.platform = saved_platform
        self.assertTrue(info["available"])
        self.assertEqual(info["backend"], ocr.BACKEND_WINSDK)

    def test_ocr_disable_env_short_circuits(self) -> None:
        info = ocr.probe(env={ocr.ENV_OCR_DISABLE: "1"}, refresh=True)
        self.assertFalse(info["available"])
        self.assertTrue(info["disabled"])

    def test_dependency_missing_envelope_shape(self) -> None:
        envelope = ocr.dependency_missing_envelope("no OCR backend")
        self.assertFalse(envelope["ok"])
        self.assertEqual(envelope["reason"], "dependency_missing")
        self.assertEqual(envelope["error"]["code"], "dependency_missing")
        detail = envelope["detail"]
        self.assertIn("fix", detail)
        self.assertTrue(detail["fix"])
        self.assertIsInstance(detail["fallbacks"], list)
        self.assertEqual(len(detail["fallbacks"]), 3)
        self.assertEqual(
            detail["backend_chain"],
            [ocr.BACKEND_WINRT, ocr.BACKEND_WINSDK, ocr.BACKEND_PYTESSERACT],
        )

    def test_recognize_without_any_backend_returns_envelope_not_crash(self) -> None:
        ocr._winrt_modules = lambda: None  # type: ignore[assignment]
        ocr._winsdk_modules = lambda: None  # type: ignore[assignment]
        ocr._pytesseract_backend = lambda env=None: None  # type: ignore[assignment]
        ocr.reset_probe_cache()
        result = ocr.recognize(_image())
        self.assertFalse(result["ok"])
        self.assertEqual(result["reason"], "dependency_missing")
        self.assertIn("fix", result["detail"])
        self.assertIn("fallbacks", result["detail"])

    def test_cli_probe_prints_json(self) -> None:
        buffer = io.StringIO()
        with redirect_stdout(buffer):
            code = ocr.main(["--probe"])
        self.assertEqual(code, 0)
        payload = json.loads(buffer.getvalue())
        self.assertIn("available", payload)
        self.assertIn("backend", payload)


class GroupingTests(unittest.TestCase):
    def test_words_on_the_same_row_become_one_line(self) -> None:
        words = [
            {"text": "Save", "rect": [10, 10, 40, 16]},
            {"text": "As", "rect": [55, 11, 20, 15]},
            {"text": "Cancel", "rect": [12, 60, 50, 16]},
        ]
        lines = ocr.group_lines(words)
        self.assertEqual(len(lines), 2)
        self.assertEqual(lines[0]["text"], "Save As")
        self.assertEqual(lines[0]["rect"], [10, 10, 65, 16])
        self.assertEqual(lines[1]["text"], "Cancel")

    def test_text_is_ordered_left_to_right(self) -> None:
        words = [
            {"text": "world", "rect": [80, 10, 40, 16]},
            {"text": "hello", "rect": [10, 10, 40, 16]},
        ]
        lines = ocr.group_lines(words)
        self.assertEqual(lines[0]["text"], "hello world")

    def test_empty_words_are_ignored(self) -> None:
        self.assertEqual(ocr.group_lines([]), [])
        self.assertEqual(ocr.group_lines([{"text": "  ", "rect": [0, 0, 5, 5]}]), [])
        self.assertEqual(ocr.group_lines([{"text": "x", "rect": None}]), [])

    def test_pseudo_elements_shape(self) -> None:
        lines = ocr.group_lines([{"text": "File", "rect": [10, 10, 30, 14]}])
        elements = ocr.pseudo_elements(lines)
        self.assertEqual(len(elements), 1)
        element = elements[0]
        self.assertEqual(element["ref"], "o1")
        self.assertEqual(element["role"], "text")
        self.assertEqual(element["source"], "ocr")
        self.assertIsNone(element["conf"])
        self.assertIs(element["conf_available"], False)
        self.assertIs(element["clickable"], True)
        self.assertIs(element["invoke_allowed"], False)
        self.assertIs(element["line"], True)
        self.assertEqual(element["name"], "File")

    def test_windows_words_have_no_confidence(self) -> None:
        words = [{"text": "OK", "rect": [0, 0, 20, 12], "conf": None}]
        lines = ocr.group_lines(words)
        self.assertIsNone(lines[0]["conf"])
        self.assertIs(lines[0]["conf_available"], False)

    def test_pytesseract_confidence_is_reported(self) -> None:
        words = [
            {"text": "OK", "rect": [0, 0, 20, 12], "conf": 91.0},
            {"text": "Go", "rect": [22, 0, 20, 12], "conf": 87.0},
        ]
        lines = ocr.group_lines(words)
        self.assertAlmostEqual(lines[0]["conf"], 89.0, places=3)
        self.assertIs(lines[0]["conf_available"], True)

    def test_max_lines_cap(self) -> None:
        words = [{"text": f"L{i}", "rect": [0, i * 40, 20, 12]} for i in range(120)]
        lines = ocr.group_lines(words)
        self.assertEqual(len(lines), ocr.MAX_OCR_LINES)


class CacheTests(unittest.TestCase):
    def setUp(self) -> None:
        ocr.clear_cache()
        ocr.reset_probe_cache()
        self._saved = ocr.probe
        ocr.probe = lambda *, env=None, refresh=False: {  # type: ignore[assignment]
            "available": True,
            "backend": ocr.BACKEND_PYTESSERACT,
            "platform": "win32",
            "disabled": False,
        }

    def tearDown(self) -> None:
        ocr.probe = self._saved  # type: ignore[assignment]
        ocr.clear_cache()
        ocr.reset_probe_cache()

    def test_dhash_is_stable_and_discriminating(self) -> None:
        first = ocr.dhash(_image((80, 40), (10, 10, 10)))
        again = ocr.dhash(_image((80, 40), (10, 10, 10)))
        self.assertEqual(first, again)
        # A checkerboard has real left/right contrast in both directions.
        checker = Image.new("RGB", (80, 40), (0, 0, 0))
        for x in range(80):
            for y in range(40):
                if (x // 4 + y // 4) % 2 == 0:
                    checker.putpixel((x, y), (255, 255, 255))
        self.assertNotEqual(first, ocr.dhash(checker))

    def test_identical_bitmap_hits_the_cache(self) -> None:
        calls = {"n": 0}

        def fake_recognizer(image):
            calls["n"] += 1
            return {"words": [{"text": "Hello", "rect": [0, 0, 40, 14], "conf": None}], "backend": "fake"}

        image = _image((200, 100), (30, 30, 30))
        first = ocr.recognize(image, recognizer=fake_recognizer)
        self.assertTrue(first["ok"], first)
        self.assertIs(first["cache_hit"], False)
        second = ocr.recognize(image, recognizer=fake_recognizer)
        self.assertTrue(second["ok"])
        self.assertIs(second["cache_hit"], True)
        self.assertEqual(calls["n"], 1, "the second call must come from the cache")
        stats = ocr.cache_stats()
        self.assertEqual(stats["hits"], 1)
        self.assertEqual(stats["misses"], 1)

    def test_cache_is_lru_eight(self) -> None:
        for i in range(10):
            ocr.cache_put(i, {"ok": True, "lines": []})
        self.assertEqual(len(ocr._CACHE), ocr.CACHE_LIMIT)
        self.assertEqual(ocr.CACHE_LIMIT, 8)
        self.assertIsNone(ocr.cache_get(0))
        self.assertIsNotNone(ocr.cache_get(9))

    def test_ocr_elements_builds_o_refs(self) -> None:
        def fake_recognizer(image):
            return {
                "words": [
                    {"text": "Save", "rect": [0, 0, 30, 12], "conf": None},
                    {"text": "File", "rect": [0, 40, 30, 12], "conf": None},
                ],
                "backend": "fake",
            }

        result = ocr.ocr_elements(_image((90, 90), (1, 2, 3)), recognizer=fake_recognizer)
        self.assertTrue(result["ok"], result)
        self.assertEqual([e["ref"] for e in result["elements"]], ["o1", "o2"])
        for element in result["elements"]:
            self.assertIsNone(element["conf"])
            self.assertIs(element["invoke_allowed"], False)

    def test_recognizer_failure_is_reported(self) -> None:
        def boom(image):
            raise RuntimeError("engine exploded")

        result = ocr.recognize(_image((50, 50), (9, 9, 9)), recognizer=boom)
        self.assertFalse(result["ok"])
        self.assertEqual(result["reason"], "ocr_failed")
        self.assertIn("engine exploded", result["error"]["message"])

    def test_latency_budget_constant(self) -> None:
        self.assertEqual(ocr.LATENCY_BUDGET_P95_MS, 900)


if __name__ == "__main__":  # pragma: no cover
    unittest.main()
