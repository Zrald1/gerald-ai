"""Image viewing tools for Gerald (``view_image`` / ``view_images``).

Gerald could screenshot the desktop but had no way to *look at* a picture on
disk.  These two tools decode an image with Pillow, downscale/re-encode it so
the payload always fits the Meta Model API's vision budget, and return real
``mcp.types.ImageContent`` blocks (base64 + mime) next to a small JSON text
manifest so the Dart agent loop can hand the pixels to the provider as a
``user``-role ``image_url`` content part (the Chat Completions API only
accepts image parts on user messages and drops inputs over ~8 MB).

Design notes (see ``Intermediate/subagent/plans/merged_gerald_vision_toolforge.md``):

* **No total cap.**  ``view_images`` pages through a list of paths or a
  directory glob: ``offset`` has no upper bound and ``limit`` defaults to 8
  (clamped 1..16) because a single provider request should carry a handful of
  images, not a thousand.  The model pages with as many calls as it needs.
* **Bounded payloads.**  EXIF transpose, longest side <= 1568 px (LANCZOS)
  unless ``detail="high"``, PNG kept only when the source was PNG *and* the
  re-encode stays under 300 KB, otherwise JPEG quantised 80 -> 70 -> 60 -> 50
  and finally shrunk to 1024 px.  A file that still exceeds
  :data:`HARD_MAX_BYTES` is refused with ``image_too_large`` — we never hand
  the API an image it is guaranteed to drop.
* **Same confinement as the filesystem tools.**  Every path goes through
  :meth:`gerald_tools.policy.PolicyConfig.resolve_path`, so allowed roots,
  protected segments and junction/symlink escapes behave identically.
* **Per-file failures never abort a page.**  Unreadable / non-image files are
  collected into the manifest's ``errors`` list; the rest of the page is still
  returned.
* Errors use the package's ``{"ok": false, "reason": ..., "error": {...}}``
  shape (``reason`` is the short snake_case code the model reasons about,
  ``error.code``/``error.message`` drive the audit log).
"""

from __future__ import annotations

import base64
import io
import json
import os
from typing import Any, Sequence

from .policy import PolicyConfig, PolicyError

# ---------------------------------------------------------------------------
# Limits / constants
# ---------------------------------------------------------------------------

#: Extensions ``dir``+``glob`` matching accepts as images (case-insensitive).
IMAGE_EXTENSIONS: tuple[str, ...] = (
    ".png",
    ".jpg",
    ".jpeg",
    ".webp",
    ".bmp",
    ".gif",
    ".tif",
    ".tiff",
)

#: Accepted ``detail`` modes (mirrors the API's ``image_url.detail``).
DETAIL_MODES: tuple[str, ...] = ("auto", "low", "high")
DEFAULT_DETAIL = "auto"

#: Default / clamped page size for ``view_images``.
DEFAULT_LIMIT = 8
MIN_LIMIT = 1
MAX_LIMIT = 16

#: Longest side an ``auto``/``low`` image is downscaled to.
MAX_LONG_SIDE = 1568
#: Longest side used for the final "still too many bytes" shrink step.
FALLBACK_LONG_SIDE = 1024
#: A PNG source is kept as PNG only while the re-encode stays below this.
PNG_KEEP_BYTES = 300_000
#: Target encoded byte budget per image.
TARGET_BYTES = 1_000_000
#: Hard refusal threshold: the API drops inputs over ~8 MB, so never send one.
HARD_MAX_BYTES = 7_500_000
#: JPEG quality ladder tried before shrinking the longest side.
JPEG_QUALITIES: tuple[int, ...] = (80, 70, 60, 50)
#: Characters of the caller's ``prompt`` echoed back in the summary.
MAX_PROMPT_CHARS = 500
#: Directories ``view_images`` never descends into when scanning a folder.
_SKIP_DIRS = {
    ".git",
    ".hg",
    ".svn",
    "node_modules",
    "__pycache__",
    ".venv",
    "venv",
    ".idea",
    ".dart_tool",
    "build",
}
#: Depth bound for ``dir``+``glob`` scans (symlinks are never followed).
_MAX_SCAN_DEPTH = 12

_PIL_IMAGE: Any = None
_PIL_IMAGE_OPS: Any = None


class _ImageFailure(Exception):
    """Per-file image failure carrying a short snake_case reason."""

    def __init__(self, reason: str, message: str) -> None:
        super().__init__(message)
        self.reason = reason
        self.message = message


# ---------------------------------------------------------------------------
# Envelopes
# ---------------------------------------------------------------------------


