"""Set-of-marks engine for Gerald (``screen_marks`` + ``mark`` click params).

Wave C, lane ``ws_c_marks_ocr`` (merged plan §3 / sub plan §3.2-3.5).

What this module does
---------------------
1. **Capture** a model-visible screenshot (desktop screen or browser tab) and
   downscale it with the *same* sizing rule :mod:`gerald_tools.vision` uses
   (longest side <= :data:`gerald_tools.vision.MAX_LONG_SIDE`, LANCZOS), so
   marks are always drawn on the exact pixels the model will look at.
2. **Normalize** every element rectangle into that downscaled image space,
   tagging each rect with the space it came from (``rect_space``):

   * ``screen_physical`` — UIA / OCR rectangles (already physical screen px)
   * ``shot_px``        — rectangles already expressed in screenshot pixels
   * ``css_px``         — browser observer rectangles (viewport CSS px; they are
     multiplied by ``devicePixelRatio`` first)

   then ``× image_scale`` into image px, minus the capture ``region`` origin.
   :func:`to_image_rect` / :func:`to_screen_rect` are exact inverses (within
   1 px of rounding), which the geometry unit tests assert.
3. **Draw** a deterministic Pillow overlay: an 18x18 filled badge at the
   rect's top-left corner (clamped into the image), white bold number, 2 px
   outline, a palette that cycles every 10 marks.  Only the *bundled bitmap
   font* or ``ImageFont.load_default()`` is ever used — never a system font,
   so the overlay is byte-stable across machines.
4. **Store** the mark table in a process-wide LRU(16) keyed ``marks_id``
   (``mark -> {ref, rect, source}``) and retain the last 5 annotated PNGs under
   ``<allowed_root>/gerald/marks/`` with filename components restricted to
   ``[A-Za-z0-9_:-]``.
5. **Resolve** ``(domain, marks_id, mark)`` for the click tools: a mark with a
   live element ref resolves to the ref path (``via: "mark_ref"``); a mark
   that only carries a rectangle falls back to a rect-centre click
   (``via: "mark_rect_fallback"`` + ``ref_stale: true``).

Failures use the package envelope ``{"ok": false, "reason": ..., "error": {...}}``.
"""

from __future__ import annotations

import os
import re
import threading
import time
from collections import OrderedDict
from typing import Any, Iterable, Mapping, Sequence

from .policy import PolicyConfig, PolicyError

# ---------------------------------------------------------------------------
# Constants
# ---------------------------------------------------------------------------

#: Every rectangle carries the coordinate space it was reported in.
RECT_SPACES: tuple[str, ...] = ("screen_physical", "shot_px", "css_px")

#: Badge geometry (image px).
BADGE_SIZE = 18
BADGE_OUTLINE = 2
NUMBER_MAX_CHARS = 2

#: Mark budget exposed by ``screen_marks``.
MAX_MARKS = 60
DEFAULT_MAX_MARKS = 40

#: Mark table LRU and retained signed PNGs.
TABLE_LIMIT = 16
RETAIN_PNGS = 5

#: Sub-directory under an allowed root that holds the annotated shots.
MARKS_SUBDIR = ("gerald", "marks")

#: Filename components are restricted to this class (no path separators, no
#: dots, no spaces): the marks_id / domain can never escape the folder.
_FILENAME_COMPONENT_RE = re.compile(r"[^A-Za-z0-9_:-]")

#: Badge palette; the colour cycles per 10-mark group.
PALETTE: tuple[tuple[int, int, int], ...] = (
    (220, 38, 38),
    (37, 99, 235),
    (22, 163, 74),
    (217, 119, 6),
    (147, 51, 234),
    (13, 148, 136),
    (190, 24, 93),
    (75, 85, 99),
    (2, 132, 199),
    (124, 58, 237),
)

_OUTLINE_RGB = (255, 255, 255)
_TEXT_RGB = (255, 255, 255)

# ---------------------------------------------------------------------------
# Coordinate normalization
# ---------------------------------------------------------------------------


