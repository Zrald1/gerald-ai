"""Ancestor-prefix mailbox resolution tests for ``gerald_tools.devin``.

Gerald's daemon runs from a subdirectory of its project, while the mailbox
file on disk is spelled for the project ROOT (``c--users-zrald-gerald-ai.md``).
``_resolve_mailbox`` therefore walks the target slug's ``-segment`` prefixes
(closest first) when no exact/collapsed match exists, never matching a bare
drive slug like ``c`` or ``c--users``.  These tests pin that behaviour down
with temp directories + ``GERALD_DEVIN_MAILBOX_DIR`` overrides only.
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

from gerald_tools import devin  # noqa: E402
from gerald_tools.policy import PolicyConfig  # noqa: E402


class _AncestorBase(unittest.TestCase):
    """Temp project tree + temp mailbox dir wired through env overrides."""

    def setUp(self) -> None:
        self.root = tempfile.mkdtemp(prefix="gerald_mb_anc_")
        self.addCleanup(shutil.rmtree, self.root, ignore_errors=True)

        self.mailbox_dir = os.path.join(self.root, "mailbox")
        os.makedirs(self.mailbox_dir, exist_ok=True)
        self.project = os.path.join(self.root, "project")
        self.sub = os.path.join(self.project, "sub")
        self.deep = os.path.join(self.sub, "deep")
        os.makedirs(self.deep, exist_ok=True)

        self.cfg = PolicyConfig(
            allowed_roots=(self.root,),
            audit_log_path=os.path.join(self.root, "audit", "audit.jsonl"),
            audit_enabled=True,
        )

        self._env_backup = {
            key: os.environ.get(key)
            for key in (
                devin.ENV_DEVIN_DB_PATH,
                devin.ENV_DEVIN_MAILBOX_DIR,
                devin.ENV_TASK_LOOP_PATH,
            )
        }
        os.environ[devin.ENV_DEVIN_MAILBOX_DIR] = self.mailbox_dir
        self.addCleanup(self._restore_env)

        # The ancestor walk is done on the slug, so the fixture paths must not
        # be truncated by MAX_SLUG_CHARS or prefix matching would be moot.
        self.assertLess(len(devin.mailbox_slug(self.deep)), devin.MAX_SLUG_CHARS)
        self.project_slug = devin.mailbox_slug(self.project)

    def _restore_env(self) -> None:
        for key, value in self._env_backup.items():
            if value is None:
                os.environ.pop(key, None)
            else:
                os.environ[key] = value

    # ------------------------------------------------------------- helpers
    def mailbox_file(self, slug: str, content: str = "") -> str:
        path = os.path.join(self.mailbox_dir, slug + ".md")
        with open(path, "w", encoding="utf-8") as handle:
            handle.write(content)
        return path

    def read_text(self, path: str) -> str:
        with open(path, "r", encoding="utf-8") as handle:
            return handle.read()

    def mailbox_names(self) -> list[str]:
        return sorted(os.listdir(self.mailbox_dir))

    def chdir(self, path: str) -> None:
        original = os.getcwd()
        self.addCleanup(os.chdir, original)
        os.chdir(path)


class AncestorResolutionTests(_AncestorBase):
    def test_nested_cwd_resolves_project_root_mailbox(self) -> None:
        path = self.mailbox_file(
            self.project_slug, "## Governor message — t\n\nproject note\n"
        )
        self.chdir(self.sub)

        out = devin.devin_mailbox_status(self.cfg)

        self.assertTrue(out["ok"], out)
        self.assertEqual(out["path"], path)
        self.assertTrue(out["exists"])
        self.assertEqual(out["target_source"], "cwd")
        self.assertEqual(out["resolved_via"], "ancestor")
        self.assertEqual(out["ancestor_slug"], self.project_slug)
        # The reported slug stays the target's own slug.
        self.assertEqual(out["slug"], devin.mailbox_slug(self.sub))
        self.assertEqual(out["newest_governor"]["text"], "project note")

    def test_deeper_nested_cwd_resolves_the_same_file(self) -> None:
        path = self.mailbox_file(self.project_slug, "")
        self.chdir(self.deep)

        out = devin.devin_mailbox_status(self.cfg)

        self.assertTrue(out["ok"], out)
        self.assertEqual(out["path"], path)
        self.assertEqual(out["resolved_via"], "ancestor")
        self.assertEqual(out["ancestor_slug"], self.project_slug)

    def test_exact_cwd_match_reports_exact(self) -> None:
        path = self.mailbox_file(self.project_slug, "")
        self.chdir(self.project)

        out = devin.devin_mailbox_status(self.cfg)

        self.assertTrue(out["ok"], out)
        self.assertEqual(out["path"], path)
        self.assertEqual(out["resolved_via"], "exact")
        self.assertIsNone(out["ancestor_slug"])

    def test_dash_collapsed_spelling_reports_collapsed(self) -> None:
        path = self.mailbox_file(self.project_slug.replace("--", "-"), "")
        out = devin.devin_mailbox_status(self.cfg, workdir=self.project)
        self.assertTrue(out["ok"], out)
        self.assertEqual(out["path"], path)
        self.assertEqual(out["resolved_via"], "collapsed")
        self.assertIsNone(out["ancestor_slug"])

    def test_no_ancestor_mailbox_still_requires_a_target(self) -> None:
        self.chdir(self.deep)
        out = devin.devin_mailbox_status(self.cfg)
        self.assertFalse(out["ok"])
        self.assertEqual(out["error"]["code"], "mailbox_target_required")
        self.assertEqual(self.mailbox_names(), [])

    def test_closest_ancestor_wins_over_a_higher_one(self) -> None:
        far = self.mailbox_file(devin.mailbox_slug(self.root), "")
        near = self.mailbox_file(self.project_slug, "")
        self.chdir(self.deep)

        out = devin.devin_mailbox_status(self.cfg)

        self.assertTrue(out["ok"], out)
        self.assertEqual(out["path"], near)
        self.assertNotEqual(out["path"], far)
        self.assertEqual(out["ancestor_slug"], self.project_slug)

    def test_collapsed_tie_on_an_ancestor_is_ambiguous(self) -> None:
        # Two files that collapse to the SAME ancestor slug but whose spellings
        # differ from the exact slug: neither is an exact match, so the ancestor
        # candidate is ambiguous instead of guessed.
        first = self.mailbox_file(self.project_slug.replace("--", "-"), "")
        second = self.mailbox_file(
            self.project_slug.replace("--", "-").replace("-users", "---users", 1), ""
        )
        self.assertNotEqual(os.path.basename(first), self.project_slug + ".md")
        out = devin.devin_mailbox_status(self.cfg, workdir=self.sub)
        self.assertFalse(out["ok"], out)
        self.assertEqual(out["error"]["code"], "ambiguous_mailbox")
        self.assertEqual(len(out["error"]["candidates"]), 2)
        self.assertNotIn(os.path.basename(first), (self.project_slug + ".md",))
        self.assertTrue(os.path.isfile(second))

    def test_never_resolves_a_single_segment_ancestor(self) -> None:
        # Only a bare drive slug and a drive-plus-one-folder slug exist.
        self.mailbox_file("c", "")
        self.mailbox_file("c--users", "")
        self.chdir(self.deep)

        out = devin.devin_mailbox_status(self.cfg)

        self.assertFalse(out["ok"])
        self.assertEqual(out["error"]["code"], "mailbox_target_required")

    def test_explicit_workdir_in_a_subdir_prefers_the_ancestor_file(self) -> None:
        path = self.mailbox_file(self.project_slug, "# Project\n")
        out = devin.devin_mailbox_status(self.cfg, workdir=self.sub)
        self.assertTrue(out["ok"], out)
        self.assertEqual(out["path"], path)
        self.assertEqual(out["resolved_via"], "ancestor")
        self.assertEqual(out["ancestor_slug"], self.project_slug)
        self.assertEqual(self.mailbox_names(), [self.project_slug + ".md"])


class AncestorSendMessageTests(_AncestorBase):
    def test_send_from_nested_cwd_appends_to_the_ancestor_file(self) -> None:
        path = self.mailbox_file(self.project_slug, "# Mailbox\n")
        self.chdir(self.deep)

        out = devin.devin_send_message(self.cfg, "mailbox resolution smoke")

        self.assertTrue(out["ok"], out)
        self.assertEqual(out["path"], path)
        self.assertFalse(out["created"])
        self.assertEqual(out["resolved_via"], "ancestor")
        self.assertEqual(out["ancestor_slug"], self.project_slug)
        self.assertEqual(self.mailbox_names(), [self.project_slug + ".md"])
        text = self.read_text(path)
        self.assertEqual(text.count("## Governor message — "), 1)
        self.assertTrue(text.endswith("mailbox resolution smoke\n"))

    def test_explicit_subdir_workdir_does_not_create_an_orphan_file(self) -> None:
        path = self.mailbox_file(self.project_slug, "")
        out = devin.devin_send_message(self.cfg, "hi devin", workdir=self.sub)

        self.assertTrue(out["ok"], out)
        self.assertEqual(out["path"], path)
        self.assertFalse(out["created"])
        self.assertEqual(out["resolved_via"], "ancestor")
        # No ``<sub-slug>.md`` orphan was created next to the project mailbox.
        self.assertEqual(self.mailbox_names(), [self.project_slug + ".md"])
        self.assertIn("hi devin", self.read_text(path))

    def test_explicit_workdir_creates_a_file_only_without_an_ancestor(self) -> None:
        out = devin.devin_send_message(self.cfg, "hi devin", workdir=self.sub)

        self.assertTrue(out["ok"], out)
        self.assertTrue(out["created"])
        self.assertEqual(out["resolved_via"], "exact")
        self.assertIsNone(out["ancestor_slug"])
        self.assertEqual(
            out["path"],
            os.path.join(self.mailbox_dir, devin.mailbox_slug(self.sub) + ".md"),
        )
        self.assertTrue(os.path.isfile(out["path"]))

    def test_single_segment_ancestors_are_never_used_for_sending(self) -> None:
        self.mailbox_file("c--users", "untouched")
        out = devin.devin_send_message(self.cfg, "hi", workdir=self.sub)
        self.assertTrue(out["ok"], out)
        self.assertTrue(out["created"])
        self.assertEqual(
            self.read_text(os.path.join(self.mailbox_dir, "c--users.md")),
            "untouched",
        )


if __name__ == "__main__":
    unittest.main()
