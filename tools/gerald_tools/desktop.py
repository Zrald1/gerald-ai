"""Windows desktop automation: clipboard, screen, windows, input, UI snapshot.

Optional dependencies (pywinauto, mss) degrade to a structured
``dependency_missing`` error instead of crashing the daemon.
"""

from __future__ import annotations

import os
import time
from typing import Any, Mapping, Sequence

from .policy import PolicyConfig, PolicyError


def _is_windows() -> bool:
    return os.name == "nt"


def _require_windows() -> None:
    if not _is_windows():
        raise PolicyError("unsupported_platform", "this desktop tool is only supported on Windows")


def _import_pyperclip():
    try:
        import pyperclip  # type: ignore

        return pyperclip
    except Exception as exc:
        raise PolicyError("dependency_missing", "pyperclip is required for clipboard tools") from exc


def _import_pyautogui():
    try:
        import pyautogui  # type: ignore

        pyautogui.FAILSAFE = True
        pyautogui.PAUSE = 0.02
        return pyautogui
    except Exception as exc:
        raise PolicyError("dependency_missing", "pyautogui is required for input tools") from exc


def _import_pil_imagegrab():
    try:
        from PIL import ImageGrab  # type: ignore

        return ImageGrab
    except Exception as exc:
        raise PolicyError("dependency_missing", "Pillow is required for screenshots") from exc


# ---------------------------------------------------------------------------
# Clipboard
# ---------------------------------------------------------------------------

MAX_CLIPBOARD_CHARS = 50_000


def clipboard_read(config: PolicyConfig) -> dict[str, Any]:
    pyperclip = _import_pyperclip()
    try:
        text = pyperclip.paste()
    except Exception as exc:
        raise PolicyError("os_error", f"clipboard read failed: {exc}") from exc
    if text is None:
        text = ""
    truncated = len(text) > MAX_CLIPBOARD_CHARS
    return {"text": text[:MAX_CLIPBOARD_CHARS], "length": len(text), "truncated": truncated}


def clipboard_write(config: PolicyConfig, text: str) -> dict[str, Any]:
    if not isinstance(text, str):
        raise PolicyError("invalid_argument", "text must be a string")
    if len(text) > MAX_CLIPBOARD_CHARS:
        raise PolicyError("content_too_large", f"text exceeds {MAX_CLIPBOARD_CHARS} characters")
    pyperclip = _import_pyperclip()
    try:
        pyperclip.copy(text)
    except Exception as exc:
        raise PolicyError("os_error", f"clipboard write failed: {exc}") from exc
    return {"written": True, "length": len(text)}


# ---------------------------------------------------------------------------
# Screen
# ---------------------------------------------------------------------------


def screen_size(config: PolicyConfig) -> dict[str, Any]:
    _require_windows()
    try:
        import ctypes

        user32 = ctypes.windll.user32
        try:
            user32.SetProcessDPIAware()
        except Exception:
            pass
        width = user32.GetSystemMetrics(0)
        height = user32.GetSystemMetrics(1)
    except Exception:
        pyautogui = _import_pyautogui()
        width, height = pyautogui.size()
    return {"width": int(width), "height": int(height)}


def screen_screenshot(config: PolicyConfig, path: str | None = None, region: list[int] | None = None) -> dict[str, Any]:
    _require_windows()
    ImageGrab = _import_pil_imagegrab()
    if path:
        target_dir = os.path.dirname(config.resolve_path(path, allow_missing_leaf=True))
    else:
        base = config.screenshot_dir or os.path.join(os.path.expanduser("~"), "Pictures", "Gerald")
        target_dir = base
    # The screenshot destination must live inside an allowed root.
    os.makedirs(target_dir, exist_ok=True)
    if path:
        out_path = path
    else:
        stamp = time.strftime("%Y%m%dT%H%M%S", time.localtime())
        out_path = os.path.join(target_dir, f"screenshot_{stamp}.png")
    out_path = config.resolve_path(out_path, allow_missing_leaf=True)
    if not out_path.lower().endswith(".png"):
        out_path = out_path + ".png"
    os.makedirs(os.path.dirname(out_path), exist_ok=True)
    try:
        if region and len(region) == 4:
            left, top, width, height = (int(v) for v in region)
            bbox = (left, top, left + width, top + height)
            image = ImageGrab.grab(bbox=bbox)
        else:
            image = ImageGrab.grab()
        image.save(out_path, format="PNG")
    except Exception as exc:
        raise PolicyError("os_error", f"screenshot failed: {exc}") from exc
    return {"path": out_path, "width": image.size[0], "height": image.size[1]}


# ---------------------------------------------------------------------------
# Windows (pywin32)
# ---------------------------------------------------------------------------


def _import_win32gui():
    _require_windows()
    try:
        import win32gui  # type: ignore
        import win32con  # type: ignore

        return win32gui, win32con
    except Exception as exc:
        raise PolicyError("dependency_missing", "pywin32 is required for window tools") from exc


def win_list(config: PolicyConfig, filter_text: str | None = None) -> dict[str, Any]:
    win32gui, _ = _import_win32gui()
    needle = (filter_text or "").strip().lower()
    windows: list[dict[str, Any]] = []

    def _cb(hwnd: int, _extra: Any) -> bool:
        if not win32gui.IsWindowVisible(hwnd):
            return True
        title = win32gui.GetWindowText(hwnd) or ""
        if not title:
            return True
        if needle and needle not in title.lower():
            return True
        try:
            rect = win32gui.GetWindowRect(hwnd)
            left, top, right, bottom = rect
            width, height = right - left, bottom - top
        except Exception:
            left = top = width = height = 0
        windows.append(
            {
                "hwnd": int(hwnd),
                "title": title,
                "left": left,
                "top": top,
                "width": width,
                "height": height,
            }
        )
        return True

    win32gui.EnumWindows(_cb, None)
    return {"windows": windows[:200], "count": len(windows)}


#: How long ``win_focus`` waits for ``GetForegroundWindow()`` to actually
#: become the target before it reports an honest ``focus_failed``.
FOCUS_VERIFY_TIMEOUT_S = 0.30
FOCUS_VERIFY_POLL_S = 0.03
#: ``SW_RESTORE`` without importing win32con (pure-helper path).
SW_RESTORE_FALLBACK = 9


def _foreground_thread_pair(win32gui: Any, hwnd: int) -> tuple[int, int]:
    """Return ``(foreground_hwnd, foreground_thread_id)`` for the desktop.

    Pure glue over pywin32 so the focus sequence can be unit-tested with a
    fake ``win32gui``.  Any missing API degrades to ``(0, 0)``: the caller
    then skips the thread-input attach and still tries the plain
    ``SetForegroundWindow`` + verify path.
    """
    try:
        foreground = int(win32gui.GetForegroundWindow() or 0)
    except Exception:
        foreground = 0
    if not foreground:
        return 0, 0
    try:
        import win32process  # type: ignore

        _thread, pid = win32process.GetWindowThreadProcessId(foreground)
        thread = int(_thread or 0)
        if not thread:
            thread = int(win32process.GetWindowThreadProcessId(int(hwnd))[0] or 0)
        return foreground, thread
    except Exception:
        return foreground, 0


def _current_thread_id() -> int:
    """Our own Win32 thread id (``0`` when pywin32 is unavailable)."""
    try:
        import win32api  # type: ignore

        return int(win32api.GetCurrentThreadId() or 0)
    except Exception:
        return 0


