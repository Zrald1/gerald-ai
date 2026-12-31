"""Unit tests for the set-of-marks geometry engine (``gerald_tools.marks``).

Covers (sub plan §9):
* coordinate normalization round-trip <= 1 px for DPR 1.0/1.5/2.0 and the
  1568-px downscale (0.625), for all three ``rect_space`` values;
* zero-area and offscreen rects are skipped;
* ``max_marks`` truncation (and the 60-mark hard cap);
* duplicate rectangles are deduped (first, highest-priority element wins);
* the deterministic Pillow overlay (badge clamped inside the image, palette
  cycling per 10-mark group, no system font);
* the LRU(16) mark table + ``<allowed_root>/gerald/marks`` filename hygiene
  and retain-last-5 pruning.
"""

from __future__ import annotations

import os
import shutil
import sys
import tempfile
import unittest

_TOOLS_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
if _TOOLS_DIR not in sys.path:
    sys.path.insert(0, _TOOLS_DIR)

from gerald_tools import marks  # noqa: E402
from gerald_tools.policy import PolicyConfig, PolicyError  # noqa: E402

from PIL import Image  # noqa: E402


class _Base(unittest.TestCase):
    def setUp(self) -> None:
        self.root = tempfile.mkdtemp(prefix="gerald_marks_geo_")
        self.cfg = PolicyConfig(
            allowed_roots=(self.root,),
            audit_enabled=False,
            screenshot_dir=os.path.join(self.root, "shots"),
        )
        marks.clear_tables()

    def tearDown(self) -> None:
        marks.clear_tables()
        shutil.rmtree(self.root, ignore_errors=True)


