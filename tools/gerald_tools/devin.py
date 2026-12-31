"""Devin bridge tools for Gerald (wave 1).

Gerald can already drive its own desktop/browser.  These tools add a *safe,
bounded* window onto the Devin side of the workflow so Gerald can answer
"what is Devin doing?" and leave a message for a live Devin window:

``devin_status``
    Where the Devin session DB / mailbox folder / task-loop file are, whether
    they are readable, and the current task-loop phase and item counts.
``devin_list_sessions``
    Bounded, newest-first summaries from ``%APPDATA%\\devin\\cli\\sessions.db``
    (hidden sessions excluded).
``devin_read_session``
    Bounded, redacted tail of one session's ``message_nodes.chat_message`` rows.
``devin_task_progress``
    ``.devin/task-loop.json`` (goal + checkpoint + bounded pending/done slices).
``devin_mailbox_status``
    Resolve the governor mailbox markdown file and summarise the newest
    ``## Governor message`` entry.
``devin_send_message``
    **Approval-gated** append of exactly one ``## Governor message — <iso>``
    entry to a resolved mailbox file.

Safety rules enforced here (see the merged plan):

* The Devin CLI database is opened **read-only** (``file:...?mode=ro`` +
  ``PRAGMA query_only=ON``) and only the ``sessions`` / ``message_nodes``
  tables are ever read.  Nothing under ``%APPDATA%\\devin`` other than
  ``sessions.db`` is touched: no prompt history, metadata blobs, tool-call
  state, subagent heads, logs, keys or tokens.
* Every result is bounded (session count, transcript tail, pending/done slices,
  message length, mailbox excerpt).
* ANSI/OSC escapes and control characters are stripped and common secret
  shapes are redacted before any transcript text reaches a model.
* ``devin_send_message`` refuses empty/oversized/secret-looking text, refuses
  to forge ``## Governor message`` / ``## Worker reply`` headings, never echoes
  the message body back, and returns an honest ``ok: false`` envelope when a
  mailbox target cannot be resolved unambiguously.
* Argument-shape mistakes raise :class:`PolicyError` (like the sibling tool
  modules, the wrapper turns it into the standard error envelope); every
  operational failure returns the same
  ``{"ok": false, "error": {"code": ..., "message": ...}}`` envelope shape.
"""

from __future__ import annotations

import datetime as _dt
import json
import os
import re
import sqlite3
from typing import Any, Mapping, Sequence
from urllib.parse import quote

from .policy import (
    DEFAULT_USER,
    SECRET_PATTERNS,
    PolicyConfig,
    PolicyError,
    redact_text,
)

# ---------------------------------------------------------------------------
# Paths / env overrides
# ---------------------------------------------------------------------------

ENV_DEVIN_DB_PATH = "GERALD_DEVIN_DB_PATH"
ENV_DEVIN_MAILBOX_DIR = "GERALD_DEVIN_MAILBOX_DIR"
ENV_TASK_LOOP_PATH = "GERALD_TASK_LOOP_PATH"

#: ``C:\\Users\\Zrald\\mycall\\extensiondevin\\runtime\\mailbox``
DEFAULT_MAILBOX_DIR = os.path.join(
    DEFAULT_USER, "mycall", "extensiondevin", "runtime", "mailbox"
)
#: ``C:\\Users\\Zrald\\Gerald-ai\\.devin\\task-loop.json``
DEFAULT_TASK_LOOP_PATH = os.path.join(
    DEFAULT_USER, "Gerald-ai", ".devin", "task-loop.json"
)

# ---------------------------------------------------------------------------
# Limits
# ---------------------------------------------------------------------------

#: Default / hard cap for ``devin_list_sessions``.
DEFAULT_SESSION_LIMIT = 20
MAX_SESSION_LIMIT = 50
#: How many visible session rows we are willing to scan before filtering.
MAX_SESSION_SCAN = 500
#: Default / hard cap for the ``devin_read_session`` transcript tail.
DEFAULT_TRANSCRIPT_TAIL = 12
MAX_TRANSCRIPT_TAIL = 50
#: Characters kept per transcript message / in total.
MAX_MESSAGE_TEXT_CHARS = 2_000
MAX_TRANSCRIPT_CHARS = 16_000
#: Default / hard cap for pending/done/nextActions/artifacts lists.
DEFAULT_TASK_LIMIT = 20
MAX_TASK_LIMIT = 100
MAX_TASK_TEXT_CHARS = 2_000
MAX_TASK_ITEM_CHARS = 500
#: Longest ``devin_send_message`` body accepted.
MAX_MESSAGE_CHARS = 2_000
#: Largest mailbox markdown file we keep appending to.
MAX_MAILBOX_BYTES = 512 * 1024
#: Shortest / longest accepted session id or workdir string.
MAX_ID_CHARS = 200
MAX_WORKDIR_CHARS = 1_024
#: Bounds for mailbox summaries.
MAX_MAILBOX_SUMMARY_CHARS = 600
MAX_MAILBOX_HEADING_CHARS = 200
MAX_MAILBOX_ENTRIES_SCANNED = 400
MAX_TITLE_CHARS = 200
MAX_SLUG_CHARS = 200

# ---------------------------------------------------------------------------
# Text cleaning / redaction
# ---------------------------------------------------------------------------

#: ANSI CSI sequences, OSC sequences and two-byte escapes.
_ANSI_CSI_RE = re.compile(r"\x1b\[[0-?]*[ -/]*[@-~]")
_ANSI_OSC_RE = re.compile(r"\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)")
_ANSI_ESC_RE = re.compile(r"\x1b[@-Z\\-_]")
#: C0/C1 control characters that never belong in a transcript excerpt.
_CONTROL_RE = re.compile(r"[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]")

#: Data URIs and long bare base64/hex blobs.
_BLOB_PATTERNS: tuple[tuple[re.Pattern[str], str], ...] = (
    (
        re.compile(
            r"data:[a-z0-9.+-]+/[a-z0-9.+-]+;base64,[A-Za-z0-9+/=\s]{16,}",
            re.IGNORECASE,
        ),
        "[binary-data-omitted]",
    ),
    (re.compile(r"\b[A-Za-z0-9+/]{120,}={0,2}\b"), "[blob-omitted]"),
    (re.compile(r"\b[A-Fa-f0-9]{96,}\b"), "[blob-omitted]"),
)

