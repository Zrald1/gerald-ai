"""Lazy OCR shim for Gerald (``desktop_observe {ocr: ...}``).

Wave C, lane ``ws_c_marks_ocr`` (merged plan §4 / sub plan §4.1-4.4).

Nothing here is imported at module load: every backend import happens inside
:func:`probe` / :func:`recognize`, so the daemon starts with **zero** OCR
dependencies installed and still imports cleanly.

Backend order
-------------
1. ``winrt-*`` split packages (``winrt.windows.media.ocr`` +
   ``winrt.windows.graphics.imaging`` …)
2. ``winsdk`` (the monolithic projection)
3. opt-in ``pytesseract`` — only when ``GERALD_OCR_BACKEND=pytesseract`` and a
   ``tesseract.exe`` is on ``PATH``.

Honest degradation: when nothing is usable the shim answers the verbatim
``dependency_missing`` envelope (:func:`dependency_missing_envelope`) with a
``fix`` string and a ``fallbacks`` list; it never raises and never pretends.

``Windows.Media.Ocr`` exposes **no** per-word confidence, so every pseudo
element carries ``conf: null`` and ``conf_available: false``.  The
``pytesseract`` backend *may* fill ``conf``.

Pipeline (Windows): region -> BGRA8 ``SoftwareBitmap`` ->
``OcrEngine::TryCreateFromUserProfileLanguages`` (falling back to an explicit
``en-US`` language) -> line-grouped pseudo-elements::

    {"ref": "o3", "role": "text", "source": "ocr", "conf": null,
     "conf_available": false, "clickable": true, "invoke_allowed": false,
     "line": true, "name": "…", "rect": [x, y, w, h]}

``o*`` refs are **not** invokable (there is no UIA element behind them); the
click path uses the rectangle centre and any invoke-style call answers
``unsupported_for_source``.  A recogniser cache keyed by a dHash of the
region bitmap keeps the p95 well inside the 900 ms budget.
"""

from __future__ import annotations

import os
import sys
import time
from collections import OrderedDict
from typing import Any, Callable, Iterable, Mapping, Sequence

# ---------------------------------------------------------------------------
# Constants
# ---------------------------------------------------------------------------

#: ``ocr`` modes accepted by ``desktop_observe``.
OCR_MODES: tuple[str, ...] = ("off", "auto", "force")
DEFAULT_OCR_MODE = "off"

#: Environment switches.
ENV_OCR_BACKEND = "GERALD_OCR_BACKEND"
ENV_OCR_DISABLE = "GERALD_OCR_DISABLE"

#: Backend identifiers reported by :func:`probe`.
BACKEND_WINRT = "winrt"
BACKEND_WINSDK = "winsdk"
BACKEND_PYTESSERACT = "pytesseract"

#: Ref prefix for OCR pseudo-elements (never collides with UIA ``w<n>``).
OCR_REF_PREFIX = "o"

#: OCR refs die after the next observe or this TTL, whichever comes first.
OCR_REF_TTL_S = 30.0

#: Latency budget the pipeline is tuned to (p95, milliseconds).
LATENCY_BUDGET_P95_MS = 900

#: Region bitmaps cached by perceptual hash.
CACHE_LIMIT = 8
DHASH_SIZE = 8

#: Maximum pseudo-elements emitted for one observation.
MAX_OCR_LINES = 80
MAX_OCR_TEXT_CHARS = 200


def _env(env: Mapping[str, str] | None = None) -> Mapping[str, str]:
    return os.environ if env is None else env


# ---------------------------------------------------------------------------
# Envelopes
# ---------------------------------------------------------------------------

#: Remediation text per backend, shown in ``dependency_missing.fix``.
FIX_HINTS: dict[str, str] = {
    "windows": (
        "pip install winrt-Windows.Media.Ocr winrt-Windows.Graphics.Imaging "
        "winrt-Windows.Globalization (or `pip install winsdk`), then restart Gerald"
    ),
    BACKEND_PYTESSERACT: (
        "install the Tesseract binary (tesseract.exe on PATH), "
        "`pip install pytesseract`, and set GERALD_OCR_BACKEND=pytesseract"
    ),
}