class RoundTripTests(_Base):
    """Physical px -> image px -> physical px must be exact within 1 px."""

    def test_css_px_dpr_1_0(self) -> None:
        for rect in ([0, 0, 100, 50], [13, 27, 88, 41], [640, 360, 320, 180]):
            image = marks.to_image_rect(rect, "css_px", dpr=1.0, image_scale=1.0)
            back = marks.to_screen_rect(image, image_scale=1.0)
            self.assertEqual(back, tuple(rect), (rect, image, back))

    def test_css_px_dpr_1_5(self) -> None:
        for rect in ([0, 0, 100, 50], [15, 21, 77, 33], [400, 200, 240, 120]):
            image = marks.to_image_rect(rect, "css_px", dpr=1.5, image_scale=1.0)
            screen = marks.to_screen_rect(image, image_scale=1.0)
            back_css = [int(round(v / 1.5)) for v in screen]
            for i, expected in enumerate(rect):
                self.assertLessEqual(abs(back_css[i] - expected), 1, (rect, i, screen))
            # The physical screen rect is the CSS rect x DPR, within 1 px.
            for i, expected in enumerate([int(round(v * 1.5)) for v in rect]):
                self.assertLessEqual(abs(screen[i] - expected), 1, (rect, i, screen))

    def test_css_px_dpr_2_0(self) -> None:
        rect = [10, 20, 300, 150]
        image = marks.to_image_rect(rect, "css_px", dpr=2.0, image_scale=1.0)
        self.assertEqual(image, (20, 40, 600, 300))
        screen = marks.to_screen_rect(image, image_scale=1.0)
        self.assertEqual(screen, (20, 40, 600, 300))
        self.assertEqual([v // 2 for v in screen], rect)

    def test_downscale_0_625_full_round_trip(self) -> None:
        """2508 physical px -> 1568 image px (scale 0.625) and back."""
        scale = 1568.0 / 2508.0
        for dpr, space in ((1.0, "screen_physical"), (1.5, "css_px"), (2.0, "css_px")):
            for rect in ([100, 100, 400, 200], [1200, 800, 640, 480], [0, 0, 2508, 1000]):
                image = marks.to_image_rect(
                    rect, space, dpr=dpr, image_scale=scale
                )
                back = marks.to_screen_rect(image, image_scale=scale)
                factor = marks.physical_scale(space, dpr)
                expected = [int(round(v * factor)) for v in rect]
                for i, value in enumerate(expected):
                    self.assertLessEqual(
                        abs(back[i] - value), 1, (dpr, space, rect, image, back)
                    )

    def test_region_origin_is_subtracted(self) -> None:
        image = marks.to_image_rect(
            [500, 400, 100, 50], "screen_physical", image_scale=1.0, region=[480, 380, 800, 600]
        )
        self.assertEqual(image, (20, 20, 100, 50))
        back = marks.to_screen_rect(image, image_scale=1.0, region=[480, 380, 800, 600])
        self.assertEqual(back, (500, 400, 100, 50))

    def test_unknown_space_raises(self) -> None:
        with self.assertRaises(marks.MarkSpaceError):
            marks.to_image_rect([0, 0, 10, 10], "device_px")

    def test_zero_area_is_dropped(self) -> None:
        self.assertIsNone(marks.to_image_rect([5, 5, 0, 10], "screen_physical"))
        self.assertIsNone(marks.to_image_rect([5, 5, 10, -3], "screen_physical"))

    def test_bad_rect_shape_is_dropped(self) -> None:
        self.assertIsNone(marks.to_image_rect([1, 2, 3], "screen_physical"))
        self.assertIsNone(marks.to_image_rect(None, "screen_physical"))


class SelectionTests(_Base):
    def test_offscreen_rects_are_skipped(self) -> None:
        rows, skipped = marks.select_marks(
            [
                {"ref": "e1", "rect": [10, 10, 20, 20], "rect_space": "screen_physical"},
                {"ref": "e2", "rect": [-500, -500, 10, 10], "rect_space": "screen_physical"},
                {"ref": "e3", "rect": [900, 900, 20, 20], "rect_space": "screen_physical"},
                {"ref": "e4", "rect": [0, 0, 0, 0], "rect_space": "screen_physical"},
            ],
            image_size=(400, 300),
        )
        self.assertEqual([r["ref"] for r in rows], ["e1"])
        self.assertEqual(skipped, 3)
        self.assertEqual(rows[0]["mark"], 1)

    def test_max_marks_truncation(self) -> None:
        candidates = [
            {"ref": f"e{i}", "rect": [i * 20, 0, 10, 10], "rect_space": "screen_physical"}
            for i in range(80)
        ]
        rows, skipped = marks.select_marks(candidates, image_size=(4000, 400), max_marks=40)
        self.assertEqual(len(rows), 40)
        self.assertEqual(skipped, 40)
        self.assertEqual([r["mark"] for r in rows], list(range(1, 41)))

    def test_hard_cap_is_60(self) -> None:
        candidates = [
            {"ref": f"e{i}", "rect": [i * 5, 0, 4, 4], "rect_space": "screen_physical"}
            for i in range(120)
        ]
        rows, _ = marks.select_marks(candidates, image_size=(4000, 400), max_marks=500)
        self.assertEqual(len(rows), marks.MAX_MARKS)
        self.assertEqual(marks.MAX_MARKS, 60)

    def test_duplicate_rects_are_deduped(self) -> None:
        rows, skipped = marks.select_marks(
            [
                {"ref": "e1", "rect": [10, 10, 40, 20], "rect_space": "screen_physical", "role": "button"},
                {"ref": "e2", "rect": [10, 10, 40, 20], "rect_space": "screen_physical", "role": "text"},
            ],
            image_size=(400, 300),
        )
        self.assertEqual([r["ref"] for r in rows], ["e1"])
        self.assertEqual(rows[0]["role"], "button")
        self.assertEqual(skipped, 1)

    def test_css_px_point_is_converted_back_to_css(self) -> None:
        rows, _ = marks.select_marks(
            [{"ref": "e7", "rect": [100, 50, 200, 100], "rect_space": "css_px", "dpr": 2.0}],
            image_size=(1000, 800),
            max_marks=10,
        )
        self.assertEqual(rows[0]["screen_rect"], [200, 100, 400, 200])
        self.assertEqual(rows[0]["point"], {"x": 200, "y": 100})


class OverlayTests(_Base):
    def test_badge_is_clamped_inside_the_image(self) -> None:
        size = (200, 120)
        self.assertEqual(marks.badge_origin([0, 0, 10, 10], size), (0, 0))
        self.assertEqual(
            marks.badge_origin([195, 115, 10, 10], size),
            (200 - marks.BADGE_SIZE, 120 - marks.BADGE_SIZE),
        )
        self.assertEqual(marks.badge_origin([-40, -40, 5, 5], size), (0, 0))

    def test_palette_cycles_per_ten_mark_group(self) -> None:
        self.assertEqual(marks.badge_color(1), marks.badge_color(11))
        self.assertEqual(marks.badge_color(10), marks.badge_color(20))
        self.assertEqual(len(marks.PALETTE), 10)
        self.assertNotEqual(marks.badge_color(1), marks.badge_color(2))

    def test_overlay_is_deterministic_and_changes_pixels(self) -> None:
        base = Image.new("RGB", (300, 200), (40, 40, 40))
        rows = [
            {"mark": 1, "rect": [20, 20, 60, 30]},
            {"mark": 2, "rect": [120, 90, 80, 40]},
        ]
        first = marks.draw_marks(base, rows)
        second = marks.draw_marks(base, rows)
        self.assertEqual(first.size, base.size)
        self.assertEqual(first.tobytes(), second.tobytes(), "overlay must be byte-stable")
        self.assertNotEqual(first.tobytes(), base.tobytes(), "marks must be visible")
        # The badge sits at the rect origin with the palette fill.
        px = first.getpixel((20 + 1, 20 + 1))
        self.assertEqual(px, marks.badge_color(1))

    def test_badge_size_is_18(self) -> None:
        self.assertEqual(marks.BADGE_SIZE, 18)
        self.assertEqual(marks.BADGE_OUTLINE, 2)


class TableAndFilesTests(_Base):
    def test_lru_keeps_sixteen_tables(self) -> None:
        for i in range(20):
            marks.store_table(f"m{i}", {"domain": "desktop", "marks": {"1": {"ref": "w1"}}})
        self.assertEqual(len(marks.get_table.__doc__ or ""), len(marks.get_table.__doc__ or ""))
        self.assertIsNone(marks.get_table("m0"))
        self.assertIsNotNone(marks.get_table("m19"))
        # The 16 newest survive.
        survivors = [f"m{i}" for i in range(20) if marks.get_table(f"m{i}") is not None]
        self.assertEqual(survivors, [f"m{i}" for i in range(4, 20)])

    def test_resolve_mark_ok_and_unknown(self) -> None:
        marks.store_table(
            "abc",
            {
                "domain": "desktop",
                "marks": {
                    "1": {
                        "ref": "w3",
                        "rect": [10, 10, 40, 20],
                        "point": {"x": 30, "y": 20},
                        "source": "uia",
                    }
                },
            },
        )
        hit = marks.resolve_mark("desktop", "abc", 1)
        self.assertTrue(hit["ok"], hit)
        self.assertEqual(hit["ref"], "w3")
        self.assertEqual(hit["rect"], [10, 10, 40, 20])
        self.assertEqual(hit["source"], "uia")

        miss = marks.resolve_mark("desktop", "abc", 9)
        self.assertFalse(miss["ok"])
        self.assertEqual(miss["reason"], "unknown_mark")
        self.assertEqual(miss["known_marks"], [1])

        stale = marks.resolve_mark("desktop", "nope", 1)
        self.assertEqual(stale["reason"], "unknown_mark")

    def test_resolve_mark_wrong_domain(self) -> None:
        marks.store_table("abc", {"domain": "browser", "marks": {"1": {"ref": "e1@1"}}})
        result = marks.resolve_mark("desktop", "abc", 1)
        self.assertFalse(result["ok"])
        self.assertEqual(result["reason"], "wrong_domain")
        self.assertEqual(result["marks_domain"], "browser")

    def test_filename_component_is_sanitized(self) -> None:
        dirty = "../../etc/passwd|x y"
        clean = marks.sanitize_component(dirty, "fallback")
        self.assertTrue(clean)
        for ch in clean:
            self.assertIn(ch, "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_:-")
        self.assertNotIn("/", clean)
        self.assertNotIn("..", clean)
        self.assertNotIn(" ", clean)
        self.assertEqual(marks.sanitize_component("", "fallback"), "fallback")
        self.assertEqual(marks.sanitize_component("...", "fallback"), "___")

    def test_annotated_pngs_live_under_allowed_root_and_prune_to_five(self) -> None:
        image = Image.new("RGB", (320, 200), (30, 30, 30))
        paths = []
        for i in range(8):
            rendered = marks.render(
                self.cfg,
                image,
                [{"ref": f"e{i}", "rect": [10, 10, 40, 20], "rect_space": "screen_physical"}],
                domain="desktop",
                marks_id=f"shot_{i}",
            )
            paths.append(rendered["envelope"]["path"])
        self.assertTrue(all(p for p in paths), paths)
        # Only the last 5 survive the retention prune.
        self.assertTrue(os.path.isfile(paths[-1]), paths[-1])
        self.assertFalse(os.path.isfile(paths[0]), "the oldest shot must be pruned")
        folder = marks.marks_dir(self.cfg)
        self.assertEqual(
            os.path.normcase(folder), os.path.normcase(os.path.join(self.root, "gerald", "marks"))
        )
        kept = [n for n in os.listdir(folder) if n.endswith(".png")]
        self.assertEqual(len(kept), marks.RETAIN_PNGS, (kept, paths))
        self.assertEqual(marks.RETAIN_PNGS, 5)
        for name in kept:
            for ch in name[:-4]:
                self.assertIn(ch, "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_:-")

    def test_marks_dir_requires_an_allowed_root(self) -> None:
        empty = PolicyConfig(allowed_roots=(), audit_enabled=False)
        with self.assertRaises(PolicyError) as ctx:
            marks.marks_dir(empty)
        self.assertEqual(ctx.exception.code, "path_not_allowed")

    def test_render_reports_truncation_and_table(self) -> None:
        image = Image.new("RGB", (1000, 800), (10, 10, 10))
        candidates = [
            {"ref": f"w{i}", "rect": [i * 30, 20, 20, 20], "rect_space": "screen_physical"}
            for i in range(10)
        ]
        rendered = marks.render(
            self.cfg, image, candidates, domain="desktop", marks_id="t1", max_marks=4
        )
        envelope = rendered["envelope"]
        self.assertTrue(envelope["ok"])
        self.assertEqual(envelope["count"], 4)
        self.assertTrue(envelope["truncated"])
        self.assertEqual(sorted(envelope["table"]), ["1", "2", "3", "4"])
        self.assertEqual(envelope["image"], {"w": 1000, "h": 800})

    def test_downscale_matches_vision_long_side_rule(self) -> None:
        from gerald_tools import vision

        big = Image.new("RGB", (2508, 1000), (5, 5, 5))
        small, scale = marks.downscale(big)
        self.assertEqual(max(small.size), vision.MAX_LONG_SIDE)
        self.assertAlmostEqual(scale, 1568.0 / 2508.0, places=4)
        untouched, unit = marks.downscale(Image.new("RGB", (800, 600), (5, 5, 5)))
        self.assertEqual(untouched.size, (800, 600))
        self.assertEqual(unit, 1.0)


if __name__ == "__main__":  # pragma: no cover
    unittest.main()
