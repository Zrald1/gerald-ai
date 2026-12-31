"""File and directory operations confined to the Gerald allowed roots."""

from __future__ import annotations

import fnmatch
import os
import shutil
import stat
import time
from typing import Any

from .policy import (
    MAX_EDIT_REPLACEMENTS,
    MAX_LIST_ENTRIES,
    MAX_READ_BYTES,
    MAX_WRITE_BYTES,
    PolicyConfig,
    PolicyError,
)

_TEXT_ENCODINGS = ("utf-8", "utf-8-sig", "utf-16", "cp1252", "latin-1")


def _read_text(path: str, max_bytes: int) -> tuple[str, dict[str, Any]]:
    with open(path, "rb") as handle:
        raw = handle.read(max_bytes + 1)
    truncated = len(raw) > max_bytes
    if truncated:
        raw = raw[:max_bytes]
    # Detect binary content (NUL bytes).
    if b"\x00" in raw[:4096]:
        raise PolicyError("binary_file", "file appears to be binary; text tools cannot read it")
    text: str | None = None
    used = "utf-8"
    for enc in _TEXT_ENCODINGS:
        try:
            text = raw.decode(enc)
            used = enc
            break
        except (UnicodeDecodeError, LookupError):
            continue
    if text is None:
        # Last resort: latin-1 never fails.
        text = raw.decode("latin-1", errors="replace")
        used = "latin-1"
    return text, {"encoding": used, "truncated": truncated, "bytes_returned": len(raw)}


def fs_list_directory(
    config: PolicyConfig,
    path: str,
    max_entries: int = MAX_LIST_ENTRIES,
    include_hidden: bool = False,
) -> dict[str, Any]:
    resolved = config.resolve_path(path, must_exist=True, expect="dir")
    max_entries = max(1, min(int(max_entries), MAX_LIST_ENTRIES))
    entries: list[dict[str, Any]] = []
    truncated = False
    total = 0
    try:
        with os.scandir(resolved) as it:
            for entry in it:
                name = entry.name
                if not include_hidden and name.startswith("."):
                    continue
                total += 1
                if len(entries) >= max_entries:
                    truncated = True
                    continue
                try:
                    is_dir = entry.is_dir(follow_symlinks=False)
                    st = entry.stat(follow_symlinks=False)
                    size = 0 if is_dir else st.st_size
                except OSError:
                    is_dir = False
                    size = 0
                entries.append(
                    {
                        "name": name,
                        "path": os.path.join(resolved, name),
                        "kind": "directory" if is_dir else "file",
                        "size": size,
                    }
                )
    except OSError as exc:
        raise PolicyError("os_error", str(exc)) from exc
    entries.sort(key=lambda e: (e["kind"] != "directory", e["name"].lower()))
    return {
        "path": resolved,
        "entries": entries,
        "total_visible": total,
        "returned": len(entries),
        "truncated": truncated,
    }


def fs_read_file(
    config: PolicyConfig,
    path: str,
    max_bytes: int = MAX_READ_BYTES,
    start_line: int | None = None,
    end_line: int | None = None,
) -> dict[str, Any]:
    max_bytes = max(1, min(int(max_bytes), MAX_READ_BYTES))
    resolved = config.resolve_path(path, must_exist=True, expect="file")
    try:
        size = os.path.getsize(resolved)
    except OSError as exc:
        raise PolicyError("os_error", str(exc)) from exc
    text, meta = _read_text(resolved, max_bytes)
    result: dict[str, Any] = {"path": resolved, "size": size, **meta}

    if start_line is not None or end_line is not None:
        lines = text.splitlines()
        start = 1 if start_line is None else max(1, int(start_line))
        end = len(lines) if end_line is None else min(len(lines), int(end_line))
        selected = lines[start - 1 : end]
        result["text"] = "\n".join(selected)
        result["line_range"] = {"start": start, "end": start + len(selected) - 1, "total_lines": len(lines)}
    else:
        result["text"] = text
    return result