#: Secret shapes that :data:`gerald_tools.policy.SECRET_PATTERNS` misses
#: (AWS access-key ids, explicit ``*_secret*``/``*_token`` assignments).
_EXTRA_SECRET_PATTERNS: tuple[tuple[re.Pattern[str], str], ...] = (
    (re.compile(r"\b(?:AKIA|ASIA|ABIA|ACCA)[0-9A-Z]{16}\b"), "***"),
    (
        re.compile(
            r"(?i)\b(?:aws_secret_access_key|client_secret|refresh_token|"
            r"id_token|session_token|passphrase|private_key)\s*[:=]\s*\S+"
        ),
        "***",
    ),
    (
        re.compile(r"(?i)\b(?:api[_-]?key|access[_-]?key)\s*[:=]\s*\S+"),
        "***",
    ),
)

#: Any of these appearing in a *message* means the message is refused.
_SECRET_DETECTORS: tuple[re.Pattern[str], ...] = tuple(
    pattern for pattern, _ in SECRET_PATTERNS
) + tuple(pattern for pattern, _ in _EXTRA_SECRET_PATTERNS)

#: A mailbox body may never forge an entry heading.
_FORGED_HEADING_RE = re.compile(
    r"^\s*##\s*(?:Governor message|Worker reply)\b", re.IGNORECASE | re.MULTILINE
)


def _strip_escapes(text: str) -> str:
    """Remove ANSI/OSC escapes and control characters."""
    text = _ANSI_OSC_RE.sub("", text)
    text = _ANSI_CSI_RE.sub("", text)
    text = _ANSI_ESC_RE.sub("", text)
    text = text.replace("\r\n", "\n").replace("\r", "\n")
    return _CONTROL_RE.sub("", text)


def clean_text(value: Any, max_chars: int = MAX_MESSAGE_TEXT_CHARS) -> str:
    """Escape-strip, redact and bound free text coming from Devin state."""
    if value is None:
        return ""
    text = value if isinstance(value, str) else str(value)
    text = _strip_escapes(text)
    text = redact_text(text)
    for pattern, replacement in _EXTRA_SECRET_PATTERNS:
        text = pattern.sub(replacement, text)
    for pattern, replacement in _BLOB_PATTERNS:
        text = pattern.sub(replacement, text)
    text = text.strip()
    if max_chars > 0 and len(text) > max_chars:
        text = text[: max(1, max_chars - 1)] + "…"
    return text


def _bound(value: Any, max_chars: int) -> tuple[str, bool]:
    text = value if isinstance(value, str) else ("" if value is None else str(value))
    if max_chars > 0 and len(text) > max_chars:
        return text[: max(1, max_chars - 1)] + "…", True
    return text, False


def looks_like_secret(text: str) -> bool:
    """True when *text* matches any known secret shape."""
    if not isinstance(text, str) or not text:
        return False
    return any(pattern.search(text) for pattern in _SECRET_DETECTORS)


def _error(code: str, message: str, **extra: Any) -> dict[str, Any]:
    error: dict[str, Any] = {"code": code, "message": message}
    error.update(extra)
    return {"ok": False, "error": error}


def _clamp_int(name: str, value: Any, low: int, high: int) -> int:
    if isinstance(value, bool) or value is None:
        raise PolicyError("invalid_argument", f"{name} must be an integer")
    try:
        number = int(value)
    except (TypeError, ValueError):
        raise PolicyError("invalid_argument", f"{name} must be an integer") from None
    if isinstance(value, float) and not value.is_integer():
        raise PolicyError("invalid_argument", f"{name} must be an integer")
    if number < low or number > high:
        raise PolicyError(
            "invalid_argument", f"{name} must be between {low} and {high}"
        )
    return number


def _clean_identifier(name: str, value: Any, *, max_chars: int = MAX_ID_CHARS) -> str:
    if not isinstance(value, str) or not value.strip():
        raise PolicyError("invalid_argument", f"{name} must be a non-empty string")
    text = value.strip()
    if "\x00" in text:
        raise PolicyError("invalid_argument", f"{name} contains a NUL byte")
    if any(ch in text for ch in ("\n", "\r", "\t")):
        raise PolicyError("invalid_argument", f"{name} contains control characters")
    if len(text) > max_chars:
        raise PolicyError("invalid_argument", f"{name} exceeds {max_chars} characters")
    return text


def _clean_path_arg(name: str, value: Any, *, max_chars: int = MAX_WORKDIR_CHARS) -> str:
    if not isinstance(value, str) or not value.strip():
        raise PolicyError("invalid_argument", f"{name} must be a non-empty string")
    text = value.strip().strip('"')
    if "\x00" in text:
        raise PolicyError("invalid_argument", f"{name} contains a NUL byte")
    if any(ch in text for ch in ("\n", "\r")):
        raise PolicyError("invalid_argument", f"{name} contains control characters")
    if len(text) > max_chars:
        raise PolicyError("invalid_argument", f"{name} exceeds {max_chars} characters")
    if ".." in [part for part in re.split(r"[\\/]+", text) if part]:
        raise PolicyError(
            "path_traversal", f"{name} must not contain a '..' traversal segment"
        )
    return text


# ---------------------------------------------------------------------------
# Resolved paths (env overrides + defaults)
# ---------------------------------------------------------------------------


def devin_db_path() -> str:
    """Resolved Devin CLI database path (override ``GERALD_DEVIN_DB_PATH``)."""
    override = (os.environ.get(ENV_DEVIN_DB_PATH) or "").strip().strip('"')
    if override:
        return os.path.abspath(override)
    appdata = (os.environ.get("APPDATA") or "").strip()
    if not appdata:
        appdata = os.path.join(os.path.expanduser("~"), "AppData", "Roaming")
    return os.path.abspath(os.path.join(appdata, "devin", "cli", "sessions.db"))


def mailbox_dir() -> str:
    """Resolved governor mailbox folder (override ``GERALD_DEVIN_MAILBOX_DIR``)."""
    override = (os.environ.get(ENV_DEVIN_MAILBOX_DIR) or "").strip().strip('"')
    if override:
        return os.path.abspath(override)
    return DEFAULT_MAILBOX_DIR


