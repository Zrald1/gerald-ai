# `tools/user_generated/` — agent-written scripts

Scripts in this folder were written **by Gerald itself at runtime**, not by a
human. When no existing tool fits the user's request, Gerald composes a Python
script with its file tools, runs it with the shell/terminal tools, verifies the
real output, and iterates until it works — instead of telling the user the
capability is missing.

## Convention

1. **One-off work** goes to a temp directory. Nothing is left behind.
2. **Reusable work** is written here as `<snake_case_name>.py` with a
   `if __name__ == "__main__":` entry point, so it can be re-run by hand.
3. Every persisted script gets **one README index line** below, so a human can
   review it before it is promoted into the canonical tool surface
   (`tools/gerald_tools/` via `toolforge_create`, or a hand-written tool).
4. Scripts here are **not** part of the MCP tool surface. They are only run
   through the shell/terminal tools, which are guarded writes/high risk and
   therefore still require approval in the Flutter app.

## Index

_No persisted agent-written scripts yet._

| Script | Written | Purpose | Reviewed |
| --- | --- | --- | --- |