def fs_write_file(
    config: PolicyConfig,
    path: str,
    content: str,
    overwrite: bool = False,
    encoding: str = "utf-8",
) -> dict[str, Any]:
    if not isinstance(content, str):
        raise PolicyError("invalid_argument", "content must be a string")
    data = content.encode(encoding)
    if len(data) > MAX_WRITE_BYTES:
        raise PolicyError("content_too_large", f"content exceeds {MAX_WRITE_BYTES} bytes")
    resolved = config.resolve_path(path, allow_missing_leaf=True)
    exists = os.path.exists(resolved)
    if exists and not overwrite:
        raise PolicyError(
            "file_exists",
            f"target already exists (pass overwrite=true to replace): {resolved}",
        )
    if os.path.isdir(resolved):
        raise PolicyError("is_a_directory", f"target is a directory: {resolved}")
    parent = os.path.dirname(resolved)
    try:
        os.makedirs(parent, exist_ok=True)
        with open(resolved, "wb") as handle:
            handle.write(data)
    except OSError as exc:
        raise PolicyError("os_error", str(exc)) from exc
    return {"path": resolved, "bytes_written": len(data), "created": not exists}


def fs_append_file(
    config: PolicyConfig,
    path: str,
    content: str,
    encoding: str = "utf-8",
) -> dict[str, Any]:
    if not isinstance(content, str):
        raise PolicyError("invalid_argument", "content must be a string")
    data = content.encode(encoding)
    if len(data) > MAX_WRITE_BYTES:
        raise PolicyError("content_too_large", f"content exceeds {MAX_WRITE_BYTES} bytes")
    resolved = config.resolve_path(path, allow_missing_leaf=True)
    if os.path.isdir(resolved):
        raise PolicyError("is_a_directory", f"target is a directory: {resolved}")
    try:
        os.makedirs(os.path.dirname(resolved), exist_ok=True)
        existed = os.path.exists(resolved)
        with open(resolved, "ab") as handle:
            handle.write(data)
    except OSError as exc:
        raise PolicyError("os_error", str(exc)) from exc
    return {"path": resolved, "bytes_appended": len(data), "created": not existed}


def fs_edit_file(
    config: PolicyConfig,
    path: str,
    old_text: str,
    new_text: str,
    replace_all: bool = False,
) -> dict[str, Any]:
    if not isinstance(old_text, str) or not old_text:
        raise PolicyError("invalid_argument", "old_text must be a non-empty string")
    if not isinstance(new_text, str):
        raise PolicyError("invalid_argument", "new_text must be a string")
    resolved = config.resolve_path(path, must_exist=True, expect="file")
    text, _meta = _read_text(resolved, MAX_WRITE_BYTES * 4)
    count = text.count(old_text)
    if count == 0:
        raise PolicyError("text_not_found", "old_text was not found in the file")
    if count > 1 and not replace_all:
        raise PolicyError(
            "ambiguous_edit",
            f"old_text appears {count} times; pass replace_all=true or use unique text",
        )
    if not replace_all:
        count = min(count, 1)
    replacements = min(count, MAX_EDIT_REPLACEMENTS)
    new_content = text.replace(old_text, new_text, replacements if not replace_all else -1)
    data = new_content.encode("utf-8")
    if len(data) > MAX_WRITE_BYTES:
        raise PolicyError("content_too_large", f"edited content exceeds {MAX_WRITE_BYTES} bytes")
    try:
        with open(resolved, "wb") as handle:
            handle.write(data)
    except OSError as exc:
        raise PolicyError("os_error", str(exc)) from exc
    return {"path": resolved, "replacements": replacements, "bytes_written": len(data)}


def fs_create_directory(config: PolicyConfig, path: str) -> dict[str, Any]:
    resolved = config.resolve_path(path, allow_missing_leaf=True)
    existed = os.path.isdir(resolved)
    if os.path.exists(resolved) and not existed:
        raise PolicyError("not_a_directory", f"target exists and is not a directory: {resolved}")
    try:
        os.makedirs(resolved, exist_ok=True)
    except OSError as exc:
        raise PolicyError("os_error", str(exc)) from exc
    return {"path": resolved, "created": not existed}


