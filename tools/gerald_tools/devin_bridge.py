"""Gerald <-> Devin session bridge tools (live registry + CLI delivery).

Three tools, following the same conventions as ``gerald_tools.devin``:

``devin_sessions`` (read-only)
    Every Devin session registered on this machine, with the governor's
    ``live`` / ``idle`` / ``stale`` state.

``devin_send_to_session`` (guarded write, audited)
    Deliver a follow-up message into a session's chatbox by resuming it
    headlessly: ``devin -r <session-id> -p <message> --permission-mode
    accept-edits --respect-workspace-trust false``.  The message is passed as
    ONE argv element (never a shell string).

``devin_spawn_session`` (guarded write, audited)
    Start a NEW headless session: ``devin -p <prompt> --permission-mode
    accept-edits --respect-workspace-trust false``, detached so the daemon
    never blocks on it.

Registry discovery (verified against the local governor MCP server at
``C:/Users/Zrald/mycall/extensiondevin/governor_mcp/server.py``):

* sessions: ``%APPDATA%/devin/cli/sessions.db`` (opened read-only; override
  ``GERALD_DEVIN_DB_PATH``).  ``sessions`` / ``message_nodes`` are the only
  tables ever read.
* liveness: ``%APPDATA%/devin/cli/session_locks/<session-id>.lock`` holds the
  owning PID as text.  PID alive -> ``live``; lock file present but the PID is
  dead or the file is unreadable -> ``stale``; no lock file -> ``idle``.
* CLI binary: ``%LOCALAPPDATA%/Programs/Devin/resources/app/extensions/
  windsurf/devin/bin/devin.exe`` (override ``GERALD_DEVIN_EXE``).

Concurrency caveat (from the ``devin-governor`` skill): resuming a ``live``
session opens a second writer on one transcript.  Direct send is the default
because the user asked for chatbox delivery, but every result reports
``concurrent_writer_risk`` honestly.
"""

from __future__ import annotations

import datetime as _dt
import os
import subprocess
from typing import Any, Mapping

from . import devin as _devin
from .policy import PolicyConfig, PolicyError, redact_text

# ---------------------------------------------------------------------------
# Env overrides / defaults
# ---------------------------------------------------------------------------

ENV_DEVIN_EXE = "GERALD_DEVIN_EXE"
ENV_DEVIN_PROJECT_DIR = "GERALD_DEVIN_PROJECT_DIR"
ENV_DEVIN_SEND_TIMEOUT_S = "GERALD_DEVIN_SEND_TIMEOUT_S"

DEFAULT_PROJECT_DIR = os.path.join(
    _devin.DEFAULT_USER, "Gerald-ai", "gerald_overlay"
)
_PERMISSION_MODE = "accept-edits"

#: Bounded send timeout (seconds) and its hard range.
DEFAULT_SEND_TIMEOUT_S = 60
MIN_SEND_TIMEOUT_S = 5
MAX_SEND_TIMEOUT_S = 300

#: Bounded stderr/stdout tails kept in a result.
MAX_TAIL_CHARS = 500
MAX_SESSION_LIMIT = 50
DEFAULT_SESSION_LIMIT = 20
MAX_MESSAGE_CHARS = _devin.MAX_MESSAGE_CHARS

_ACTIVE_STATES = frozenset({"live", "idle", "stale"})


def _error(code: str, message: str, **extra: Any) -> dict[str, Any]:
    error: dict[str, Any] = {"code": code, "message": message}
    error.update(extra)
    return {"ok": False, "error": error}


# ---------------------------------------------------------------------------
# Paths
# ---------------------------------------------------------------------------


def devin_exe_path() -> str:
    """Resolved ``devin`` CLI binary (override ``GERALD_DEVIN_EXE``)."""
    override = (os.environ.get(ENV_DEVIN_EXE) or "").strip().strip('"')
    if override:
        return os.path.abspath(override)
    local = (os.environ.get("LOCALAPPDATA") or "").strip()
    if not local:
        local = os.path.join(os.path.expanduser("~"), "AppData", "Local")
    return os.path.abspath(
        os.path.join(
            local,
            "Programs",
            "Devin",
            "resources",
            "app",
            "extensions",
            "windsurf",
            "devin",
            "bin",
            "devin.exe",
        )
    )


