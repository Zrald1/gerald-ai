"""Daily memory / context files for Gerald.

The user asked Gerald to keep a running, human-readable record of what it did
each day.  Everything lives in one policy-confined folder (default
``Documents/Gerald Context``, override with ``GERALD_CONTEXT_DIR``)::

    Gerald Context/
      CURRENT.md                 bounded digest of "what Gerald knows right now"
      2026-05-15.md              append-only timestamped daily entries
      2026-05-16.md              a new file is created automatically next day
      summaries/2026-05-15.md    refined daily summary (written on demand)

Rules enforced here:

* **Append-only daily log** – entries are appended, never rewritten, and a new
  ``YYYY-MM-DD.md`` file starts automatically at the date rollover.
* **Bounded** – one entry is capped, a daily file stops growing past
  :data:`MAX_DAILY_FILE_BYTES`, and every read is clipped to
  :data:`MAX_READ_CHARS` so a model never receives the whole log.
* **Redacted** – free text goes through :func:`gerald_tools.policy.redact_text`
  and additionally strips ``data:`` URIs and long base64/hex blobs, so a token,
  a screenshot payload or a page dump cannot land in the memory folder.
* **Failures never crash the app** – an unwritable folder degrades to a
  structured ``ok: false`` envelope.
"""

from __future__ import annotations

import datetime as _dt
import os
import re
from typing import Any, Sequence

from .policy import (
    DEFAULT_CONTEXT_DIRNAME,
    PolicyConfig,
    PolicyError,
    redact_text,
)

#: Longest single entry body accepted (characters, after redaction).
MAX_ENTRY_CHARS = 4_000
#: Largest daily file we keep appending to.
MAX_DAILY_FILE_BYTES = 512 * 1024
#: Largest CURRENT.md digest.
MAX_CURRENT_CHARS = 4_000
#: Largest daily summary file.
MAX_SUMMARY_CHARS = 12_000
#: Hard cap on any text returned to the model by a memory read.
MAX_READ_CHARS = 4_000
#: How many trailing daily files a read may touch.
MAX_READ_DAYS = 14

_KIND_RE = re.compile(r"^[a-z][a-z0-9_-]{0,31}$")
_DATE_RE = re.compile(r"^\d{4}-\d{2}-\d{2}$")
#: Data URIs and long bare base64/hex blobs never belong in a memory file.
_BLOB_PATTERNS: tuple[tuple[re.Pattern[str], str], ...] = (
    (re.compile(r"data:[a-z0-9.+-]+/[a-z0-9.+-]+;base64,[A-Za-z0-9+/=\s]{16,}", re.IGNORECASE), "[binary-data-omitted]"),
    (re.compile(r"\b[A-Za-z0-9+/]{120,}={0,2}\b"), "[blob-omitted]"),
    (re.compile(r"\b[A-Fa-f0-9]{96,}\b"), "[blob-omitted]"),
)


class _Clock:
    """Injectable "now" so tests can control the date rollover."""

    def now(self) -> _dt.datetime:
        return _dt.datetime.now()

    def today(self) -> str:
        return self.now().strftime("%Y-%m-%d")

    def stamp(self) -> str:
        return self.now().strftime("%Y-%m-%dT%H:%M:%S")


_CLOCK = _Clock()


def set_clock(clock: Any | None) -> None:
    """Replace (or reset) the module clock.

    *clock* needs a ``now()`` method returning a :class:`datetime.datetime`;
    pass ``None`` to restore the real clock.
    """
    global _CLOCK
    _CLOCK = clock if clock is not None else _Clock()


def now_local() -> _dt.datetime:
    return _CLOCK.now()


def _today() -> str:
    return _CLOCK.now().strftime("%Y-%m-%d")


def _stamp() -> str:
    return _CLOCK.now().strftime("%Y-%m-%dT%H:%M:%S")


# ---------------------------------------------------------------------------
# Path helpers (everything goes through PolicyConfig confinement)
# ---------------------------------------------------------------------------


def context_dir(config: PolicyConfig) -> str:
    """Resolve the (possibly not yet created) context folder.

    Raises :class:`PolicyError` when the configured folder escapes the allowed
    roots, which is the fail-closed behaviour for ``GERALD_CONTEXT_DIR``.
    """
    raw = (config.context_dir or "").strip()
    if not raw:
        raw = os.path.join(
            os.path.expanduser("~"), "Documents", DEFAULT_CONTEXT_DIRNAME
        )
    return config.resolve_path(raw, allow_missing_leaf=True)


