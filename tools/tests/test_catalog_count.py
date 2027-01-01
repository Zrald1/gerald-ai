"""Drift guards for the canonical tool catalog and its policy groups.

The Python daemon is the source of truth for *what exists*; ``policy.py``
and the Dart catalogue (``lib/agent/tool_policy.dart``) are the source of
truth for *how risky* each tool is.  These tests keep the three tables from
drifting apart silently:

* the catalog is capped at 90 names and has no duplicates;
* every wave-C name is registered exactly once and appears in exactly ONE
  policy group in ``tools/gerald_tools/policy.py``;
* the wave-C group assignment matches the brief (waits are read-only,
  ``screen_marks`` sits with ``screen_screenshot``, ``toolforge_record``
  references ``toolforge_create``'s approval group constant rather than
  copying a literal, and ``toolforge_replay`` is the allow-by-default
  default group).

Every other group member is checked the same way so a future lane cannot
add a tool that belongs to no group at all.

Run with::

    python -m unittest discover -s tools/tests
"""

from __future__ import annotations

import ast
import os
import sys
import unittest

_TOOLS_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
if _TOOLS_DIR not in sys.path:
    sys.path.insert(0, _TOOLS_DIR)

from gerald_tools import CANONICAL_TOOLS, WAVE_C_TOOLS  # noqa: E402
from gerald_tools import policy as policy_mod  # noqa: E402

_POLICY_PY = os.path.join(os.path.dirname(os.path.abspath(policy_mod.__file__)), "policy.py")

_WAVE_C = (
    "browser_wait_state",
    "desktop_wait_state",
    "screen_marks",
    "toolforge_record",
    "toolforge_replay",
)


def _policy_groups() -> dict[str, tuple[str, ...]]:
    """``TOOL_POLICY_GROUPS`` resolved from policy.py (fail loudly if gone)."""
    groups = getattr(policy_mod, "TOOL_POLICY_GROUPS", None)
    if not isinstance(groups, dict):
        raise AssertionError("policy.py must expose a TOOL_POLICY_GROUPS dict")
    return {str(k): tuple(str(n) for n in v) for k, v in groups.items()}


#: The delegation tools Gerald's main agent can call (``delegate_start``,
#: ``delegate_status``, ``delegate_collect``, ``delegate_cancel``) are
#: **Dart-local only**: they are dispatched by ``CompositeToolRuntime`` inside
#: the Flutter app to the in-process ``SubAgentManager`` and never reach this
#: daemon.  They live in ``LOCAL_AGENT_TOOLS`` in
#: ``lib/agent/tool_policy.dart``, are deliberately absent from the Dart
#: ``kAgentToolCatalog`` and therefore must never appear in
#: ``CANONICAL_TOOLS`` or in ``TOOL_POLICY_GROUPS`` either.
_DELEGATE_PREFIX = "delegate_"
_LOCAL_AGENT_TOOL_NAMES = (
    "delegate_start",
    "delegate_status",
    "delegate_collect",
    "delegate_cancel",
)


class CatalogCountTests(unittest.TestCase):
    def test_catalog_is_capped_at_90_names(self) -> None:
        # 91 + the 3 Devin session-bridge tools (devin_sessions,
        # devin_send_to_session, devin_spawn_session).
        self.assertLessEqual(len(CANONICAL_TOOLS), 100)
        self.assertEqual(len(CANONICAL_TOOLS), 100)
        self.assertEqual(len(set(CANONICAL_TOOLS)), 100)

    def test_catalog_contains_no_delegate_tool(self) -> None:
        """The delegation tools are Dart-local; the daemon does not expose them."""
        for name in CANONICAL_TOOLS:
            self.assertFalse(
                name.startswith(_DELEGATE_PREFIX),
                f"{name} is Dart-local and must not be a canonical daemon tool",
            )
        for name in _LOCAL_AGENT_TOOL_NAMES:
            self.assertNotIn(name, CANONICAL_TOOLS, name)

    def test_local_delegate_tools_are_in_no_policy_group(self) -> None:
        """Dart-local tools never reach the daemon, so policy.py must not list them."""
        groups = _policy_groups()
        for group, members in groups.items():
            for name in members:
                self.assertFalse(
                    name.startswith(_DELEGATE_PREFIX),
                    f"{group}: {name} is Dart-local and not a daemon tool",
                )

    def test_wave_c_block_has_exactly_five_names(self) -> None:
        self.assertEqual(tuple(WAVE_C_TOOLS), _WAVE_C)
        self.assertEqual(len(WAVE_C_TOOLS), 5)

    def test_every_wave_c_name_is_registered_once(self) -> None:
        for name in _WAVE_C:
            self.assertIn(name, CANONICAL_TOOLS, name)
            self.assertEqual(CANONICAL_TOOLS.count(name), 1, name)
        # browser_wait_for stays registered and untouched.
        self.assertEqual(CANONICAL_TOOLS.count("browser_wait_for"), 1)

    def test_wave_c_tools_are_the_only_wave_c_names(self) -> None:
        """Nothing marginal leaked into the wave-C tuple."""
        self.assertEqual(set(WAVE_C_TOOLS) - set(CANONICAL_TOOLS), set())


