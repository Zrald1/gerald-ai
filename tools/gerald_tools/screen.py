"""Set-of-marks screenshot tool (``screen_marks``) for Gerald.

Wave C, lane ``ws_c_marks_ocr`` (merged plan §3 / sub plan §3.1-3.5).

``screen_marks`` captures a screenshot of the desktop (or the observed browser
tab), numbers the actionable elements on it, and returns the model-visible
**downscaled** annotated image next to a JSON manifest:

* the manifest lists every mark (``mark``, ``ref``, ``rect``, ``rect_space``,
  ``source``, ``role``, ``name``) plus the ``marks_id`` the click tools take;
* the annotated image is drawn with the deterministic Pillow overlay from
  :mod:`gerald_tools.marks` (18x18 badge, white bold number, 2 px outline,
  palette cycling per 10-mark group, bundled/default bitmap font only);
* the image bytes travel as a real ``mcp.types.ImageContent`` block (same
  contract as ``view_image``) so the model sees exactly the pixels the marks
  are drawn on;
* the PNG is kept under ``<allowed_root>/gerald/marks/`` with the last 5
  retained and every filename component restricted to ``[A-Za-z0-9_:-]``.

Honest failures: ``invalid_argument`` (bad ``domain``/``region``/``max_marks``),
``dependency_missing`` (Pillow missing), ``screenshot_failed`` (capture went
wrong), ``observe_unavailable`` (no element source for the requested domain).
There are **no** silent partial answers: a domain with no elements still
returns an image with ``count: 0`` and the reason in ``note``.
"""

from __future__ import annotations

import base64
import binascii
import io
import json
import os
import sys
from typing import Any, Mapping, Sequence

from . import marks as _marks
from .policy import PolicyConfig, PolicyError

#: Domains ``screen_marks`` accepts.
MARK_DOMAINS: tuple[str, ...] = ("browser", "desktop")

#: Element budget pulled from the observation source (marks cap is separate).
MAX_SOURCE_ELEMENTS = 500


# ---------------------------------------------------------------------------
# Envelopes
# ---------------------------------------------------------------------------


def _error_envelope(reason: str, message: str, **extra: Any) -> dict[str, Any]:
    payload: dict[str, Any] = {
        "ok": False,
        "reason": reason,
        "error": {"code": reason, "message": message},
    }
    payload.update(extra)
    return payload


def _json_block(payload: Mapping[str, Any]) -> Any:
    from mcp.types import TextContent

    return TextContent(type="text", text=json.dumps(payload, ensure_ascii=False))


def _image_block(data: bytes, mime: str) -> Any:
    from mcp.types import ImageContent

    return ImageContent(
        type="image", data=base64.b64encode(data).decode("ascii"), mimeType=mime
    )


def _error_blocks(reason: str, message: str, **extra: Any) -> list[Any]:
    return [_json_block(_error_envelope(reason, message, **extra))]


# ---------------------------------------------------------------------------
# Argument validation
# ---------------------------------------------------------------------------


def _normalize_region(region: Any) -> list[int] | None:
    if region is None:
        return None
    if not isinstance(region, (list, tuple)) or len(region) != 4:
        raise PolicyError("invalid_argument", "region must be [x, y, w, h]")
    try:
        x, y, w, h = (int(v) for v in region)
    except (TypeError, ValueError):
        raise PolicyError("invalid_argument", "region must contain integers") from None
    if w <= 0 or h <= 0:
        raise PolicyError("invalid_argument", "region width and height must be positive")
    if any(abs(v) > 100_000 for v in (x, y, w, h)):
        raise PolicyError("invalid_argument", "region is out of range")
    return [x, y, w, h]


def _normalize_max_marks(value: Any) -> int:
    if isinstance(value, bool) or value is None:
        raise PolicyError("invalid_argument", "max_marks must be an integer")
    try:
        limit = int(value)
    except (TypeError, ValueError):
        raise PolicyError("invalid_argument", "max_marks must be an integer") from None
    if limit < 1:
        raise PolicyError("invalid_argument", "max_marks must be >= 1")
    return min(limit, _marks.MAX_MARKS)


# ---------------------------------------------------------------------------
# Capture
# ---------------------------------------------------------------------------


