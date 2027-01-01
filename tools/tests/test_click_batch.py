"""Unit tests for the batch click tools - validation and honest reporting."""
import os
import sys
import unittest
from unittest import mock

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

from gerald_tools import desktop  # noqa: E402
from gerald_tools import wininput  # noqa: E402
from gerald_tools.policy import PolicyConfig, PolicyError  # noqa: E402


def _cfg():
    return PolicyConfig(allowed_roots=(os.getcwd(),), audit_enabled=False)


class ValidationTests(unittest.TestCase):
    def test_empty_points_rejected(self):
        with self.assertRaises(PolicyError):
            desktop.input_mouse_click_series(_cfg(), points=[])

    def test_non_list_rejected(self):
        with self.assertRaises(PolicyError):
            desktop.input_mouse_click_series(_cfg(), points="nope")

    def test_over_limit_rejected(self):
        pts = [{"x": 1, "y": 1}] * 33
        with self.assertRaises(PolicyError):
            desktop.input_mouse_click_series(_cfg(), points=pts)

    def test_malformed_point_rejected(self):
        with self.assertRaises(PolicyError):
            desktop.input_mouse_click_series(_cfg(), points=[{"x": "a", "y": 1}])

    def test_parallel_validation_shared(self):
        with self.assertRaises(PolicyError):
            desktop.input_mouse_click_parallel(_cfg(), points=[])


class SeriesTests(unittest.TestCase):
    def test_clicks_each_point_in_order(self):
        calls = []

        def fake_click(x, y, button="left"):
            calls.append((x, y, button))

        with mock.patch.object(wininput, "click", side_effect=fake_click):
            r = desktop.input_mouse_click_series(
                _cfg(),
                points=[{"x": 10, "y": 20}, {"x": 30, "y": 40}],
                interval_ms=0,
            )
        self.assertTrue(r["ok"])
        self.assertEqual(calls, [(10, 20, "left"), (30, 40, "left")])
        self.assertEqual(r["performed"], 2)

    def test_failure_stops_series_honestly(self):
        state = {"n": 0}

        def flaky(x, y, button="left"):
            state["n"] += 1
            if state["n"] == 2:
                raise wininput.InputError("boom")

        with mock.patch.object(wininput, "click", side_effect=flaky):
            r = desktop.input_mouse_click_series(
                _cfg(),
                points=[{"x": 1, "y": 1}, {"x": 2, "y": 2}, {"x": 3, "y": 3}],
                interval_ms=0,
            )
        self.assertFalse(r["ok"])
        self.assertEqual(r["performed"], 1)
        failed = [p for p in r["results"] if not p["ok"]]
        self.assertEqual(failed[0]["index"], 1)


class ParallelTests(unittest.TestCase):
    def test_posts_every_point_without_cursor(self):
        posted = []

        def fake_post(x, y, button="left"):
            posted.append((x, y))
            return {"hwnd": 42, "delivered": True}

        with mock.patch.object(wininput, "post_click_at", side_effect=fake_post):
            r = desktop.input_mouse_click_parallel(
                _cfg(), points=[{"x": 5, "y": 6}, {"x": 7, "y": 8}]
            )
        self.assertEqual(posted, [(5, 6), (7, 8)])
        self.assertEqual(r["delivered"], 2)
        self.assertEqual(r["method"], "posted_window_click")

    def test_undelivered_points_reported(self):
        # Real contract: post_click_at raises InputError when no window is at
        # the point or posting is refused; the tool reports it per-point.
        def no_window(x, y, button="left"):
            raise wininput.InputError("no window at (5, 6)")

        with mock.patch.object(wininput, "post_click_at", side_effect=no_window):
            r = desktop.input_mouse_click_parallel(
                _cfg(), points=[{"x": 5, "y": 6}]
            )
        self.assertEqual(r["delivered"], 0)
        self.assertFalse(r["results"][0]["ok"])
        self.assertIn("no window", r["results"][0]["error"])


if __name__ == "__main__":
    unittest.main()
