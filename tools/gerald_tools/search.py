"""Bounded filename and text-content search within allowed roots."""

from __future__ import annotations

import fnmatch
import os
import re
from typing import Any

from .policy import (
    MAX_GLOB_DEPTH,
    MAX_LINE_CHARS,
    MAX_SEARCH_FILE_BYTES,
    MAX_SEARCH_FILES_SCANNED,
    MAX_SEARCH_MATCHES_PER_FILE,
    MAX_SEARCH_RESULTS,
    PolicyConfig,
    PolicyError,
)

_SKIP_DIRS = {".git", ".hg", ".svn", "node_modules", "__pycache__", ".venv", "venv", ".idea", ".dart_tool", "build"}


def _walk_files(root: str, name_glob: str | None, max_depth: int):
    """Yield candidate file paths under *root*, skipping heavy/system dirs."""
    root = os.path.abspath(root)
    root_depth = root.rstrip("\\/").count(os.sep)
    for current, dirs, files in os.walk(root, followlinks=False):
        dirs[:] = [d for d in dirs if d.lower() not in _SKIP_DIRS and not d.startswith(".")]
        depth = current.rstrip("\\/").count(os.sep) - root_depth
        if depth >= max_depth:
            dirs[:] = []
        for name in files:
            if name.startswith("."):
                continue
            if name_glob and not fnmatch.fnmatch(name.lower(), name_glob.lower()):
                continue
            yield os.path.join(current, name)


def fs_find_files(
    config: PolicyConfig,
    path: str,
    pattern: str = "*",
    max_results: int = MAX_SEARCH_RESULTS,
    max_depth: int = 6,
) -> dict[str, Any]:
    root = config.resolve_path(path, must_exist=True)
    if not os.path.isdir(root):
        # Single-file "find": match the file itself.
        matched = fnmatch.fnmatch(os.path.basename(root).lower(), (pattern or "*").lower())
        return {"root": root, "pattern": pattern, "results": [{"path": root, "kind": "file"}] if matched else [], "truncated": False}
    max_results = max(1, min(int(max_results), MAX_SEARCH_RESULTS))
    max_depth = max(1, min(int(max_depth), MAX_GLOB_DEPTH))
    results: list[dict[str, Any]] = []
    scanned = 0
    truncated = False
    for dirpath, dirs, files in os.walk(root, followlinks=False):
        dirs[:] = [d for d in dirs if d.lower() not in _SKIP_DIRS]
        root_depth = root.rstrip("\\/").count(os.sep)
        depth = dirpath.rstrip("\\/").count(os.sep) - root_depth
        if depth >= max_depth:
            dirs[:] = []
        for name in dirs:
            scanned += 1
            if pattern and fnmatch.fnmatch(name.lower(), pattern.lower()):
                results.append({"path": os.path.join(dirpath, name), "kind": "directory"})
                if len(results) >= max_results:
                    truncated = True
                    break
        if truncated:
            break
        for name in files:
            scanned += 1
            if scanned > MAX_SEARCH_FILES_SCANNED:
                truncated = True
                break
            if pattern and fnmatch.fnmatch(name.lower(), pattern.lower()):
                results.append({"path": os.path.join(dirpath, name), "kind": "file"})
                if len(results) >= max_results:
                    truncated = True
                    break
        if truncated:
            break
    return {"root": root, "pattern": pattern, "results": results, "scanned": scanned, "truncated": truncated}


def fs_search_text(
    config: PolicyConfig,
    path: str,
    query: str,
    name_glob: str | None = None,
    max_results: int = MAX_SEARCH_RESULTS,
    case_sensitive: bool = False,
    regex: bool = False,
    max_depth: int = 6,
) -> dict[str, Any]:
    if not isinstance(query, str) or not query:
        raise PolicyError("invalid_argument", "query must be a non-empty string")
    root = config.resolve_path(path, must_exist=True)
    max_results = max(1, min(int(max_results), MAX_SEARCH_RESULTS))
    max_depth = max(1, min(int(max_depth), MAX_GLOB_DEPTH))

    flags = 0 if case_sensitive else re.IGNORECASE
    try:
        pattern = re.compile(query if regex else re.escape(query), flags)
    except re.error as exc:
        raise PolicyError("invalid_regex", f"invalid regex: {exc}") from exc

    files: list[str]
    if os.path.isfile(root):
        files = [root]
    else:
        files = list(_walk_files(root, name_glob, max_depth))

    matches: list[dict[str, Any]] = []
    scanned = 0
    truncated = False
    for file_path in files:
        if scanned >= MAX_SEARCH_FILES_SCANNED:
            truncated = True
            break
        try:
            if os.path.getsize(file_path) > MAX_SEARCH_FILE_BYTES:
                continue
        except OSError:
            continue
        scanned += 1
        try:
            with open(file_path, "rb") as handle:
                raw = handle.read(MAX_SEARCH_FILE_BYTES)
        except OSError:
            continue
        if b"\x00" in raw[:4096]:
            continue
        try:
            text = raw.decode("utf-8")
        except UnicodeDecodeError:
            text = raw.decode("latin-1", errors="replace")
        per_file = 0
        for lineno, line in enumerate(text.splitlines(), start=1):
            if pattern.search(line):
                snippet = line if len(line) <= MAX_LINE_CHARS else line[:MAX_LINE_CHARS] + "…"
                matches.append({"path": file_path, "line": lineno, "text": snippet})
                per_file += 1
                if per_file >= MAX_SEARCH_MATCHES_PER_FILE or len(matches) >= max_results:
                    break
        if len(matches) >= max_results:
            truncated = True
            break
    return {
        "root": root,
        "query": query,
        "results": matches,
        "files_scanned": scanned,
        "truncated": truncated,
    }


__all__ = ["fs_find_files", "fs_search_text"]