def _capture_desktop(region: Sequence[int] | None) -> Any:
    """Physical-pixel desktop capture (Pillow ImageGrab)."""
    try:
        from PIL import ImageGrab  # type: ignore
    except Exception as exc:
        raise PolicyError("dependency_missing", f"Pillow is required to capture the screen: {exc}") from exc
    try:
        if region:
            left, top, width, height = (int(v) for v in region)
            return ImageGrab.grab(bbox=(left, top, left + width, top + height))
        return ImageGrab.grab()
    except Exception as exc:
        raise PolicyError("screenshot_failed", f"desktop capture failed: {exc}") from exc


def _capture_browser(config: PolicyConfig) -> Any:
    """Screenshot of the observed browser tab, decoded to a Pillow image."""
    from . import browser as _browser

    raw = _browser._bridge_call(config, "screenshot", {}, timeout_s=_browser._TIMEOUTS["screenshot"])
    if not raw.get("ok"):
        err = raw.get("error") or {}
        raise PolicyError(
            str(err.get("code") or "screenshot_failed"),
            str(err.get("message") or "the browser screenshot failed")[:500],
        )
    result = raw.get("result") or {}
    data = result.get("data")
    if not isinstance(data, str) or not data:
        raise PolicyError("screenshot_failed", "the extension returned no screenshot data")
    if data.startswith("data:") and "," in data:
        data = data.split(",", 1)[1]
    try:
        blob = base64.b64decode(data, validate=True)
    except (binascii.Error, ValueError):
        raise PolicyError("screenshot_failed", "the screenshot payload was not valid base64") from None
    if not blob:
        raise PolicyError("screenshot_failed", "the screenshot payload was empty")
    try:
        from PIL import Image  # type: ignore

        with Image.open(io.BytesIO(blob)) as opened:
            opened.load()
            return opened.copy()
    except PolicyError:
        raise
    except Exception as exc:
        raise PolicyError("screenshot_failed", f"could not decode the browser screenshot: {exc}") from exc


# ---------------------------------------------------------------------------
# Element sources
# ---------------------------------------------------------------------------


def _desktop_candidates(observer_view: Any, *, image_scale: float, region: Sequence[int] | None) -> list[dict[str, Any]]:
    """UIA rectangles are physical screen px -> ``screen_physical``."""
    elements = []
    if isinstance(observer_view, Mapping):
        elements = list(observer_view.get("elements") or [])
        for window in observer_view.get("windows") or []:
            if isinstance(window, Mapping):
                elements.extend(window.get("elements") or [])
    candidates: list[dict[str, Any]] = []
    for element in elements[:MAX_SOURCE_ELEMENTS]:
        if not isinstance(element, Mapping):
            continue
        rect = element.get("rect")
        if not isinstance(rect, (list, tuple)) or len(rect) != 4:
            continue
        candidates.append(
            {
                "ref": element.get("ref"),
                "rect": list(rect),
                "rect_space": "screen_physical",
                "source": "ocr" if element.get("source") == "ocr" else "uia",
                "role": element.get("role") or "",
                "name": element.get("name") or "",
                "dpr": 1.0,
                "image_scale": image_scale,
            }
        )
    return candidates


def _browser_candidates(observer_view: Any, *, image_scale: float) -> list[dict[str, Any]]:
    """Browser element rects are viewport CSS px -> ``css_px`` + dpr."""
    if not isinstance(observer_view, Mapping):
        return []
    dpr = 1.0
    viewport = observer_view.get("viewport")
    if isinstance(viewport, Mapping):
        try:
            dpr = float(viewport.get("dpr") or 1.0)
        except (TypeError, ValueError):
            dpr = 1.0
    if dpr <= 0:
        dpr = 1.0
    candidates: list[dict[str, Any]] = []
    for element in list(observer_view.get("elements") or [])[:MAX_SOURCE_ELEMENTS]:
        if not isinstance(element, Mapping):
            continue
        rect = element.get("rect")
        if not isinstance(rect, (list, tuple)) or len(rect) != 4:
            continue
        candidates.append(
            {
                "ref": element.get("ref"),
                "rect": list(rect),
                "rect_space": "css_px",
                "source": "browser",
                "role": element.get("role") or element.get("tag") or "",
                "name": element.get("name") or "",
                "dpr": dpr,
                "image_scale": image_scale,
            }
        )
    return candidates