def _error_envelope(reason: str, message: str, **extra: Any) -> dict[str, Any]:
    """Standard ``ok:false`` envelope: short ``reason`` + audit-friendly ``error``."""
    payload: dict[str, Any] = {
        "ok": False,
        "reason": reason,
        "error": {"code": reason, "message": message},
    }
    payload.update(extra)
    return payload


def _policy_reason(code: str) -> str:
    """Map a :class:`PolicyError` code onto the short vision ``reason``."""
    if code == "path_not_found":
        return "not_found"
    if code == "path_not_allowed":
        return "outside_roots"
    if code == "path_protected":
        return "outside_roots"
    if code == "path_not_absolute":
        return "outside_roots"
    if code == "not_a_file":
        return "not_a_file"
    return code or "error"


def _json_block(payload: dict[str, Any]) -> Any:
    from mcp.types import TextContent

    return TextContent(type="text", text=json.dumps(payload, ensure_ascii=False))


def _error_blocks(reason: str, message: str, **extra: Any) -> list[Any]:
    return [_json_block(_error_envelope(reason, message, **extra))]


# ---------------------------------------------------------------------------
# Pillow helpers
# ---------------------------------------------------------------------------


def _ensure_pil() -> tuple[Any, Any]:
    """Import Pillow lazily so the daemon still starts without it."""
    global _PIL_IMAGE, _PIL_IMAGE_OPS
    if _PIL_IMAGE is None or _PIL_IMAGE_OPS is None:
        try:
            from PIL import Image, ImageOps
        except Exception as exc:  # pragma: no cover - Pillow is a hard requirement
            raise PolicyError(
                "pillow_missing", f"Pillow is required to view images: {exc}"
            ) from exc
        _PIL_IMAGE, _PIL_IMAGE_OPS = Image, ImageOps
    return _PIL_IMAGE, _PIL_IMAGE_OPS


def _normalize_detail(detail: Any) -> str:
    value = str(detail or "").strip().lower()
    return value if value in DETAIL_MODES else DEFAULT_DETAIL


def _resize_to_fit(img: Any, max_side: int) -> tuple[Any, bool]:
    """Downscale *img* so its longest side is <= *max_side* (LANCZOS)."""
    Image, _ = _ensure_pil()
    width, height = img.size
    longest = max(width, height)
    if longest <= max_side:
        return img, False
    scale = float(max_side) / float(longest)
    size = (max(1, int(round(width * scale))), max(1, int(round(height * scale))))
    resampling = getattr(Image, "Resampling", Image).LANCZOS
    return img.resize(size, resampling), True


def _to_rgb(img: Any) -> Any:
    """Flatten any Pillow mode to RGB on a white background (for JPEG)."""
    Image, _ = _ensure_pil()
    if img.mode == "RGB":
        return img
    if img.mode in ("RGBA", "LA") or (
        img.mode == "P" and "transparency" in getattr(img, "info", {})
    ):
        rgba = img.convert("RGBA")
        background = Image.new("RGB", rgba.size, (255, 255, 255))
        background.paste(rgba, mask=rgba.split()[-1])
        return background
    return img.convert("RGB")


def _encode(img: Any, *, prefer_png: bool) -> tuple[bytes, str]:
    """Encode *img* to PNG (small sources) or JPEG within the byte budget."""
    Image, _ = _ensure_pil()
    if prefer_png:
        buffer = io.BytesIO()
        img.save(buffer, format="PNG", optimize=True)
        data = buffer.getvalue()
        if len(data) <= PNG_KEEP_BYTES:
            return data, "image/png"
    rgb = _to_rgb(img)
    data = b""
    for quality in JPEG_QUALITIES:
        buffer = io.BytesIO()
        rgb.save(buffer, format="JPEG", quality=quality, optimize=True)
        data = buffer.getvalue()
        if len(data) <= TARGET_BYTES:
            return data, "image/jpeg"
    return data, "image/jpeg"