def task_loop_path() -> str:
    """Resolved task-loop file (override ``GERALD_TASK_LOOP_PATH``)."""
    override = (os.environ.get(ENV_TASK_LOOP_PATH) or "").strip().strip('"')
    if override:
        return os.path.abspath(override)
    return DEFAULT_TASK_LOOP_PATH


# ---------------------------------------------------------------------------
# Read-only Devin CLI database access
# ---------------------------------------------------------------------------

_REQUIRED_SESSION_COLUMNS = (
    "id",
    "working_directory",
    "title",
    "model",
    "agent_mode",
    "created_at",
    "last_activity_at",
    "hidden",
)
_REQUIRED_MESSAGE_COLUMNS = (
    "row_id",
    "session_id",
    "node_id",
    "chat_message",
    "created_at",
)


class _DbUnavailable(Exception):
    """A structured, model-safe Devin DB failure."""

    def __init__(self, code: str, message: str) -> None:
        super().__init__(message)
        self.code = code
        self.message = message


def sqlite_readonly_uri(path: str) -> str:
    """``file:...?mode=ro`` URI for *path* (never writable)."""
    posix = os.path.abspath(path).replace("\\", "/")
    return "file:" + quote(posix, safe="/:~+") + "?mode=ro"


def open_devin_db() -> sqlite3.Connection:
    """Open ``sessions.db`` read-only; raise :class:`_DbUnavailable` on failure.

    Only this one file is ever opened: no other file under ``%APPDATA%\\devin``
    is read, and the connection refuses writes twice over (``mode=ro`` URI plus
    ``PRAGMA query_only=ON``).
    """
    path = devin_db_path()
    if "\x00" in path:
        raise _DbUnavailable("invalid_argument", "the Devin DB path contains a NUL byte")
    if not os.path.isfile(path):
        raise _DbUnavailable(
            "devin_db_missing", f"the Devin session database was not found: {path}"
        )
    try:
        connection = sqlite3.connect(sqlite_readonly_uri(path), uri=True, timeout=2.0)
    except sqlite3.Error as exc:
        raise _DbUnavailable(
            "devin_db_unreadable", f"could not open the Devin database read-only: {exc}"
        ) from exc
    try:
        connection.row_factory = sqlite3.Row
        connection.execute("PRAGMA query_only = ON")
    except sqlite3.Error as exc:  # pragma: no cover - defensive
        connection.close()
        raise _DbUnavailable(
            "devin_db_unreadable", f"could not prepare the Devin database: {exc}"
        ) from exc
    return connection


def _table_columns(connection: sqlite3.Connection, table: str) -> set[str] | None:
    if table not in {"sessions", "message_nodes"}:
        raise PolicyError("invalid_argument", f"unexpected table name: {table}")
    try:
        rows = connection.execute(f"PRAGMA table_info({table})").fetchall()
    except sqlite3.Error as exc:
        raise _DbUnavailable(
            "devin_db_unreadable", f"could not introspect table {table}: {exc}"
        ) from exc
    if not rows:
        return None
    columns: set[str] = set()
    for row in rows:
        try:
            columns.add(str(row["name"]))
        except (IndexError, KeyError, TypeError):
            columns.add(str(row[1]))
    return columns


def _require_schema(
    connection: sqlite3.Connection,
    table: str,
    required: Sequence[str],
) -> None:
    columns = _table_columns(connection, table)
    if columns is None:
        raise _DbUnavailable(
            "devin_schema_mismatch",
            f"the Devin database has no {table} table",
        )
    missing = [name for name in required if name not in columns]
    if missing:
        raise _DbUnavailable(
            "devin_schema_mismatch",
            f"the Devin {table} table is missing expected columns: {', '.join(missing)}",
        )


def _iso_from_epoch(value: Any) -> str | None:
    """Unix epoch seconds -> ISO-8601 UTC (best effort, never raises)."""
    if value is None or isinstance(value, bool):
        return None
    try:
        number = float(value)
    except (TypeError, ValueError):
        text = clean_text(value, 64)
        return text or None
    if number != number:  # NaN
        return None
    if number > 1e11:  # milliseconds
        number /= 1000.0
    try:
        stamp = _dt.datetime.fromtimestamp(number, tz=_dt.timezone.utc)
    except (OverflowError, OSError, ValueError):
        return None
    return stamp.replace(microsecond=0).isoformat()


def _row_value(row: sqlite3.Row, key: str, default: Any = None) -> Any:
    try:
        return row[key]
    except (IndexError, KeyError, TypeError):
        return default


def _session_summary(row: sqlite3.Row) -> dict[str, Any]:
    title, _ = _bound(clean_text(_row_value(row, "title") or "", MAX_TITLE_CHARS), MAX_TITLE_CHARS)
    return {
        "id": clean_text(_row_value(row, "id") or "", MAX_ID_CHARS),
        "title": title,
        "working_directory": clean_text(
            _row_value(row, "working_directory") or "", MAX_WORKDIR_CHARS
        ),
        "model": clean_text(_row_value(row, "model") or "", 80) or None,
        "agent_mode": clean_text(_row_value(row, "agent_mode") or "", 80) or None,
        "created_at": _iso_from_epoch(_row_value(row, "created_at")),
        "last_activity_at": _iso_from_epoch(_row_value(row, "last_activity_at")),
        "last_activity_epoch": _row_value(row, "last_activity_at"),
    }


def _normalise_dir(value: str) -> str:
    text = str(value or "").strip().strip('"')
    if not text:
        return ""
    return os.path.normcase(os.path.normpath(text)).rstrip("\\/")


def _dir_matches(workdir: str, session_dir: str) -> bool:
    """True when the session lives in (or under) *workdir*."""
    wanted = _normalise_dir(workdir)
    candidate = _normalise_dir(session_dir)
    if not wanted or not candidate:
        return False
    if candidate == wanted:
        return True
    return candidate.startswith(wanted + os.sep)


# ---------------------------------------------------------------------------
# Mailbox resolution
# ---------------------------------------------------------------------------