def session_lock_dir() -> str:
    """``session_locks`` next to the session DB (same registry root)."""
    return os.path.join(os.path.dirname(_devin.devin_db_path()), "session_locks")


def project_workdir() -> str:
    """Default workdir for a spawned/sent session."""
    override = (os.environ.get(ENV_DEVIN_PROJECT_DIR) or "").strip().strip('"')
    if override:
        return os.path.abspath(override)
    return DEFAULT_PROJECT_DIR


# ---------------------------------------------------------------------------
# Session state (live / idle / stale)
# ---------------------------------------------------------------------------


def pid_alive(pid: int) -> bool:
    """True when *pid* names a live process (Windows + POSIX best effort)."""
    if not isinstance(pid, int) or pid <= 0:
        return False
    if os.name == "nt":
        try:
            import ctypes

            PROCESS_QUERY_LIMITED_INFORMATION = 0x1000
            handle = ctypes.windll.kernel32.OpenProcess(
                PROCESS_QUERY_LIMITED_INFORMATION, False, pid
            )
            if not handle:
                return False
            ctypes.windll.kernel32.CloseHandle(handle)
            return True
        except Exception:  # pragma: no cover - defensive
            return False
    try:
        os.kill(pid, 0)
    except OSError:
        return False
    return True


def session_state(session_id: str, lock_dir: str | None = None) -> tuple[str, int | None]:
    """``('live'|'idle'|'stale', pid)`` — mirrors the governor's semantics."""
    directory = lock_dir if lock_dir is not None else session_lock_dir()
    path = os.path.join(directory, f"{session_id}.lock")
    if not os.path.isfile(path):
        return "idle", None
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as handle:
            pid = int(handle.read().strip())
    except (OSError, ValueError):
        return "stale", None
    return ("live", pid) if pid_alive(pid) else ("stale", pid)


def _iso_from_epoch(value: Any) -> str | None:
    if value is None or isinstance(value, bool):
        return None
    try:
        number = float(value)
    except (TypeError, ValueError):
        return None
    if number <= 0:
        return None
    if number > 1e11:
        number /= 1000.0
    try:
        stamp = _dt.datetime.fromtimestamp(number, tz=_dt.timezone.utc)
    except (OverflowError, OSError, ValueError):
        return None
    return stamp.replace(microsecond=0).isoformat()


def _normalise_dir(value: str) -> str:
    text = str(value or "").strip().strip('"')
    if not text:
        return ""
    return os.path.normcase(os.path.normpath(text)).rstrip("\\/")


def _dir_matches(workdir: str, session_dir: str) -> bool:
    wanted = _normalise_dir(workdir)
    candidate = _normalise_dir(session_dir)
    if not wanted or not candidate:
        return False
    if candidate == wanted:
        return True
    return candidate.startswith(wanted + os.sep)


def _clean_message(value: Any) -> str:
    if not isinstance(value, str):
        raise PolicyError("invalid_argument", "message must be a string")
    if "\x00" in value:
        raise PolicyError("invalid_argument", "message contains a NUL byte")
    text = value.replace("\r\n", "\n").replace("\r", "\n").strip()
    return text


def _validate_message(message: str) -> dict[str, Any] | None:
    """Return an honest error envelope for an unusable message, else None."""
    if not message:
        return _error("invalid_argument", "message must not be empty")
    if len(message) > MAX_MESSAGE_CHARS:
        return _error(
            "message_too_long",
            f"message is {len(message)} characters; the limit is {MAX_MESSAGE_CHARS}",
        )
    if _devin.looks_like_secret(message):
        return _error(
            "secret_in_message",
            "message looks like it contains a credential or secret; remove it "
            "before sending it to a Devin session",
        )
    return None


# ---------------------------------------------------------------------------
# Registry read
# ---------------------------------------------------------------------------