def _prepare_image(path: str, detail: str) -> tuple[dict[str, Any], str]:
    """Decode, bound and re-encode one image file.

    Returns ``(metadata, base64_data)``.  Raises :class:`_ImageFailure` with a
    short reason (``not_image`` / ``image_too_large``) when the file cannot be
    turned into a payload the provider will accept.
    """
    Image, ImageOps = _ensure_pil()
    try:
        with Image.open(path) as opened:
            source_format = (opened.format or "").upper()
            try:
                opened.load()
            except Exception as exc:
                raise _ImageFailure("not_image", f"could not decode image: {exc}") from exc
            img = ImageOps.exif_transpose(opened) or opened.copy()
    except _ImageFailure:
        raise
    except PolicyError:
        raise
    except Image.UnidentifiedImageError as exc:
        raise _ImageFailure("not_image", f"not a recognised image: {exc}") from exc
    except Exception as exc:
        raise _ImageFailure("not_image", f"could not read image: {exc}") from exc

    if img.mode not in ("1", "L", "LA", "P", "RGB", "RGBA"):
        img = img.convert("RGB")
    orig_w, orig_h = img.size

    working = img
    if detail != "high":
        working, _changed = _resize_to_fit(working, MAX_LONG_SIDE)

    prefer_png = source_format == "PNG"
    data, mime = _encode(working, prefer_png=prefer_png)
    if len(data) > TARGET_BYTES:
        shrunk, changed = _resize_to_fit(working, FALLBACK_LONG_SIDE)
        if changed:
            working = shrunk
            data, mime = _encode(working, prefer_png=False)
    if len(data) > HARD_MAX_BYTES:
        raise _ImageFailure(
            "image_too_large",
            f"re-encoded image is {len(data)} bytes, above the {HARD_MAX_BYTES} byte limit",
        )

    sent_w, sent_h = working.size
    meta = {
        "mime": mime,
        "bytes_sent": len(data),
        "orig_w": orig_w,
        "orig_h": orig_h,
        "sent_w": sent_w,
        "sent_h": sent_h,
    }
    return meta, base64.b64encode(data).decode("ascii")


def _image_block(meta: dict[str, Any], b64_data: str) -> Any:
    from mcp.types import ImageContent

    return ImageContent(type="image", data=b64_data, mimeType=meta["mime"])


# ---------------------------------------------------------------------------
# Candidate resolution
# ---------------------------------------------------------------------------


def _is_image_name(name: str) -> bool:
    return os.path.splitext(name)[1].lower() in IMAGE_EXTENSIONS


def _matches_glob(name: str, relative: str, pattern: str) -> bool:
    import fnmatch

    lowered = pattern.lower()
    if fnmatch.fnmatch(name.lower(), lowered):
        return True
    rel = relative.replace(os.sep, "/").lower()
    return fnmatch.fnmatch(rel, lowered)


def _scan_dir(directory: str, pattern: str) -> list[str]:
    """Image files under *directory* matching *pattern* (case-insensitive)."""
    found: list[str] = []
    root_depth = directory.rstrip("\\/").count(os.sep)
    for current, dirs, files in os.walk(directory, followlinks=False):
        dirs[:] = [
            d for d in dirs if d.lower() not in _SKIP_DIRS and not d.startswith(".")
        ]
        depth = current.rstrip("\\/").count(os.sep) - root_depth
        if depth >= _MAX_SCAN_DEPTH:
            dirs[:] = []
        for name in files:
            if name.startswith(".") or not _is_image_name(name):
                continue
            relative = os.path.relpath(os.path.join(current, name), directory)
            if _matches_glob(name, relative, pattern):
                found.append(os.path.join(current, name))
    return found


def _resolve_directories(
    config: PolicyConfig, directory: str, pattern: str
) -> tuple[list[str], list[dict[str, str]]]:
    resolved = config.resolve_path(directory, must_exist=True, expect="dir")
    found = _scan_dir(resolved, pattern)
    kept: list[str] = []
    errors: list[dict[str, str]] = []
    for candidate in found:
        try:
            config.resolve_path(candidate, must_exist=True, expect="file")
        except PolicyError as exc:
            errors.append({"path": candidate, "error": _policy_reason(exc.code)})
            continue
        kept.append(candidate)
    return kept, errors


def _resolve_paths(
    config: PolicyConfig, paths: Sequence[Any]
) -> tuple[list[str], list[dict[str, str]]]:
    kept: list[str] = []
    errors: list[dict[str, str]] = []
    for raw in paths:
        label = raw if isinstance(raw, str) else str(raw)
        try:
            kept.append(config.resolve_path(raw, must_exist=True, expect="file"))
        except PolicyError as exc:
            errors.append({"path": label, "error": _policy_reason(exc.code)})
    return kept, errors


# ---------------------------------------------------------------------------
# Tools
# ---------------------------------------------------------------------------