def mailbox_slug(workdir: str) -> str:
    """Mailbox file slug: workdir lowercased, every non-alphanumeric -> ``-``.

    ``C:\\Users\\Zrald\\mycall`` becomes ``c--users-zrald-mycall``, which is the
    spelling of the mailbox files Devin's ``devin-inbox`` skill actually reads.
    """
    raw = str(workdir or "").strip().strip('"')
    if not raw:
        return ""
    slug = re.sub(r"[^a-z0-9]", "-", raw.lower())
    if len(slug) > MAX_SLUG_CHARS:
        slug = slug[:MAX_SLUG_CHARS]
    return slug.strip("-")


def _collapsed_slug(slug: str) -> str:
    return re.sub(r"-+", "-", slug).strip("-")


def _find_existing_mailbox(dir_path: str, slug: str) -> tuple[str | None, list[str]]:
    """Resolve an *existing* mailbox file for *slug*.

    Returns ``(path, ambiguous_names)``.  Exact slug matches win; otherwise a
    dash-collapsed comparison resolves a file whose slug was written with a
    different (single vs repeated) dash spelling.  More than one candidate is
    reported as ambiguous instead of guessing.
    """
    if not os.path.isdir(dir_path):
        return None, []
    try:
        names = sorted(os.listdir(dir_path))
    except OSError:
        return None, []
    stems = [name[:-3] for name in names if name.lower().endswith(".md")]
    lowered = slug.lower()
    exact = [stem for stem in stems if stem.lower() == lowered]
    if len(exact) == 1:
        return os.path.join(dir_path, exact[0] + ".md"), []
    if len(exact) > 1:
        return None, [stem + ".md" for stem in exact]
    wanted = _collapsed_slug(lowered)
    if not wanted:
        return None, []
    loose = [
        stem for stem in stems if _collapsed_slug(stem.lower()) == wanted
    ]
    if len(loose) == 1:
        return os.path.join(dir_path, loose[0] + ".md"), []
    if len(loose) > 1:
        return None, [stem + ".md" for stem in loose]
    return None, []


#: Smallest number of collapsed slug components an ancestor candidate may keep:
#: the drive plus two directory segments.  A bare drive slug (``c``) or a drive
#: plus a single folder (``c--users``) is never an ancestor match.
MIN_ANCESTOR_COMPONENTS = 3


def _slug_component_count(slug: str) -> int:
    """Number of non-empty dash-separated segments in a collapsed slug."""
    return len([part for part in _collapsed_slug(slug).split("-") if part])


def _ancestor_slugs(slug: str) -> list[str]:
    """Progressively stripped ancestor candidates for *slug*, closest first.

    Walks the normalised slug itself (``-`` boundaries), not the filesystem:
    each step drops one trailing ``-segment``.  Candidates that would collapse
    to fewer than :data:`MIN_ANCESTOR_COMPONENTS` segments are never yielded,
    so ancestor fallback can never resolve ``c`` or ``c--users``.
    """
    candidates: list[str] = []
    current = slug
    while True:
        cut = current.rfind("-")
        if cut <= 0:
            break
        current = current[:cut].rstrip("-")
        if not current or _slug_component_count(current) < MIN_ANCESTOR_COMPONENTS:
            break
        candidates.append(current)
    return candidates


def _find_existing_mailbox_ancestor(
    dir_path: str, slug: str
) -> tuple[str | None, list[str], str | None]:
    """First existing mailbox for an ancestor prefix of *slug*.

    Returns ``(path, ambiguous_names, ancestor_slug)``.  The longest matching
    prefix wins; a candidate that matches more than one file is reported as
    ambiguous immediately rather than skipped.
    """
    for candidate in _ancestor_slugs(slug):
        found, ambiguous = _find_existing_mailbox(dir_path, candidate)
        if ambiguous:
            return None, ambiguous, candidate
        if found is not None:
            return found, [], candidate
    return None, [], None


def _match_kind(path: str, slug: str) -> str:
    """``"exact"`` when the matched file stem equals *slug*, else ``"collapsed"``."""
    stem = os.path.basename(path)[:-3]
    return "exact" if stem.lower() == slug.lower() else "collapsed"


def _session_workdir(session_id: str) -> tuple[str | None, dict[str, Any] | None]:
    """Look up one session's working directory, read-only."""
    connection: sqlite3.Connection | None = None
    try:
        connection = open_devin_db()
        _require_schema(connection, "sessions", _REQUIRED_SESSION_COLUMNS)
        row = connection.execute(
            "SELECT working_directory FROM sessions WHERE id = ?", (session_id,)
        ).fetchone()
    except _DbUnavailable as exc:
        return None, _error(exc.code, exc.message)
    except sqlite3.Error as exc:
        return None, _error(
            "devin_db_unreadable", f"could not read the Devin session: {exc}"
        )
    finally:
        if connection is not None:
            connection.close()
    if row is None:
        return None, _error(
            "session_not_found", f"no Devin session with id {session_id!r} was found"
        )
    workdir = str(_row_value(row, "working_directory") or "").strip()
    if not workdir:
        return None, _error(
            "session_not_found",
            f"Devin session {session_id!r} has no recorded working directory",
        )
    return workdir, None