def dependency_missing_envelope(message: str, *, platform_hint: str | None = None) -> dict[str, Any]:
    """The verbatim ``dependency_missing`` envelope (sub plan §4.2)."""
    fix = FIX_HINTS["windows"] if platform_hint in (None, "windows") else FIX_HINTS[platform_hint]
    return {
        "ok": False,
        "reason": "dependency_missing",
        "error": {"code": "dependency_missing", "message": message},
        "detail": {
            "backend_chain": [BACKEND_WINRT, BACKEND_WINSDK, BACKEND_PYTESSERACT],
            "fix": fix,
            "fallbacks": [
                "desktop_observe with ocr='off' keeps returning the UIA tree only",
                "screen_screenshot + view_image lets the model read the pixels directly",
                "screen_marks labels the actionable elements so the model can click by mark",
            ],
        },
    }


# ---------------------------------------------------------------------------
# Backend discovery (all imports are lazy and individually guarded)
# ---------------------------------------------------------------------------


def _try_import(module_path: str) -> Any | None:
    try:
        return __import__(module_path, fromlist=["*"])
    except Exception:
        return None


def _winrt_modules() -> tuple[Any, Any, Any] | None:
    """``winrt-*`` split packages: (Ocr, Imaging, Globalization)."""
    ocr = _try_import("winrt.windows.media.ocr")
    imaging = _try_import("winrt.windows.graphics.imaging")
    langs = _try_import("winrt.windows.globalization")
    if ocr is not None and imaging is not None and langs is not None:
        return ocr, imaging, langs
    return None


def _winsdk_modules() -> tuple[Any, Any, Any] | None:
    """``winsdk`` monolithic projection."""
    ocr = _try_import("winsdk.windows.media.ocr")
    imaging = _try_import("winsdk.windows.graphics.imaging")
    langs = _try_import("winsdk.windows.globalization")
    if ocr is not None and imaging is not None and langs is not None:
        return ocr, imaging, langs
    return None


def _tesseract_available() -> bool:
    for folder in (os.environ.get("PATH") or "").split(os.pathsep):
        if not folder:
            continue
        try:
            if os.path.isfile(os.path.join(folder.strip('"'), "tesseract.exe")):
                return True
        except OSError:
            continue
    import shutil

    return bool(shutil.which("tesseract"))


def _pytesseract_backend(env: Mapping[str, str]) -> Any | None:
    """Opt-in only: ``GERALD_OCR_BACKEND=pytesseract`` + tesseract on PATH."""
    requested = str(env.get(ENV_OCR_BACKEND) or "").strip().lower()
    if requested != BACKEND_PYTESSERACT:
        return None
    if not _tesseract_available():
        return None
    module = _try_import("pytesseract")
    if module is None:
        return None
    from PIL import Image  # noqa: F401  (pytesseract needs Pillow images)

    return module


_PROBE_CACHE: dict[str, Any] | None = None


def probe(*, env: Mapping[str, str] | None = None, refresh: bool = False) -> dict[str, Any]:
    """Report ``{available, backend, ...}`` without importing anything eagerly."""
    global _PROBE_CACHE
    env = _env(env)
    if _PROBE_CACHE is not None and not refresh:
        return dict(_PROBE_CACHE)
    disabled = str(env.get(ENV_OCR_DISABLE, "")).strip().lower() in {"1", "true", "yes", "on"}
    if disabled:
        result = {
            "available": False,
            "backend": None,
            "platform": sys.platform,
            "disabled": True,
            "reason": "ocr_disabled",
        }
        _PROBE_CACHE = result
        return dict(result)
    backend: str | None = None
    if sys.platform == "win32":
        if _winrt_modules() is not None:
            backend = BACKEND_WINRT
        elif _winsdk_modules() is not None:
            backend = BACKEND_WINSDK
    if backend is None and _pytesseract_backend(env) is not None:
        backend = BACKEND_PYTESSERACT
    result = {
        "available": backend is not None,
        "backend": backend,
        "platform": sys.platform,
        "disabled": False,
    }
    _PROBE_CACHE = result
    return dict(result)


def reset_probe_cache() -> None:
    """Test seam: forget the cached probe result."""
    global _PROBE_CACHE
    _PROBE_CACHE = None


# ---------------------------------------------------------------------------
# Perceptual cache (dHash, LRU 8)
# ---------------------------------------------------------------------------


