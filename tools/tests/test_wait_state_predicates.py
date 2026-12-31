"""Unit tests for the ``wait_state`` predicate language (wave C, ws_c_wait).

Covers: every atom, ``all_of`` arity/depth rules, bad schemas →
``invalid_predicate`` (with the offending key named), wrong-domain atoms →
``unsupported_predicate``, ``*``/``**`` glob edges (path segments, trailing
slash, query string), text matching (case-insensitive substring, 200 KB scan
cap, ``regex:true`` with the 200-char pattern cap), and both predicate shapes
being accepted by the public ``evaluate_predicate`` contract that
``gerald_tools.macros`` lazy-imports.
"""

from __future__ import annotations

import os
import sys
import unittest

_TOOLS_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
if _TOOLS_DIR not in sys.path:
    sys.path.insert(0, _TOOLS_DIR)

from gerald_tools import wait_state  # noqa: E402
from gerald_tools.wait_state import (  # noqa: E402
    MAX_REGEX_CHARS,
    PredicateError,
    evaluate_predicate,
    glob_match,
    normalize_predicate,
)


def _browser_snapshot():
    return {
        "url": "https://example.com/app/settings?tab=profile",
        "title": "Settings — Example",
        "epoch": 4,
        "elements": [
            {"ref": "e1@4", "role": "button", "name": "Save", "tag": "button"},
            {"ref": "e2@4", "role": "textbox", "name": "Email", "tag": "input", "value": "a@b.c"},
            {"ref": "e3@4", "role": "button", "name": "Delete", "tag": "button", "disabled": True},
        ],
    }


def _desktop_snapshot():
    return {
        "epoch": 11,
        "hwnd": 100,
        "window": {"hwnd": 100, "title": "Notepad — untitled", "focused": True},
        "elements": [
            {"ref": "w1", "role": "button", "name": "OK", "enabled": True,
             "rect": [10, 10, 40, 20], "actions": ["invoke"]},
            {"ref": "w2", "role": "button", "name": "Apply", "enabled": False,
             "rect": [60, 10, 40, 20], "actions": []},
            {"ref": "w3", "role": "edit", "name": "Filename", "enabled": True,
             "rect": [10, 40, 120, 20], "actions": []},
        ],
    }


class NormalizeTests(unittest.TestCase):
    def test_each_browser_atom_normalizes(self):
        self.assertEqual(
            normalize_predicate({"url_matches": "https://example.com/app/**"}, "browser"),
            {"url_matches": "https://example.com/app/**"},
        )
        self.assertEqual(
            normalize_predicate({"element_present": {"role": "button", "name": "Save"}}, "browser"),
            {"element_present": {"role": "button", "name": "Save"}},
        )
        self.assertEqual(
            normalize_predicate({"element_absent": {"name": "Spinner"}}, "browser"),
            {"element_absent": {"name": "Spinner"}},
        )
        self.assertEqual(
            normalize_predicate({"text_present": {"text": "Done"}}, "browser"),
            {"text_present": {"text": "Done", "regex": False, "scope": "visible"}},
        )
        self.assertEqual(
            normalize_predicate({"element_enabled": {"ref": "e1@4"}}, "browser"),
            {"element_enabled": {"expect": True, "ref": "e1@4"}},
        )

    def test_each_desktop_atom_normalizes(self):
        self.assertEqual(
            normalize_predicate({"window_title_matches": "Notepad*"}, "desktop"),
            {"window_title_matches": "Notepad*"},
        )
        self.assertEqual(
            normalize_predicate({"element_enabled": {"ref": "w2", "expect": False}}, "desktop"),
            {"element_enabled": {"expect": False, "ref": "w2"}},
        )

    def test_permissive_shape_is_accepted(self):
        """The macros fallback shape (bare strings) normalizes identically."""
        self.assertEqual(
            normalize_predicate({"text_present": "Done"}, "browser"),
            normalize_predicate({"text_present": {"text": "Done"}}, "browser"),
        )
        self.assertEqual(
            normalize_predicate({"element_present": "Save"}, "desktop"),
            {"element_present": {"name": "Save"}},
        )
        self.assertEqual(
            normalize_predicate({"element_enabled": "w1"}, "desktop"),
            {"element_enabled": {"expect": True, "ref": "w1"}},
        )

    def test_all_of_two_to_four_atoms(self):
        canonical = normalize_predicate(
            {
                "all_of": [
                    {"url_matches": "https://example.com/**"},
                    {"element_present": {"role": "button", "name": "Save"}},
                ]
            },
            "browser",
        )
        self.assertIn("all_of", canonical)
        self.assertEqual(len(canonical["all_of"]), 2)
        four = normalize_predicate(
            {
                "all_of": [
                    {"url_matches": "https://example.com/**"},
                    {"element_present": {"name": "Save"}},
                    {"element_absent": {"name": "Spinner"}},
                    {"text_present": {"text": "Saved"}},
                ]
            },
            "browser",
        )
        self.assertEqual(len(four["all_of"]), 4)

    def test_all_of_arity_is_enforced(self):
        with self.assertRaises(PredicateError) as ctx:
            normalize_predicate({"all_of": [{"url_matches": "x"}]}, "browser")
        self.assertEqual(ctx.exception.reason, "invalid_predicate")
        self.assertEqual(ctx.exception.key, "all_of")
        with self.assertRaises(PredicateError) as ctx:
            normalize_predicate(
                {"all_of": [{"url_matches": "x"}] * 5}, "browser"
            )
        self.assertEqual(ctx.exception.reason, "invalid_predicate")

    def test_nested_all_of_is_rejected_at_depth_2(self):
        with self.assertRaises(PredicateError) as ctx:
            normalize_predicate(
                {
                    "all_of": [
                        {"url_matches": "https://x/**"},
                        {"all_of": [{"text_present": "a"}, {"text_present": "b"}]},
                    ]
                },
                "browser",
            )
        self.assertEqual(ctx.exception.reason, "invalid_predicate")
        self.assertEqual(ctx.exception.key, "all_of")