def _resolve_mailbox(
    workdir: str | None,
    session_id: str | None,
) -> tuple[dict[str, Any] | None, dict[str, Any] | None]:
    """Resolve the mailbox file for a target.

    Returns ``(resolution, error)``.  ``resolution`` carries ``path``,
    ``dir``, ``slug``, ``source`` and ``exists``.  A missing target (no
    ``workdir``/``session_id`` and no mailbox matching Gerald's own workdir) is
    an honest error rather than a guess.
    """
    dir_path = mailbox_dir()
    if "\x00" in dir_path:
        return None, _error(
            "invalid_argument", "the mailbox directory path contains a NUL byte"
        )
    if not os.path.isdir(dir_path):
        return None, _error(
            "mailbox_dir_missing",
            f"the Devin mailbox directory does not exist: {dir_path} "
            f"(override with {ENV_DEVIN_MAILBOX_DIR})",
        )

    explicit = bool(workdir) or bool(session_id)
    target = ""
    source = "workdir"
    if workdir:
        target = _clean_path_arg("workdir", workdir)
        source = "workdir"
    elif session_id:
        sid = _clean_identifier("session_id", session_id)
        resolved, error = _session_workdir(sid)
        if error is not None:
            return None, error
        target = str(resolved)
        source = "session"
    else:
        target = os.getcwd()
        source = "cwd"

    slug = mailbox_slug(target)
    if not slug:
        return None, _error(
            "mailbox_target_required",
            "could not derive a mailbox slug from the working directory; "
            "pass workdir or session_id explicitly",
        )

    existing, ambiguous = _find_existing_mailbox(dir_path, slug)
    if ambiguous:
        return None, _error(
            "ambiguous_mailbox",
            f"several mailbox files match {slug!r}: {', '.join(ambiguous)}; "
            "pass workdir explicitly",
            candidates=ambiguous,
        )
    resolved_via = "exact"
    ancestor_slug: str | None = None
    if existing is not None:
        resolved_via = _match_kind(existing, slug)
        path = existing
    else:
        # Ancestor-prefix fallback: Gerald's daemon runs from a subdirectory of
        # a project whose mailbox is spelled for the project root.
        ancestor_path, ancestor_ambiguous, matched_slug = (
            _find_existing_mailbox_ancestor(dir_path, slug)
        )
        if ancestor_ambiguous:
            return None, _error(
                "ambiguous_mailbox",
                f"several mailbox files match {matched_slug!r}: "
                f"{', '.join(ancestor_ambiguous)}; pass workdir explicitly",
                candidates=ancestor_ambiguous,
            )
        if ancestor_path is not None:
            path = ancestor_path
            resolved_via = "ancestor"
            ancestor_slug = matched_slug
        elif explicit:
            path = os.path.join(dir_path, slug + ".md")
            resolved_via = "exact"
        else:
            return None, _error(
                "mailbox_target_required",
                "no mailbox file matches Gerald's current working directory; "
                "pass workdir or session_id explicitly",
                slug=slug,
            )

    # Defense in depth: the derived slug may contain no separator, and the
    # resolved file must sit directly inside the mailbox directory.
    resolved_dir = os.path.realpath(dir_path)
    resolved_path = os.path.realpath(path)
    if os.path.dirname(resolved_path) != resolved_dir:
        return None, _error(
            "path_not_allowed", f"the resolved mailbox path escapes {dir_path}"
        )
    resolution: dict[str, Any] = {
        "dir": dir_path,
        "path": path,
        "slug": slug,
        "source": source,
        "workdir": target,
        "exists": os.path.isfile(path),
        "resolved_via": resolved_via,
    }
    if ancestor_slug is not None:
        resolution["ancestor_slug"] = ancestor_slug
    return resolution, None


def _parse_mailbox_entries(text: str) -> list[dict[str, Any]]:
    """Split a mailbox file into ``## heading`` entries (bounded)."""
    entries: list[dict[str, Any]] = []
    current: dict[str, Any] | None = None
    for line in text.splitlines():
        if line.startswith("## "):
            if current is not None:
                entries.append(current)
            current = {"heading": line[3:].strip(), "lines": []}
            if len(entries) >= MAX_MAILBOX_ENTRIES_SCANNED:
                break
        elif current is not None:
            current["lines"].append(line)
    if current is not None and len(entries) < MAX_MAILBOX_ENTRIES_SCANNED:
        entries.append(current)
    for entry in entries:
        body_lines = [
            line for line in entry["lines"] if line.strip() not in {"---", ""}
        ]
        entry["body"] = "\n".join(body_lines).strip()
        entry.pop("lines", None)
    return entries


def _entry_kind(heading: str) -> str:
    lowered = heading.strip().lower()
    if lowered.startswith("governor message"):
        return "governor"
    if lowered.startswith("worker reply"):
        return "worker"
    return "other"


def _newest_governor_summary(
    entries: Sequence[Mapping[str, Any]],
) -> tuple[dict[str, Any] | None, int]:
    """Return (bounded newest Governor-message summary, reply count after it)."""
    governor_index: int | None = None
    for index, entry in enumerate(entries):
        if _entry_kind(str(entry.get("heading") or "")) == "governor":
            governor_index = index
    if governor_index is None:
        return None, 0
    entry = entries[governor_index]
    replies_after = sum(
        1
        for other in entries[governor_index + 1 :]
        if _entry_kind(str(other.get("heading") or "")) == "worker"
    )
    body = clean_text(entry.get("body") or "", MAX_MAILBOX_SUMMARY_CHARS)
    heading, _ = _bound(
        clean_text(entry.get("heading") or "", MAX_MAILBOX_HEADING_CHARS),
        MAX_MAILBOX_HEADING_CHARS,
    )
    return (
        {
            "heading": heading,
            "text": body,
            "chars": len(str(entry.get("body") or "")),
            "handled": replies_after > 0,
            "worker_replies_after": replies_after,
            "position": governor_index,
        },
        replies_after,
    )


# ---------------------------------------------------------------------------
# Tools - read only
# ---------------------------------------------------------------------------


