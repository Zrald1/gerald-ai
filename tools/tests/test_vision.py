"""Unit tests for the Gerald vision tools (``view_image`` / ``view_images``).

Run with::

    python -m unittest discover -s tools/tests
"""

from __future__ import annotations

import base64
import io
import json
import os
import shutil
import sys
import tempfile
import unittest

_TOOLS_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
if _TOOLS_DIR not in sys.path:
    sys.path.insert(0, _TOOLS_DIR)

from gerald_tools import _vision  # noqa: E402
from gerald_tools.policy import PolicyConfig  # noqa: E402

from PIL import Image  # noqa: E402
from mcp.types import ImageContent, TextContent  # noqa: E402


def _payload(blocks: list) -> dict:
    first = blocks[0]
    assert isinstance(first, TextContent), type(first)
    return json.loads(first.text)


class _Base(unittest.TestCase):
    def setUp(self) -> None:
        self.root = tempfile.mkdtemp(prefix="gerald_vision_")
        self.outside = tempfile.mkdtemp(prefix="gerald_vision_out_")
        self.cfg = PolicyConfig(
            allowed_roots=(self.root,),
            audit_log_path=os.path.join(self.root, "audit", "audit.jsonl"),
            audit_enabled=True,
            screenshot_dir=os.path.join(self.root, "shots"),
            shell_timeout_s=10,
        )

    def tearDown(self) -> None:
        shutil.rmtree(self.root, ignore_errors=True)
        shutil.rmtree(self.outside, ignore_errors=True)

    def path(self, *parts: str) -> str:
        return os.path.join(self.root, *parts)

    def make_png(self, name: str, size: tuple[int, int], color=(200, 30, 40)) -> str:
        target = self.path(name)
        Image.new("RGB", size, color).save(target, format="PNG")
        return target

    def make_jpeg(self, name: str, size: tuple[int, int], color=(10, 120, 200)) -> str:
        target = self.path(name)
        Image.new("RGB", size, color).save(target, format="JPEG", quality=90)
        return target