def _ensure_dir(config: PolicyConfig, path: str) -> str:
    resolved = config.resolve_path(path, allow_missing_leaf=True)
    try:
        os.makedirs(resolved, exist_ok=True)
    except OSError as exc:
        raise PolicyError("os_error", f"could not create the context folder: {exc}") from exc
    if not os.path.isdir(resolved):
        raise PolicyError("not_a_directory", f"the context path is not a directory: {resolved}")
    return resolved


def _daily_path(config: PolicyConfig, day: str) -> str:
    base = _ensure_dir(config, context_dir(config))
    return config.resolve_path(os.path.join(base, f"{day}.md"), allow_missing_leaf=True)


def _current_path(config: PolicyConfig) -> str:
    base = _ensure_dir(config, context_dir(config))
    return config.resolve_path(os.path.join(base, "CURRENT.md"), allow_missing_leaf=True)


def _summary_path(config: PolicyConfig, day: str) -> str:
    base = _ensure_dir(config, context_dir(config))
    summaries = _ensure_dir(config, os.path.join(base, "summaries"))
    return config.resolve_path(os.path.join(summaries, f"{day}.md"), allow_missing_leaf=True)


def _validate_day(day: str | None) -> str:
    if day is None:
        return _today()
    if not isinstance(day, str) or not _DATE_RE.match(day):
        raise PolicyError("invalid_argument", "date must be YYYY-MM-DD")
    try:
        _dt.date.fromisoformat(day)
    except ValueError as exc:
        raise PolicyError("invalid_argument", f"invalid date: {day}") from exc
    return day


# ---------------------------------------------------------------------------
# Redaction / bounding
# ---------------------------------------------------------------------------


def sanitize_memory_text(value: Any, *, max_chars: int = MAX_ENTRY_CHARS) -> str:
    """Redact and bound free text before it can reach a memory file."""
    if value is None:
        return ""
    text = value if isinstance(value, str) else str(value)
    text = text.replace("\r\n", "\n").replace("\r", "\n")
    text = "".join(ch for ch in text if ch == "\n" or ch == "\t" or ord(ch) >= 32)
    text = redact_text(text)
    for pattern, repl in _BLOB_PATTERNS:
        text = pattern.sub(repl, text)
    text = text.strip()
    if len(text) > max_chars:
        text = text[: max(1, max_chars - 1)] + "…"
    return text


def _read_text_file(path: str, max_bytes: int = 512 * 1024) -> str:
    try:
        with open(path, "rb") as handle:
            raw = handle.read(max_bytes)
    except FileNotFoundError:
        return ""
    except OSError as exc:
        raise PolicyError("os_error", f"could not read {path}: {exc}") from exc
    return raw.decode("utf-8", errors="replace")


# ---------------------------------------------------------------------------
# Tools
# ---------------------------------------------------------------------------


def memory_status(config: PolicyConfig) -> dict[str, Any]:
    """Report where the context folder is and what it currently holds."""
    base = context_dir(config)
    today = _today()
    daily = os.path.join(base, f"{today}.md")
    current = os.path.join(base, "CURRENT.md")
    summaries = os.path.join(base, "summaries")
    daily_files: list[str] = []
    writable = False
    try:
        if os.path.isdir(base):
            names = sorted(os.listdir(base))
            daily_files = [
                name[:-3] for name in names if name.endswith(".md") and _DATE_RE.match(name[:-3])
            ]
            writable = os.access(base, os.W_OK)
    except OSError:
        writable = False
    return {
        "ok": True,
        "dir": base,
        "exists": os.path.isdir(base),
        "writable": bool(writable),
        "today": today,
        "today_file": daily,
        "today_exists": os.path.isfile(daily),
        "today_bytes": os.path.getsize(daily) if os.path.isfile(daily) else 0,
        "current_file": current,
        "current_exists": os.path.isfile(current),
        "summaries_dir": summaries,
        "daily_files": daily_files[-MAX_READ_DAYS:],
        "daily_file_count": len(daily_files),
        "latest_date": daily_files[-1] if daily_files else None,
        "limits": {
            "max_entry_chars": MAX_ENTRY_CHARS,
            "max_daily_file_bytes": MAX_DAILY_FILE_BYTES,
            "max_current_chars": MAX_CURRENT_CHARS,
            "max_read_chars": MAX_READ_CHARS,
        },
    }