def devin_status(config: PolicyConfig) -> dict[str, Any]:
    """Report Devin bridge availability: DB, mailbox folder, task loop, phase.

    ``ok`` stays ``true`` when something is missing: like ``browser_status``
    this is an honest availability report (``exists``/``readable``/``error``
    per source), not a fabricated success.
    """
    db_path = devin_db_path()
    db_info: dict[str, Any] = {
        "path": db_path,
        "exists": os.path.isfile(db_path),
        "readable": False,
        "visible_sessions": None,
        "hidden_sessions": None,
        "error": None,
    }
    if db_info["exists"]:
        connection: sqlite3.Connection | None = None
        try:
            connection = open_devin_db()
            _require_schema(connection, "sessions", _REQUIRED_SESSION_COLUMNS)
            row = connection.execute(
                "SELECT COUNT(*) AS total,"
                " SUM(CASE WHEN COALESCE(hidden, 0) = 0 THEN 1 ELSE 0 END) AS visible"
                " FROM sessions"
            ).fetchone()
            total = int(_row_value(row, "total") or 0)
            visible = int(_row_value(row, "visible") or 0)
            db_info["readable"] = True
            db_info["visible_sessions"] = visible
            db_info["hidden_sessions"] = max(0, total - visible)
        except _DbUnavailable as exc:
            db_info["error"] = {"code": exc.code, "message": exc.message}
        except sqlite3.Error as exc:
            db_info["error"] = {
                "code": "devin_db_unreadable",
                "message": f"could not read the Devin database: {exc}",
            }
        finally:
            if connection is not None:
                connection.close()

    mb_dir = mailbox_dir()
    mailbox_info: dict[str, Any] = {
        "dir": mb_dir,
        "exists": os.path.isdir(mb_dir),
        "file_count": 0,
        "newest_file": None,
    }
    if mailbox_info["exists"]:
        try:
            names = sorted(
                name for name in os.listdir(mb_dir) if name.lower().endswith(".md")
            )
        except OSError:
            names = []
        mailbox_info["file_count"] = len(names)
        mailbox_info["newest_file"] = names[-1] if names else None

    loop_path = task_loop_path()
    task_info: dict[str, Any] = {
        "path": loop_path,
        "exists": os.path.isfile(loop_path),
        "enabled": None,
        "task": None,
        "phase": None,
        "pending": 0,
        "done": 0,
        "error": None,
    }
    if task_info["exists"]:
        payload, error = _read_task_loop()
        if error is not None:
            task_info["error"] = error.get("error")
        else:
            assert payload is not None
            checkpoint = payload.get("checkpoint")
            checkpoint = checkpoint if isinstance(checkpoint, Mapping) else {}
            task_info["enabled"] = bool(payload.get("enabled")) if "enabled" in payload else None
            task_info["task"] = clean_text(checkpoint.get("task") or "", 300) or None
            task_info["phase"] = clean_text(checkpoint.get("phase") or "", 300) or None
            task_info["pending"] = len(_as_list(payload.get("pending")))
            task_info["done"] = len(_as_list(payload.get("done")))

    return {
        "ok": True,
        "database": db_info,
        "mailbox": mailbox_info,
        "task_loop": task_info,
        "available": bool(db_info["readable"] or mailbox_info["exists"] or task_info["exists"]),
        "limits": {
            "max_sessions": MAX_SESSION_LIMIT,
            "max_transcript_tail": MAX_TRANSCRIPT_TAIL,
            "max_task_items": MAX_TASK_LIMIT,
            "max_message_chars": MAX_MESSAGE_CHARS,
        },
    }


def devin_list_sessions(
    config: PolicyConfig,
    workdir: str | None = None,
    limit: int = DEFAULT_SESSION_LIMIT,
) -> dict[str, Any]:
    """Bounded newest-first Devin session summaries (hidden sessions excluded).

    An optional ``workdir`` keeps only sessions whose working directory *is*
    that folder or lives inside it.
    """
    limit_n = _clamp_int("limit", limit, 1, MAX_SESSION_LIMIT)
    filter_dir = _clean_path_arg("workdir", workdir) if workdir else None

    connection: sqlite3.Connection | None = None
    try:
        connection = open_devin_db()
        _require_schema(connection, "sessions", _REQUIRED_SESSION_COLUMNS)
        rows = connection.execute(
            "SELECT id, title, working_directory, model, agent_mode,"
            " created_at, last_activity_at, hidden"
            " FROM sessions"
            " WHERE COALESCE(hidden, 0) = 0"
            " ORDER BY COALESCE(last_activity_at, 0) DESC, id ASC"
            " LIMIT ?",
            (MAX_SESSION_SCAN,),
        ).fetchall()
    except _DbUnavailable as exc:
        return _error(exc.code, exc.message)
    except sqlite3.Error as exc:
        return _error(
            "devin_db_unreadable", f"could not read the Devin sessions: {exc}"
        )
    finally:
        if connection is not None:
            connection.close()

    sessions: list[dict[str, Any]] = []
    matched = 0
    for row in rows:
        summary = _session_summary(row)
        if filter_dir and not _dir_matches(filter_dir, summary["working_directory"]):
            continue
        matched += 1
        if len(sessions) < limit_n:
            sessions.append(summary)

    return {
        "ok": True,
        "db_path": devin_db_path(),
        "workdir": filter_dir,
        "limit": limit_n,
        "count": len(sessions),
        "scanned": len(rows),
        "truncated": matched > len(sessions),
        "sessions": sessions,
    }


def _message_from_row(row: sqlite3.Row) -> dict[str, Any]:
    """Turn one ``message_nodes`` row into a bounded transcript entry."""
    raw = _row_value(row, "chat_message")
    raw_text = raw if isinstance(raw, str) else ("" if raw is None else str(raw))
    role = ""
    body = raw_text
    tool_names: list[str] = []
    tool_call_count = 0
    try:
        payload = json.loads(raw_text)
    except (ValueError, TypeError):
        payload = None
    if isinstance(payload, Mapping):
        role = str(payload.get("role") or "").strip()
        content = payload.get("content")
        if isinstance(content, str):
            body = content
        elif content is None:
            body = ""
        elif isinstance(content, (list, tuple)):
            parts: list[str] = []
            for block in content:
                if isinstance(block, str):
                    parts.append(block)
                elif isinstance(block, Mapping):
                    text = block.get("text")
                    if isinstance(text, str):
                        parts.append(text)
            body = "\n".join(parts)
        else:
            body = str(content)
        calls = payload.get("tool_calls")
        if isinstance(calls, (list, tuple)):
            tool_call_count = len(calls)
            for call in calls:
                if isinstance(call, Mapping):
                    name = call.get("name")
                    if isinstance(name, str) and name.strip():
                        tool_names.append(clean_text(name, 60))
            tool_names = tool_names[:20]
    elif payload is not None:
        body = raw_text

    text, was_cut = _bound(clean_text(body, MAX_MESSAGE_TEXT_CHARS), MAX_MESSAGE_TEXT_CHARS)
    entry: dict[str, Any] = {
        "row_id": _row_value(row, "row_id"),
        "node_id": _row_value(row, "node_id"),
        "role": clean_text(role, 40) or None,
        "created_at": _iso_from_epoch(_row_value(row, "created_at")),
        "text": text,
        "truncated": bool(was_cut),
    }
    if tool_call_count:
        # Tool-call *arguments* are deliberately never surfaced: they can carry
        # commands, paths and payloads.  Only the bounded names are reported.
        entry["tool_call_count"] = tool_call_count
        entry["tool_names"] = tool_names
    return entry