def _load_sessions(workdir: str | None) -> tuple[list[dict[str, Any]], dict[str, Any] | None]:
    """Newest-first session rows from the read-only Devin session DB."""
    connection = None
    try:
        connection = _devin.open_devin_db()
        connection.row_factory = None  # tuple rows; columns resolved below
    except Exception as exc:  # _DbUnavailable
        code = getattr(exc, "code", "devin_db_unreadable")
        message = getattr(exc, "message", str(exc))
        return [], _error(code, message)
    try:
        cursor = connection.execute(
            "SELECT id, title, working_directory, model, agent_mode,"
            " created_at, last_activity_at, hidden FROM sessions"
        )
        names = [column[0] for column in cursor.description]
        rows = cursor.fetchall()
    except Exception as exc:
        return [], _error(
            "devin_db_unreadable", f"could not read the Devin sessions: {exc}"
        )
    finally:
        connection.close()

    lock_dir = session_lock_dir()
    sessions: list[dict[str, Any]] = []
    for row in rows:
        record = dict(zip(names, row))
        if int(record.get("hidden") or 0) != 0:
            continue
        session_id = _devin.clean_text(record.get("id") or "", _devin.MAX_ID_CHARS)
        if not session_id:
            continue
        working_directory = _devin.clean_text(
            record.get("working_directory") or "", _devin.MAX_WORKDIR_CHARS
        )
        if workdir and not _dir_matches(workdir, working_directory):
            continue
        state, pid = session_state(session_id, lock_dir)
        sessions.append(
            {
                "id": session_id,
                "title": _devin.clean_text(record.get("title") or "", _devin.MAX_TITLE_CHARS),
                "workdir": working_directory,
                "state": state,
                "pid": pid,
                "model": _devin.clean_text(record.get("model") or "", 80) or None,
                "agent_mode": _devin.clean_text(record.get("agent_mode") or "", 80) or None,
                "created_at": _iso_from_epoch(record.get("created_at")),
                "last_activity": _iso_from_epoch(record.get("last_activity_at")),
                "last_activity_epoch": record.get("last_activity_at"),
            }
        )
    sessions.sort(
        key=lambda item: (
            float(item.get("last_activity_epoch") or 0),
            str(item.get("id") or ""),
        ),
        reverse=True,
    )
    return sessions, None


def _most_recent_session(workdir: str | None) -> tuple[str | None, dict[str, Any] | None]:
    """Most recent session id for *workdir* (or None + error envelope)."""
    sessions, error = _load_sessions(workdir)
    if error is not None:
        return None, error
    if not sessions:
        return None, _error(
            "session_not_found",
            "no Devin session matches "
            f"{workdir or project_workdir()!r}; pass session_id explicitly",
        )
    return str(sessions[0]["id"]), None


# ---------------------------------------------------------------------------
# Subprocess plumbing (mockable)
# ---------------------------------------------------------------------------


def _send_argv(exe: str, session_id: str, message: str) -> list[str]:
    """argv for a headless resume — ONE list, no shell string anywhere."""
    return [
        exe,
        "-r",
        session_id,
        "-p",
        message,
        "--permission-mode",
        _PERMISSION_MODE,
        "--respect-workspace-trust",
        "false",
    ]


def _spawn_argv(exe: str, prompt: str) -> list[str]:
    return [
        exe,
        "-p",
        prompt,
        "--permission-mode",
        _PERMISSION_MODE,
        "--respect-workspace-trust",
        "false",
    ]


def _run_devin(argv: list[str], timeout_s: float, cwd: str | None = None):
    """Run the Devin CLI with an argv list, never a shell."""
    return subprocess.run(  # noqa: S603 - argv list, shell disabled
        argv,
        shell=False,
        capture_output=True,
        text=True,
        timeout=timeout_s,
        cwd=cwd,
        check=False,
    )


def _popen_devin(argv: list[str], cwd: str | None = None):
    """Fire-and-forget spawn (detached, no window on Windows)."""
    kwargs: dict[str, Any] = {
        "shell": False,
        "cwd": cwd,
        "stdin": subprocess.DEVNULL,
        "stdout": subprocess.DEVNULL,
        "stderr": subprocess.DEVNULL,
    }
    if os.name == "nt":
        kwargs["creationflags"] = getattr(subprocess, "CREATE_NO_WINDOW", 0) | getattr(
            subprocess, "DETACHED_PROCESS", 0
        )
    else:
        kwargs["start_new_session"] = True
    return subprocess.Popen(argv, **kwargs)  # noqa: S603 - argv list, shell=False


