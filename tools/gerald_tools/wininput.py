"""Real-time mouse input through ``SendInput`` plus process DPI awareness.

Two established Windows facts drive this module:

* ``pyautogui`` clicks ride the legacy ``mouse_event`` injection pipeline
  (deprecated since Windows Vista).  RawInput consumers — games, Parsec,
  full-screen browsers, pointer-lock apps — never see those events at all.
  ``SendInput`` injects into the same Raw Input pipeline real hardware uses,
  so every application observes the click, and a down+up pair can be batched
  into one atomic call: real-time, no tweening, no per-call library pauses.
* Without explicit DPI awareness, Windows virtualises a process's coordinate
  space on scaled displays: ``GetWindowRect``/DWM measurements and injected
  clicks drift apart by the scale factor — the classic "clicks land off by
  a bit" defect.  ``SetProcessDpiAwarenessContext(PER_MONITOR_AWARE_V2)``
  makes every coordinate in the process a physical pixel end to end, but it
  must run BEFORE the first DPI-dependent API call (awareness locks at first
  use), so :func:`ensure_dpi_aware` is invoked at package import time.
"""
from __future__ import annotations

import ctypes
import time
from ctypes import wintypes

# ---------------------------------------------------------------------------
# DPI awareness — must be established before any coordinate API in the process
# ---------------------------------------------------------------------------

_DPI_STATUS: str | None = None


def ensure_dpi_aware() -> str:
    """Pin the process to Per-Monitor v2 DPI awareness, once.

    Preference order mirrors the established fallback chain:
    ``SetProcessDpiAwarenessContext(PER_MONITOR_AWARE_V2)`` (Win10 1703+),
    then ``shcore.SetProcessDpiAwareness(2)`` (Win8.1+), then the legacy
    ``user32.SetProcessDPIAware()`` (Vista+).  Returns a short status string
    for diagnostics; never raises — input still works in the virtualised
    space when every measurement shares it, it is simply less exact across
    mixed-DPI monitor setups.
    """
    global _DPI_STATUS
    if _DPI_STATUS is not None:
        return _DPI_STATUS
    try:
        set_ctx = ctypes.windll.user32.SetProcessDpiAwarenessContext
        set_ctx.argtypes = [ctypes.c_void_p]
        set_ctx.restype = wintypes.BOOL
        # DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2 == (HANDLE)-4
        if set_ctx(ctypes.c_void_p(-4)):
            _DPI_STATUS = "per_monitor_v2"
            return _DPI_STATUS
    except Exception:
        pass
    try:
        if ctypes.windll.shcore.SetProcessDpiAwareness(2) == 0:  # PER_MONITOR_DPI_AWARE
            _DPI_STATUS = "per_monitor"
            return _DPI_STATUS
    except Exception:
        pass
    try:
        if ctypes.windll.user32.SetProcessDPIAware():
            _DPI_STATUS = "system"
        else:
            _DPI_STATUS = "unaware"
    except Exception:
        _DPI_STATUS = "unaware"
    return _DPI_STATUS


# Pin awareness at package import: no coordinate API can have run yet.
ensure_dpi_aware()

# ---------------------------------------------------------------------------
# SendInput structures (mouse + keyboard + hardware union for correct sizing)
# ---------------------------------------------------------------------------

INPUT_MOUSE = 0
INPUT_KEYBOARD = 1
INPUT_HARDWARE = 2

MOUSEEVENTF_MOVE = 0x0001
MOUSEEVENTF_LEFTDOWN = 0x0002
MOUSEEVENTF_LEFTUP = 0x0004
MOUSEEVENTF_RIGHTDOWN = 0x0008
MOUSEEVENTF_RIGHTUP = 0x0010
MOUSEEVENTF_MIDDLEDOWN = 0x0020
MOUSEEVENTF_MIDDLEUP = 0x0040
MOUSEEVENTF_WHEEL = 0x0800