def devin_read_session(
    config: PolicyConfig,
    session_id: str,
    tail: int = DEFAULT_TRANSCRIPT_TAIL,
) -> dict[str, Any]:
    """Bounded, redacted tail of one Devin session transcript."""
    sid = _clean_identifier("session_id", session_id)
    tail_n = _clamp_int("tail", tail, 1, MAX_TRANSCRIPT_TAIL)

    connection: sqlite3.Connection | None = None
    try:
        connection = open_devin_db()
        _require_schema(connection, "sessions", _REQUIRED_SESSION_COLUMNS)
        _require_schema(connection, "message_nodes", _REQUIRED_MESSAGE_COLUMNS)
        row = connection.execute(
            "SELECT id, title, working_directory, model, agent_mode,"
            " created_at, last_activity_at, hidden"
            " FROM sessions WHERE id = ?",
            (sid,),
        ).fetchone()
        if row is None:
            return _error(
                "session_not_found", f"no Devin session with id {sid!r} was found"
            )
        session = _session_summary(row)
        session["hidden"] = bool(_row_value(row, "hidden") or 0)
        rows = connection.execute(
            "SELECT row_id, session_id, node_id, chat_message, created_at"
            " FROM message_nodes WHERE session_id = ?"
            " ORDER BY node_id DESC, row_id DESC LIMIT ?",
            (sid, tail_n),
        ).fetchall()
    except _DbUnavailable as exc:
        return _error(exc.code, exc.message)
    except sqlite3.Error as exc:
        return _error(
            "devin_db_unreadable", f"could not read the Devin transcript: {exc}"
        )
    finally:
        if connection is not None:
            connection.close()

    messages: list[dict[str, Any]] = []
    total_chars = 0
    truncated = False
    # Newest-first iteration keeps the most recent material when the total
    # budget is reached; the collected page is reversed into chronological order.
    for candidate in rows:
        entry = _message_from_row(candidate)
        size = len(entry["text"])
        if messages and total_chars + size > MAX_TRANSCRIPT_CHARS:
            truncated = True
            break
        total_chars += size
        messages.append(entry)
    messages.reverse()

    return {
        "ok": True,
        "db_path": devin_db_path(),
        "session_id": sid,
        "session": session,
        "tail": tail_n,
        "message_count": len(messages),
        "truncated": truncated,
        "total_chars": total_chars,
        "messages": messages,
    }


# ---------------------------------------------------------------------------
# Task loop
# ---------------------------------------------------------------------------


def _as_list(value: Any) -> list[Any]:
    if isinstance(value, list):
        return value
    if isinstance(value, tuple):
        return list(value)
    return []


def _read_task_loop() -> tuple[dict[str, Any] | None, dict[str, Any] | None]:
    path = task_loop_path()
    if "\x00" in path:
        return None, _error(
            "invalid_argument", "the task-loop path contains a NUL byte"
        )
    if not os.path.isfile(path):
        return None, _error(
            "task_loop_not_found",
            f"the task-loop file was not found: {path} "
            f"(override with {ENV_TASK_LOOP_PATH})",
        )
    try:
        with open(path, "rb") as handle:
            raw = handle.read(1_048_576)
    except OSError as exc:
        return None, _error(
            "task_loop_unreadable", f"could not read the task-loop file: {exc}"
        )
    try:
        payload = json.loads(raw.decode("utf-8", errors="replace"))
    except ValueError as exc:
        return None, _error(
            "task_loop_invalid", f"the task-loop file is not valid JSON: {exc}"
        )
    if not isinstance(payload, Mapping):
        return None, _error(
            "task_loop_invalid", "the task-loop file does not contain a JSON object"
        )
    return dict(payload), None


def _bounded_items(
    values: Any, *, limit: int, take_last: bool
) -> tuple[list[str], int, bool]:
    items = _as_list(values)
    total = len(items)
    selected = items[-limit:] if (take_last and total > limit) else items[:limit]
    cleaned = [
        clean_text(item, MAX_TASK_ITEM_CHARS)
        for item in selected
    ]
    return [item for item in cleaned if item], total, total > len(cleaned)


def devin_task_progress(
    config: PolicyConfig,
    limit: int = DEFAULT_TASK_LIMIT,
) -> dict[str, Any]:
    """Read ``.devin/task-loop.json``: goal, checkpoint, bounded item slices.

    ``pending`` returns the *first* ``limit`` entries (the head of the queue is
    what is next), ``done`` the *most recent* ``limit`` entries; both report the
    full total and a truncation flag.
    """
    limit_n = _clamp_int("limit", limit, 1, MAX_TASK_LIMIT)
    payload, error = _read_task_loop()
    if error is not None:
        return error
    assert payload is not None

    checkpoint = payload.get("checkpoint")
    checkpoint = checkpoint if isinstance(checkpoint, Mapping) else {}

    pending, pending_total, pending_truncated = _bounded_items(
        payload.get("pending"), limit=limit_n, take_last=False
    )
    done, done_total, done_truncated = _bounded_items(
        payload.get("done"), limit=limit_n, take_last=True
    )
    next_actions, next_total, next_truncated = _bounded_items(
        checkpoint.get("nextActions"), limit=limit_n, take_last=False
    )
    artifacts, artifacts_total, artifacts_truncated = _bounded_items(
        checkpoint.get("artifacts"), limit=limit_n, take_last=True
    )

    return {
        "ok": True,
        "path": task_loop_path(),
        "enabled": bool(payload.get("enabled")) if "enabled" in payload else None,
        "goal": clean_text(payload.get("goal") or "", MAX_TASK_TEXT_CHARS) or None,
        "checkpoint": {
            "task": clean_text(checkpoint.get("task") or "", 400) or None,
            "phase": clean_text(checkpoint.get("phase") or "", 400) or None,
            "progress": clean_text(checkpoint.get("progress") or "", MAX_TASK_TEXT_CHARS)
            or None,
            "nextActions": next_actions,
            "nextActions_total": next_total,
            "nextActions_truncated": next_truncated,
            "artifacts": artifacts,
            "artifacts_total": artifacts_total,
            "artifacts_truncated": artifacts_truncated,
        },
        "pending": pending,
        "pending_total": pending_total,
        "pending_truncated": pending_truncated,
        "done": done,
        "done_total": done_total,
        "done_truncated": done_truncated,
        "limit": limit_n,
    }


# ---------------------------------------------------------------------------
# Mailbox
# ---------------------------------------------------------------------------