def _tail(text: Any) -> str:
    """Redacted, bounded stderr/stdout tail (never a secret)."""
    if not isinstance(text, str):
        return ""
    cleaned = redact_text(text)
    cleaned = cleaned.strip()
    if len(cleaned) > MAX_TAIL_CHARS:
        cleaned = cleaned[-MAX_TAIL_CHARS:]
    return cleaned


def _clamp_timeout(value: Any) -> float:
    if value is None:
        raw = (os.environ.get(ENV_DEVIN_SEND_TIMEOUT_S) or "").strip()
        try:
            number = float(raw) if raw else float(DEFAULT_SEND_TIMEOUT_S)
        except ValueError:
            number = float(DEFAULT_SEND_TIMEOUT_S)
    else:
        if isinstance(value, bool):
            raise PolicyError("invalid_argument", "timeout_s must be a number")
        try:
            number = float(value)
        except (TypeError, ValueError):
            raise PolicyError("invalid_argument", "timeout_s must be a number") from None
    return max(float(MIN_SEND_TIMEOUT_S), min(float(MAX_SEND_TIMEOUT_S), number))


# ---------------------------------------------------------------------------
# Tools
# ---------------------------------------------------------------------------


def devin_sessions(
    config: PolicyConfig,
    workdir: str | None = None,
    limit: int = DEFAULT_SESSION_LIMIT,
) -> dict[str, Any]:
    """List Devin sessions with state (live/idle/stale) and last activity.

    Implemented by reading the on-disk registry the governor MCP server reads:
    ``%APPDATA%/devin/cli/sessions.db`` (read-only) plus the PID lock files in
    ``%APPDATA%/devin/cli/session_locks/``.
    """
    if isinstance(limit, bool) or not isinstance(limit, int):
        raise PolicyError("invalid_argument", "limit must be an integer")
    if limit < 1 or limit > MAX_SESSION_LIMIT:
        raise PolicyError(
            "invalid_argument", f"limit must be between 1 and {MAX_SESSION_LIMIT}"
        )
    filter_dir = _devin._clean_path_arg("workdir", workdir) if workdir else None

    sessions, error = _load_sessions(filter_dir)
    if error is not None:
        return error

    counts = {"live": 0, "idle": 0, "stale": 0}
    for item in sessions:
        state = str(item.get("state") or "")
        if state in counts:
            counts[state] += 1
    shown = sessions[:limit]
    return {
        "ok": True,
        "source": "registry_db+session_locks",
        "db_path": _devin.devin_db_path(),
        "lock_dir": session_lock_dir(),
        "workdir": filter_dir,
        "limit": limit,
        "count": len(shown),
        "total": len(sessions),
        "truncated": len(sessions) > len(shown),
        "counts": counts,
        "sessions": shown,
    }