_BUTTON_FLAGS = {
    "left": (MOUSEEVENTF_LEFTDOWN, MOUSEEVENTF_LEFTUP),
    "primary": (MOUSEEVENTF_LEFTDOWN, MOUSEEVENTF_LEFTUP),
    "right": (MOUSEEVENTF_RIGHTDOWN, MOUSEEVENTF_RIGHTUP),
    "secondary": (MOUSEEVENTF_RIGHTDOWN, MOUSEEVENTF_RIGHTUP),
    "middle": (MOUSEEVENTF_MIDDLEDOWN, MOUSEEVENTF_MIDDLEUP),
}


class MOUSEINPUT(ctypes.Structure):
    _fields_ = [
        ("dx", wintypes.LONG),
        ("dy", wintypes.LONG),
        ("mouseData", wintypes.DWORD),
        ("dwFlags", wintypes.DWORD),
        ("time", wintypes.DWORD),
        ("dwExtraInfo", ctypes.c_size_t),
    ]


class KEYBDINPUT(ctypes.Structure):
    _fields_ = [
        ("wVk", wintypes.WORD),
        ("wScan", wintypes.WORD),
        ("dwFlags", wintypes.DWORD),
        ("time", wintypes.DWORD),
        ("dwExtraInfo", ctypes.c_size_t),
    ]


class HARDWAREINPUT(ctypes.Structure):
    _fields_ = [
        ("uMsg", wintypes.DWORD),
        ("wParamL", wintypes.WORD),
        ("wParamH", wintypes.WORD),
    ]


class _INPUTUNION(ctypes.Union):
    _fields_ = [("mi", MOUSEINPUT), ("ki", KEYBDINPUT), ("hi", HARDWAREINPUT)]


class INPUT(ctypes.Structure):
    _fields_ = [("type", wintypes.DWORD), ("union", _INPUTUNION)]


def _mouse_event(flags: int, data: int = 0) -> INPUT:
    event = INPUT()
    event.type = INPUT_MOUSE
    event.union.mi.dwFlags = flags
    event.union.mi.mouseData = data
    return event


def _send_input(*events: INPUT) -> int:
    """Dispatch *events* atomically; returns how many the OS accepted."""
    count = len(events)
    arr = (INPUT * count)(*events)
    return int(ctypes.windll.user32.SendInput(count, arr, ctypes.sizeof(INPUT)))


class InputError(Exception):
    """Raised when the OS refuses injected input (blocked or off-screen)."""


def move_to(x: int, y: int) -> None:
    """Position the cursor instantly at the physical pixel (*x*, *y*)."""
    if not ctypes.windll.user32.SetCursorPos(int(x), int(y)):
        raise InputError(
            f"SetCursorPos({x}, {y}) failed — off-screen point or locked session"
        )


def cursor_pos() -> tuple[int, int]:
    """Current cursor position in physical pixels."""
    point = wintypes.POINT()
    ctypes.windll.user32.GetCursorPos(ctypes.byref(point))
    return int(point.x), int(point.y)


def click(
    x: int | None = None,
    y: int | None = None,
    button: str = "left",
    clicks: int = 1,
    interval: float = 0.05,
) -> dict:
    """Real-time click through the hardware input pipeline.

    Positioning is instant (``SetCursorPos``); the down+up pair is batched
    into ONE ``SendInput`` call per click, so the press itself is atomic —
    no tweening, no inter-call library pause.  A short acceptance count means
    the input was blocked (UIPI: a more-elevated window holds focus) and is
    raised honestly instead of pretending success.
    """
    flags = _BUTTON_FLAGS.get(button, _BUTTON_FLAGS["left"])
    if x is not None and y is not None:
        move_to(x, y)
        # One centisecond for the cursor position to settle before the press.
        time.sleep(0.01)
    performed = 0
    for index in range(max(1, int(clicks))):
        if index > 0:
            time.sleep(max(0.0, min(float(interval), 2.0)))
        sent = _send_input(_mouse_event(flags[0]), _mouse_event(flags[1]))
        if sent != 2:
            raise InputError(
                f"SendInput delivered {sent}/2 events — input blocked by a "
                "more-privileged foreground window (UIPI)"
            )
        performed += 1
    return {"clicks": performed, "button": button}