class ViewImageTests(_Base):
    def test_png_downscaled_and_decodable(self) -> None:
        src = self.make_png("big.png", (3200, 2000))
        blocks = _vision.view_image(self.cfg, src)
        self.assertEqual(len(blocks), 2, blocks)
        summary = _payload(blocks)
        image = blocks[1]
        self.assertIsInstance(image, ImageContent)
        self.assertTrue(summary["ok"], summary)
        self.assertEqual(summary["orig_w"], 3200)
        self.assertEqual(summary["orig_h"], 2000)
        self.assertLessEqual(max(summary["sent_w"], summary["sent_h"]), 1568)
        self.assertLessEqual(summary["bytes_sent"], 1_000_000)
        self.assertIn(summary["mime"], {"image/png", "image/jpeg"})
        raw = base64.b64decode(image.data)
        self.assertEqual(len(raw), summary["bytes_sent"])
        self.assertEqual(image.mimeType, summary["mime"])
        with Image.open(io.BytesIO(raw)) as decoded:
            self.assertEqual(decoded.size, (summary["sent_w"], summary["sent_h"]))

    def test_jpeg_800x600_not_upscaled(self) -> None:
        src = self.make_jpeg("small.jpg", (800, 600))
        blocks = _vision.view_image(self.cfg, src)
        summary = _payload(blocks)
        self.assertTrue(summary["ok"], summary)
        self.assertEqual((summary["sent_w"], summary["sent_h"]), (800, 600))
        self.assertEqual(summary["mime"], "image/jpeg")
        self.assertTrue(summary["bytes_sent"] < 1_000_000)

    def test_high_detail_keeps_original_dimensions(self) -> None:
        src = self.make_png("big.png", (3200, 2000))
        blocks = _vision.view_image(self.cfg, src, detail="high")
        summary = _payload(blocks)
        self.assertTrue(summary["ok"], summary)
        self.assertEqual(summary["detail"], "high")
        self.assertEqual((summary["sent_w"], summary["sent_h"]), (3200, 2000))
        self.assertLessEqual(summary["bytes_sent"], 1_000_000, "still inside the byte budget")

    def test_prompt_is_echoed_not_executed(self) -> None:
        src = self.make_png("p.png", (64, 64))
        blocks = _vision.view_image(self.cfg, src, prompt="what colour is this?")
        summary = _payload(blocks)
        self.assertEqual(summary["prompt"], "what colour is this?")

    def test_not_found(self) -> None:
        blocks = _vision.view_image(self.cfg, self.path("missing.png"))
        self.assertEqual(len(blocks), 1)
        payload = _payload(blocks)
        self.assertFalse(payload["ok"])
        self.assertEqual(payload["reason"], "not_found")

    def test_outside_roots_rejected(self) -> None:
        target = os.path.join(self.outside, "evil.png")
        Image.new("RGB", (16, 16), (0, 0, 0)).save(target, format="PNG")
        payload = _payload(_vision.view_image(self.cfg, target))
        self.assertFalse(payload["ok"])
        self.assertEqual(payload["reason"], "outside_roots")

    def test_directory_is_not_a_file(self) -> None:
        payload = _payload(_vision.view_image(self.cfg, self.root))
        self.assertFalse(payload["ok"])
        self.assertEqual(payload["reason"], "not_a_file")

    def test_non_image_file(self) -> None:
        target = self.path("notes.txt")
        with open(target, "w", encoding="utf-8") as handle:
            handle.write("not an image")
        payload = _payload(_vision.view_image(self.cfg, target))
        self.assertFalse(payload["ok"])
        self.assertEqual(payload["reason"], "not_image")

    def test_truncated_image_is_not_image(self) -> None:
        src = self.make_png("broken.png", (400, 400))
        with open(src, "rb") as handle:
            data = handle.read()
        with open(src, "wb") as handle:
            handle.write(data[: len(data) // 3])
        payload = _payload(_vision.view_image(self.cfg, src))
        self.assertFalse(payload["ok"])
        self.assertEqual(payload["reason"], "not_image")


class ViewImagesTests(_Base):
    def _make_many(self, count: int) -> list[str]:
        paths: list[str] = []
        for index in range(count):
            name = f"frame_{index:03d}.png"
            paths.append(self.make_png(name, (120 + index, 90), color=(index * 9 % 255, 40, 90)))
        return paths

    def test_paging_across_25_images(self) -> None:
        self._make_many(25)
        seen: list[str] = []
        offset = 0
        pages = 0
        while offset is not None:
            blocks = _vision.view_images(self.cfg, dir=self.root, offset=offset, limit=8)
            manifest = _payload(blocks)
            pages += 1
            self.assertTrue(manifest["ok"], manifest)
            self.assertEqual(manifest["total"], 25)
            seen.extend(item["path"] for item in manifest["items"])
            images = [b for b in blocks[1:] if isinstance(b, ImageContent)]
            labels = [b for b in blocks[1:] if isinstance(b, TextContent)]
            self.assertEqual(len(images), manifest["returned"])
            self.assertEqual(len(labels), manifest["returned"])
            if manifest["next_offset"] is None:
                break
            offset = manifest["next_offset"]
            self.assertLess(pages, 10)
        self.assertEqual(len(seen), 25)
        self.assertEqual(len(set(seen)), 25)
        self.assertEqual(pages, 4)  # 8 + 8 + 8 + 1

    def test_no_upper_cap_on_offset(self) -> None:
        self._make_many(3)
        manifest = _payload(_vision.view_images(self.cfg, dir=self.root, offset=9999, limit=8))
        self.assertTrue(manifest["ok"])
        self.assertEqual(manifest["total"], 3)
        self.assertEqual(manifest["returned"], 0)
        self.assertIsNone(manifest["next_offset"])
        self.assertEqual(manifest["offset"], 9999)

    def test_limit_is_clamped(self) -> None:
        self._make_many(20)
        manifest = _payload(_vision.view_images(self.cfg, dir=self.root, limit=64))
        self.assertEqual(manifest["limit"], 16)
        self.assertEqual(manifest["returned"], 16)
        manifest = _payload(_vision.view_images(self.cfg, dir=self.root, limit=0))
        self.assertEqual(manifest["limit"], 1)
        self.assertEqual(manifest["returned"], 1)

    def test_paths_mode_and_glob_filter(self) -> None:
        jpg = self.make_jpeg("a.jpg", (100, 80))
        png = self.make_png("b.PNG", (90, 90))
        with open(self.path("c.txt"), "w", encoding="utf-8") as handle:
            handle.write("skip me")
        manifest = _payload(_vision.view_images(self.cfg, paths=[jpg, png]))
        self.assertEqual(manifest["total"], 2)
        self.assertEqual([i["index"] for i in manifest["items"]], [0, 1])
        manifest = _payload(_vision.view_images(self.cfg, dir=self.root, glob="*.png"))
        self.assertEqual(manifest["total"], 1)
        self.assertTrue(manifest["items"][0]["path"].lower().endswith("b.png"))

    def test_per_file_errors_are_collected(self) -> None:
        good = self.make_png("good.png", (80, 80))
        broken = self.path("broken.png")
        with open(broken, "w", encoding="utf-8") as handle:
            handle.write("definitely not a png")
        manifest = _payload(_vision.view_images(self.cfg, paths=[good, broken]))
        self.assertTrue(manifest["ok"])
        self.assertEqual(manifest["total"], 2)
        self.assertEqual(manifest["returned"], 1)
        self.assertEqual(len(manifest["errors"]), 1)
        self.assertEqual(manifest["errors"][0]["path"], broken)
        self.assertEqual(manifest["errors"][0]["error"], "not_image")
        self.assertEqual(manifest["items"][0]["path"], good)

    def test_outside_root_paths_rejected(self) -> None:
        outside = os.path.join(self.outside, "evil.png")
        Image.new("RGB", (16, 16), (0, 0, 0)).save(outside, format="PNG")
        manifest = _payload(_vision.view_images(self.cfg, paths=[outside]))
        self.assertFalse(manifest["ok"])
        self.assertEqual(manifest["reason"], "outside_roots")
        self.assertEqual(manifest["errors"][0]["error"], "outside_roots")

    def test_dir_outside_root_rejected(self) -> None:
        payload = _payload(_vision.view_images(self.cfg, dir=self.outside))
        self.assertFalse(payload["ok"])
        self.assertEqual(payload["reason"], "outside_roots")

    def test_requires_paths_or_dir(self) -> None:
        payload = _payload(_vision.view_images(self.cfg))
        self.assertFalse(payload["ok"])
        self.assertEqual(payload["reason"], "invalid_argument")

    def test_image_bytes_within_budget_for_every_page_item(self) -> None:
        self._make_many(6)
        blocks = _vision.view_images(self.cfg, dir=self.root, limit=6)
        manifest = _payload(blocks)
        for block in blocks[1:]:
            if isinstance(block, ImageContent):
                raw = base64.b64decode(block.data)
                self.assertLessEqual(len(raw), 1_000_000)
                with Image.open(io.BytesIO(raw)) as decoded:
                    decoded.load()
                    self.assertGreaterEqual(decoded.size[0], 1)
        self.assertEqual(manifest["returned"], 6)


if __name__ == "__main__":
    unittest.main()
