# Recorded macros

Compiled record/replay macros (`<name>.macro.json`) are written here by
`toolforge_record(action="stop", save=true)` and executed by
`toolforge_replay`.

The JSON is data only — no Python is generated from a recording.  Refs are
never reused: each recorded ref is rewritten to a symbolic selector
(`{role, name, automation_id?}`) that replay resolves to a **fresh** ref,
failing closed on 0 (`selector_not_found`) or >1 (`selector_ambiguous`)
matches.

Secrets are never stored: redacted arguments become `{{var:<i>.<arg>}}`
placeholders filled in at replay time via `toolforge_replay(vars=...)`.