class InvalidSchemaTests(unittest.TestCase):
    def _bad(self, predicate, domain="browser", key=None):
        with self.assertRaises(PredicateError) as ctx:
            normalize_predicate(predicate, domain)
        self.assertEqual(ctx.exception.reason, "invalid_predicate", str(predicate))
        if key is not None:
            self.assertEqual(ctx.exception.key, key, str(predicate))
        return ctx.exception

    def test_empty_and_non_object(self):
        self._bad({}, "browser", "predicate")
        self._bad("url_matches", "browser", "predicate")
        self._bad(None, "desktop", "predicate")

    def test_unknown_and_multiple_keys(self):
        self._bad({"url_match": "x"}, "browser", "url_match")
        self._bad({"url_matches": "x", "text_present": "y"}, "browser", "text_present")

    def test_bad_atom_payloads(self):
        self._bad({"url_matches": ""}, "browser", "url_matches")
        self._bad({"url_matches": 5}, "browser", "url_matches")
        self._bad({"element_present": {}}, "browser", "element_present")
        self._bad({"element_present": {"role": 5}}, "browser", "element_present")
        self._bad({"element_present": {"bogus": "x"}}, "browser", "element_present")
        self._bad({"element_absent": "   "}, "desktop", "element_absent")
        self._bad({"text_present": {"text": ""}}, "browser", "text_present")
        self._bad({"text_present": {"text": "x", "regex": "yes"}}, "browser", "text_present")
        self._bad({"text_present": {"text": "x", "scope": "everything"}}, "browser", "text_present")
        self._bad({"element_enabled": {"ref": "w1", "expect": "yes"}}, "desktop", "element_enabled")
        self._bad({"element_enabled": {}}, "desktop", "element_enabled")
        self._bad({"text_present": {"text": "x", "extra": 1}}, "browser", "text_present")

    def test_regex_pattern_cap_and_compile_errors(self):
        self._bad({"text_present": {"text": "(" , "regex": True}}, "browser", "text_present")
        long_pattern = "a" * (MAX_REGEX_CHARS + 1)
        self._bad({"text_present": {"text": long_pattern, "regex": True}}, "browser", "text_present")
        # Exactly at the cap compiles fine.
        normalize_predicate(
            {"text_present": {"text": "a" * MAX_REGEX_CHARS, "regex": True}}, "browser"
        )

    def test_ref_length_and_glob_length(self):
        self._bad({"element_enabled": {"ref": "e" * 200}}, "browser", "element_enabled")
        self._bad({"url_matches": "x" * 500}, "browser", "url_matches")


