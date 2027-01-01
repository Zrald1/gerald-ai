"""Visible fire-and-forget launcher (``app_open``).

Why this tool exists: ``shell_run_command`` is synchronous and captures
stdout/stderr through pipes.  GUI launches through it hang or misbehave
(the child inherits the pipe handles, so ``communicate()`` blocks until a
timeout), which pushed every "open X for the user" request into invisible
file operations.  ``app_open`` is the opposite semantic: it asks Windows to
open the target VISIBLY with its default handler — a folder in Explorer, a
document in its app, a URL in the browser, an executable on the desktop —
and returns immediately without waiting for the target to exit.

Honesty contract:
  * Fire-and-forget means the result proves the launch request was accepted,
    NOT that a window is on screen.  The caller verifies visible outcomes
    with ``win_list`` / ``desktop_observe`` — never claim the window is
    showing without looking.
  * Silent/background execution is a different tool (``shell_run_command``);
    ``app_open`` is never the invisible path.
"""
from __future__ import annotations

import os
import sys
from typing import Any

from .policy import PolicyError

MAX_TARGET_CHARS = 500
MAX_ARGS_CHARS = 500


def _validate_text(value: Any, field: str, cap: int) -> str:
    text = str(value or "").strip()
    if not text:
        raise PolicyError("invalid_target", f"{field} must be a non-empty string")
    if len(text) > cap:
        raise PolicyError("invalid_target", f"{field} too long (max {cap} chars)")
    return text


def app_open(
    config,
    target: str,
    arguments: str | None = None,
    workdir: str | None = None,
) -> dict[str, Any]:
    """Open a file, folder, URL or application VISIBLY for the user.

    Fire-and-forget: returns as soon as Windows accepts the request.  Use
    win_list or desktop_observe afterwards when the result matters.
    """
    del config  # policy/approval is enforced at the dispatch layer
    if os.name != "nt":
        raise PolicyError(
            "unsupported_platform", "app_open currently supports Windows only"
        )
    target_text = _validate_text(target, "target", MAX_TARGET_CHARS)
    args_text = ""
    if arguments is not None:
        args_text = str(arguments)
        if len(args_text) > MAX_ARGS_CHARS:
            raise PolicyError(
                "invalid_target", f"arguments too long (max {MAX_ARGS_CHARS} chars)"
            )
    cwd = None
    if workdir:
        cwd_text = str(workdir).strip()
        if cwd_text and os.path.isdir(cwd_text):
            cwd = cwd_text
    try:
        # show_cmd=1 is SW_SHOWNORMAL: the visible default.  os.startfile is
        # the canonical shell "open" — it never waits for the child to exit.
        os.startfile(  # noqa: S606 - intentional user-facing visible launch
            target_text,
            "open",
            args_text,
            cwd or "",
            1,
        )
    except OSError as exc:
        raise PolicyError("launch_failed", f"Windows refused the open: {exc}") from exc
    return {
        "ok": True,
        "launched": True,
        "visible": True,
        "target": target_text,
        "arguments": args_text or None,
        "verify": (
            "fire-and-forget: confirm the window actually appeared with "
            "win_list or desktop_observe before claiming it is open"
        ),
    }


__all__ = ["app_open"]