class MarkSpaceError(ValueError):
    """A rectangle was reported in an unknown coordinate space."""


def _num(value: Any, default: float = 0.0) -> float:
    try:
        out = float(value)
    except (TypeError, ValueError):
        return default
    if out != out:  # NaN
        return default
    return out


def physical_scale(rect_space: str, dpr: float = 1.0) -> float:
    """Factor that converts a rect in *rect_space* into physical screen px.

    ``screen_physical`` and ``shot_px`` are already physical pixels;
    ``css_px`` (browser viewport rectangles) are multiplied by the device
    pixel ratio exactly once.
    """
    space = str(rect_space or "").strip().lower()
    if space == "css_px":
        ratio = _num(dpr, 1.0)
        return ratio if ratio > 0 else 1.0
    if space in ("screen_physical", "shot_px"):
        return 1.0
    raise MarkSpaceError(f"unknown rect_space: {rect_space!r}")


def image_scale_for(image_size: Sequence[int], physical_size: Sequence[int]) -> float:
    """Downscale factor mapping physical px -> model-visible image px."""
    try:
        img_w = max(1, int(image_size[0]))
        phys_w = max(1, int(physical_size[0]))
    except (TypeError, ValueError, IndexError):
        return 1.0
    scale = float(img_w) / float(phys_w)
    return scale if scale > 0 else 1.0


def to_image_rect(
    rect: Sequence[Any],
    rect_space: str,
    *,
    dpr: float = 1.0,
    image_scale: float = 1.0,
    region: Sequence[int] | None = None,
) -> tuple[int, int, int, int] | None:
    """Normalize *rect* ([x, y, w, h]) into downscaled-image pixels.

    Returns ``None`` when the rectangle is unusable (zero/negative area).
    The result may still lie outside the image; callers drop offscreen rects
    or clamp the badge.  ``region`` is the capture origin in physical px
    (``[x, y, w, h]``) so a region capture subtracts its own origin.
    """
    if not isinstance(rect, (list, tuple)) or len(rect) != 4:
        return None
    factor = physical_scale(rect_space, dpr)
    scale = _num(image_scale, 1.0)
    if scale <= 0:
        scale = 1.0
    origin_x = origin_y = 0.0
    if region is not None and len(region) == 4:
        origin_x = _num(region[0])
        origin_y = _num(region[1])
    x = (_num(rect[0]) * factor - origin_x) * scale
    y = (_num(rect[1]) * factor - origin_y) * scale
    w = _num(rect[2]) * factor * scale
    h = _num(rect[3]) * factor * scale
    if w <= 0 or h <= 0:
        return None
    return (int(round(x)), int(round(y)), int(round(w)), int(round(h)))


def to_screen_rect(
    image_rect: Sequence[Any],
    *,
    image_scale: float = 1.0,
    region: Sequence[int] | None = None,
) -> tuple[int, int, int, int]:
    """Inverse of :func:`to_image_rect`: image px -> physical screen px."""
    scale = _num(image_scale, 1.0)
    if scale <= 0:
        scale = 1.0
    origin_x = origin_y = 0.0
    if region is not None and len(region) == 4:
        origin_x = _num(region[0])
        origin_y = _num(region[1])
    x = _num(image_rect[0]) / scale + origin_x
    y = _num(image_rect[1]) / scale + origin_y
    w = _num(image_rect[2]) / scale
    h = _num(image_rect[3]) / scale
    return (int(round(x)), int(round(y)), int(round(w)), int(round(h)))


def _clamp_point(x: float, y: float, size: Sequence[int]) -> tuple[int, int]:
    width = max(1, int(size[0]))
    height = max(1, int(size[1]))
    return (max(0, min(int(round(x)), width - 1)), max(0, min(int(round(y)), height - 1)))