def dhash(image: Any, size: int = DHASH_SIZE) -> int:
    """Difference hash of a Pillow image (pure, deterministic)."""
    try:
        small = image.convert("L").resize((size + 1, size), 1)
    except Exception:
        return 0
    pixels = list(small.getdata())
    bits = 0
    index = 0
    for row in range(size):
        for col in range(size):
            left = pixels[row * (size + 1) + col]
            right = pixels[row * (size + 1) + col + 1]
            bits = (bits << 1) | (1 if left > right else 0)
            index += 1
    return bits


_CACHE: "OrderedDict[int, dict[str, Any]]" = OrderedDict()
_CACHE_STATS = {"hits": 0, "misses": 0}
_LAST_LATENCY_MS = 0.0


def cache_get(key: int) -> dict[str, Any] | None:
    entry = _CACHE.get(key)
    if entry is None:
        _CACHE_STATS["misses"] += 1
        return None
    _CACHE.move_to_end(key)
    _CACHE_STATS["hits"] += 1
    return entry


def cache_put(key: int, value: Mapping[str, Any]) -> None:
    _CACHE[key] = dict(value)
    _CACHE.move_to_end(key)
    while len(_CACHE) > CACHE_LIMIT:
        _CACHE.popitem(last=False)


def clear_cache() -> None:
    _CACHE.clear()
    _CACHE_STATS["hits"] = 0
    _CACHE_STATS["misses"] = 0


def cache_stats() -> dict[str, int]:
    return dict(_CACHE_STATS)


def last_latency_ms() -> float:
    return _LAST_LATENCY_MS


# ---------------------------------------------------------------------------
# Line grouping
# ---------------------------------------------------------------------------


def group_lines(words: Iterable[Mapping[str, Any]], *, max_lines: int = MAX_OCR_LINES) -> list[dict[str, Any]]:
    """Group OCR words into line pseudo-elements.

    A word is ``{"text", "rect": [x, y, w, h], "conf"?: float|None}``.  Words
    whose rectangles overlap vertically are folded into one line ordered by
    x, so the model reads whole lines instead of ``depth``-many single words.
    """
    items = []
    for word in words:
        text = str(word.get("text") or "").strip()
        rect = word.get("rect")
        if not text or not isinstance(rect, (list, tuple)) or len(rect) != 4:
            continue
        items.append({"text": text, "rect": [int(v) for v in rect], "conf": word.get("conf")})
    if not items:
        return []
    items.sort(key=lambda w: (w["rect"][1], w["rect"][0]))
    lines: list[list[dict[str, Any]]] = []
    for word in items:
        placed = False
        for line in lines:
            ref = line[0]["rect"]
            top = min(ref[1], word["rect"][1])
            bottom = max(ref[1] + ref[3], word["rect"][1] + word["rect"][3])
            height = max(1, bottom - top)
            overlap = min(ref[1] + ref[3], word["rect"][1] + word["rect"][3]) - max(ref[1], word["rect"][1])
            if overlap > height * 0.5:
                line.append(word)
                placed = True
                break
        if not placed:
            lines.append([word])
    out: list[dict[str, Any]] = []
    for line in lines:
        line.sort(key=lambda w: w["rect"][0])
        left = min(w["rect"][0] for w in line)
        top = min(w["rect"][1] for w in line)
        right = max(w["rect"][0] + w["rect"][2] for w in line)
        bottom = max(w["rect"][1] + w["rect"][3] for w in line)
        text = " ".join(w["text"] for w in line)[:MAX_OCR_TEXT_CHARS]
        confidences = [float(w["conf"]) for w in line if isinstance(w.get("conf"), (int, float))]
        conf = round(sum(confidences) / len(confidences), 3) if confidences else None
        out.append(
            {
                "text": text,
                "rect": [int(left), int(top), int(right - left), int(bottom - top)],
                "conf": conf,
                "conf_available": conf is not None,
            }
        )
        if len(out) >= max_lines:
            break
    return out


