# Fix brief: devin mailbox resolution needs ancestor-prefix fallback

## Sources
- https://microsoft.github.io/multi-agent-reference-architecture/docs/agents-communication/Request-Based.html
- https://docs.python.org/3/library/os.path.html

## Context
Repo `C:\Users\Zrald\Gerald-ai\gerald_overlay`. Work ONLY in `tools/`. Python `C:\Python314\python.exe`. Test: `python -m unittest discover -s tools/tests` from repo root (or `discover -s tests` from tools/).

USER-SEEN BUG: Gerald called `devin_send_message` and it failed — the TTS said "sent to Devin" but nothing arrived. Root cause verified live: `_resolve_mailbox` (tools/gerald_tools/devin.py ~line 548) with no explicit `workdir`/`session_id` uses `os.getcwd()` → slug `c--users-zrald-gerald-ai-gerald-overlay` → `_find_existing_mailbox` finds no exact/collapsed match → error `mailbox_target_required` (lines ~609-614). The mailbox dir (`C:\Users\Zrald\mycall\extensiondevin\runtime\mailbox`) contains `c--users-zrald-gerald-ai.md` — the mailbox for the PROJECT ROOT `C:\Users\Zrald\Gerald-ai` — and Gerald's daemon runs from a subdirectory of it.

## Fix
In `_resolve_mailbox` (and share via `_find_existing_mailbox` or a new helper `_find_existing_mailbox_ancestor`), implement ANCESTOR-PREFIX resolution for the existing-file lookup:

- Compute the target slug as today (`mailbox_slug(target)`).
- First try exact/collapsed match (unchanged — existing semantics).
- If none, progressively strip the trailing `-segment` from the slug and retry, until a file matches or the slug has < 2 segments (never match a bare drive slug like `c`). Closest ancestor = longest matching prefix wins. If TWO files match the same ancestor candidate → `ambiguous_mailbox` (existing error path).
- Rules:
  * Implicit (cwd) target: ancestor match → use that file (this is THE fix); still `mailbox_target_required` when no ancestor exists either.
  * Explicit `workdir`/`session_id` target: ancestor existing file WINS over creating `slug.md` — only create the new file when no ancestor exists. Rationale: a caller naming a subdir of a project wants the project mailbox, not a new orphan file.
  * Record HOW it resolved in the result: extend `resolution`/`source` reporting with `resolved_via: "exact"|"collapsed"|"ancestor"` and `ancestor_slug` when applicable, and surface it in `devin_send_message`/`devin_mailbox_status` results (the resolution dict already carries `slug`/`source`/`exists` — add fields, don't remove).
- Segment-stripping must happen on the SLUG (`-` separators after `mailbox_slug` normalization), not filesystem dirs — slugs lose the separator distinction but `-segment` walking is the established convention here (see `_collapsed_slug`).

## Edge cases (tests REQUIRED in the matching test file — find `test_devin*.py` or wherever devin tests live)
- cwd `Gerald-ai\gerald_overlay` + mailbox `c--users-zrald-gerald-ai.md` → resolves ancestor, `resolved_via:"ancestor"`.
- cwd `Gerald-ai\gerald_overlay\tools` → same file, same result.
- cwd `Gerald-ai` → exact match, `resolved_via:"exact"`.
- cwd with NO ancestor mailbox → `mailbox_target_required` (unchanged).
- Two files where collapsed slug ties → `ambiguous_mailbox` (unchanged).
- Explicit workdir pointing at a subdir: ancestor file wins over creating a new md.
- Never resolves `c--users` or `c` (single-segment guard).
- `devin_mailbox_status` default call works from a nested cwd (regression = the user's exact symptom).
- Existing tests keep passing: `python -m unittest discover -s tests` from tools/ → no failures.

## Report
Diff summary, the ancestor-walk semantics as implemented, test count delta, and paste a live `devin_mailbox_status` + `devin_send_message` (dry small message is OK — it appends to the real mailbox so keep text trivial like "mailbox resolution smoke") result from cwd=tools/ showing `resolved_via:"ancestor"`.