class DomainTests(unittest.TestCase):
    def test_url_matches_is_unsupported_on_desktop(self):
        with self.assertRaises(PredicateError) as ctx:
            normalize_predicate({"url_matches": "https://x/**"}, "desktop")
        self.assertEqual(ctx.exception.reason, "unsupported_predicate")
        self.assertEqual(ctx.exception.key, "url_matches")

    def test_window_title_matches_is_unsupported_on_browser(self):
        with self.assertRaises(PredicateError) as ctx:
            normalize_predicate({"window_title_matches": "Notepad*"}, "browser")
        self.assertEqual(ctx.exception.reason, "unsupported_predicate")
        self.assertEqual(ctx.exception.key, "window_title_matches")

    def test_domain_inside_all_of_is_checked(self):
        with self.assertRaises(PredicateError) as ctx:
            normalize_predicate(
                {"all_of": [{"window_title_matches": "x*"}, {"text_present": "y"}]},
                "browser",
            )
        self.assertEqual(ctx.exception.reason, "unsupported_predicate")


class GlobTests(unittest.TestCase):
    def test_star_stays_inside_one_segment(self):
        self.assertTrue(glob_match("https://example.com/app/*", "https://example.com/app/settings"))
        self.assertFalse(
            glob_match("https://example.com/app/*", "https://example.com/app/settings/profile")
        )

    def test_double_star_crosses_segments(self):
        self.assertTrue(
            glob_match("https://example.com/app/**", "https://example.com/app/settings/profile")
        )
        self.assertTrue(glob_match("https://example.com/app/**", "https://example.com/app"))

    def test_query_string_is_part_of_the_match(self):
        self.assertTrue(
            glob_match(
                "https://example.com/app/settings?tab=*",
                "https://example.com/app/settings?tab=profile",
            )
        )
        self.assertFalse(
            glob_match(
                "https://example.com/app/settings",
                "https://example.com/app/settings?tab=profile",
            )
        )

    def test_trailing_slash_is_ignored(self):
        self.assertTrue(glob_match("https://example.com/app/", "https://example.com/app"))
        self.assertTrue(glob_match("https://example.com/app/**", "https://example.com/app/"))

    def test_anchored_at_both_ends(self):
        self.assertFalse(glob_match("example.com", "https://example.com/x"))
        self.assertFalse(glob_match("https://example.com/a", "https://example.com/abc"))

    def test_window_titles_have_no_segments(self):
        self.assertTrue(glob_match("Notepad*", "Notepad — untitled", path_mode=False))
        self.assertTrue(glob_match("*untitled", "Notepad — untitled", path_mode=False))
        self.assertFalse(glob_match("Notepad", "Notepad — untitled", path_mode=False))

    def test_empty_pattern_never_matches(self):
        self.assertFalse(glob_match("", "anything"))
        self.assertFalse(glob_match("   ", "anything"))

    def test_regex_metacharacters_are_literal(self):
        self.assertTrue(glob_match("https://x/a.b", "https://x/a.b"))
        self.assertFalse(glob_match("https://x/a.b", "https://x/aXb"))
        self.assertTrue(glob_match("https://x/(a)+", "https://x/(a)+"))