def pseudo_elements(
    lines: Sequence[Mapping[str, Any]], *, ref_start: int = 1
) -> list[dict[str, Any]]:
    """Turn grouped lines into ``o*`` observation pseudo-elements."""
    out: list[dict[str, Any]] = []
    for index, line in enumerate(lines):
        conf = line.get("conf")
        out.append(
            {
                "ref": f"{OCR_REF_PREFIX}{ref_start + index}",
                "role": "text",
                "name": str(line.get("text") or "")[:MAX_OCR_TEXT_CHARS],
                "rect": list(line.get("rect") or [0, 0, 0, 0]),
                "enabled": True,
                "actions": ["click"],
                "focused": False,
                "source": "ocr",
                "conf": conf,
                "conf_available": bool(line.get("conf_available")),
                "clickable": True,
                "invoke_allowed": False,
                "line": True,
            }
        )
    return out


# ---------------------------------------------------------------------------
# Recognition
# ---------------------------------------------------------------------------


def _bgra_software_bitmap(imaging: Any, image: Any) -> Any:
    """Region image -> BGRA8 ``SoftwareBitmap`` (Windows)."""
    width, height = image.size
    rgba = image.convert("RGBA")
    raw = bytearray(rgba.tobytes())
    # RGBA -> BGRA in place (swap the R and B channels of every pixel).
    raw[0::4], raw[2::4] = raw[2::4], raw[0::4]
    buffer = imaging.SoftwareBitmap.create_copy_from_buffer(
        _as_buffer(bytes(raw)), imaging.BitmapPixelFormat.bgra8, width, height
    )
    return buffer


def _as_buffer(data: bytes) -> Any:
    """Wrap *data* in the ``IBuffer`` a SoftwareBitmap copy needs."""
    try:
        from winrt.windows.storage.streams import DataWriter  # type: ignore

        writer = DataWriter()
        writer.write_bytes(data)
        return writer.detach_buffer()
    except Exception:
        try:
            from winsdk.windows.storage.streams import DataWriter  # type: ignore

            writer = DataWriter()
            writer.write_bytes(data)
            return writer.detach_buffer()
        except Exception:
            return data


def _recognize_windows(image: Any) -> dict[str, Any]:
    """Run ``Windows.Media.Ocr`` and return ``{words, backend}``."""
    modules = _winrt_modules() or _winsdk_modules()
    if modules is None:
        raise RuntimeError("no Windows OCR projection is importable")
    ocr_mod, imaging, langs = modules
    bitmap = _bgra_software_bitmap(imaging, image)
    engine = None
    try:
        engine = ocr_mod.OcrEngine.try_create_from_user_profile_languages()
    except Exception:
        engine = None
    if engine is None:
        try:
            language = langs.Language("en-US")
            engine = ocr_mod.OcrEngine.try_create_from_language(language)
        except Exception:
            engine = None
    if engine is None:
        raise RuntimeError("OcrEngine could not be created for the user profile or en-US")
    result = engine.recognize_async(bitmap).get()
    words: list[dict[str, Any]] = []
    for line in getattr(result, "lines", []) or []:
        for word in getattr(line, "words", []) or []:
            box = getattr(word, "bounding_rect", None)
            rect = (
                [
                    int(getattr(box, "x", 0)),
                    int(getattr(box, "y", 0)),
                    int(getattr(box, "width", 0)),
                    int(getattr(box, "height", 0)),
                ]
                if box is not None
                else [0, 0, 0, 0]
            )
            words.append({"text": getattr(word, "text", ""), "rect": rect, "conf": None})
    return {"words": words, "backend": BACKEND_WINRT}


def _recognize_pytesseract(image: Any) -> dict[str, Any]:
    module = _pytesseract_backend(os.environ)
    if module is None:
        raise RuntimeError("pytesseract backend is not enabled or not installed")
    data = module.image_to_data(image, output_type=module.Output.DICT)
    words: list[dict[str, Any]] = []
    count = len(data.get("text") or [])
    for index in range(count):
        text = str(data["text"][index] or "").strip()
        if not text:
            continue
        try:
            conf = float(data["conf"][index])
        except (KeyError, TypeError, ValueError):
            conf = None
        words.append(
            {
                "text": text,
                "rect": [
                    int(data["left"][index]),
                    int(data["top"][index]),
                    int(data["width"][index]),
                    int(data["height"][index]),
                ],
                "conf": conf,
            }
        )
    return {"words": words, "backend": BACKEND_PYTESSERACT}