def _copy_tree_or_file(src: str, dst: str) -> None:
    if os.path.isdir(src):
        shutil.copytree(src, dst, symlinks=False)
    else:
        os.makedirs(os.path.dirname(dst), exist_ok=True)
        shutil.copy2(src, dst)


def fs_move_path(config: PolicyConfig, source: str, destination: str, overwrite: bool = False) -> dict[str, Any]:
    src = config.resolve_path(source, must_exist=True)
    dst = config.resolve_path(destination, allow_missing_leaf=True)
    if os.path.exists(dst) and not overwrite:
        raise PolicyError("destination_exists", f"destination exists (pass overwrite=true): {dst}")
    try:
        os.makedirs(os.path.dirname(dst), exist_ok=True)
        if os.path.exists(dst):
            if os.path.isdir(dst) and not os.path.islink(dst):
                shutil.rmtree(dst)
            else:
                os.remove(dst)
        shutil.move(src, dst)
    except OSError as exc:
        raise PolicyError("os_error", str(exc)) from exc
    return {"source": src, "destination": dst}


def fs_copy_path(config: PolicyConfig, source: str, destination: str, overwrite: bool = False) -> dict[str, Any]:
    src = config.resolve_path(source, must_exist=True)
    dst = config.resolve_path(destination, allow_missing_leaf=True)
    if os.path.exists(dst) and not overwrite:
        raise PolicyError("destination_exists", f"destination exists (pass overwrite=true): {dst}")
    try:
        if os.path.exists(dst):
            if os.path.isdir(dst) and not os.path.islink(dst):
                shutil.rmtree(dst)
            else:
                os.remove(dst)
        _copy_tree_or_file(src, dst)
    except OSError as exc:
        raise PolicyError("os_error", str(exc)) from exc
    return {"source": src, "destination": dst, "kind": "directory" if os.path.isdir(dst) else "file"}


def fs_delete_path(config: PolicyConfig, path: str, recursive: bool = False) -> dict[str, Any]:
    resolved = config.resolve_path(path, must_exist=True)
    # Refuse to delete an allowed root itself.
    for root in config.resolved_roots():
        if os.path.normcase(resolved) == os.path.normcase(root):
            raise PolicyError("path_protected", "refusing to delete an allowed root directory")
    try:
        if os.path.isdir(resolved) and not os.path.islink(resolved):
            if not recursive:
                os.rmdir(resolved)
            else:
                shutil.rmtree(resolved)
            kind = "directory"
        else:
            os.remove(resolved)
            kind = "file"
    except OSError as exc:
        raise PolicyError("os_error", str(exc)) from exc
    return {"path": resolved, "deleted": True, "kind": kind}


def fs_get_metadata(config: PolicyConfig, path: str) -> dict[str, Any]:
    resolved = config.resolve_path(path, must_exist=True)
    try:
        st = os.stat(resolved)
    except OSError as exc:
        raise PolicyError("os_error", str(exc)) from exc
    is_dir = stat.S_ISDIR(st.st_mode)
    meta: dict[str, Any] = {
        "path": resolved,
        "name": os.path.basename(resolved),
        "kind": "directory" if is_dir else "file",
        "size": st.st_size,
        "created": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(st.st_ctime)),
        "modified": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(st.st_mtime)),
        "accessed": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(st.st_atime)),
        "is_symlink": os.path.islink(resolved),
        "readonly": not os.access(resolved, os.W_OK),
    }
    if not is_dir:
        _, ext = os.path.splitext(resolved)
        meta["extension"] = ext.lower()
    return meta


__all__ = [
    "fs_list_directory",
    "fs_read_file",
    "fs_write_file",
    "fs_append_file",
    "fs_edit_file",
    "fs_create_directory",
    "fs_move_path",
    "fs_copy_path",
    "fs_delete_path",
    "fs_get_metadata",
]