def _attach_input_threads(our_tid: int, other_tid: int) -> bool:
    """``AttachThreadInput(our, other, TRUE)`` — shares input-queue authority.

    Windows' foreground lock refuses ``SetForegroundWindow`` from a
    background process (the call still returns, only the taskbar flashes).
    Sharing the input queue with the current foreground thread lifts that
    check.  Returns ``True`` only when the attach really happened, so the
    caller detaches exactly what it attached.
    """
    if not our_tid or not other_tid or our_tid == other_tid:
        return False
    try:
        import win32process  # type: ignore

        win32process.AttachThreadInput(int(our_tid), int(other_tid), True)
        return True
    except Exception:
        return False


def _detach_input_threads(our_tid: int, other_tid: int) -> None:
    """``AttachThreadInput(our, other, FALSE)`` — never raises."""
    if not our_tid or not other_tid or our_tid == other_tid:
        return
    try:
        import win32process  # type: ignore

        win32process.AttachThreadInput(int(our_tid), int(other_tid), False)
    except Exception:
        return


def _await_foreground(
    get_foreground: Any,
    hwnd: int,
    *,
    timeout_s: float = FOCUS_VERIFY_TIMEOUT_S,
    poll_s: float = FOCUS_VERIFY_POLL_S,
    sleep: Any = None,
    clock: Any = None,
) -> bool:
    """Poll ``GetForegroundWindow()`` until it is *hwnd* or the budget runs out.

    Pure helper: the caller supplies ``get_foreground`` (and optionally
    ``sleep``/``clock``) so the verify loop is testable without Windows.

    Contract: every sleep is *capped* so the loop never sleeps past the
    deadline — a poll that has already consumed the budget returns ``False``
    immediately instead of sleeping one interval too many.
    """
    sleep = sleep or time.sleep
    clock = clock or time.monotonic
    deadline = clock() + max(0.0, float(timeout_s))
    step = max(0.0, float(poll_s))
    while True:
        try:
            if int(get_foreground() or 0) == int(hwnd):
                return True
        except Exception:
            return False
        now = clock()
        remaining = deadline - now
        if remaining <= 0:
            return False
        sleep(min(step, remaining))


def win_focus(config: PolicyConfig, hwnd: int) -> dict[str, Any]:
    """Bring a window to the foreground and *verify* it really got there.

    A bare ``SetForegroundWindow`` from the background daemon is refused by
    Windows' foreground lock (no error, just a taskbar flash).  The sequence
    used here shares input-queue authority with the current foreground
    thread (``AttachThreadInput``), restores a minimized window, sets the
    foreground and brings the window to the top, then detaches.  The result
    is only reported as focused when ``GetForegroundWindow() == hwnd``;
    otherwise the tool answers with an honest ``focus_failed``.
    """
    win32gui, win32con = _import_win32gui()
    value = _require_valid_hwnd(win32gui, hwnd)
    _require_controllable(win32gui, value)
    try:
        visible = bool(win32gui.IsWindowVisible(value))
    except Exception:
        visible = True
    if not visible:
        raise PolicyError("focus_failed", f"window {value} is hidden and cannot be focused")
    our_tid = _current_thread_id()
    foreground, other_tid = _foreground_thread_pair(win32gui, value)
    attached = False
    try:
        attached = _attach_input_threads(our_tid, other_tid)
        try:
            if win32gui.IsIconic(value):
                win32gui.ShowWindow(value, getattr(win32con, "SW_RESTORE", SW_RESTORE_FALLBACK))
        except Exception:
            pass
        try:
            import win32com.client  # type: ignore

            shell = win32com.client.Dispatch("WScript.Shell")
            shell.SendKeys("%")  # release any stuck Alt
        except Exception:
            pass
        win32gui.SetForegroundWindow(value)
        try:
            win32gui.BringWindowToTop(value)
        except Exception:
            pass
    except PolicyError:
        raise
    except Exception as exc:
        raise PolicyError("os_error", f"failed to focus window: {exc}") from exc
    finally:
        if attached:
            _detach_input_threads(our_tid, other_tid)
    verified = _await_foreground(win32gui.GetForegroundWindow, value)
    title = ""
    try:
        title = win32gui.GetWindowText(value) or ""
    except Exception:
        pass
    if not verified:
        raise PolicyError(
            "focus_failed",
            f"window {value} did not become the foreground window "
            f"(foreground is still {foreground or 'unknown'}); "
            "Windows refused the activation instead of reporting an error",
        )
    return {
        "ok": True,
        "hwnd": value,
        "title": title,
        "focused": True,
        "verified": True,
        "shared_input_queue": bool(attached),
    }


def win_close(config: PolicyConfig, hwnd: int) -> dict[str, Any]:
    win32gui, win32con = _import_win32gui()
    try:
        hwnd = int(hwnd)
        if not win32gui.IsWindow(hwnd):
            raise PolicyError("window_not_found", f"no window with hwnd {hwnd}")
        win32gui.PostMessage(hwnd, win32con.WM_CLOSE, 0, 0)
    except PolicyError:
        raise
    except Exception as exc:
        raise PolicyError("os_error", f"failed to close window: {exc}") from exc
    return {"hwnd": hwnd, "close_requested": True}


# ---------------------------------------------------------------------------
# Window geometry: pure rect helpers (unit-testable on any platform)
# ---------------------------------------------------------------------------

#: Smallest rectangle ``win_move_resize``/``win_snap``/``desktop_arrange``
#: will ever produce, so a window can never be collapsed to zero pixels.
MIN_WINDOW_WIDTH = 200
MIN_WINDOW_HEIGHT = 120
MAX_WINDOW_DIM = 20_000

#: Window class names that belong to the Windows shell itself.  Moving,
#: resizing, hiding or closing them breaks the desktop/taskbar, so every
#: mutating window tool refuses them with ``window_protected``.
PROTECTED_WINDOW_CLASSES: frozenset[str] = frozenset(
    {"progman", "workerw", "shell_traywnd", "shell_secondarytraywnd"}
)

#: Accepted ``win_snap`` positions.  ``center`` uses a centred 60% region of
#: the monitor work area; ``maximize`` uses the native maximize state.
WIN_SNAP_POSITIONS: tuple[str, ...] = (
    "left",
    "right",
    "top",
    "bottom",
    "top_left",
    "top_right",
    "bottom_left",
    "bottom_right",
    "center",
    "maximize",
)

#: Accepted ``win_show_state`` states.
WIN_SHOW_STATES: frozenset[str] = frozenset({"minimize", "maximize", "restore"})


def _as_rect(left: Any, top: Any, width: Any, height: Any) -> dict[str, int]:
    """Build a normalized ``{left, top, width, height}`` mapping."""
    return {
        "left": int(left),
        "top": int(top),
        "width": int(width),
        "height": int(height),
    }


def _rect_from_bounds(left: int, top: int, right: int, bottom: int) -> dict[str, int]:
    return _as_rect(left, top, int(right) - int(left), int(bottom) - int(top))


def _clamp_rect(rect: Mapping[str, Any], area: Mapping[str, Any]) -> dict[str, int]:
    """Clamp *rect* into *area* with sane minimum and maximum sizes.

    The size is capped to the area (and to ``MAX_WINDOW_DIM``) and the origin
    is pulled inside so a window can never be parked off-screen or collapsed
    below ``MIN_WINDOW_WIDTH`` x ``MIN_WINDOW_HEIGHT`` (unless the work area
    itself is smaller, in which case the work area wins).
    """
    area_left = int(area["left"])
    area_top = int(area["top"])
    area_width = max(1, int(area["width"]))
    area_height = max(1, int(area["height"]))

    width = max(MIN_WINDOW_WIDTH, min(int(rect["width"]), MAX_WINDOW_DIM))
    height = max(MIN_WINDOW_HEIGHT, min(int(rect["height"]), MAX_WINDOW_DIM))
    width = min(width, area_width) if area_width >= MIN_WINDOW_WIDTH else area_width
    height = min(height, area_height) if area_height >= MIN_WINDOW_HEIGHT else area_height

    left = max(area_left, min(int(rect["left"]), area_left + area_width - width))
    top = max(area_top, min(int(rect["top"]), area_top + area_height - height))
    return _as_rect(left, top, width, height)