def scroll(amount: int) -> None:
    """Vertical wheel scroll; *amount* in detents (positive = up)."""
    delta = int(amount) * 120
    sent = _send_input(_mouse_event(MOUSEEVENTF_WHEEL, ctypes.c_ulong(delta & 0xFFFFFFFF).value))
    if sent != 1:
        raise InputError("SendInput refused the wheel event (UIPI block)")


# ---------------------------------------------------------------------------
# Window-targeted posted clicks (the parallel path)
# ---------------------------------------------------------------------------

WM_LBUTTONDOWN = 0x0201
WM_LBUTTONUP = 0x0202
WM_RBUTTONDOWN = 0x0204
WM_RBUTTONUP = 0x0205
WM_MBUTTONDOWN = 0x0207
WM_MBUTTONUP = 0x0208
WM_NCHITTEST = 0x0084
WM_MOUSEACTIVATE = 0x0021
MK_LBUTTON = 0x0001
MK_RBUTTON = 0x0002
MK_MBUTTON = 0x0010

_POST_BUTTONS = {
    "left": (WM_LBUTTONDOWN, WM_LBUTTONUP, MK_LBUTTON),
    "primary": (WM_LBUTTONDOWN, WM_LBUTTONUP, MK_LBUTTON),
    "right": (WM_RBUTTONDOWN, WM_RBUTTONUP, MK_RBUTTON),
    "secondary": (WM_RBUTTONDOWN, WM_RBUTTONUP, MK_RBUTTON),
    "middle": (WM_MBUTTONDOWN, WM_MBUTTONUP, MK_MBUTTON),
}


def _makelong(x: int, y: int) -> int:
    """lParam packing with correct signed-16-bit semantics per coordinate."""
    return ((int(y) & 0xFFFF) << 16) | (int(x) & 0xFFFF)


def post_click_at(x: int, y: int, button: str = "left") -> dict:
    """Post a click to the window at physical screen point (*x*, *y*).

    This is the parallelism primitive: the message is delivered straight to
    the target window's queue, so the physical cursor never moves and many
    windows can be clicked in the same instant.  The delivery follows the
    established virtual-input pattern: hit-test the point, translate into
    the target's client space with ScreenToClient, wake the window with
    WM_NCHITTEST + WM_MOUSEACTIVATE, then post the button pair.

    Honest contract: posted input is NOT raw input.  Applications that read
    only the hardware queue (games, Parsec, some custom controls) or that
    validate event provenance will ignore it — the caller must treat the
    result as ``possibly_ignored`` and verify the effect, exactly like the
    browser DOM-click ladder.
    """
    down, up, mk = _POST_BUTTONS.get(button, _POST_BUTTONS["left"])
    point = wintypes.POINT(int(x), int(y))
    hwnd = ctypes.windll.user32.WindowFromPoint(point)
    if not hwnd:
        raise InputError(f"no window at ({x}, {y})")
    client = wintypes.POINT(int(x), int(y))
    if not ctypes.windll.user32.ScreenToClient(hwnd, ctypes.byref(client)):
        raise InputError(f"ScreenToClient failed for hwnd {hwnd}")
    lparam = _makelong(client.x, client.y)
    user32 = ctypes.windll.user32
    # Wake/activation sequence first (best-effort: results are per-window).
    user32.SendMessageW(hwnd, WM_NCHITTEST, 0, _makelong(int(x), int(y)))
    user32.SendMessageW(hwnd, WM_MOUSEACTIVATE, 0, lparam)
    # Position context first: applications that track the pointer internally
    # ignore button messages that arrive without a preceding move.
    user32.PostMessageW(hwnd, 0x0200, 0, lparam)  # WM_MOUSEMOVE
    posted_down = bool(user32.PostMessageW(hwnd, down, mk, lparam))
    posted_up = bool(user32.PostMessageW(hwnd, up, 0, lparam))
    if not (posted_down and posted_up):
        raise InputError(f"PostMessage refused by hwnd {hwnd}")
    return {
        "hwnd": int(hwnd),
        "client_x": int(client.x),
        "client_y": int(client.y),
        "x": int(x),
        "y": int(y),
    }