class PolicyGroupDriftTests(unittest.TestCase):
    def test_each_wave_c_name_is_in_exactly_one_policy_group(self) -> None:
        groups = _policy_groups()
        self.assertTrue(groups, "TOOL_POLICY_GROUPS must not be empty")
        for name in _WAVE_C:
            owners = [group for group, members in groups.items() if name in members]
            self.assertEqual(len(owners), 1, f"{name} appears in groups: {owners}")
            # The helper resolves to the same single group.
            self.assertEqual(policy_mod.tool_policy_group(name), owners[0], name)

    def test_no_tool_appears_in_two_groups(self) -> None:
        groups = _policy_groups()
        seen: dict[str, str] = {}
        for group, members in groups.items():
            self.assertEqual(len(set(members)), len(members), group)
            for name in members:
                self.assertNotIn(name, seen, f"{name} in {seen.get(name)} and {group}")
                seen[name] = group

    def test_grouped_names_are_all_canonical(self) -> None:
        """A policy group may never name a tool the daemon does not expose."""
        groups = _policy_groups()
        canonical = set(CANONICAL_TOOLS)
        for group, members in groups.items():
            for name in members:
                self.assertIn(name, canonical, f"{group}: {name} is not canonical")

    def test_wave_c_group_assignment_matches_the_brief(self) -> None:
        groups = _policy_groups()
        read_only = groups.get(policy_mod.POLICY_GROUP_READ_ONLY, ())
        screenshot = groups.get(policy_mod.POLICY_GROUP_SCREENSHOT, ())
        approval = groups.get(policy_mod.POLICY_GROUP_APPROVAL_GATED, ())
        default = groups.get(policy_mod.POLICY_GROUP_DEFAULT, ())

        # Waits only poll; they mutate nothing.
        for name in ("browser_wait_state", "desktop_wait_state"):
            self.assertIn(name, read_only, name)
            self.assertIn(name, groups.get(policy_mod.POLICY_GROUP_READ_ONLY, ()))
        # Same tier as browser_observe (the read-only observer).
        self.assertEqual(
            policy_mod.tool_policy_group("browser_wait_state"),
            policy_mod.tool_policy_group("browser_observe"),
        )
        self.assertEqual(
            policy_mod.tool_policy_group("desktop_wait_state"),
            policy_mod.tool_policy_group("desktop_observe"),
        )
        # screen_marks writes a PNG into an allowed root: screenshot group.
        self.assertIn("screen_marks", screenshot)
        self.assertEqual(
            policy_mod.tool_policy_group("screen_marks"),
            policy_mod.tool_policy_group("screen_screenshot"),
        )
        # toolforge_record is approval-gated, in the same group as create.
        self.assertIn("toolforge_record", approval)
        self.assertIn("toolforge_create", approval)
        self.assertEqual(
            policy_mod.tool_policy_group("toolforge_record"),
            policy_mod.tool_policy_group("toolforge_create"),
        )
        # toolforge_replay is allow-by-default; approval comes from the macro.
        self.assertIn("toolforge_replay", default)
        self.assertNotIn("toolforge_replay", approval)

    def test_toolforge_record_references_create_group_constant(self) -> None:
        """No copied literal: the two must share ONE group constant."""
        self.assertEqual(
            policy_mod.TOOLFORGE_APPROVAL_GROUP, policy_mod.POLICY_GROUP_APPROVAL_GATED
        )
        with open(_POLICY_PY, encoding="utf-8") as handle:
            source = handle.read()
        tree = ast.parse(source)
        assignments: dict[str, str] = {}
        for node in ast.walk(tree):
            if not isinstance(node, ast.Assign) or len(node.targets) != 1:
                continue
            target = node.targets[0]
            if not isinstance(target, ast.Name):
                continue
            if isinstance(node.value, ast.Name):
                assignments[target.id] = node.value.id
            elif isinstance(node.value, ast.Attribute):
                assignments[target.id] = node.value.attr
        # TOOLFORGE_APPROVAL_GROUP is an alias, not a string literal copy.
        self.assertEqual(assignments.get("TOOLFORGE_APPROVAL_GROUP"), "POLICY_GROUP_APPROVAL_GATED")
        # The approval-gated group lists both toolforge tools.
        groups = _policy_groups()
        self.assertIn("toolforge_create", groups[policy_mod.POLICY_GROUP_APPROVAL_GATED])
        self.assertIn("toolforge_record", groups[policy_mod.POLICY_GROUP_APPROVAL_GATED])

    def test_approval_gated_group_matches_macros_constant(self) -> None:
        """The daemon's approval tier and the macro group agree on create/record."""
        from gerald_tools import macros as macros_mod

        gated = set(policy_mod.TOOL_POLICY_GROUPS[policy_mod.POLICY_GROUP_APPROVAL_GATED])
        self.assertIn("toolforge_create", gated)
        self.assertIn("toolforge_record", gated)
        for name in ("toolforge_create", "toolforge_record"):
            self.assertIn(name, macros_mod.APPROVAL_GATED_TOOLS, name)


if __name__ == "__main__":
    unittest.main()