def view_image(
    config: PolicyConfig,
    path: str,
    detail: str = DEFAULT_DETAIL,
    prompt: str | None = None,
) -> list[Any]:
    """View one image file and return it as MCP image content.

    ``prompt`` is only echoed into the summary text: the model's question
    travels in the user-role message that the agent loop attaches next to the
    image, never in the tool call.  Returns ``[TextContent(json),
    ImageContent]`` or a single ``TextContent`` error envelope
    (``not_found`` / ``outside_roots`` / ``not_a_file`` / ``not_image`` /
    ``image_too_large``).
    """
    mode = _normalize_detail(detail)
    try:
        resolved = config.resolve_path(path, must_exist=True, expect="file")
    except PolicyError as exc:
        return _error_blocks(_policy_reason(exc.code), exc.message, path=path)

    try:
        meta, b64_data = _prepare_image(resolved, mode)
    except _ImageFailure as exc:
        return _error_blocks(exc.reason, exc.message, path=resolved)
    except PolicyError as exc:
        return _error_blocks(exc.code or "error", exc.message, path=resolved)

    summary: dict[str, Any] = {
        "ok": True,
        "path": resolved,
        "detail": mode,
        **meta,
    }
    if prompt:
        summary["prompt"] = str(prompt)[:MAX_PROMPT_CHARS]
    return [_json_block(summary), _image_block(meta, b64_data)]


def view_images(
    config: PolicyConfig,
    paths: Sequence[str] | None = None,
    dir: str | None = None,
    glob: str | None = None,
    offset: int = 0,
    limit: int = DEFAULT_LIMIT,
    detail: str = DEFAULT_DETAIL,
) -> list[Any]:
    """View a page of images from explicit paths or a directory + glob.

    ``paths`` (or ``dir`` + ``glob``) select the candidate set; candidates are
    sorted by resolved path so paging is deterministic.  ``offset`` is
    unbounded and ``limit`` is clamped to 1..16, so the caller can walk through
    any number of images across calls.  Returns a manifest ``TextContent``
    followed by ``"image i/N: <basename>"`` labels each paired with one
    ``ImageContent``.  Per-file failures are reported in the manifest's
    ``errors`` list and never abort the page.
    """
    mode = _normalize_detail(detail)
    try:
        start = int(offset)
    except (TypeError, ValueError):
        return _error_blocks("invalid_argument", "offset must be an integer")
    if isinstance(offset, bool):
        return _error_blocks("invalid_argument", "offset must be an integer")
    start = max(0, start)
    try:
        page_size = int(limit)
    except (TypeError, ValueError):
        return _error_blocks("invalid_argument", "limit must be an integer")
    if isinstance(limit, bool):
        return _error_blocks("invalid_argument", "limit must be an integer")
    page_size = max(MIN_LIMIT, min(page_size, MAX_LIMIT))

    resolved_paths: list[str] = []
    errors: list[dict[str, str]] = []

    if paths is not None:
        if not isinstance(paths, (list, tuple)):
            return _error_blocks("invalid_argument", "paths must be a list of paths")
        resolved_paths, errors = _resolve_paths(config, list(paths))
        if not resolved_paths:
            reason = errors[0]["error"] if errors else "not_found"
            message = (
                "no usable image path was supplied"
                if not errors
                else "every supplied path was rejected"
            )
            return [
                _json_block(
                    _error_envelope(
                        reason,
                        message,
                        total=0,
                        errors=errors,
                    )
                )
            ]
    elif dir is not None:
        try:
            resolved_paths, errors = _resolve_directories(
                config, dir, (glob or "*").strip() or "*"
            )
        except PolicyError as exc:
            return _error_blocks(_policy_reason(exc.code), exc.message, dir=dir)
    else:
        return _error_blocks(
            "invalid_argument", "pass either paths or dir (+ optional glob)"
        )

    candidates = sorted(resolved_paths, key=lambda item: item.lower())
    total = len(candidates)
    page = candidates[start : start + page_size]

    items: list[dict[str, Any]] = []
    body: list[Any] = []
    for position, candidate in enumerate(page):
        index = start + position
        try:
            meta, b64_data = _prepare_image(candidate, mode)
        except _ImageFailure as exc:
            errors.append({"path": candidate, "error": exc.reason})
            continue
        except PolicyError as exc:
            errors.append({"path": candidate, "error": exc.code or "error"})
            continue
        item = {"index": index, "path": candidate, **meta}
        items.append(item)
        from mcp.types import TextContent

        body.append(
            TextContent(
                type="text",
                text=f"image {index + 1}/{total}: {os.path.basename(candidate)}",
            )
        )
        body.append(_image_block(meta, b64_data))

    consumed = start + len(page)
    next_offset = consumed if consumed < total else None
    manifest: dict[str, Any] = {
        "ok": True,
        "detail": mode,
        "total": total,
        "offset": start,
        "limit": page_size,
        "returned": len(items),
        "next_offset": next_offset,
        "items": items,
        "errors": errors,
    }
    blocks: list[Any] = [_json_block(manifest)]
    blocks.extend(body)
    return blocks


__all__ = ["view_image", "view_images"]