def devin_mailbox_status(
    config: PolicyConfig,
    workdir: str | None = None,
    session_id: str | None = None,
) -> dict[str, Any]:
    """Resolve the governor mailbox file and summarise its newest instruction."""
    resolution, error = _resolve_mailbox(workdir, session_id)
    if error is not None:
        return error
    assert resolution is not None
    path = str(resolution["path"])
    exists = bool(resolution["exists"])

    payload: dict[str, Any] = {
        "ok": True,
        "mailbox_dir": resolution["dir"],
        "path": path,
        "slug": resolution["slug"],
        "target_source": resolution["source"],
        "resolved_via": resolution["resolved_via"],
        "ancestor_slug": resolution.get("ancestor_slug"),
        "exists": exists,
        "bytes": 0,
        "entry_count": 0,
        "governor_message_count": 0,
        "worker_reply_count": 0,
        "newest_governor": None,
        "truncated": False,
    }
    if not exists:
        return payload

    try:
        with open(path, "rb") as handle:
            raw = handle.read(MAX_MAILBOX_BYTES)
    except OSError as exc:
        return _error("os_error", f"could not read the mailbox file: {exc}")
    payload["bytes"] = len(raw)
    text = raw.decode("utf-8", errors="replace")
    entries = _parse_mailbox_entries(text)
    payload["entry_count"] = len(entries)
    payload["governor_message_count"] = sum(
        1 for entry in entries if _entry_kind(str(entry.get("heading") or "")) == "governor"
    )
    payload["worker_reply_count"] = sum(
        1 for entry in entries if _entry_kind(str(entry.get("heading") or "")) == "worker"
    )
    summary, _ = _newest_governor_summary(entries)
    payload["newest_governor"] = summary
    payload["truncated"] = len(raw) >= MAX_MAILBOX_BYTES
    return payload


def devin_send_message(
    config: PolicyConfig,
    text: str,
    workdir: str | None = None,
    session_id: str | None = None,
) -> dict[str, Any]:
    """Append one ``## Governor message`` entry to a resolved mailbox file.

    This is the approval-gated tool: it writes into Devin's inbox so a live
    Devin window picks the instruction up through its ``devin-inbox`` skill.
    The message body is never echoed back in the result or the audit record —
    only its length and the resolved path are.
    """
    if not isinstance(text, str):
        raise PolicyError("invalid_argument", "text must be a string")
    if "\x00" in text:
        raise PolicyError("invalid_argument", "text contains a NUL byte")
    body = _CONTROL_RE.sub("", text.replace("\r\n", "\n").replace("\r", "\n")).strip()
    if not body:
        return _error("invalid_argument", "text must not be empty")
    if len(body) > MAX_MESSAGE_CHARS:
        return _error(
            "message_too_long",
            f"text is {len(body)} characters; the limit is {MAX_MESSAGE_CHARS}",
        )
    if _FORGED_HEADING_RE.search(body):
        return _error(
            "mailbox_injection",
            "text may not contain a '## Governor message' or '## Worker reply' "
            "heading: it would forge a mailbox entry",
        )
    if looks_like_secret(body):
        return _error(
            "secret_in_message",
            "text looks like it contains a credential or secret; remove it "
            "before sending the message to Devin",
        )

    resolution, error = _resolve_mailbox(workdir, session_id)
    if error is not None:
        return error
    assert resolution is not None
    path = str(resolution["path"])

    existed = os.path.isfile(path)
    prefix = ""
    if existed:
        try:
            with open(path, "rb") as handle:
                handle.seek(0, os.SEEK_END)
                size = handle.tell()
                if size > MAX_MAILBOX_BYTES:
                    return _error(
                        "mailbox_file_full",
                        f"the mailbox file is larger than {MAX_MAILBOX_BYTES} bytes: {path}",
                    )
                handle.seek(max(0, size - 2))
                tail = handle.read().decode("utf-8", errors="replace")
        except OSError as exc:
            return _error("os_error", f"could not read the mailbox file: {exc}")
        if tail.endswith("\n\n"):
            prefix = ""
        elif tail.endswith("\n"):
            prefix = "\n"
        else:
            prefix = "\n\n"

    stamp = _dt.datetime.now().astimezone().replace(microsecond=0).isoformat()
    entry = f"---\n## Governor message — {stamp}\n\n{body}\n"
    block = prefix + entry
    try:
        with open(path, "a", encoding="utf-8") as handle:
            handle.write(block)
    except OSError as exc:
        return _error("os_error", f"could not append to the mailbox file: {exc}")

    return {
        "ok": True,
        "path": path,
        "mailbox_dir": resolution["dir"],
        "slug": resolution["slug"],
        "target_source": resolution["source"],
        "resolved_via": resolution["resolved_via"],
        "ancestor_slug": resolution.get("ancestor_slug"),
        "created": not existed,
        "stamp": stamp,
        "message_chars": len(body),
        "bytes_written": len(block.encode("utf-8")),
    }


DEVIN_TOOLS: tuple[str, ...] = (
    "devin_status",
    "devin_list_sessions",
    "devin_read_session",
    "devin_task_progress",
    "devin_mailbox_status",
    "devin_send_message",
)

__all__ = [
    "DEFAULT_MAILBOX_DIR",
    "DEFAULT_SESSION_LIMIT",
    "DEFAULT_TASK_LIMIT",
    "DEFAULT_TASK_LOOP_PATH",
    "DEFAULT_TRANSCRIPT_TAIL",
    "DEVIN_TOOLS",
    "ENV_DEVIN_DB_PATH",
    "ENV_DEVIN_MAILBOX_DIR",
    "ENV_TASK_LOOP_PATH",
    "MAX_MAILBOX_BYTES",
    "MAX_MESSAGE_CHARS",
    "MAX_SESSION_LIMIT",
    "MAX_TASK_LIMIT",
    "MAX_TRANSCRIPT_TAIL",
    "clean_text",
    "devin_db_path",
    "devin_list_sessions",
    "devin_mailbox_status",
    "devin_read_session",
    "devin_send_message",
    "devin_status",
    "devin_task_progress",
    "looks_like_secret",
    "mailbox_dir",
    "mailbox_slug",
    "open_devin_db",
    "sqlite_readonly_uri",
    "task_loop_path",
]