def _split_work_area(
    work: Mapping[str, Any],
    ratio: float = 0.5,
    side: str = "left",
    *,
    gutter: int = 8,
) -> tuple[dict[str, int], dict[str, int]]:
    """Split *work* into two side-by-side rectangles.

    ``side`` is which half the **first** returned rectangle occupies and
    ``ratio`` is the first rectangle's share of the width (clamped to
    ``0.25..0.75``).  A small ``gutter`` separates the two halves so the
    Windows frame borders do not overlap.

    >>> _split_work_area(_as_rect(0, 0, 1920, 1040), 0.5, "left")
    ({'left': 0, 'top': 0, 'width': 956, 'height': 1040},
     {'left': 964, 'top': 0, 'width': 956, 'height': 1040})
    """
    workspace = _as_rect(work["left"], work["top"], work["width"], work["height"])
    ratio = max(0.25, min(float(ratio), 0.75))
    total = max(2, workspace["width"])
    gutter = max(0, min(int(gutter), total // 8))
    first_width = int(round((total - gutter) * ratio))
    first_width = max(1, min(first_width, total - gutter - 1))
    second_width = max(1, total - gutter - first_width)

    left_rect = _as_rect(workspace["left"], workspace["top"], first_width, workspace["height"])
    right_rect = _as_rect(
        workspace["left"] + first_width + gutter,
        workspace["top"],
        second_width,
        workspace["height"],
    )
    if str(side).strip().lower() == "right":
        return right_rect, left_rect
    return left_rect, right_rect


def _snap_rect(work: Mapping[str, Any], position: str) -> dict[str, int]:
    """Compute the work-area region for one ``win_snap`` position."""
    area = _clamp_rect(
        _as_rect(work["left"], work["top"], work["width"], work["height"]),
        _as_rect(work["left"], work["top"], max(1, int(work["width"])), max(1, int(work["height"]))),
    )
    pos = str(position).strip().lower()
    if pos not in WIN_SNAP_POSITIONS:  # pragma: no cover - validated by caller
        raise PolicyError("invalid_argument", f"unsupported snap position: {position!r}")
    left, top, width, height = area["left"], area["top"], area["width"], area["height"]
    half_w = max(1, width // 2)
    half_h = max(1, height // 2)
    if pos == "maximize":
        return _as_rect(left, top, width, height)
    if pos == "left":
        return _as_rect(left, top, half_w, height)
    if pos == "right":
        return _as_rect(left + half_w, top, width - half_w, height)
    if pos == "top":
        return _as_rect(left, top, width, half_h)
    if pos == "bottom":
        return _as_rect(left, top + half_h, width, height - half_h)
    if pos == "top_left":
        return _as_rect(left, top, half_w, half_h)
    if pos == "top_right":
        return _as_rect(left + half_w, top, width - half_w, half_h)
    if pos == "bottom_left":
        return _as_rect(left, top + half_h, half_w, height - half_h)
    if pos == "bottom_right":
        return _as_rect(left + half_w, top + half_h, width - half_w, height - half_h)
    # center: a centred 60% region (never smaller than the sane minimum size).
    centre_w = max(MIN_WINDOW_WIDTH, int(round(width * 0.6)))
    centre_h = max(MIN_WINDOW_HEIGHT, int(round(height * 0.6)))
    centre_w = min(centre_w, width)
    centre_h = min(centre_h, height)
    return _as_rect(
        left + (width - centre_w) // 2,
        top + (height - centre_h) // 2,
        centre_w,
        centre_h,
    )


# ---------------------------------------------------------------------------
# Monitor targeting: pure helpers (unit-testable on any platform)
# ---------------------------------------------------------------------------


def _rect_center(rect: Mapping[str, Any]) -> tuple[int, int]:
    return (
        int(rect["left"]) + max(1, int(rect["width"])) // 2,
        int(rect["top"]) + max(1, int(rect["height"])) // 2,
    )


def _rect_overlap_area(rect: Mapping[str, Any], area: Mapping[str, Any]) -> int:
    """Overlapping pixel area of *rect* and *area* (``0`` when disjoint)."""
    left = max(int(rect["left"]), int(area["left"]))
    top = max(int(rect["top"]), int(area["top"]))
    right = min(
        int(rect["left"]) + max(0, int(rect["width"])),
        int(area["left"]) + max(0, int(area["width"])),
    )
    bottom = min(
        int(rect["top"]) + max(0, int(rect["height"])),
        int(area["top"]) + max(0, int(area["height"])),
    )
    if right <= left or bottom <= top:
        return 0
    return (right - left) * (bottom - top)


def _monitor_index_for_rect(
    monitors: Sequence[Mapping[str, Any]], rect: Mapping[str, Any]
) -> int:
    """Index of the monitor that holds most of *rect* (0 when unknown).

    Falls back to the monitor whose centre is nearest the rect's centre so a
    window parked between two screens still resolves to a real monitor.
    """
    if not monitors:
        return 0
    best_index = 0
    best_area = -1
    for index, monitor in enumerate(monitors):
        area = _rect_overlap_area(rect, monitor)
        if area > best_area:
            best_area = area
            best_index = index
    if best_area > 0:
        return best_index
    cx, cy = _rect_center(rect)
    best_distance: float | None = None
    for index, monitor in enumerate(monitors):
        mx, my = _rect_center(monitor)
        distance = float((mx - cx) ** 2 + (my - cy) ** 2)
        if best_distance is None or distance < best_distance:
            best_distance = distance
            best_index = index
    return best_index


#: Accepted ``win_move_to_monitor`` selector keywords (besides an int index).
MONITOR_SELECTORS: tuple[str, ...] = ("next", "prev", "primary")


def _resolve_monitor_index(
    monitors: Sequence[Mapping[str, Any]],
    selector: Any,
    current_index: int = 0,
) -> int:
    """Resolve a ``win_move_to_monitor`` selector to a monitor index.

    *selector* may be an integer index into ``_monitor_work_areas()`` (which
    is primary-first) or one of ``next`` / ``prev`` / ``primary``.  Anything
    else raises ``invalid_argument``; an out-of-range index is refused
    rather than silently clamped onto another screen.
    """
    if not monitors:
        raise PolicyError("os_error", "no monitors were reported by Windows")
    count = len(monitors)
    if isinstance(selector, bool):
        raise PolicyError("invalid_argument", "monitor must be an index or next|prev|primary")
    if isinstance(selector, int):
        index = int(selector)
        if index < 0 or index >= count:
            raise PolicyError(
                "invalid_argument",
                f"monitor index {index} is out of range (0..{count - 1})",
            )
        return index
    text = str(selector if selector is not None else "").strip().lower()
    if not text:
        raise PolicyError("invalid_argument", "monitor is required (index, next, prev or primary)")
    if text in {"next", "prev"}:
        step = 1 if text == "next" else -1
        return (int(current_index) + step) % count
    if text == "primary":
        for index, monitor in enumerate(monitors):
            if monitor.get("primary"):
                return index
        return 0
    try:
        numeric = int(text)
    except (TypeError, ValueError):
        numeric = -1
    if 0 <= numeric < count:
        return numeric
    raise PolicyError(
        "invalid_argument",
        "monitor must be an index or one of: " + ", ".join(MONITOR_SELECTORS),
    )


def _relocate_rect(
    rect: Mapping[str, Any],
    source_area: Mapping[str, Any],
    target_area: Mapping[str, Any],
    *,
    keep_size: bool = True,
) -> dict[str, int]:
    """Map *rect* from *source_area* onto *target_area*.

    ``keep_size=True`` keeps the window's pixel size and carries over its
    **fractional** position inside the source work area's *free room*: the
    offset is expressed as a fraction of ``src_width - width`` (0.0 = flush
    left, 0.5 = centred, 1.0 = flush right) and reproduced at the same
    fraction of ``dst_width - width``.  That is the only mapping that is the
    identity on an equal-sized monitor, keeps a centred window centred and a
    flush window flush on a monitor of a different size, and round-trips
    losslessly.  A window with no free room on the source is treated as
    centred.  ``keep_size=False`` fills the target work area instead (the
    "give it the whole screen" case).  The result is *not* clamped — the
    caller clamps with ``_clamp_rect`` so minimum sizes stay in one place.
    """
    src_width = max(1, int(source_area["width"]))
    src_height = max(1, int(source_area["height"]))
    dst_width = max(1, int(target_area["width"]))
    dst_height = max(1, int(target_area["height"]))
    if not keep_size:
        return _as_rect(target_area["left"], target_area["top"], dst_width, dst_height)
    source_w = max(1, int(rect["width"]))
    source_h = max(1, int(rect["height"]))
    width = max(1, min(source_w, dst_width))
    height = max(1, min(source_h, dst_height))
    offset_x = int(rect["left"]) - int(source_area["left"])
    offset_y = int(rect["top"]) - int(source_area["top"])
    src_room_x = src_width - source_w
    src_room_y = src_height - source_h
    frac_x = 0.5 if src_room_x <= 0 else max(0.0, min(1.0, float(offset_x) / float(src_room_x)))
    frac_y = 0.5 if src_room_y <= 0 else max(0.0, min(1.0, float(offset_y) / float(src_room_y)))
    room_x = max(0, dst_width - width)
    room_y = max(0, dst_height - height)
    left = int(target_area["left"]) + int(round(frac_x * room_x))
    top = int(target_area["top"]) + int(round(frac_y * room_y))
    return _as_rect(left, top, width, height)


# ---------------------------------------------------------------------------
# Window geometry: Windows implementation (pywin32)
# ---------------------------------------------------------------------------


def _require_valid_hwnd(win32gui: Any, hwnd: Any) -> int:
    try:
        value = int(hwnd)
    except (TypeError, ValueError):
        raise PolicyError("invalid_argument", "hwnd must be an integer") from None
    if value <= 0 or not win32gui.IsWindow(value):
        raise PolicyError("window_not_found", f"no window with hwnd {value}")
    return value


def _require_controllable(win32gui: Any, hwnd: int) -> None:
    """Refuse the desktop/taskbar shell windows (they must never be moved)."""
    try:
        klass = (win32gui.GetClassName(hwnd) or "").strip().lower()
    except Exception:
        klass = ""
    if klass in PROTECTED_WINDOW_CLASSES:
        raise PolicyError(
            "window_protected",
            f"window {hwnd} is a protected shell window ({klass}) and cannot be controlled",
        )


def _window_rect(win32gui: Any, hwnd: int) -> dict[str, int]:
    try:
        left, top, right, bottom = win32gui.GetWindowRect(hwnd)
    except Exception as exc:
        raise PolicyError("os_error", f"could not read window bounds: {exc}") from exc
    return _rect_from_bounds(int(left), int(top), int(right), int(bottom))


def _window_state(win32gui: Any, hwnd: int) -> dict[str, Any]:
    try:
        foreground = int(win32gui.GetForegroundWindow())
    except Exception:
        foreground = 0
    rect = _window_rect(win32gui, hwnd)
    return {
        "hwnd": int(hwnd),
        "title": win32gui.GetWindowText(hwnd) or "",
        "left": rect["left"],
        "top": rect["top"],
        "width": rect["width"],
        "height": rect["height"],
        "minimized": bool(win32gui.IsIconic(hwnd)),
        "maximized": bool(win32gui.IsZoomed(hwnd)),
        "visible": bool(win32gui.IsWindowVisible(hwnd)),
        "foreground": bool(foreground and foreground == int(hwnd)),
    }


def _virtual_screen_rect(fallback: Mapping[str, Any]) -> dict[str, int]:
    """Union of all monitors (virtual screen), or *fallback* when unknown."""
    try:
        import ctypes

        user32 = ctypes.windll.user32
        left = int(user32.GetSystemMetrics(76))  # SM_XVIRTUALSCREEN
        top = int(user32.GetSystemMetrics(77))  # SM_YVIRTUALSCREEN
        width = int(user32.GetSystemMetrics(78))  # SM_CXVIRTUALSCREEN
        height = int(user32.GetSystemMetrics(79))  # SM_CYVIRTUALSCREEN
        if width > 0 and height > 0:
            return _as_rect(left, top, width, height)
    except Exception:
        pass
    return _as_rect(fallback["left"], fallback["top"], fallback["width"], fallback["height"])


def _monitor_work_areas() -> list[dict[str, Any]]:
    """Enumerate monitors with their work areas (primary first)."""
    try:
        import win32api  # type: ignore
        import win32gui  # type: ignore
    except Exception as exc:
        raise PolicyError("dependency_missing", "pywin32 is required for screen_work_area") from exc
    monitors: list[dict[str, Any]] = []
    try:
        handles = win32api.EnumDisplayMonitors()
    except Exception as exc:
        raise PolicyError("os_error", f"could not enumerate monitors: {exc}") from exc
    for item in handles:
        handle = item[0] if isinstance(item, (tuple, list)) else item
        try:
            info = win32gui.GetMonitorInfo(handle)
        except Exception:
            continue
        work = info.get("Work") or info.get("Monitor")
        if not work or len(work) != 4:
            continue
        rect = _rect_from_bounds(int(work[0]), int(work[1]), int(work[2]), int(work[3]))
        rect["primary"] = bool(int(info.get("Flags") or 0) & 1)
        monitors.append(rect)
    monitors.sort(key=lambda m: (not m["primary"], m["left"], m["top"]))
    return monitors


def _work_area_for_window(win32gui: Any, hwnd: int) -> dict[str, int]:
    """Work area of the monitor nearest *hwnd* (falls back to the primary)."""
    try:
        import win32api  # type: ignore

        handle = win32api.MonitorFromWindow(hwnd, 2)  # MONITOR_DEFAULTTONEAREST
        info = win32gui.GetMonitorInfo(handle)
        work = info.get("Work") or info.get("Monitor")
        if work and len(work) == 4:
            return _rect_from_bounds(int(work[0]), int(work[1]), int(work[2]), int(work[3]))
    except Exception:
        pass
    return _primary_work_area()


def _primary_work_area() -> dict[str, int]:
    """Primary monitor work area (pywin32 first, then ``SPI_GETWORKAREA``)."""
    try:
        monitors = _monitor_work_areas()
    except PolicyError:
        monitors = []
    for monitor in monitors:
        if monitor.get("primary"):
            return _as_rect(monitor["left"], monitor["top"], monitor["width"], monitor["height"])
    if monitors:
        first = monitors[0]
        return _as_rect(first["left"], first["top"], first["width"], first["height"])
    try:
        import ctypes
        from ctypes import wintypes

        rect = wintypes.RECT()
        if ctypes.windll.user32.SystemParametersInfoW(0x0030, 0, ctypes.byref(rect), 0):
            return _rect_from_bounds(int(rect.left), int(rect.top), int(rect.right), int(rect.bottom))
    except Exception:
        pass
    raise PolicyError("os_error", "could not determine the primary monitor work area")


def screen_work_area(config: PolicyConfig) -> dict[str, Any]:
    """Return the primary monitor work area plus a bounded monitor list.

    Falls back to the plain screen size (``screen_size``) when the work-area
    APIs are unavailable, and reports ``fallback: true`` so the caller knows
    the result is an approximation.
    """
    _require_windows()
    try:
        monitors = _monitor_work_areas()
    except PolicyError as exc:
        if exc.code == "unsupported_platform":
            raise
        monitors = []
    if monitors:
        monitors = sorted(
            monitors,
            key=lambda m: (not m.get("primary"), int(m["left"]), int(m["top"])),
        )
        primary = monitors[0] if monitors[0].get("primary") else next(
            (m for m in monitors if m.get("primary")),
            monitors[0],
        )
        area = _as_rect(primary["left"], primary["top"], primary["width"], primary["height"])
        listed = [
            {
                "left": m["left"],
                "top": m["top"],
                "width": m["width"],
                "height": m["height"],
                "primary": bool(m.get("primary")),
            }
            for m in monitors[:8]
        ]
        return {
            "ok": True,
            "left": area["left"],
            "top": area["top"],
            "width": area["width"],
            "height": area["height"],
            "monitors": listed,
            "monitor_count": len(listed),
            "fallback": False,
        }
    size = screen_size(config)
    area = _as_rect(0, 0, size["width"], size["height"])
    return {
        "ok": True,
        "left": area["left"],
        "top": area["top"],
        "width": area["width"],
        "height": area["height"],
        "monitors": [dict(area, primary=True)],
        "monitor_count": 1,
        "fallback": True,
    }


def win_get(config: PolicyConfig, hwnd: int) -> dict[str, Any]:
    """Return the current title, bounds, state and foreground flag of a window."""
    win32gui, _ = _import_win32gui()
    value = _require_valid_hwnd(win32gui, hwnd)
    try:
        state = _window_state(win32gui, value)
    except PolicyError:
        raise
    except Exception as exc:
        raise PolicyError("os_error", f"could not read window state: {exc}") from exc
    return {"ok": True, **state}


def win_move_resize(
    config: PolicyConfig,
    hwnd: int,
    left: int | None = None,
    top: int | None = None,
    width: int | None = None,
    height: int | None = None,
) -> dict[str, Any]:
    """Move/resize a window; restores it first and clamps bounds on-screen."""
    win32gui, win32con = _import_win32gui()
    value = _require_valid_hwnd(win32gui, hwnd)
    _require_controllable(win32gui, value)
    if all(v is None for v in (left, top, width, height)):
        raise PolicyError(
            "invalid_argument", "provide at least one of left, top, width, height"
        )
    parsed: dict[str, int | None] = {}
    for name, raw in (("left", left), ("top", top), ("width", width), ("height", height)):
        if raw is None:
            parsed[name] = None
            continue
        try:
            parsed[name] = int(raw)
        except (TypeError, ValueError):
            raise PolicyError("invalid_argument", f"{name} must be an integer") from None
    if parsed["width"] is not None and parsed["width"] <= 0:
        raise PolicyError("invalid_argument", "width must be positive")
    if parsed["height"] is not None and parsed["height"] <= 0:
        raise PolicyError("invalid_argument", "height must be positive")
    try:
        observed = _window_state(win32gui, value)
        area = _virtual_screen_rect(_primary_work_area())
        requested = _as_rect(
            parsed["left"] if parsed["left"] is not None else observed["left"],
            parsed["top"] if parsed["top"] is not None else observed["top"],
            parsed["width"] if parsed["width"] is not None else observed["width"],
            parsed["height"] if parsed["height"] is not None else observed["height"],
        )
        target = _clamp_rect(requested, area)
        # A minimized/maximized window cannot be moved; restore it first.
        if observed["minimized"] or observed["maximized"]:
            win32gui.ShowWindow(value, win32con.SW_RESTORE)
        flags = (
            getattr(win32con, "SWP_NOZORDER", 0x0004)
            | getattr(win32con, "SWP_NOACTIVATE", 0x0010)
        )
        win32gui.SetWindowPos(
            value,
            0,
            target["left"],
            target["top"],
            target["width"],
            target["height"],
            flags,
        )
        after = _window_state(win32gui, value)
    except PolicyError:
        raise
    except Exception as exc:
        raise PolicyError("os_error", f"failed to move/resize window: {exc}") from exc
    return {"ok": True, **after, "requested": target}


def win_show_state(config: PolicyConfig, hwnd: int, state: str) -> dict[str, Any]:
    """Minimize, maximize or restore a window and report the observed state."""
    win32gui, win32con = _import_win32gui()
    value = _require_valid_hwnd(win32gui, hwnd)
    _require_controllable(win32gui, value)
    desired = (state or "").strip().lower()
    if desired not in WIN_SHOW_STATES:
        raise PolicyError(
            "invalid_argument", "state must be one of: minimize, maximize, restore"
        )
    command = {
        "minimize": win32con.SW_MINIMIZE,
        "maximize": win32con.SW_MAXIMIZE,
        "restore": win32con.SW_RESTORE,
    }[desired]
    try:
        win32gui.ShowWindow(value, command)
        after = _window_state(win32gui, value)
    except Exception as exc:
        raise PolicyError("os_error", f"failed to change window state: {exc}") from exc
    observed = (
        "minimized"
        if after["minimized"]
        else "maximized"
        if after["maximized"]
        else "normal"
    )
    return {"ok": True, **after, "requested_state": desired, "state": observed}


def win_snap(
    config: PolicyConfig,
    hwnd: int,
    position: str | None = None,
    side: str | None = None,
) -> dict[str, Any]:
    """Snap a window to a work-area region (or maximize it).

    ``position`` (``side`` is accepted as an alias) is one of
    ``left|right|top|bottom|top_left|top_right|bottom_left|bottom_right|center|maximize``.
    The target region is computed from the monitor work area nearest the
    window, using a pure helper so the geometry is testable without Windows.
    """
    win32gui, win32con = _import_win32gui()
    value = _require_valid_hwnd(win32gui, hwnd)
    _require_controllable(win32gui, value)
    if position is None and side is None:
        raise PolicyError("invalid_argument", "position is required")
    if position is not None and side is not None and str(position).strip().lower() != str(side).strip().lower():
        raise PolicyError("invalid_argument", "position and side disagree; pass only one")
    chosen = (position or side or "").strip().lower()
    if chosen not in WIN_SNAP_POSITIONS:
        raise PolicyError(
            "invalid_argument",
            "position must be one of: " + ", ".join(WIN_SNAP_POSITIONS),
        )
    try:
        if chosen == "maximize":
            win32gui.ShowWindow(value, win32con.SW_MAXIMIZE)
            after = _window_state(win32gui, value)
            return {
                "ok": True,
                **after,
                "position": chosen,
                "state": "maximized" if after["maximized"] else "normal",
            }
        observed = _window_state(win32gui, value)
        work = _work_area_for_window(win32gui, value)
        target = _clamp_rect(_snap_rect(work, chosen), work)
        if observed["minimized"] or observed["maximized"]:
            win32gui.ShowWindow(value, win32con.SW_RESTORE)
        flags = (
            getattr(win32con, "SWP_NOZORDER", 0x0004)
            | getattr(win32con, "SWP_NOACTIVATE", 0x0010)
        )
        win32gui.SetWindowPos(
            value,
            0,
            target["left"],
            target["top"],
            target["width"],
            target["height"],
            flags,
        )
        after = _window_state(win32gui, value)
    except PolicyError:
        raise
    except Exception as exc:
        raise PolicyError("os_error", f"failed to snap window: {exc}") from exc
    return {
        "ok": True,
        **after,
        "position": chosen,
        "state": "minimized" if after["minimized"] else "maximized" if after["maximized"] else "normal",
        "target": target,
        "work_area": work,
    }


def desktop_arrange(
    config: PolicyConfig,
    left_hwnd: int,
    right_hwnd: int | None = None,
    ratio: float = 0.5,
) -> dict[str, Any]:
    """Arrange two windows side-by-side on the primary work area.

    ``left_hwnd`` takes the left ``ratio`` slice and ``right_hwnd`` the
    remainder.  When ``right_hwnd`` is omitted the next visible top-level
    window that is neither ``left_hwnd`` nor a protected shell window is used.
    Both windows are restored first; the observed rects are returned.
    """
    win32gui, win32con = _import_win32gui()
    left = _require_valid_hwnd(win32gui, left_hwnd)
    _require_controllable(win32gui, left)
    try:
        ratio_value = float(ratio)
    except (TypeError, ValueError):
        raise PolicyError("invalid_argument", "ratio must be a number") from None
    ratio_value = max(0.25, min(ratio_value, 0.75))
    right: int | None = None
    if right_hwnd is not None:
        right = _require_valid_hwnd(win32gui, right_hwnd)
        _require_controllable(win32gui, right)
        if right == left:
            raise PolicyError("invalid_argument", "left_hwnd and right_hwnd must differ")
    try:
        if right is None:
            candidates: list[int] = []

            def _collect(hwnd: int, _extra: Any) -> bool:
                if hwnd == left or not win32gui.IsWindowVisible(hwnd):
                    return True
                try:
                    if not (win32gui.GetWindowText(hwnd) or ""):
                        return True
                    klass = (win32gui.GetClassName(hwnd) or "").strip().lower()
                except Exception:
                    return True
                if klass in PROTECTED_WINDOW_CLASSES:
                    return True
                candidates.append(int(hwnd))
                return len(candidates) < 8

            win32gui.EnumWindows(_collect, None)
            if not candidates:
                raise PolicyError(
                    "window_not_found",
                    "no second visible window was found to arrange next to that one",
                )
            right = candidates[0]
        work = _primary_work_area()
        left_target_raw, right_target_raw = _split_work_area(work, ratio_value, "left")
        left_target = _clamp_rect(left_target_raw, work)
        right_target = _clamp_rect(right_target_raw, work)
        flags = (
            getattr(win32con, "SWP_NOZORDER", 0x0004)
            | getattr(win32con, "SWP_NOACTIVATE", 0x0010)
        )
        for handle, target in ((left, left_target), (right, right_target)):
            state = _window_state(win32gui, handle)
            if state["minimized"] or state["maximized"]:
                win32gui.ShowWindow(handle, win32con.SW_RESTORE)
            win32gui.SetWindowPos(
                handle,
                0,
                target["left"],
                target["top"],
                target["width"],
                target["height"],
                flags,
            )
        left_after = _window_state(win32gui, left)
        right_after = _window_state(win32gui, right)
    except PolicyError:
        raise
    except Exception as exc:
        raise PolicyError("os_error", f"failed to arrange windows: {exc}") from exc
    return {
        "ok": True,
        "left": left_after,
        "right": right_after,
        "ratio": ratio_value,
        "work_area": work,
    }


def win_move_to_monitor(
    config: PolicyConfig,
    hwnd: int,
    monitor: Any = "primary",
    keep_size: bool = True,
) -> dict[str, Any]:
    """Move a window onto another monitor, preserving its relative position.

    ``monitor`` is an index into the primary-first monitor list
    (``screen_work_area`` reports it) or ``next`` / ``prev`` / ``primary``.
    With ``keep_size`` (default) the window keeps its pixel size and its
    fractional position inside its current work area; with
    ``keep_size=false`` it fills the target work area.  A minimized or
    maximized window is restored first, the target rect is clamped into the
    target work area, and the observed rect plus both monitor indexes are
    returned.  Protected shell windows are refused like every sibling.
    """
    win32gui, win32con = _import_win32gui()
    value = _require_valid_hwnd(win32gui, hwnd)
    _require_controllable(win32gui, value)
    if not isinstance(keep_size, bool):
        if isinstance(keep_size, str):
            keep_size = keep_size.strip().lower() not in {"0", "false", "no", "off", ""}
        else:
            keep_size = bool(keep_size)
    try:
        monitors = _monitor_work_areas()
        observed = _window_state(win32gui, value)
        source_index = _monitor_index_for_rect(monitors, observed)
        target_index = _resolve_monitor_index(monitors, monitor, source_index)
        source_area = _as_rect(
            monitors[source_index]["left"],
            monitors[source_index]["top"],
            monitors[source_index]["width"],
            monitors[source_index]["height"],
        )
        target_area = _as_rect(
            monitors[target_index]["left"],
            monitors[target_index]["top"],
            monitors[target_index]["width"],
            monitors[target_index]["height"],
        )
        target = _clamp_rect(
            _relocate_rect(observed, source_area, target_area, keep_size=keep_size),
            target_area,
        )
        # A minimized/maximized window cannot be moved; restore it first.
        if observed["minimized"] or observed["maximized"]:
            win32gui.ShowWindow(value, getattr(win32con, "SW_RESTORE", SW_RESTORE_FALLBACK))
        flags = (
            getattr(win32con, "SWP_NOZORDER", 0x0004)
            | getattr(win32con, "SWP_NOACTIVATE", 0x0010)
        )
        win32gui.SetWindowPos(
            value,
            0,
            target["left"],
            target["top"],
            target["width"],
            target["height"],
            flags,
        )
        after = _window_state(win32gui, value)
        observed_index = _monitor_index_for_rect(monitors, after)
    except PolicyError:
        raise
    except Exception as exc:
        raise PolicyError("os_error", f"failed to move window to monitor: {exc}") from exc
    return {
        "ok": True,
        **after,
        "keep_size": bool(keep_size),
        "requested": target,
        "source_monitor": source_index,
        "target_monitor": target_index,
        "observed_monitor": observed_index,
        "moved_to_target_monitor": observed_index == target_index,
        "monitor_count": len(monitors),
        "target_work_area": target_area,
    }


# ---------------------------------------------------------------------------
# Mouse / keyboard (pyautogui)
# ---------------------------------------------------------------------------

_MOUSE_BUTTONS = {"left", "right", "middle", "primary", "secondary", "back"}


def input_mouse_move(config: PolicyConfig, x: int, y: int, duration: float = 0.0) -> dict[str, Any]:
    _require_windows()
    # Real-time positioning: SetCursorPos is instant - pyautogui's tweening
    # added up to `duration` seconds of artificial latency per move.
    from . import wininput as _wininput
    try:
        _wininput.move_to(int(x), int(y))
    except _wininput.InputError as exc:
        raise PolicyError("os_error", f"mouse move failed: {exc}") from exc
    return {"x": int(x), "y": int(y)}


def _window_from_point(x: int, y: int) -> int:
    """Pure-Win32 hit test at a screen point (no COM, thread-safe)."""
    try:
        import ctypes
        from ctypes import wintypes

        return int(ctypes.windll.user32.WindowFromPoint(wintypes.POINT(int(x), int(y))) or 0)
    except Exception:
        return 0


def _belongs_to(expected_hwnd: int, hit_hwnd: int) -> bool:
    """True when *hit_hwnd* is *expected_hwnd* or a child of it."""
    if not hit_hwnd:
        return False
    if int(hit_hwnd) == int(expected_hwnd):
        return True
    win32gui, win32con = _import_win32gui()
    try:
        ancestor = win32gui.GetAncestor(int(hit_hwnd), getattr(win32con, "GA_ROOT", 2))
    except Exception:
        return False
    return int(ancestor or 0) == int(expected_hwnd)


def input_mouse_click(
    config: PolicyConfig,
    x: int | None = None,
    y: int | None = None,
    button: str = "left",
    clicks: int = 1,
    interval: float = 0.05,
    ref: str | None = None,
    hwnd: int | None = None,
    prefer: str = "invoke",
    force: bool = False,
    mark: int | None = None,
    marks_id: str | None = None,
) -> dict[str, Any]:
    """Click at (x, y), at the cursor, or a ``desktop_observe`` element ref.

    ``ref`` (a ``w<n>`` from ``desktop_observe``) resolves through the observer
    cache and prefers the element's own UIA ``Invoke`` pattern — no cursor
    movement, no focus steal and immune to a window moving between resolution
    and execution (``via: "invoke"``).  When the element exposes no Invoke (or
    ``prefer="mouse"``) it clicks the element's live centre after a
    ``WindowFromPoint`` guard: if another window covers the point the click is
    refused with ``target_moved`` instead of misfiring.  Without ``ref`` this is
    the original real-mouse click, unchanged.

    ``mark`` (+ ``marks_id``) targets a number printed by ``screen_marks``
    (domain ``desktop``): the mark table resolves to the element ref
    (``via: "mark_ref"``) when one is recorded, otherwise the recorded
    rectangle centre is clicked (``via: "mark_rect_fallback"`` with
    ``ref_stale: true``).  ``mark`` is mutually exclusive with ``ref``/``x``/
    ``y``.
    """
    _require_windows()
    button = (button or "left").lower()
    if button not in _MOUSE_BUTTONS:
        raise PolicyError("invalid_argument", f"unsupported mouse button: {button}")
    clicks = max(1, min(int(clicks), 3))
    preferred = (prefer or "invoke").strip().lower()
    if preferred not in {"invoke", "mouse"}:
        raise PolicyError("invalid_argument", "prefer must be 'invoke' or 'mouse'")
    mark_resolved: dict[str, Any] | None = None
    if mark is not None or marks_id is not None:
        if ref is not None or x is not None or y is not None:
            raise PolicyError(
                "invalid_argument",
                "give either mark+marks_id or ref/x/y, not both",
            )
        if mark is None or marks_id is None:
            raise PolicyError("invalid_argument", "mark and marks_id must be given together")
        from . import marks as _marks

        mark_resolved = _marks.resolve_mark("desktop", str(marks_id), mark)
        if not mark_resolved.get("ok"):
            # unknown_mark / wrong_domain: nothing was dispatched.
            return mark_resolved
        if mark_resolved.get("ref"):
            ref = str(mark_resolved["ref"])
        else:
            point = mark_resolved.get("point") or {}
            if point.get("x") is None or point.get("y") is None:
                raise PolicyError("invalid_argument", "the mark has neither a ref nor a point")
            x, y = int(point["x"]), int(point["y"])
    plan = None
    if ref is not None:
        from . import desktop_observe as _observe

        if _observe.is_ocr_ref(ref) and preferred == "invoke":
            # OCR pseudo-elements have no UIA element to invoke.  The honest
            # answer is the envelope, not a raise: `prefer="mouse"` still
            # clicks the pseudo-element's rectangle centre.
            return {
                "ok": False,
                "reason": "unsupported_for_source",
                "error": {
                    "code": "unsupported_for_source",
                    "message": (
                        f"ref {ref} is an OCR pseudo-element (invoke_allowed:false): "
                        "use screen_marks + mark, or pass prefer='mouse' to click "
                        "its rectangle centre"
                    ),
                },
                "ref": str(ref),
                "source": "ocr",
                "invoke_allowed": False,
            }
        try:
            observer = _observe.get_observer()
            plan = observer.plan_click(
                str(ref), hwnd=None if hwnd is None else int(hwnd), prefer=preferred, force=bool(force)
            )
        except _observe.DependencyMissing as exc:
            raise PolicyError("dependency_missing", str(exc)) from exc
        except _observe.DesktopError as exc:
            detail = exc.message if not exc.hint else f"{exc.message} ({exc.hint})"
            point = (mark_resolved or {}).get("point") or {}
            if exc.reason == "stale_ref" and mark_resolved is not None and point.get("x") is not None:
                # The mark's ref aged out: fall back to its rectangle centre.
                x, y = int(point["x"]), int(point["y"])
                mark_resolved = {**mark_resolved, "ref": None}
                ref = None
            else:
                raise PolicyError(exc.reason, detail) from exc
    if plan is not None:
        if plan.action == "invoked":
            invoked: dict[str, Any] = {
                "ok": True,
                "action": "invoke",
                "via": "invoke",
                "ref": plan.ref,
                "hwnd": plan.hwnd,
                "rect": list(plan.rect),
            }
            if mark_resolved is not None:
                invoked.update(_mark_fields(mark_resolved, via_ref=True))
            return invoked
        hit = _window_from_point(plan.x, plan.y)
        if hit and not _belongs_to(plan.hwnd, hit):
            raise PolicyError(
                "target_moved",
                f"point ({plan.x},{plan.y}) now belongs to hwnd {hit}, not {plan.hwnd}; "
                "call desktop_observe and retry",
            )
        x, y = plan.x, plan.y
    from . import wininput as _wininput
    try:
        if x is not None and y is not None:
            _wininput.click(x=int(x), y=int(y), button=button, clicks=clicks,
                            interval=max(0.0, min(float(interval), 2.0)))
        else:
            _wininput.click(button=button, clicks=clicks,
                            interval=max(0.0, min(float(interval), 2.0)))
    except _wininput.InputError as exc:
        raise PolicyError("os_error", f"mouse click failed: {exc}") from exc
    result: dict[str, Any] = {"x": x, "y": y, "button": button, "clicks": clicks}
    if mark_resolved is not None:
        result.update({"ok": True, "action": "click"})
        result.update(_mark_fields(mark_resolved, via_ref=bool(ref)))
        return result
    if ref is not None:
        result.update({"ok": True, "action": "click", "via": "mouse", "ref": str(ref)})
    return result


def _mark_fields(resolved: Mapping[str, Any], *, via_ref: bool) -> dict[str, Any]:
    """Envelope fields a mark-targeted click adds (sub plan §3.4)."""
    fields: dict[str, Any] = {
        "via": "mark_ref" if via_ref else "mark_rect_fallback",
        "mark": resolved.get("mark"),
        "marks_id": resolved.get("marks_id"),
        "mark_source": resolved.get("source"),
    }
    if via_ref:
        fields["ref"] = resolved.get("ref")
    else:
        fields["ref_stale"] = True
    return fields


def input_mouse_scroll(config: PolicyConfig, amount: int, x: int | None = None, y: int | None = None) -> dict[str, Any]:
    _require_windows()
    pyautogui = _import_pyautogui()
    amount = max(-100, min(int(amount), 100))
    from . import wininput as _wininput
    try:
        if x is not None and y is not None:
            _wininput.move_to(int(x), int(y))
        _wininput.scroll(amount)
    except _wininput.InputError as exc:
        raise PolicyError("os_error", f"mouse scroll failed: {exc}") from exc
    return {"amount": amount}


MAX_TYPE_CHARS = 4_000


def input_type_text(config: PolicyConfig, text: str, interval: float = 0.0) -> dict[str, Any]:
    _require_windows()
    if not isinstance(text, str):
        raise PolicyError("invalid_argument", "text must be a string")
    if len(text) > MAX_TYPE_CHARS:
        raise PolicyError("content_too_large", f"text exceeds {MAX_TYPE_CHARS} characters")
    pyautogui = _import_pyautogui()
    try:
        pyautogui.write(text, interval=max(0.0, min(float(interval), 0.5)))
    except Exception as exc:
        raise PolicyError("os_error", f"typing failed: {exc}") from exc
    return {"typed_chars": len(text)}


def input_press_key(config: PolicyConfig, key: str, presses: int = 1, interval: float = 0.0) -> dict[str, Any]:
    _require_windows()
    if not isinstance(key, str) or not key.strip():
        raise PolicyError("invalid_argument", "key must be a non-empty string")
    pyautogui = _import_pyautogui()
    key = key.strip().lower()
    presses = max(1, min(int(presses), 20))
    try:
        pyautogui.press(key, presses=presses, interval=max(0.0, min(float(interval), 1.0)))
    except Exception as exc:
        raise PolicyError("invalid_key", f"key press failed: {exc}") from exc
    return {"key": key, "presses": presses}


def input_hotkey(config: PolicyConfig, keys: list[str]) -> dict[str, Any]:
    _require_windows()
    if not keys:
        raise PolicyError("invalid_argument", "keys must be a non-empty list")
    pyautogui = _import_pyautogui()
    cleaned = [str(k).strip().lower() for k in keys if str(k).strip()]
    try:
        pyautogui.hotkey(*cleaned)
    except Exception as exc:
        raise PolicyError("invalid_key", f"hotkey failed: {exc}") from exc
    return {"keys": cleaned}


# ---------------------------------------------------------------------------
# UI snapshot (best effort; optional pywinauto)
# ---------------------------------------------------------------------------


def ui_snapshot(config: PolicyConfig, hwnd: int | None = None, max_depth: int = 3, max_elements: int = 120) -> dict[str, Any]:
    """DEPRECATED — use ``desktop_observe`` (UIA, event-driven, stable refs).

    Kept as the dependency-free shallow fallback: it returns
    ``dependency_missing`` unless the optional ``pywinauto`` package is
    installed (it is commented out in ``requirements.txt``).
    """
    _require_windows()
    try:
        from pywinauto import Desktop, Application  # type: ignore
    except Exception as exc:
        raise PolicyError(
            "dependency_missing",
            "pywinauto is not installed; ui_snapshot is unavailable",
        ) from exc

    max_depth = max(1, min(int(max_depth), 6))
    max_elements = max(1, min(int(max_elements), 400))

    def _walk(element, depth: int, out: list[dict[str, Any]]) -> None:
        if depth > max_depth or len(out) >= max_elements:
            return
        try:
            info = element.element_info
            out.append(
                {
                    "name": info.name,
                    "control_type": info.control_type,
                    "hwnd": info.handle,
                    "depth": depth,
                }
            )
            for child in element.children():
                _walk(child, depth + 1, out)
                if len(out) >= max_elements:
                    return
        except Exception:
            return

    try:
        if hwnd is not None:
            app = Application(backend="uia").connect(handle=int(hwnd))
            root = app.window(handle=int(hwnd))
        else:
            root = Desktop(backend="uia")
        elements: list[dict[str, Any]] = []
        _walk(root, 0, elements)
    except Exception as exc:
        raise PolicyError("os_error", f"ui_snapshot failed: {exc}") from exc
    return {"hwnd": hwnd, "elements": elements, "count": len(elements)}


__all__ = [
    "MIN_WINDOW_HEIGHT",
    "MIN_WINDOW_WIDTH",
    "PROTECTED_WINDOW_CLASSES",
    "WIN_SHOW_STATES",
    "WIN_SNAP_POSITIONS",
    "clipboard_read",
    "clipboard_write",
    "screen_size",
    "screen_screenshot",
    "screen_work_area",
    "win_list",
    "win_focus",
    "win_close",

    "win_get",
    "win_move_resize",
    "win_show_state",
    "win_snap",
    "win_move_to_monitor",
    "desktop_arrange",
    "input_mouse_move",
    "input_mouse_click",
    "input_mouse_scroll",
    "input_type_text",
    "input_press_key",
    "input_hotkey",
    "ui_snapshot",
]


# ---------------------------------------------------------------------------
# Batch clicking: sequential series and window-targeted parallel
# ---------------------------------------------------------------------------

_MAX_BATCH_POINTS = 32


def _validate_points(points: Any) -> list[tuple[int, int]]:
    if not isinstance(points, (list, tuple)) or not points:
        raise PolicyError("invalid_argument", "points must be a non-empty list")
    if len(points) > _MAX_BATCH_POINTS:
        raise PolicyError(
            "invalid_argument", f"points exceeds {_MAX_BATCH_POINTS} entries"
        )
    out: list[tuple[int, int]] = []
    for index, point in enumerate(points):
        if not isinstance(point, dict):
            raise PolicyError("invalid_argument", f"points[{index}] must be an object")
        try:
            px = int(point["x"])
            py = int(point["y"])
        except (KeyError, TypeError, ValueError):
            raise PolicyError(
                "invalid_argument", f"points[{index}] needs integer x and y"
            ) from None
        out.append((px, py))
    return out


def input_mouse_click_series(
    config: PolicyConfig,
    points: Any,
    button: str = "left",
    interval_ms: int = 60,
) -> dict[str, Any]:
    """Click a sequence of screen points in order with the real cursor.

    Each press rides the atomic SendInput path, so a series is rapid-fire:
    the travel plus press costs only a few milliseconds per point, paced by
    ``interval_ms`` (bounded to 500) so the target applications can keep up.
    Results are honest per point — a failure stops the series and reports
    exactly which index failed and how far it got.
    """
    _require_windows()
    targets = _validate_points(points)
    interval_s = max(0.0, min(float(interval_ms), 500.0)) / 1000.0
    from . import wininput as _wininput

    results: list[dict[str, Any]] = []
    import time as _time

    for index, (px, py) in enumerate(targets):
        if index > 0 and interval_s:
            _time.sleep(interval_s)
        try:
            _wininput.click(x=px, y=py, button=button)
            results.append({"index": index, "x": px, "y": py, "ok": True})
        except _wininput.InputError as exc:
            results.append(
                {"index": index, "x": px, "y": py, "ok": False, "error": str(exc)}
            )
            return {
                "ok": False,
                "performed": index,
                "failed_index": index,
                "results": results,
                "error": str(exc),
            }
    return {
        "ok": True,
        "performed": len(targets),
        "results": results,
        "method": "sendinput_series",
        "trusted": True,
    }


def input_mouse_click_parallel(
    config: PolicyConfig,
    points: Any,
    button: str = "left",
) -> dict[str, Any]:
    """Click several screen points effectively in parallel.

    One physical cursor cannot be in two places at once, so parallel clicks
    never move it: each point's window is hit-tested and the button pair is
    posted straight into that window's queue (the virtual-input pattern), so
    every target receives its click in the same instant — even windows that
    are covered or backgrounded.  Honest contract: posted input is not raw
    input, so a target that validates provenance may ignore it; per-point
    results always carry ``possibly_ignored: true`` and the effect should be
    verified (observe afterward) before claiming success.  When trusted
    input matters more than simultaneity, use input_mouse_click_series.
    """
    _require_windows()
    targets = _validate_points(points)
    from . import wininput as _wininput

    results: list[dict[str, Any]] = []
    delivered = 0
    for index, (px, py) in enumerate(targets):
        try:
            info = _wininput.post_click_at(px, py, button=button)
            delivered += 1
            results.append(
                {
                    "index": index,
                    "x": px,
                    "y": py,
                    "ok": True,
                    "hwnd": info["hwnd"],
                    "possibly_ignored": True,
                }
            )
        except _wininput.InputError as exc:
            results.append(
                {"index": index, "x": px, "y": py, "ok": False, "error": str(exc)}
            )
    return {
        "ok": delivered == len(targets),
        "delivered": delivered,
        "of": len(targets),
        "results": results,
        "method": "posted_window_click",
        "trusted": False,
        "cursor_moved": False,
    }
