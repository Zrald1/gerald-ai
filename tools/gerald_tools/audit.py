"""Append-only JSONL audit log for Gerald computer-tool invocations."""

from __future__ import annotations

import json
import os
import threading
import time
from typing import Any, Mapping

from .policy import PolicyConfig, redact_arguments, redact_text

_LOCK = threading.Lock()

#: A single JSONL record is clipped to this many characters so an unexpected
#: payload can never grow the log file without bound.
MAX_JSONL_LINE_CHARS = 4_000


def utc_now_iso() -> str:
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())


def append_jsonl(path: str, record: Mapping[str, Any], *, lock: threading.Lock | None = None) -> bool:
    """Append one bounded JSON object as a line to *path*.

    Shared by :class:`AuditLogger` and the browser auto-pair diagnostic log.
    Never raises: a log write must never break a tool call.  Returns ``True``
    when the line was written.
    """
    if not path:
        return False
    try:
        line = json.dumps(record, ensure_ascii=False, default=str)
    except Exception:
        try:
            line = json.dumps({"log_error": "unserialisable record"}, ensure_ascii=False)
        except Exception:  # pragma: no cover - defensive
            return False
    if len(line) > MAX_JSONL_LINE_CHARS:
        line = json.dumps(
            {"ts": record.get("ts"), "event": record.get("event"), "truncated": line[:2000]},
            ensure_ascii=False,
            default=str,
        )
    try:
        directory = os.path.dirname(path)
        if directory:
            os.makedirs(directory, exist_ok=True)
        with lock if lock is not None else _LOCK:
            with open(path, "a", encoding="utf-8") as handle:
                handle.write(line + "\n")
        return True
    except Exception:  # pragma: no cover - audit/diagnostic must never break a tool
        return False


class AuditLogger:
    """Writes one JSON object per line; failures never break the tool call."""

    def __init__(self, config: PolicyConfig) -> None:
        self._config = config

    def log(
        self,
        tool: str,
        arguments: Mapping[str, Any] | None,
        *,
        success: bool,
        error_code: str | None = None,
        error_message: str | None = None,
        duration_ms: float | None = None,
    ) -> None:
        if not self._config.audit_enabled or not self._config.audit_log_path:
            return
        record: dict[str, Any] = {
            "ts": utc_now_iso(),
            "tool": tool,
            "arguments": redact_arguments(arguments or {}),
            "success": bool(success),
        }
        if duration_ms is not None:
            record["duration_ms"] = round(duration_ms, 2)
        if error_code:
            record["error_code"] = error_code
        if error_message:
            record["error"] = redact_text(str(error_message))[:500]
        append_jsonl(self._config.audit_log_path, record)


__all__ = ["AuditLogger", "append_jsonl", "utc_now_iso", "MAX_JSONL_LINE_CHARS"]