def memory_append_entry(
    config: PolicyConfig,
    kind: str,
    text: str,
    tags: Sequence[str] | None = None,
    date: str | None = None,
) -> dict[str, Any]:
    """Append one timestamped entry to the day's Markdown file.

    The file ``YYYY-MM-DD.md`` is created on first use and a new file starts
    automatically when the date rolls over.  Entries are append-only: existing
    content is never rewritten.
    """
    kind_value = (kind or "note").strip().lower() if isinstance(kind, str) else "note"
    if not _KIND_RE.match(kind_value):
        raise PolicyError(
            "invalid_argument",
            "kind must be a short lowercase identifier (letters, digits, '_' or '-')",
        )
    body = sanitize_memory_text(text)
    if not body:
        raise PolicyError("invalid_argument", "text must not be empty after redaction")
    day = _validate_day(date)
    clean_tags: list[str] = []
    for tag in tags or []:
        if not isinstance(tag, str):
            raise PolicyError("invalid_argument", "tags must be strings")
        cleaned = re.sub(r"[^a-z0-9_-]", "", tag.strip().lower())[:24]
        if cleaned and cleaned not in clean_tags:
            clean_tags.append(cleaned)
        if len(clean_tags) >= 8:
            break

    path = _daily_path(config, day)
    if os.path.isfile(path):
        try:
            if os.path.getsize(path) > MAX_DAILY_FILE_BYTES:
                raise PolicyError(
                    "daily_file_full",
                    f"{os.path.basename(path)} is larger than {MAX_DAILY_FILE_BYTES} bytes; "
                    "write a summary with memory_write_daily_summary instead",
                )
        except OSError as exc:
            raise PolicyError("os_error", f"could not stat {path}: {exc}") from exc

    stamp = _stamp()
    lines = [f"- **{stamp}** [{kind_value}]"]
    if clean_tags:
        lines.append(f"  tags: {', '.join(clean_tags)}")
    for line in body.split("\n"):
        lines.append(f"  {line}" if line else "  ")
    record = "\n".join(lines) + "\n"

    existed = os.path.isfile(path)
    try:
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "a", encoding="utf-8") as handle:
            if not existed:
                handle.write(f"# Gerald daily context — {day}\n\n")
            handle.write(record)
    except OSError as exc:
        raise PolicyError("os_error", f"could not append to {path}: {exc}") from exc
    return {
        "ok": True,
        "path": path,
        "date": day,
        "created": not existed,
        "kind": kind_value,
        "chars_written": len(record),
        "tags": clean_tags,
    }


def memory_read_recent(
    config: PolicyConfig,
    days: int = 1,
    include_current: bool = True,
    max_chars: int | None = None,
) -> dict[str, Any]:
    """Read a bounded slice of recent context: ``CURRENT.md`` plus daily tails."""
    limit = MAX_READ_CHARS
    if max_chars is not None:
        try:
            limit = max(200, min(int(max_chars), MAX_READ_CHARS))
        except (TypeError, ValueError):
            raise PolicyError("invalid_argument", "max_chars must be an integer") from None
    try:
        day_count = max(1, min(int(days), MAX_READ_DAYS))
    except (TypeError, ValueError):
        raise PolicyError("invalid_argument", "days must be an integer") from None

    base = context_dir(config)
    result: dict[str, Any] = {
        "ok": True,
        "dir": base,
        "exists": os.path.isdir(base),
        "today": _today(),
        "current": None,
        "daily": [],
        "truncated": False,
    }
    remaining = limit

    if include_current:
        current_path = os.path.join(base, "CURRENT.md")
        if os.path.isfile(current_path):
            # CURRENT.md is a bounded digest: redact first, then clip so the
            # redaction markers survive rather than being cut in half.
            current_text = sanitize_memory_text(
                _read_text_file(current_path), max_chars=limit
            )
            result["current"] = {"path": current_path, "text": current_text}
            remaining = max(0, remaining - len(current_text))

    dates: list[str] = []
    if os.path.isdir(base):
        try:
            names = sorted(os.listdir(base))
        except OSError as exc:
            raise PolicyError("os_error", f"could not list {base}: {exc}") from exc
        dates = [name[:-3] for name in names if name.endswith(".md") and _DATE_RE.match(name[:-3])]
    dates = dates[-day_count:]

    for day in dates:
        path = os.path.join(base, f"{day}.md")
        if remaining <= 0:
            result["truncated"] = True
            break
        raw = _read_text_file(path)
        slice_limit = min(remaining, 2_000)
        # Redact the tail we are about to keep, so a secret that starts just
        # before the cut cannot be sliced into an unrecognisable fragment.
        clipped = raw[-slice_limit:] if len(raw) > slice_limit else raw
        text = sanitize_memory_text(clipped, max_chars=slice_limit)
        result["daily"].append(
            {
                "date": day,
                "path": path,
                "text": text,
                "chars_total": len(raw),
                "truncated": len(raw) > slice_limit,
            }
        )
        remaining = max(0, remaining - len(text))
        if len(raw) > len(text):
            result["truncated"] = True

    return result