def recognize(
    image: Any,
    *,
    env: Mapping[str, str] | None = None,
    recognizer: Callable[[Any], Mapping[str, Any]] | None = None,
) -> dict[str, Any]:
    """OCR one region image; cached by dHash.

    Returns either ``{"ok": True, "lines": [...], "backend": ..., "cache_hit":
    bool}`` or the ``dependency_missing`` envelope when no backend exists.
    A ``recognizer`` callable is a test seam (it receives the image and
    returns ``{"words": [...], "backend": ...}``).
    """
    global _LAST_LATENCY_MS
    started = time.monotonic()
    key = dhash(image)
    cached = cache_get(key)
    if cached is not None:
        _LAST_LATENCY_MS = (time.monotonic() - started) * 1000.0
        return {**cached, "cache_hit": True}
    if recognizer is None and not probe(env=env).get("available"):
        info = probe(env=env)
        hint = None if sys.platform == "win32" else BACKEND_PYTESSERACT
        return {
            **dependency_missing_envelope(
                f"no OCR backend is available on this platform ({info.get('platform')})",
                platform_hint=hint,
            ),
            "available": False,
            "backend": None,
        }
    try:
        if recognizer is not None:
            raw = recognizer(image)
        elif probe(env=env).get("backend") == BACKEND_PYTESSERACT:
            raw = _recognize_pytesseract(image)
        else:
            raw = _recognize_windows(image)
    except Exception as exc:
        return {
            "ok": False,
            "reason": "ocr_failed",
            "error": {"code": "ocr_failed", "message": f"{type(exc).__name__}: {exc}"},
            "backend": probe(env=env).get("backend"),
        }
    lines = group_lines(raw.get("words") or [])
    payload = {
        "ok": True,
        "backend": raw.get("backend") or probe(env=env).get("backend"),
        "lines": lines,
        "line_count": len(lines),
    }
    cache_put(key, payload)
    _LAST_LATENCY_MS = (time.monotonic() - started) * 1000.0
    return {**payload, "cache_hit": False}


def ocr_elements(
    image: Any, *, ref_start: int = 1, env: Mapping[str, str] | None = None,
    recognizer: Callable[[Any], Mapping[str, Any]] | None = None,
) -> dict[str, Any]:
    """Convenience: recognize + build ``o*`` pseudo-elements."""
    result = recognize(image, env=env, recognizer=recognizer)
    if not result.get("ok"):
        return result
    elements = pseudo_elements(result.get("lines") or [], ref_start=ref_start)
    return {
        "ok": True,
        "backend": result.get("backend"),
        "cache_hit": bool(result.get("cache_hit")),
        "elements": elements,
        "line_count": len(elements),
    }


# ---------------------------------------------------------------------------
# CLI: ``python -m tools.gerald_tools.ocr --probe``
# ---------------------------------------------------------------------------


def is_ocr_ref(ref: Any) -> bool:
    """True for an OCR pseudo-element ref (``o1``, ``o2`` …)."""
    text = str(ref or "")
    return len(text) > 1 and text[0] == OCR_REF_PREFIX and text[1:].isdigit()


def main(argv: Sequence[str] | None = None) -> int:
    import json

    args = list(sys.argv[1:] if argv is None else argv)
    if "--probe" in args or not args:
        info = probe(refresh=True)
        print(json.dumps(info, ensure_ascii=False))
        return 0
    if "--version" in args:
        print("gerald ocr shim (lazy; no imports at module load)")
        return 0
    print(json.dumps({"ok": False, "reason": "unknown_argument", "args": args}))
    return 2


if __name__ == "__main__":  # pragma: no cover - CLI
    raise SystemExit(main())


__all__ = [
    "BACKEND_PYTESSERACT",
    "BACKEND_WINSDK",
    "BACKEND_WINRT",
    "CACHE_LIMIT",
    "DEFAULT_OCR_MODE",
    "LATENCY_BUDGET_P95_MS",
    "OCR_MODES",
    "OCR_REF_PREFIX",
    "OCR_REF_TTL_S",
    "cache_get",
    "cache_put",
    "cache_stats",
    "clear_cache",
    "dependency_missing_envelope",
    "dhash",
    "group_lines",
    "is_ocr_ref",
    "last_latency_ms",
    "main",
    "ocr_elements",
    "probe",
    "pseudo_elements",
    "recognize",
    "reset_probe_cache",
]