class EvaluateTests(unittest.TestCase):
    def test_url_matches_atom(self):
        hit = evaluate_predicate(
            {"url_matches": "https://example.com/app/**"}, _browser_snapshot(), domain="browser"
        )
        self.assertTrue(hit["matched"])
        miss = evaluate_predicate(
            {"url_matches": "https://example.com/other/**"}, _browser_snapshot(), domain="browser"
        )
        self.assertFalse(miss["matched"])

    def test_url_matches_is_a_glob_not_a_regex(self):
        """``example.com/app/settings|profile`` must NOT behave as alternation."""
        result = evaluate_predicate(
            {"url_matches": "https://example.com/app/settings|profile"},
            _browser_snapshot(),
            domain="browser",
        )
        self.assertFalse(result["matched"])

    def test_element_present_and_absent(self):
        snap = _browser_snapshot()
        present = evaluate_predicate(
            {"element_present": {"role": "button", "name": "save"}}, snap, domain="browser"
        )
        self.assertTrue(present["matched"])  # case-insensitive
        absent = evaluate_predicate({"element_absent": {"name": "Spinner"}}, snap, domain="browser")
        self.assertTrue(absent["matched"])
        not_absent = evaluate_predicate(
            {"element_absent": {"name": "Save"}}, snap, domain="browser"
        )
        self.assertFalse(not_absent["matched"])

    def test_element_enabled_reads_browser_disabled_flag(self):
        snap = _browser_snapshot()
        enabled = evaluate_predicate(
            {"element_enabled": {"ref": "e1@4"}}, snap, domain="browser"
        )
        self.assertTrue(enabled["matched"])
        disabled = evaluate_predicate(
            {"element_enabled": {"ref": "e3@4"}}, snap, domain="browser"
        )
        self.assertFalse(disabled["matched"])
        waiting_until_disabled = evaluate_predicate(
            {"element_enabled": {"ref": "e3@4", "expect": False}}, snap, domain="browser"
        )
        self.assertTrue(waiting_until_disabled["matched"])

    def test_element_enabled_reads_desktop_enabled_flag(self):
        snap = _desktop_snapshot()
        self.assertTrue(
            evaluate_predicate({"element_enabled": {"ref": "w1"}}, snap, domain="desktop")["matched"]
        )
        self.assertFalse(
            evaluate_predicate({"element_enabled": {"ref": "w2"}}, snap, domain="desktop")["matched"]
        )
        self.assertFalse(
            evaluate_predicate(
                {"element_enabled": {"name": "DoesNotExist"}}, snap, domain="desktop"
            )["matched"]
        )

    def test_element_enabled_by_descriptor_without_ref(self):
        snap = _desktop_snapshot()
        result = evaluate_predicate(
            {"element_enabled": {"role": "button", "name": "OK"}}, snap, domain="desktop"
        )
        self.assertTrue(result["matched"])

    def test_element_enabled_selector_form_does_not_leak_expect(self):
        """``expect`` must be compared, never carried into the selector match.

        ws_c_macros reported that ``{"element_enabled": {"role": "button",
        "name": "Sign in"}}`` never matched because ``expect`` leaked into the
        selector.  The selector part matches first, then ``enabled == expect``.
        """
        snap = {
            "url": "https://example.com/login",
            "elements": [
                {"ref": "e1@2", "role": "button", "name": "Sign in", "enabled": True},
                {"ref": "e2@2", "role": "button", "name": "Continue", "disabled": True},
            ],
        }
        enabled = evaluate_predicate(
            {"element_enabled": {"role": "button", "name": "Sign in"}},
            snap,
            domain="browser",
        )
        self.assertTrue(enabled["matched"], enabled)
        self.assertEqual(enabled["detail"]["matches"], 1)
        self.assertEqual(enabled["detail"]["enabled"], [True])

        # An explicit expect:true selector form matches the same way.
        explicit = evaluate_predicate(
            {"element_enabled": {"role": "button", "name": "Sign in", "expect": True}},
            snap,
            domain="browser",
        )
        self.assertTrue(explicit["matched"], explicit)

        # expect:false matches the disabled element, not the enabled one.
        disabled = evaluate_predicate(
            {"element_enabled": {"role": "button", "name": "Continue", "expect": False}},
            snap,
            domain="browser",
        )
        self.assertTrue(disabled["matched"], disabled)
        self.assertEqual(disabled["detail"]["enabled"], [False])

        # A missing selector never matches (and never matches on expect alone).
        none = evaluate_predicate(
            {"element_enabled": {"role": "button", "name": "Ghost"}},
            snap,
            domain="browser",
        )
        self.assertFalse(none["matched"], none)
        self.assertEqual(none["detail"]["matches"], 0)

    def test_text_present_substring_is_case_insensitive(self):
        snap = _browser_snapshot()
        self.assertTrue(
            evaluate_predicate({"text_present": {"text": "SAVE"}}, snap, domain="browser")["matched"]
        )
        self.assertFalse(
            evaluate_predicate({"text_present": {"text": "Nope"}}, snap, domain="browser")["matched"]
        )

    def test_text_present_regex_mode(self):
        snap = _browser_snapshot()
        # Regex mode is case-insensitive, matching the substring mode.
        self.assertTrue(
            evaluate_predicate(
                {"text_present": {"text": "Sav.", "regex": True}}, snap, domain="browser"
            )["matched"]
        )
        self.assertTrue(
            evaluate_predicate(
                {"text_present": {"text": "sav.", "regex": True}}, snap, domain="browser"
            )["matched"]
        )
        self.assertFalse(
            evaluate_predicate(
                {"text_present": {"text": "^Zzz$", "regex": True}}, snap, domain="browser"
            )["matched"]
        )

    def test_text_present_scope_page_includes_text_field(self):
        snap = {
            "url": "https://example.com/x",
            "text": "Total due: 42 EUR",
            "elements": [],
        }
        visible = evaluate_predicate(
            {"text_present": {"text": "Total due", "scope": "visible"}}, snap, domain="browser"
        )
        self.assertFalse(visible["matched"])
        page = evaluate_predicate(
            {"text_present": {"text": "Total due", "scope": "page"}}, snap, domain="browser"
        )
        self.assertTrue(page["matched"])

    def test_text_scan_is_capped_at_200kb(self):
        big = "x" * (wait_state.MAX_TEXT_SCAN_BYTES + 5_000) + "NEEDLE"
        snap = {"elements": [{"ref": "e1@1", "name": big}]}
        result = evaluate_predicate(
            {"text_present": {"text": "NEEDLE"}}, snap, domain="browser"
        )
        self.assertFalse(result["matched"])

    def test_window_title_matches_desktop(self):
        snap = _desktop_snapshot()
        hit = evaluate_predicate(
            {"window_title_matches": "Notepad*untitled"}, snap, domain="desktop"
        )
        self.assertTrue(hit["matched"])
        miss = evaluate_predicate(
            {"window_title_matches": "Chrome*"}, snap, domain="desktop"
        )
        self.assertFalse(miss["matched"])

    def test_all_of_requires_every_atom(self):
        snap = _browser_snapshot()
        ok = evaluate_predicate(
            {
                "all_of": [
                    {"url_matches": "https://example.com/app/**"},
                    {"element_present": {"name": "Save"}},
                ]
            },
            snap,
            domain="browser",
        )
        self.assertTrue(ok["matched"])
        bad = evaluate_predicate(
            {
                "all_of": [
                    {"url_matches": "https://example.com/app/**"},
                    {"element_absent": {"name": "Save"}},
                ]
            },
            snap,
            domain="browser",
        )
        self.assertFalse(bad["matched"])

    def test_snapshot_unwrapping_shapes(self):
        """``{"result": {...}}``, ``tabs[]`` and desktop ``windows[]`` unwrap."""
        wrapped = {"ok": True, "result": _browser_snapshot()}
        self.assertTrue(
            evaluate_predicate(
                {"element_present": {"name": "Save"}}, wrapped, domain="browser"
            )["matched"]
        )
        desktop_scope = {
            "scope": "desktop",
            "epoch": 3,
            "windows": [
                {"hwnd": 1, "title": "A", "elements": [{"ref": "w9", "role": "button", "name": "Go",
                                                       "enabled": True}]}
            ],
        }
        self.assertTrue(
            evaluate_predicate(
                {"element_present": {"name": "Go"}}, desktop_scope, domain="desktop"
            )["matched"]
        )

    def test_invalid_predicate_never_raises_and_reports_reason(self):
        result = evaluate_predicate({"nonsense": 1}, _browser_snapshot(), domain="browser")
        self.assertFalse(result["matched"])
        self.assertEqual(result["detail"]["reason"], "invalid_predicate")

    def test_wrong_domain_reports_unsupported(self):
        result = evaluate_predicate(
            {"url_matches": "https://x/**"}, _desktop_snapshot(), domain="desktop"
        )
        self.assertFalse(result["matched"])
        self.assertEqual(result["detail"]["reason"], "unsupported_predicate")

    def test_domain_is_inferred_when_not_supplied(self):
        """macros.py calls ``evaluate_predicate(predicate, snapshot)`` with no domain."""
        self.assertTrue(
            evaluate_predicate(
                {"window_title_matches": "Notepad*"}, _desktop_snapshot()
            )["matched"]
        )
        self.assertTrue(
            evaluate_predicate(
                {"url_matches": "https://example.com/**"}, _browser_snapshot()
            )["matched"]
        )

    def test_both_shapes_accepted_by_the_public_contract(self):
        snap = _browser_snapshot()
        structured = evaluate_predicate(
            {"text_present": {"text": "Save"}}, snap, domain="browser"
        )
        permissive = evaluate_predicate({"text_present": "Save"}, snap, domain="browser")
        self.assertTrue(structured["matched"])
        self.assertTrue(permissive["matched"])

    def test_macros_local_shape_all_of_list(self):
        """The macros fallback evaluates ``all_of`` as a list of single-key atoms."""
        snap = _browser_snapshot()
        result = evaluate_predicate(
            {"all_of": [{"element_present": {"name": "Save"}}, {"text_present": "Email"}]},
            snap,
            domain="browser",
        )
        self.assertTrue(result["matched"])


if __name__ == "__main__":
    unittest.main()