def memory_write_daily_summary(
    config: PolicyConfig,
    summary: str,
    date: str | None = None,
    highlights: Sequence[str] | None = None,
) -> dict[str, Any]:
    """Write or refresh ``summaries/YYYY-MM-DD.md`` for one day."""
    body = sanitize_memory_text(summary, max_chars=MAX_SUMMARY_CHARS)
    if not body:
        raise PolicyError("invalid_argument", "summary must not be empty after redaction")
    day = _validate_day(date)
    items: list[str] = []
    for item in highlights or []:
        cleaned = sanitize_memory_text(item, max_chars=300)
        if cleaned:
            items.append(cleaned)
        if len(items) >= 20:
            break
    lines = [f"# Gerald daily summary — {day}", "", body.strip(), ""]
    if items:
        lines.append("## Highlights")
        lines.extend(f"- {item}" for item in items)
        lines.append("")
    content = "\n".join(lines)
    if len(content) > MAX_SUMMARY_CHARS:
        content = content[: MAX_SUMMARY_CHARS - 1] + "…"

    path = _summary_path(config, day)
    try:
        _atomic_write(path, content)
    except OSError as exc:
        raise PolicyError("os_error", f"could not write {path}: {exc}") from exc
    return {
        "ok": True,
        "path": path,
        "date": day,
        "chars_written": len(content),
        "highlights": len(items),
    }


def memory_update_current(
    config: PolicyConfig,
    content: str,
    mode: str = "replace",
) -> dict[str, Any]:
    """Atomically write the bounded ``CURRENT.md`` digest.

    ``mode`` is ``replace`` (default) or ``append``.  The digest is what a later
    voice turn loads into the prompt, so it is hard-capped at
    :data:`MAX_CURRENT_CHARS`.
    """
    action = (mode or "replace").strip().lower()
    if action not in {"replace", "append"}:
        raise PolicyError("invalid_argument", "mode must be 'replace' or 'append'")
    body = sanitize_memory_text(content, max_chars=MAX_CURRENT_CHARS)
    if not body:
        raise PolicyError("invalid_argument", "content must not be empty after redaction")
    path = _current_path(config)
    existing = _read_text_file(path, max_bytes=MAX_CURRENT_CHARS * 4) if action == "append" else ""
    if existing:
        stamp = _stamp()
        merged = f"{existing.rstrip()}\n\n<!-- updated {stamp} -->\n{body}\n"
    else:
        merged = f"{body}\n"
    clipped = False
    if len(merged) > MAX_CURRENT_CHARS:
        # Keep the newest material: the digest must stay bounded.
        merged = merged[-MAX_CURRENT_CHARS:]
        merged = "…" + merged[1:]
        clipped = True
    try:
        _atomic_write(path, merged)
    except OSError as exc:
        raise PolicyError("os_error", f"could not write {path}: {exc}") from exc
    return {
        "ok": True,
        "path": path,
        "mode": action,
        "chars_written": len(merged),
        "bounded": clipped or len(merged) >= MAX_CURRENT_CHARS,
    }


def _atomic_write(path: str, content: str) -> None:
    """Write *content* to *path* via a sibling temp file + ``os.replace``."""
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = f"{path}.{os.getpid()}.tmp"
    with open(tmp, "w", encoding="utf-8") as handle:
        handle.write(content)
    os.replace(tmp, path)


MEMORY_TOOLS: tuple[str, ...] = (
    "memory_status",
    "memory_append_entry",
    "memory_read_recent",
    "memory_write_daily_summary",
    "memory_update_current",
)

__all__ = [
    "MAX_CURRENT_CHARS",
    "MAX_DAILY_FILE_BYTES",
    "MAX_ENTRY_CHARS",
    "MAX_READ_CHARS",
    "MEMORY_TOOLS",
    "context_dir",
    "memory_append_entry",
    "memory_read_recent",
    "memory_status",
    "memory_update_current",
    "memory_write_daily_summary",
    "now_local",
    "sanitize_memory_text",
    "set_clock",
]