def _rect_center(rect: Sequence[int]) -> tuple[int, int]:
    return (int(rect[0]) + int(rect[2]) // 2, int(rect[1]) + int(rect[3]) // 2)


def _visible_in(rect: Sequence[int], size: Sequence[int]) -> bool:
    """True when the rect overlaps the image at all."""
    width = int(size[0])
    height = int(size[1])
    x, y, w, h = (int(v) for v in rect)
    return x < width and y < height and x + w > 0 and y + h > 0


# ---------------------------------------------------------------------------
# Candidate selection (dedupe / truncate)
# ---------------------------------------------------------------------------


def _rect_key(rect: Sequence[int]) -> tuple[int, int, int, int]:
    return (int(rect[0]), int(rect[1]), int(rect[2]), int(rect[3]))


def select_marks(
    candidates: Iterable[Mapping[str, Any]],
    *,
    image_size: Sequence[int],
    max_marks: int = DEFAULT_MAX_MARKS,
    region: Sequence[int] | None = None,
) -> tuple[list[dict[str, Any]], int]:
    """Normalize + dedupe + truncate candidates into mark rows.

    Each candidate is ``{"ref", "rect", "rect_space", "source", "role",
    "name", "dpr"}``.  Zero-area or fully offscreen rects are skipped;
    duplicate rectangles keep the first (highest-priority) element.  Returns
    ``(rows, skipped)`` where each row carries the image rect, the physical
    screen rect and the domain-native click point.
    """
    limit = max(1, min(int(max_marks), MAX_MARKS))
    rows: list[dict[str, Any]] = []
    seen: set[tuple[int, int, int, int]] = set()
    skipped = 0
    for item in candidates:
        space = str(item.get("rect_space") or "screen_physical")
        dpr = _num(item.get("dpr"), 1.0)
        scale = _num(item.get("image_scale"), 1.0) or 1.0
        image_rect = to_image_rect(
            item.get("rect"),
            space,
            dpr=dpr,
            image_scale=scale,
            region=region,
        )
        if image_rect is None or not _visible_in(image_rect, image_size):
            skipped += 1
            continue
        key = _rect_key(image_rect)
        if key in seen:
            skipped += 1
            continue
        seen.add(key)
        if len(rows) >= limit:
            skipped += 1
            continue
        screen_rect = to_screen_rect(image_rect, image_scale=scale, region=region)
        if space == "css_px":
            # Browser clicks are addressed in viewport CSS px.
            point = {
                "x": int(round(float(screen_rect[0]) / (dpr or 1.0) + float(screen_rect[2]) / (2.0 * (dpr or 1.0)))),
                "y": int(round(float(screen_rect[1]) / (dpr or 1.0) + float(screen_rect[3]) / (2.0 * (dpr or 1.0)))),
            }
        else:
            point = {
                "x": int(screen_rect[0] + screen_rect[2] // 2),
                "y": int(screen_rect[1] + screen_rect[3] // 2),
            }
        rows.append(
            {
                "mark": len(rows) + 1,
                "ref": item.get("ref"),
                "source": str(item.get("source") or "uia"),
                "role": str(item.get("role") or ""),
                "name": str(item.get("name") or "")[:120],
                "rect": list(image_rect),
                "rect_space": space,
                "screen_rect": list(screen_rect),
                "point": point,
            }
        )
    return rows, skipped


# ---------------------------------------------------------------------------
# Overlay rendering (deterministic Pillow)
# ---------------------------------------------------------------------------

_PIL: Any = None


def _ensure_pil() -> Any:
    global _PIL
    if _PIL is None:
        try:
            from PIL import Image, ImageDraw, ImageFont  # type: ignore
        except Exception as exc:  # pragma: no cover - Pillow is a hard dep here
            raise PolicyError("dependency_missing", f"Pillow is required for screen_marks: {exc}") from exc
        _PIL = (Image, ImageDraw, ImageFont)
    return _PIL


def _badge_font(ImageFont: Any, size: int) -> Any:
    """Bundled bitmap font or ``load_default`` — never a system font."""
    try:
        return ImageFont.load_default(size=size)
    except TypeError:  # older Pillow: no size kwarg
        return ImageFont.load_default()


def badge_color(mark: int) -> tuple[int, int, int]:
    """Palette colour for *mark* (cycles per 10-mark group)."""
    return PALETTE[(max(1, int(mark)) - 1) % len(PALETTE)]


def badge_origin(rect: Sequence[int], size: Sequence[int]) -> tuple[int, int]:
    """Top-left badge position for *rect*, clamped inside the image."""
    x, y = int(rect[0]), int(rect[1])
    width, height = int(size[0]), int(size[1])
    x = max(0, min(x, max(0, width - BADGE_SIZE)))
    y = max(0, min(y, max(0, height - BADGE_SIZE)))
    return (x, y)


def draw_marks(image: Any, rows: Sequence[Mapping[str, Any]]) -> Any:
    """Draw numbered badges onto a copy of *image* and return it."""
    Image, ImageDraw, ImageFont = _ensure_pil()
    canvas = image.convert("RGB").copy()
    draw = ImageDraw.Draw(canvas)
    size = canvas.size
    font = _badge_font(ImageFont, max(9, BADGE_SIZE - 6))
    for row in rows:
        rect = row.get("rect") or (0, 0, 0, 0)
        mark = int(row.get("mark") or 0)
        if mark < 1:
            continue
        fill = badge_color(mark)
        left, top, width, height = (int(v) for v in rect)
        # 2 px outline around the element rectangle (clipped by Pillow).
        try:
            draw.rectangle(
                [left - BADGE_OUTLINE, top - BADGE_OUTLINE, left + width + BADGE_OUTLINE, top + height + BADGE_OUTLINE],
                outline=fill,
                width=1,
            )
        except Exception:  # pragma: no cover - degenerate rect
            pass
        bx, by = badge_origin(rect, size)
        draw.rectangle([bx, by, bx + BADGE_SIZE - 1, by + BADGE_SIZE - 1], fill=fill)
        label = str(mark)[:NUMBER_MAX_CHARS]
        try:
            box = draw.textbbox((0, 0), label, font=font)
            tw, th = box[2] - box[0], box[3] - box[1]
        except Exception:  # pragma: no cover - very old Pillow
            tw = th = BADGE_SIZE // 2
        tx = bx + max(0, (BADGE_SIZE - tw) // 2)
        ty = by + max(0, (BADGE_SIZE - th) // 2)
        draw.text((tx, ty), label, fill=_TEXT_RGB, font=font)
    return canvas


# ---------------------------------------------------------------------------
# Mark table (LRU 16)
# ---------------------------------------------------------------------------

_TABLES: "OrderedDict[str, dict[str, Any]]" = OrderedDict()
_TABLES_LOCK = threading.Lock()
_SEQ = 0


def new_marks_id(domain: str) -> str:
    """Deterministic-ish unique marks id (``<domain>-<ms>-<n>``)."""
    global _SEQ
    with _TABLES_LOCK:
        _SEQ += 1
        seq = _SEQ
    stamp = int(time.time() * 1000)
    return sanitize_component(f"{domain}-{stamp}-{seq}", "marks")


def sanitize_component(value: Any, fallback: str = "x") -> str:
    """Restrict a filename/table component to ``[A-Za-z0-9_:-]``."""
    text = _FILENAME_COMPONENT_RE.sub("_", str(value or "").strip())
    text = text[:64]
    return text or fallback


def store_table(marks_id: str, entry: Mapping[str, Any]) -> dict[str, Any]:
    """Insert/refresh *entry* in the LRU(16) table."""
    key = sanitize_component(marks_id, "marks")
    record = dict(entry)
    record["marks_id"] = key
    with _TABLES_LOCK:
        _TABLES[key] = record
        _TABLES.move_to_end(key)
        while len(_TABLES) > TABLE_LIMIT:
            _TABLES.popitem(last=False)
    return record


def get_table(marks_id: str) -> dict[str, Any] | None:
    key = sanitize_component(marks_id, "marks")
    with _TABLES_LOCK:
        entry = _TABLES.get(key)
        if entry is not None:
            _TABLES.move_to_end(key)
        return entry


def clear_tables() -> None:
    """Test/daemon seam: drop every stored mark table."""
    with _TABLES_LOCK:
        _TABLES.clear()


def resolve_mark(domain: str, marks_id: str, mark: Any) -> dict[str, Any]:
    """Resolve ``mark`` from the table for *domain*.

    Returns either the resolved mark record (``ok: true`` plus ``ref``,
    ``rect``, ``source``, ``point`` …) or an honest ``unknown_mark`` /
    ``wrong_domain`` envelope carrying ``known_marks``.
    """
    wanted = sanitize_component(domain, "desktop")
    entry = get_table(marks_id)
    if entry is None:
        return {
            "ok": False,
            "reason": "unknown_mark",
            "error": {"code": "unknown_mark", "message": f"marks_id {marks_id!r} is unknown or expired"},
            "known_marks": [],
        }
    if str(entry.get("domain") or "") != wanted:
        return {
            "ok": False,
            "reason": "wrong_domain",
            "error": {
                "code": "wrong_domain",
                "message": (
                    f"marks_id {marks_id!r} was produced for domain "
                    f"{entry.get('domain')!r}, not {wanted!r}"
                ),
            },
            "marks_domain": entry.get("domain"),
            "known_marks": sorted(int(k) for k in (entry.get("marks") or {})),
        }
    try:
        number = int(mark)
    except (TypeError, ValueError):
        return {
            "ok": False,
            "reason": "unknown_mark",
            "error": {"code": "unknown_mark", "message": "mark must be an integer"},
            "known_marks": sorted(int(k) for k in (entry.get("marks") or {})),
        }
    table = entry.get("marks") or {}
    record = table.get(number) or table.get(str(number))
    if record is None:
        return {
            "ok": False,
            "reason": "unknown_mark",
            "error": {"code": "unknown_mark", "message": f"mark {number} is not in marks_id {marks_id!r}"},
            "known_marks": sorted(int(k) for k in table),
        }
    resolved = dict(record)
    resolved.update(
        {
            "ok": True,
            "marks_id": entry.get("marks_id"),
            "domain": wanted,
            "mark": number,
            "ref": record.get("ref"),
            "rect": list(record.get("rect") or []),
            "source": record.get("source"),
            "point": dict(record.get("point") or {}),
            "rect_space": record.get("rect_space"),
        }
    )
    return resolved


# ---------------------------------------------------------------------------
# Annotated PNG retention
# ---------------------------------------------------------------------------


def marks_dir(config: PolicyConfig) -> str:
    """``<first allowed root>/gerald/marks`` (created on demand)."""
    roots = list(getattr(config, "allowed_roots", ()) or ())
    if not roots:
        raise PolicyError("path_not_allowed", "no allowed root is configured for marks output")
    base = roots[0]
    target = os.path.join(base, *MARKS_SUBDIR)
    # Confinement is enforced through the policy config, not by string math.
    resolved = config.resolve_path(target, allow_missing_leaf=True)
    os.makedirs(resolved, exist_ok=True)
    return resolved


def _prune(folder: str, keep: int = RETAIN_PNGS) -> None:
    try:
        names = sorted(
            (n for n in os.listdir(folder) if n.lower().endswith(".png")),
            key=lambda n: os.path.getmtime(os.path.join(folder, n)),
        )
    except OSError:
        return
    for stale in names[: max(0, len(names) - keep)]:
        try:
            os.remove(os.path.join(folder, stale))
        except OSError:
            pass


def save_annotated(config: PolicyConfig, image: Any, domain: str, marks_id: str) -> str:
    """Write the annotated PNG under the marks folder and prune to last 5."""
    folder = marks_dir(config)
    name = f"{sanitize_component(domain, 'shot')}_{sanitize_component(marks_id, 'marks')}.png"
    target = config.resolve_path(os.path.join(folder, name), allow_missing_leaf=True)
    try:
        image.save(target, format="PNG", optimize=True)
    except Exception as exc:  # pragma: no cover - disk errors
        raise PolicyError("os_error", f"could not write the marks image: {exc}") from exc
    _prune(folder, RETAIN_PNGS)
    return target


# ---------------------------------------------------------------------------
# Pipeline
# ---------------------------------------------------------------------------


def downscale(image: Any) -> tuple[Any, float]:
    """Downscale with the same rule ``vision.py`` uses (longest side 1568)."""
    from . import vision as _vision

    longest_side = getattr(_vision, "MAX_LONG_SIDE", 1568)
    width, height = image.size
    longest = max(width, height)
    if longest <= longest_side:
        return image, 1.0
    scale = float(longest_side) / float(longest)
    Image, _ = _vision._ensure_pil()
    size = (max(1, int(round(width * scale))), max(1, int(round(height * scale))))
    resampling = getattr(Image, "Resampling", Image).LANCZOS
    return image.resize(size, resampling), size[0] / float(max(1, width))


def render(
    config: PolicyConfig,
    image: Any,
    candidates: Sequence[Mapping[str, Any]],
    *,
    domain: str,
    marks_id: str | None = None,
    max_marks: int = DEFAULT_MAX_MARKS,
    include_table: bool = True,
    region: Sequence[int] | None = None,
) -> dict[str, Any]:
    """Annotate *image* with candidate marks and store the table.

    ``image`` must be the **model-visible** (already downscaled) picture; the
    candidates carry their own ``rect_space`` / ``dpr`` / ``image_scale`` so
    every DPI factor is applied exactly once.
    """
    if image is None:
        raise PolicyError("screenshot_failed", "no screenshot was available for marks")
    size = image.size
    rows, skipped = select_marks(
        candidates, image_size=size, max_marks=max_marks, region=region
    )
    annotated = draw_marks(image, rows)
    ident = sanitize_component(marks_id or new_marks_id(domain), "marks")
    table = {
        str(row["mark"]): {
            "ref": row.get("ref"),
            "rect": list(row["rect"]),
            "screen_rect": list(row["screen_rect"]),
            "point": dict(row["point"]),
            "source": row.get("source"),
            "rect_space": row.get("rect_space"),
            "role": row.get("role"),
            "name": row.get("name"),
        }
        for row in rows
    }
    entry = {
        "marks_id": ident,
        "domain": sanitize_component(domain, "desktop"),
        "ts": time.time(),
        "marks": table,
        "image": list(size),
        "rect_space": rows[0]["rect_space"] if rows else None,
        "region": list(region) if region else None,
    }
    store_table(ident, entry)
    path = None
    try:
        path = save_annotated(config, annotated, domain, ident)
    except PolicyError:
        path = None
    envelope: dict[str, Any] = {
        "ok": True,
        "domain": entry["domain"],
        "marks_id": ident,
        "image": {"w": int(size[0]), "h": int(size[1])},
        "count": len(rows),
        "skipped": skipped,
        "truncated": skipped > 0,
        "max_marks": max(1, min(int(max_marks), MAX_MARKS)),
        "path": path,
        "marks": [
            {
                "mark": row["mark"],
                "ref": row.get("ref"),
                "rect": list(row["rect"]),
                "rect_space": row.get("rect_space"),
                "source": row.get("source"),
                "role": row.get("role"),
                "name": row.get("name"),
            }
            for row in rows
        ],
    }
    if include_table:
        envelope["table"] = table
    envelope["image_b64"] = None  # filled by the tool layer when it returns pixels
    return {"envelope": envelope, "annotated": annotated, "rows": rows}


__all__ = [
    "BADGE_OUTLINE",
    "BADGE_SIZE",
    "DEFAULT_MAX_MARKS",
    "MAX_MARKS",
    "PALETTE",
    "RECT_SPACES",
    "RETAIN_PNGS",
    "TABLE_LIMIT",
    "MarkSpaceError",
    "badge_color",
    "badge_origin",
    "clear_tables",
    "downscale",
    "draw_marks",
    "get_table",
    "image_scale_for",
    "marks_dir",
    "new_marks_id",
    "physical_scale",
    "render",
    "resolve_mark",
    "sanitize_component",
    "save_annotated",
    "select_marks",
    "store_table",
    "to_image_rect",
    "to_screen_rect",
]