def _observe_source(config: PolicyConfig, domain: str, hwnd: int | None) -> dict[str, Any]:
    """Pull the current observation for *domain* (never raises)."""
    if domain == "browser":
        from . import browser as _browser

        try:
            envelope = _browser.browser_observe(config, scope="tab")
        except PolicyError as exc:
            return {"ok": False, "reason": exc.code, "message": exc.message}
        except Exception as exc:  # pragma: no cover - defensive
            return {"ok": False, "reason": "observe_unavailable", "message": str(exc)}
        if not envelope.get("ok"):
            err = envelope.get("error") or {}
            return {
                "ok": False,
                "reason": str(err.get("code") or "observe_unavailable"),
                "message": str(err.get("message") or "browser observation failed"),
            }
        return {"ok": True, "result": envelope.get("result") or {}}
    from . import desktop_observe as _desktop_observe

    try:
        if hwnd is not None:
            result = _desktop_observe.desktop_observe(config, scope="window", hwnd=int(hwnd))
        else:
            result = _desktop_observe.desktop_observe(config, scope="focused")
    except PolicyError as exc:
        return {"ok": False, "reason": exc.code, "message": exc.message}
    except Exception as exc:  # pragma: no cover - defensive
        return {"ok": False, "reason": "observe_unavailable", "message": str(exc)}
    return {"ok": True, "result": result}


# ---------------------------------------------------------------------------
# Tool
# ---------------------------------------------------------------------------


def screen_marks(
    config: PolicyConfig,
    domain: str = "desktop",
    hwnd: int | None = None,
    region: list[int] | None = None,
    max_marks: int = _marks.DEFAULT_MAX_MARKS,
    include_table: bool = True,
) -> list[Any]:
    """Number the actionable elements on a screenshot (Set-of-Marks).

    ``domain`` is ``desktop`` (UIA/OCR elements, physical screen px) or
    ``browser`` (the observed tab, viewport CSS px scaled by
    ``devicePixelRatio``).  ``region`` captures only ``[x, y, w, h]`` of the
    screen (desktop only) and its origin is subtracted before marking.
    ``max_marks`` is clamped to 1..60 (default 40).  Marks are drawn on the
    **downscaled** image the model receives, so every rectangle in the
    manifest is in that same pixel space and tagged with the ``rect_space`` it
    came from.  Pass ``marks_id`` + ````mark`` to ``browser_click`` /
    ``desktop_click`` to act on a number instead of a coordinate.
    """
    mode = str(domain or "").strip().lower()
    if mode not in MARK_DOMAINS:
        return _error_blocks("invalid_argument", "domain must be one of: browser, desktop")
    try:
        window = None if hwnd is None else int(hwnd)
    except (TypeError, ValueError):
        return _error_blocks("invalid_argument", "hwnd must be an integer")
    try:
        box = _normalize_region(region)
        limit = _normalize_max_marks(max_marks)
    except PolicyError as exc:
        return _error_blocks(exc.code, exc.message)

    source = _observe_source(config, mode, window)
    note: str | None = None
    if not source.get("ok"):
        note = f"no element source: {source.get('reason')}: {source.get('message')}"
        source = {"ok": True, "result": {}}

    try:
        if mode == "browser":
            box = None  # a tab screenshot is never a screen-region crop
            image = _capture_browser(config)
        else:
            image = _capture_desktop(box)
    except PolicyError as exc:
        return _error_blocks(exc.code, exc.message)

    try:
        visible, scale = _marks.downscale(image)
    except PolicyError as exc:
        return _error_blocks(exc.code, exc.message)

    if mode == "browser":
        candidates = _browser_candidates(source.get("result"), image_scale=scale)
    else:
        candidates = _desktop_candidates(source.get("result"), image_scale=scale, region=box)

    try:
        rendered = _marks.render(
            config,
            visible,
            candidates,
            domain=mode,
            max_marks=limit,
            include_table=bool(include_table),
            region=box,
        )
    except PolicyError as exc:
        return _error_blocks(exc.code, exc.message)

    envelope = dict(rendered["envelope"])
    envelope.pop("image_b64", None)
    envelope["image"]["downscaled_from"] = {"w": int(image.size[0]), "h": int(image.size[1])}
    envelope["image"]["scale"] = round(float(scale), 6)
    envelope["region"] = list(box) if box else None
    if note:
        envelope["note"] = note
    try:
        buffer = io.BytesIO()
        rendered["annotated"].save(buffer, format="PNG", optimize=True)
        blob = buffer.getvalue()
    except Exception as exc:  # pragma: no cover - encoder failure
        return _error_blocks("screenshot_failed", f"could not encode the marks image: {exc}")
    envelope["bytes"] = len(blob)
    envelope["mime"] = "image/png"
    return [_json_block(envelope), _image_block(blob, "image/png")]


__all__ = ["MARK_DOMAINS", "screen_marks"]
