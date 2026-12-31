Your ancestor-prefix fix in tools/gerald_tools/devin.py is landed and verified working live (devin_mailbox_status from a nested cwd resolves resolved_via:"ancestor" -> c--users-zrald-gerald-ai.md; existing 52 devin tests pass).

MISSING: regression tests for the new behavior. The existing test file was unreadable for you (secret filter). Create a NEW file `tools/tests/test_devin_mailbox_ancestor.py` (self-contained, use tempfile dirs + monkeypatch env like other tests do — check test_devin_bridge.py conventions via `search` if the file is still unreadable; devin.py's ENV_DEVIN_MAILBOX_DIR override + mailbox_slug() are all you need).

Cover:
1. nested cwd (a/b under project) + mailbox at project-root slug -> resolves ancestor, resolved_via="ancestor", ancestor_slug set
2. exact cwd match -> resolved_via="exact"
3. no ancestor -> mailbox_target_required
4. two collapsed-equal candidates -> ambiguous_mailbox
5. never resolves single-segment ancestor (slug like "c" or "c--users")
6. explicit workdir under a project with an ancestor file -> ancestor wins over creating slug.md
7. devin_send_message path: append lands in the ANCESTOR file, not a new orphan file (use a temp mailbox dir via env override)

Run: python -m unittest tests.test_devin_mailbox_ancestor -v AND discover -s tests (no regressions). Report results verbatim.
