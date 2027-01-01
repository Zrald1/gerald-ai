"""Conversion math for the real-mouse click path (synthetic window metrics)."""
import unittest
from unittest import mock

from gerald_tools import browser as b


def fake_frame(left, top, width, height):
    return (left, top, width, height)


class ViewportToPhysicalTest(unittest.TestCase):
    def _convert(self, frame, metrics, vx, vy):
        with mock.patch.object(b, "_dwm_frame_rect", return_value=frame):
            return b._viewport_to_physical(1234, metrics, vx, vy)

    def test_identity_ratio_no_scaling(self):
        # Window at (100, 200), css == physical (ratio 1.0). Chrome ui: 0 horizontal,
        # 88px vertical (tab strip + toolbar). Element at viewport (50, 30).
        metrics = {"outerWidth": 1000, "outerHeight": 700, "innerWidth": 1000, "innerHeight": 612}
        cx, cy, diag = self._convert(fake_frame(100, 200, 1000, 700), metrics, 50, 30)
        # rel_x = 0 + 50; rel_y = 88 + 30 = 118 -> screen (150, 318)
        self.assertEqual((cx, cy), (150, 318))
        self.assertAlmostEqual(diag["ratio_x"], 1.0)

    def test_scaled_ratio_150_percent(self):
        # 150% scaling: win32 frame is 1.5x the css outer size.
        metrics = {"outerWidth": 1000, "outerHeight": 700, "innerWidth": 1000, "innerHeight": 612}
        cx, cy, _ = self._convert(fake_frame(150, 300, 1500, 1050), metrics, 50, 30)
        # rel_x = 50 * 1.5 = 75 -> 225; rel_y = 118 * 1.5 = 177 -> 477
        self.assertEqual((cx, cy), (225, 477))

    def test_horizontal_border_halved(self):
        # Windowed chrome with 16px total horizontal border: 8 left, 8 right.
        metrics = {"outerWidth": 1016, "outerHeight": 700, "innerWidth": 1000, "innerHeight": 612}
        cx, cy, _ = self._convert(fake_frame(100, 200, 1016, 700), metrics, 0, 0)
        # rel_x = 8 + 0 = 8 -> 108; rel_y = 88 -> 288
        self.assertEqual((cx, cy), (108, 288))

    def test_viewport_offset_inside_window_not_absolute(self):
        # Same window metrics, different window position: the screen point must
        # move exactly with the window (no dependence on page-reported screenX).
        metrics = {"outerWidth": 1000, "outerHeight": 700, "innerWidth": 1000, "innerHeight": 612}
        x1, y1, _ = self._convert(fake_frame(100, 200, 1000, 700), metrics, 50, 30)
        x2, y2, _ = self._convert(fake_frame(400, 500, 1000, 700), metrics, 50, 30)
        self.assertEqual((x2 - x1, y2 - y1), (300, 300))

    def test_implausible_metrics_refused(self):
        metrics = {"outerWidth": 10, "outerHeight": 10, "innerWidth": 5, "innerHeight": 5}
        with mock.patch.object(b, "_dwm_frame_rect", return_value=fake_frame(0, 0, 1000, 700)):
            with self.assertRaises(b.PolicyError) as ctx:
                b._viewport_to_physical(1, metrics, 0, 0)
        self.assertEqual(ctx.exception.code, "conversion_failed")

    def test_missing_metrics_refused(self):
        with mock.patch.object(b, "_dwm_frame_rect", return_value=fake_frame(0, 0, 1000, 700)):
            with self.assertRaises(b.PolicyError):
                b._viewport_to_physical(1, {"outerWidth": 1000}, 0, 0)


if __name__ == "__main__":
    unittest.main()