def devin_send_to_session(
    config: PolicyConfig,
    message: str,
    session_id: str | None = None,
    workdir: str | None = None,
    timeout_s: float | None = None,
) -> dict[str, Any]:
    """Send a follow-up prompt into a session's chatbox (headless resume).

    ``devin -r <session-id> -p <message>`` appends the message as a real
    follow-up turn in the session transcript.  The message is one argv element
    and is never echoed back nor written to the audit log.

    Concurrency caveat: resuming a ``live`` session means two writers on one
    transcript.  Direct send is the default (the user asked for chatbox
    delivery); the result reports ``concurrent_writer_risk`` so the caller can
    decide, and the governor's mailbox path stays available via
    ``devin_send_message``.
    """
    body = _clean_message(message)
    invalid = _validate_message(body)
    if invalid is not None:
        return invalid
    timeout = _clamp_timeout(timeout_s)

    filter_dir = _devin._clean_path_arg("workdir", workdir) if workdir else None
    if session_id:
        sid = _devin._clean_identifier("session_id", session_id)
    else:
        sid, error = _most_recent_session(filter_dir or project_workdir())
        if error is not None:
            return error
        assert sid is not None

    state, pid = session_state(sid)
    exe = devin_exe_path()
    argv = _send_argv(exe, sid, body)
    try:
        completed = _run_devin(argv, timeout, cwd=None)
    except subprocess.TimeoutExpired:
        return {
            "ok": False,
            "sent": False,
            "session_id": sid,
            "state": state,
            "timed_out": True,
            "timeout_s": timeout,
            "error": {
                "code": "devin_timeout",
                "message": (
                    f"devin did not finish within {timeout:g}s; the message may "
                    "still land in the transcript — check the session before retrying"
                ),
            },
        }
    except FileNotFoundError:
        return {
            "ok": False,
            "sent": False,
            "session_id": sid,
            "error": {
                "code": "devin_missing",
                "message": f"the Devin CLI was not found at {exe} "
                f"(override with {ENV_DEVIN_EXE})",
            },
        }
    except OSError as exc:
        return {
            "ok": False,
            "sent": False,
            "session_id": sid,
            "error": {"code": "os_error", "message": f"could not start devin: {exc}"},
        }

    returncode = getattr(completed, "returncode", None)
    stderr_tail = _tail(getattr(completed, "stderr", ""))
    stdout_tail = _tail(getattr(completed, "stdout", ""))
    payload: dict[str, Any] = {
        "ok": returncode == 0,
        "sent": returncode == 0,
        "session_id": sid,
        "state": state,
        "pid": pid,
        "concurrent_writer_risk": state == "live",
        "message_chars": len(body),
        "timeout_s": timeout,
        "permission_mode": _PERMISSION_MODE,
        "stderr_tail": stderr_tail or None,
        "stdout_tail": stdout_tail or None,
    }
    if returncode != 0:
        payload["ok"] = False
        payload["error"] = {
            "code": "devin_send_failed",
            "message": f"devin exited with code {returncode}",
            "returncode": returncode,
        }
    return payload


def devin_spawn_session(
    config: PolicyConfig,
    prompt: str,
    workdir: str | None = None,
) -> dict[str, Any]:
    """Start a NEW headless Devin session (detached fire-and-forget).

    Returns as soon as the process is spawned — it does not wait for the
    session to finish.  Any early launch error is reported honestly.
    """
    body = _clean_message(prompt)
    invalid = _validate_message(body)
    if invalid is not None:
        return invalid
    cwd = _devin._clean_path_arg("workdir", workdir) if workdir else project_workdir()
    if not os.path.isdir(cwd):
        return _error(
            "path_not_found", f"the workdir does not exist: {cwd}", workdir=cwd
        )
    exe = devin_exe_path()
    argv = _spawn_argv(exe, body)
    try:
        process = _popen_devin(argv, cwd=cwd)
    except FileNotFoundError:
        return {
            "ok": False,
            "spawned": False,
            "workdir": cwd,
            "error": {
                "code": "devin_missing",
                "message": f"the Devin CLI was not found at {exe} "
                f"(override with {ENV_DEVIN_EXE})",
            },
        }
    except OSError as exc:
        return {
            "ok": False,
            "spawned": False,
            "workdir": cwd,
            "error": {"code": "os_error", "message": f"could not start devin: {exc}"},
        }
    return {
        "ok": True,
        "spawned": True,
        "workdir": cwd,
        "pid": getattr(process, "pid", None),
        "prompt_chars": len(body),
        "permission_mode": _PERMISSION_MODE,
        "note": "Detached headless session started; poll devin_sessions for its state.",
    }


DEVIN_BRIDGE_TOOLS: tuple[str, ...] = (
    "devin_sessions",
    "devin_send_to_session",
    "devin_spawn_session",
)

__all__ = [
    "DEFAULT_PROJECT_DIR",
    "DEFAULT_SEND_TIMEOUT_S",
    "DEVIN_BRIDGE_TOOLS",
    "ENV_DEVIN_EXE",
    "ENV_DEVIN_PROJECT_DIR",
    "MAX_MESSAGE_CHARS",
    "devin_exe_path",
    "devin_send_to_session",
    "devin_sessions",
    "devin_spawn_session",
    "pid_alive",
    "project_workdir",
    "session_lock_dir",
    "session_state",
]
