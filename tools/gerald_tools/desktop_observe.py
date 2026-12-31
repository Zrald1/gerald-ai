"""Realtime desktop observation (Windows UI Automation) + ref-based clicking.

The observer is the desktop analog of ``browser_observe``: a read-only pull
model over a live element cache with stable refs (``w1``..``wN``), a global
monotonic ``epoch`` and a digest-based ``changed`` flag.  It gives the agent
the *changes* on screen (structure/focus/geometry events, debounced) so a
screenshot is optional rather than required.

Architecture (verified against ``uiautomation`` 2.0.29 / ``comtypes`` 1.4.16):

* ``uiautomation`` is only used as the COM bootstrap for ``UIAutomationCore``
  (``comtypes.client.GetModule`` + ``CreateObject``); it exposes **no** cache
  request and **no** event-handler helpers, so the provider talks to the raw
  ``IUIAutomation`` interface through comtypes.
* UIA event callbacks and COM require an STA thread with a Win32 message pump:
  the library provides none, so :class:`DesktopObserver` owns a daemon thread
  that pumps ``PeekMessageW``/``DispatchMessageW`` and runs every UIA call from
  a work queue.  Nothing calls UIA from the MCP handler thread.
* Event callbacks are *strictly UIA-free*: they only stamp a dirty flag and a
  timestamp (re-entering UIA from a callback deadlocks).
* A ``CacheRequest`` is mandatory: properties/patterns for the whole walk come
  back in one cross-process hit per node (measured ~40 ms for a warm 14-node
  window walk on this machine).

Everything degrades honestly: no Windows → ``dependency_missing``; elevated
target → ``access_denied``; locked/secure desktop → ``desktop_unavailable``;
gone element → ``stale_ref``.
"""

from __future__ import annotations

import atexit
import ctypes
import hashlib
import os
import queue
import sys
import threading
import time
from collections import OrderedDict
from dataclasses import dataclass, field
from typing import Any, Callable, Iterable, Mapping, Sequence

IS_WINDOWS = sys.platform == "win32"

# ---------------------------------------------------------------------------
# Tuning constants (internal; the tool schema only exposes max_elements).
# ---------------------------------------------------------------------------

MAX_DEPTH = 8
MAX_ELEMENTS = 500
DEFAULT_MAX_ELEMENTS = 120
MAX_VISITED = 4000
MAX_REFS = 4096
REF_TTL_MISSES = 2
DEBOUNCE_S = 0.25
MIN_GAP_S = 0.50
MAX_DELAY_S = 2.0
STALE_TTL_S = 30.0
#: OCR pseudo-element refs (``o1``..) die on the next observe or after this
#: TTL, whichever comes first.
OCR_REF_TTL_S = 30.0
OCR_MAX_LINES = 80
OCR_MODES: tuple[str, ...] = ("off", "auto", "force")


def is_ocr_ref(ref: Any) -> bool:
    """True for an OCR pseudo-element ref (``o1``, ``o2`` …)."""
    text = str(ref or "")
    return len(text) > 1 and text[0] == "o" and text[1:].isdigit()


def _capture_region(rect: Any) -> Any:
    """Grab the screen region of a window as a Pillow image (``None`` on failure).

    OCR works on real pixels, so this is the only place the observer touches
    the screen.  It returns ``None`` when Pillow/mss is unavailable rather
    than raising into the observation path.
    """
    try:
        from PIL import ImageGrab  # type: ignore
    except Exception:
        return None
    try:
        if isinstance(rect, (list, tuple)) and len(rect) == 4 and int(rect[2]) > 0 and int(rect[3]) > 0:
            left, top, width, height = (int(v) for v in rect)
            return ImageGrab.grab(bbox=(left, top, left + width, top + height))
        return ImageGrab.grab()
    except Exception:
        return None
MAX_WAIT_MS = 3000
NAME_MAX = 120
MAX_WINDOWS = 40
SCOPES: tuple[str, ...] = ("focused", "window", "desktop")

#: Control types (UIA ids) worth reporting as interactive elements.
INTERACTIVE_CONTROL_TYPES: frozenset[int] = frozenset(
    {
        50000,  # Button
        50002,  # CheckBox
        50003,  # ComboBox
        50004,  # Edit
        50005,  # Hyperlink
        50007,  # ListItem
        50008,  # List
        50009,  # Menu
        50010,  # MenuBar
        50011,  # MenuItem
        50013,  # RadioButton
        50015,  # Slider
        50016,  # Spinner
        50017,  # SplitButton
        50019,  # Tab
        50020,  # TabItem
        50024,  # TreeItem
        50025,  # Custom
        50026,  # Pane
        50027,  # Thumb
        50028,  # DataGrid
        50029,  # DataItem
        50030,  # Document
        50032,  # Window
    }
)

CONTROL_TYPE_ROLES: dict[int, str] = {
    50000: "button",
    50001: "calendar",
    50002: "checkbox",
    50003: "combobox",
    50004: "edit",
    50005: "link",
    50006: "image",
    50007: "listitem",
    50008: "list",
    50009: "menu",
    50010: "menubar",
    50011: "menuitem",
    50012: "progressbar",
    50013: "radio",
    50014: "scrollbar",
    50015: "slider",
    50016: "spinner",
    50017: "splitbutton",
    50018: "statusbar",
    50019: "tab",
    50020: "tabitem",
    50021: "table",
    50022: "text",
    50023: "toolbar",
    50024: "treeitem",
    50025: "custom",
    50026: "pane",
    50027: "thumb",
    50028: "datagrid",
    50029: "dataitem",
    50030: "document",
    50031: "group",
    50033: "headeritem",
    50034: "header",
    50035: "table",
    50036: "titlebar",
    50037: "tooltip",
    50038: "tree",
    50039: "window",
    50040: "appbar",
}


class DependencyMissing(Exception):
    """``uiautomation``/``comtypes`` (or Windows) is unavailable."""


class DesktopError(Exception):
    """Honest, agent-readable desktop observation failure."""

    def __init__(self, reason: str, message: str = "", *, hint: str | None = None, **extra: Any) -> None:
        super().__init__(message or reason)
        self.reason = reason
        self.message = message or reason
        self.hint = hint
        self.extra = extra


# ---------------------------------------------------------------------------
# Provider-facing dataclasses
# ---------------------------------------------------------------------------


@dataclass
class RawElement:
    """One observed UI element (provider output, before ref allocation)."""

    role: str
    name: str
    rect: tuple[int, int, int, int]  # left, top, width, height (screen px)
    hwnd: int
    control_type: int
    enabled: bool = True
    focusable: bool = False
    parent: int | None = None
    actions: tuple[str, ...] = ()
    runtime_id: tuple[int, ...] = ()
    element: Any = None


@dataclass
class WindowInfo:
    hwnd: int
    title: str = ""
    klass: str = ""
    rect: tuple[int, int, int, int] = (0, 0, 0, 0)
    z: int = 0
    focused: bool = False

    def as_dict(self) -> dict[str, Any]:
        return {
            "hwnd": self.hwnd,
            "title": self.title[:NAME_MAX],
            "class": self.klass,
            "rect": list(self.rect),
            "z": self.z,
            "focused": self.focused,
        }


@dataclass
class WindowScan:
    elements: list[RawElement] = field(default_factory=list)
    truncated: bool = False
    visited: int = 0
    note: str | None = None


@dataclass
class ScopeState:
    epoch: int = 0
    ts: float = 0.0
    mono_ts: float = 0.0
    digest: str = ""
    elements: list[dict[str, Any]] = field(default_factory=list)
    windows: list[dict[str, Any]] = field(default_factory=list)
    window: dict[str, Any] | None = None
    truncated: bool = False
    element_count: int = 0
    elements_omitted: int = 0
    note: str | None = None
    foreground_hwnd: int = 0
    dirty: bool = False
    dirty_since: float = 0.0
    last_event_ts: float = 0.0
    masked: bool = False


@dataclass
class RefEntry:
    ref: str
    key: tuple
    hwnd: int
    runtime_id: tuple[int, ...]
    element: Any
    rect: tuple[int, int, int, int]
    role: str
    name: str
    enabled: bool
    actions: tuple[str, ...]
    last_seen_epoch: int = 0
    misses: int = 0


@dataclass
class ClickPlan:
    action: str  # "invoked" | "mouse"
    ref: str
    hwnd: int
    rect: tuple[int, int, int, int]
    x: int = 0
    y: int = 0
    via: str = "invoke"


# ---------------------------------------------------------------------------
# Real provider (Windows only)
# ---------------------------------------------------------------------------


class UiaProvider:
    """The only place that talks to UIA. Every method runs on the STA thread."""

    def __init__(self) -> None:
        if not IS_WINDOWS:
            raise DependencyMissing("desktop observation requires Windows")
        self._mod: Any = None
        self._iu: Any = None
        self._cr: Any = None
        self._win32gui: Any = None
        self._sinks: list[Any] = []
        self._root: Any = None
        self._subscribed_hwnd: int = 0

    # -- lifecycle --------------------------------------------------------
    def init_thread(self) -> None:
        try:
            import uiautomation  # noqa: F401  (COM bootstrap / dependency marker)
            import comtypes
            import comtypes.client
        except Exception as exc:  # pragma: no cover - non-Windows / not installed
            raise DependencyMissing(f"uiautomation is not installed: {exc}") from exc
        try:
            comtypes.CoInitialize()
        except Exception:
            pass
        try:
            self._mod = comtypes.client.GetModule("UIAutomationCore.dll")
            self._iu = comtypes.client.CreateObject(
                "{ff48dba4-60ef-4201-aa87-54103eef594e}",
                interface=self._mod.IUIAutomation,
            )
        except Exception as exc:  # pragma: no cover
            raise DependencyMissing(f"UIAutomationCore could not be created: {exc}") from exc
        self._cr = self._build_cache()
        try:
            self._root = self._iu.GetRootElement()
        except Exception:  # pragma: no cover
            self._root = None
        try:
            import win32gui  # type: ignore

            self._win32gui = win32gui
        except Exception:  # pragma: no cover
            self._win32gui = None

    def shutdown_thread(self) -> None:  # pragma: no cover - live only
        self.unsubscribe()
        self._sinks = []
        try:
            import comtypes

            comtypes.CoUninitialize()
        except Exception:
            pass

    def _build_cache(self) -> Any:  # pragma: no cover - live only
        mod = self._mod
        cr = self._iu.CreateCacheRequest()
        for prop in (
            "UIA_NamePropertyId",
            "UIA_ControlTypePropertyId",
            "UIA_BoundingRectanglePropertyId",
            "UIA_IsEnabledPropertyId",
            "UIA_IsOffscreenPropertyId",
            "UIA_IsKeyboardFocusablePropertyId",
            "UIA_NativeWindowHandlePropertyId",
            "UIA_IsPasswordPropertyId",
        ):
            cr.AddProperty(getattr(mod, prop))
        for pat in (
            "UIA_InvokePatternId",
            "UIA_ValuePatternId",
            "UIA_TogglePatternId",
            "UIA_ExpandCollapsePatternId",
            "UIA_SelectionItemPatternId",
            "UIA_ScrollItemPatternId",
        ):
            cr.AddPattern(getattr(mod, pat))
        cr.TreeScope = mod.TreeScope_Element
        return cr

    # -- events (subscriptions only; callbacks live in the observer) -------
    def subscribe(self, on_structure: Callable[[int], None], on_focus: Callable[[], None]) -> None:  # pragma: no cover
        from comtypes import COMObject

        mod = self._mod
        if self._root is None:
            self._root = self._iu.GetRootElement()
        provider = self

        class _Structure(COMObject):
            _com_interfaces_ = [mod.IUIAutomationStructureChangedEventHandler]

            def HandleStructureChangedEvent(self, sender, change_type, runtime_id):
                # Strictly UIA-free: hand the raw runtime id to the observer.
                try:
                    on_structure(0)
                except Exception:
                    pass
                return 0

        class _Focus(COMObject):
            _com_interfaces_ = [mod.IUIAutomationFocusChangedEventHandler]

            def HandleFocusChangedEvent(self, sender):
                try:
                    on_focus()
                except Exception:
                    pass
                return 0

        structure = _Structure()
        focus = _Focus()
        self._sinks = [structure, focus]
        # Root-Children: popups/dialogs/tooltips are top-level HWNDs.
        self._iu.AddStructureChangedEventHandler(self._root, mod.TreeScope_Children, None, structure)
        self._iu.AddFocusChangedEventHandler(None, focus)

    def retarget(self, hwnd: int) -> None:  # pragma: no cover - live only
        if not hwnd or hwnd == self._subscribed_hwnd or not self._sinks:
            return
        mod = self._mod
        try:
            element = self._iu.ElementFromHandle(hwnd)
        except Exception:
            return
        if not element:
            return
        try:
            self._iu.AddStructureChangedEventHandler(
                element, mod.TreeScope_Subtree, None, self._sinks[0]
            )
            self._subscribed_hwnd = hwnd
        except Exception:
            pass

    def unsubscribe(self) -> None:  # pragma: no cover - live only
        for sink in self._sinks:
            for remove in ("RemoveStructureChangedEventHandler", "RemoveFocusChangedEventHandler"):
                fn = getattr(self._iu, remove, None) if self._iu else None
                if fn is None:
                    continue
                try:
                    fn(sink)
                except Exception:
                    pass
        try:
            self._iu.RemoveAllEventHandlers()
        except Exception:
            pass
        self._sinks = []
        self._subscribed_hwnd = 0

    # -- queries ----------------------------------------------------------
    def foreground_hwnd(self) -> int:  # pragma: no cover - live only
        try:
            return int(ctypes.windll.user32.GetForegroundWindow() or 0)
        except Exception:
            return 0

    def window_info(self, hwnd: int) -> WindowInfo | None:  # pragma: no cover - live only
        if not hwnd:
            return None
        try:
            if not ctypes.windll.user32.IsWindow(hwnd):
                return None
        except Exception:
            return None
        title = ""
        klass = ""
        rect = (0, 0, 0, 0)
        if self._win32gui is not None:
            try:
                title = self._win32gui.GetWindowText(hwnd) or ""
                klass = self._win32gui.GetClassName(hwnd) or ""
                left, top, right, bottom = self._win32gui.GetWindowRect(hwnd)
                rect = (left, top, max(0, right - left), max(0, bottom - top))
            except Exception:
                pass
        return WindowInfo(
            hwnd=int(hwnd),
            title=title,
            klass=klass,
            rect=rect,
            focused=(hwnd == self.foreground_hwnd()),
        )

    def list_windows(self) -> list[WindowInfo]:  # pragma: no cover - live only
        gui = self._win32gui
        if gui is None:
            return []
        out: list[WindowInfo] = []
        fg = self.foreground_hwnd()

        def _cloaked(hwnd: int) -> bool:
            try:
                cloaked = ctypes.c_int(0)
                ctypes.windll.dwmapi.DwmGetWindowAttribute(
                    hwnd, 14, ctypes.byref(cloaked), ctypes.sizeof(cloaked)
                )
                return bool(cloaked.value)
            except Exception:
                return False

        def _cb(hwnd: int, _extra: Any) -> bool:
            try:
                if not gui.IsWindowVisible(hwnd) or _cloaked(hwnd):
                    return True
                title = gui.GetWindowText(hwnd) or ""
                if not title:
                    return True
                left, top, right, bottom = gui.GetWindowRect(hwnd)
                out.append(
                    WindowInfo(
                        hwnd=int(hwnd),
                        title=title,
                        klass=gui.GetClassName(hwnd) or "",
                        rect=(left, top, max(0, right - left), max(0, bottom - top)),
                        z=len(out),
                        focused=(int(hwnd) == fg),
                    )
                )
            except Exception:
                return True
            return len(out) < MAX_WINDOWS

        try:
            gui.EnumWindows(_cb, None)
        except Exception:
            return out
        return out

    def scan_window(
        self,
        hwnd: int,
        *,
        max_depth: int = MAX_DEPTH,
        cap: int = DEFAULT_MAX_ELEMENTS,
        max_visited: int = MAX_VISITED,
    ) -> WindowScan:  # pragma: no cover - live only
        mod = self._mod
        cr = self._cr
        try:
            root = self._iu.ElementFromHandleBuildCache(hwnd, cr)
        except Exception as exc:
            reason = com_reason(exc)
            if reason:
                raise DesktopError(reason, str(exc)) from exc
            raise DesktopError("window_not_found", f"no UIA element for hwnd {hwnd}") from exc
        if not root:
            raise DesktopError("window_not_found", f"no UIA element for hwnd {hwnd}")
        walker = self._iu.ControlViewWalker
        elements: list[RawElement] = []
        truncated = False
        visited = 0
        # BFS so shallow (more important) nodes win the budget.
        frontier: list[tuple[Any, int, int | None]] = [(root, 0, None)]
        while frontier:
            element, depth, parent = frontier.pop(0)
            visited += 1
            if visited > max_visited:
                truncated = True
                break
            if depth > max_depth:
                truncated = True
                continue
            index: int | None = None
            try:
                ctrl_type = int(element.CachedControlType or 0)
                rect_obj = element.CachedBoundingRectangle
                rect = (
                    int(rect_obj.left),
                    int(rect_obj.top),
                    max(0, int(rect_obj.right) - int(rect_obj.left)),
                    max(0, int(rect_obj.bottom) - int(rect_obj.top)),
                )
                enabled = bool(element.CachedIsEnabled)
                offscreen = bool(element.CachedIsOffscreen)
                focusable = bool(element.CachedIsKeyboardFocusable)
                name = str(element.CachedName or "")
                actions = self._actions_of(element)
            except Exception:
                continue
            if not offscreen and (
                focusable or (enabled and (ctrl_type in INTERACTIVE_CONTROL_TYPES or actions))
            ):
                if len(elements) >= cap:
                    truncated = True
                else:
                    index = len(elements)
                    elements.append(
                        RawElement(
                            role=CONTROL_TYPE_ROLES.get(ctrl_type, "custom"),
                            name=name[:NAME_MAX],
                            rect=rect,
                            hwnd=hwnd,
                            control_type=ctrl_type,
                            enabled=enabled,
                            focusable=focusable,
                            parent=parent,
                            actions=actions,
                            runtime_id=self._runtime_id(element),
                            element=element,
                        )
                    )
            if depth >= max_depth or offscreen:
                continue
            children: list[Any] = []
            try:
                child = walker.GetFirstChildElementBuildCache(element, cr)
                while child:
                    children.append(child)
                    if len(children) >= 400:
                        truncated = True
                        break
                    child = walker.GetNextSiblingElementBuildCache(child, cr)
            except Exception:
                children = []
            for child in reversed(children):
                frontier.insert(0, (child, depth + 1, index))
            if len(elements) >= cap and not frontier:
                break
        note = None
        if not elements:
            note = "no accessible controls in this window; the app may not expose UIA — use screen_screenshot"
        return WindowScan(elements=elements, truncated=truncated, visited=visited, note=note)

    def _actions_of(self, element: Any) -> tuple[str, ...]:  # pragma: no cover - live only
        mod = self._mod
        out: list[str] = []
        for attr, label in (
            ("UIA_InvokePatternId", "invoke"),
            ("UIA_ValuePatternId", "value"),
            ("UIA_TogglePatternId", "toggle"),
            ("UIA_ExpandCollapsePatternId", "expand"),
            ("UIA_SelectionItemPatternId", "select"),
            ("UIA_ScrollItemPatternId", "scroll"),
        ):
            try:
                pattern = element.GetCachedPattern(getattr(mod, attr))
            except Exception:
                pattern = None
            if pattern:
                out.append(label)
        return tuple(out)

    def _runtime_id(self, element: Any) -> tuple[int, ...]:  # pragma: no cover - live only
        try:
            return tuple(int(v) for v in (element.GetRuntimeId() or ()))
        except Exception:
            return ()

    def live_rect(self, element: Any) -> tuple[int, int, int, int] | None:  # pragma: no cover
        try:
            rect = element.GetCurrentBoundingRectangle()
            return (
                int(rect.left),
                int(rect.top),
                max(0, int(rect.right) - int(rect.left)),
                max(0, int(rect.bottom) - int(rect.top)),
            )
        except Exception as exc:
            if com_reason(exc) == "access_denied":
                raise DesktopError("access_denied", str(exc)) from exc
            return None

    def is_alive(self, element: Any) -> bool:  # pragma: no cover - live only
        try:
            element.GetCurrentControlType()
            return True
        except Exception:
            return False

    def invoke(self, element: Any) -> None:  # pragma: no cover - live only
        mod = self._mod
        try:
            raw = element.GetCurrentPattern(mod.UIA_InvokePatternId)
            if not raw:
                raise DesktopError("no_invoke", "element exposes no Invoke pattern")
            pattern = raw.QueryInterface(mod.IUIAutomationInvokePattern)
            pattern.Invoke()
        except DesktopError:
            raise
        except Exception as exc:
            reason = com_reason(exc)
            if reason:
                raise DesktopError(reason, str(exc)) from exc
            raise DesktopError("invoke_failed", str(exc)) from exc


def com_reason(exc: BaseException) -> str | None:
    """Map a COM error to a Gerald reason (``access_denied`` / ``stale_ref``)."""
    hresult = getattr(exc, "hresult", None)
    if hresult is None:
        window = getattr(exc, "args", ())
        if window and isinstance(window[0], int):
            hresult = window[0]
    if hresult is None:
        return None
    code = int(hresult) & 0xFFFFFFFF
    if code == 0x80070005:
        return "access_denied"
    if code in (0x80040201, 0x80040200):
        return "stale_ref"
    return None


# ---------------------------------------------------------------------------
# Observer
# ---------------------------------------------------------------------------


class DesktopObserver:
    """Event-driven element cache with stable refs.

    ``inline=True`` runs every job on the calling thread (tests — no STA
    thread, no pump, no UIA).  Production uses the STA daemon thread with the
    ``PeekMessageW``/``DispatchMessageW`` pump.
    """

    def __init__(self, provider: Any | None = None, *, inline: bool = False) -> None:
        self._provider = provider
        self._inline = bool(inline)
        self._lock = threading.RLock()
        self._cond = threading.Condition(self._lock)
        self._scopes: dict[str, ScopeState] = {}
        self._refs: OrderedDict[str, RefEntry] = OrderedDict()
        self._keys: dict[tuple, str] = {}
        self._ocr_refs: dict[str, dict[str, Any]] = {}
        self._seq = 0
        self._next_ref = 0
        self._epoch_digest: "OrderedDict[int, str]" = OrderedDict()
        self._jobs: "queue.Queue[tuple]" = queue.Queue()
        self._thread: threading.Thread | None = None
        self._ready = threading.Event()
        self._stop = threading.Event()
        self._tid = 0
        self._init_error: BaseException | None = None
        self._busy_since: float | None = None
        self._init_ms: float | None = None
        self._subscribed_hwnd = 0
        self._retarget_hwnd = 0
        self._subscribed_provider = False

    # -- lifecycle --------------------------------------------------------
    def ensure_started(self) -> None:
        if self._inline:
            if self._provider is None:
                raise DependencyMissing("no provider configured")
            return
        if self._thread is not None and self._thread.is_alive():
            return
        if not IS_WINDOWS:
            raise DependencyMissing("desktop observation requires Windows")
        self._ready.clear()
        self._stop.clear()
        self._init_error = None
        self._thread = threading.Thread(
            target=self._run, name="gerald-desktop-observer", daemon=True
        )
        self._thread.start()
        if not self._ready.wait(8.0):
            raise DesktopError("observe_timeout", "desktop observer thread did not initialize")
        if self._init_error is not None:
            raise self._init_error

    def is_alive(self) -> bool:
        if self._inline:
            return True
        return bool(self._thread is not None and self._thread.is_alive())

    def stop(self, join_timeout: float = 2.0) -> None:
        self._stop.set()
        self._post_wake()
        thread = self._thread
        if thread is not None and thread.is_alive():
            thread.join(join_timeout)

    def _post_wake(self) -> None:
        if self._tid:
            try:
                ctypes.windll.user32.PostThreadMessageW(self._tid, 0x8000 + 0x41, 0, 0)
            except Exception:
                pass

    def _run(self) -> None:  # pragma: no cover - thread body (live only)
        started = time.perf_counter()
        try:
            if self._provider is None:
                self._provider = UiaProvider()
            self._provider.init_thread()
            self._tid = int(ctypes.windll.kernel32.GetCurrentThreadId())
            from ctypes import wintypes

            ctypes.windll.user32.PeekMessageW(ctypes.byref(wintypes.MSG()), None, 0, 0, 0)
            self._subscribe()
            self._init_ms = (time.perf_counter() - started) * 1000.0
            self._ready.set()
            self._pump()
        except BaseException as exc:  # noqa: BLE001
            self._init_error = exc
            self._ready.set()
        finally:
            try:
                if self._provider is not None:
                    self._provider.unsubscribe()
            except Exception:
                pass
            try:
                if self._provider is not None:
                    self._provider.shutdown_thread()
            except Exception:
                pass

    def _pump(self) -> None:  # pragma: no cover - live only
        from ctypes import wintypes

        msg = wintypes.MSG()
        user32 = ctypes.windll.user32
        while not self._stop.is_set():
            self._drain_jobs()
            user32.MsgWaitForMultipleObjects(0, None, False, 50, 0x04FF)
            while user32.PeekMessageW(ctypes.byref(msg), None, 0, 0, 1):
                if msg.message == 0x0012:  # WM_QUIT
                    self._stop.set()
                    break
                if msg.message == 0x8000 + 0x41:
                    continue
                user32.TranslateMessage(ctypes.byref(msg))
                user32.DispatchMessageW(ctypes.byref(msg))
            self.tick()

    def _subscribe(self) -> None:  # pragma: no cover - live only
        if self._subscribed_provider or self._provider is None:
            return
        subscribe = getattr(self._provider, "subscribe", None)
        if subscribe is None:
            return
        subscribe(self._on_structure_event, self._on_focus_event)
        self._subscribed_provider = True

    def _drain_jobs(self) -> None:  # pragma: no cover - live only
        while True:
            try:
                fn, args, kwargs, box, done = self._jobs.get_nowait()
            except queue.Empty:
                return
            self._busy_since = time.monotonic()
            try:
                box.append((True, fn(*args, **kwargs)))
            except BaseException as exc:  # noqa: BLE001
                box.append((False, exc))
            finally:
                self._busy_since = None
                done.set()

    def _call(self, fn: Callable[..., Any], *args: Any, timeout: float = 3.0, **kwargs: Any) -> Any:
        if self._inline:
            return fn(*args, **kwargs)
        self.ensure_started()
        if not self.is_alive():
            raise DesktopError("observe_unavailable", "desktop observer thread is not running")
        box: list[Any] = []
        done = threading.Event()
        self._jobs.put((fn, args, kwargs, box, done))
        self._post_wake()
        if not done.wait(timeout):
            raise DesktopError(
                "observe_timeout",
                "target application did not answer; the observer thread is busy",
            )
        ok, payload = box[0]
        if ok:
            return payload
        raise payload

    # -- event callbacks (UIA-free: flags + timestamps only) ---------------
    def _mark_dirty(self, hwnd: int | None = None) -> None:
        now = time.monotonic()
        with self._lock:
            keys = {"focused", "desktop"}
            if hwnd:
                keys.add(f"hwnd:{int(hwnd)}")
                self._retarget_hwnd = int(hwnd)
            for key in keys:
                state = self._scopes.get(key)
                if state is None:
                    state = ScopeState()
                    self._scopes[key] = state
                if not state.dirty:
                    state.dirty = True
                    state.dirty_since = now
                state.last_event_ts = now
            self._cond.notify_all()

    def _on_structure_event(self, hwnd: int = 0) -> None:
        self._mark_dirty(hwnd or None)

    def _on_focus_event(self) -> None:
        self._mark_dirty(None)

    def tick(self) -> None:
        """Debounced rescan of dirty scopes (STA-thread tick; also unit-testable)."""
        if self._provider is None:
            return
        if self._retarget_hwnd and not self._inline:  # pragma: no cover - live only
            hwnd = self._retarget_hwnd
            self._retarget_hwnd = 0
            retarget = getattr(self._provider, "retarget", None)
            if retarget is not None and hwnd != self._subscribed_hwnd:
                try:
                    retarget(hwnd)
                    self._subscribed_hwnd = hwnd
                except Exception:
                    pass
        now = time.monotonic()
        with self._lock:
            pending = [
                (key, state)
                for key, state in self._scopes.items()
                if state.dirty and key.startswith("hwnd:") and not state.masked
            ]
        for key, state in pending:
            quiet = (now - state.last_event_ts) >= DEBOUNCE_S
            capped = (now - state.dirty_since) >= MAX_DELAY_S
            cooled = (now - state.mono_ts) >= MIN_GAP_S
            if (quiet or capped) and cooled:
                hwnd = int(key.split(":", 1)[1])
                try:
                    self._scan_window(hwnd, DEFAULT_MAX_ELEMENTS)
                except DesktopError:
                    pass

    # -- scanning ---------------------------------------------------------
    def _provider_call(self, name: str, *args: Any, **kwargs: Any) -> Any:
        provider = self._provider
        if provider is None:
            raise DependencyMissing("no provider configured")
        fn = getattr(provider, name, None)
        if fn is None:
            raise DependencyMissing(f"provider has no {name}()")
        return fn(*args, **kwargs)

    def _scan_window(self, hwnd: int, max_elements: int) -> ScopeState:
        try:
            scan = self._provider_call(
                "scan_window",
                hwnd,
                max_depth=MAX_DEPTH,
                cap=max_elements,
                max_visited=MAX_VISITED,
            )
        except DesktopError:
            raise
        except Exception as exc:
            reason = com_reason(exc) or "observe_unavailable"
            raise DesktopError(reason, str(exc)) from exc
        window = self._provider_call("window_info", hwnd)
        rendered, truncated, refs = self._render(scan.elements, hwnd)
        digest = _digest(rendered)
        with self._lock:
            self._seq += 1
            epoch = self._seq
            self._epoch_digest[epoch] = digest
            _trim(self._epoch_digest, 64)
            state = self._scopes.get(f"hwnd:{hwnd}")
            if state is None:
                state = ScopeState()
                self._scopes[f"hwnd:{hwnd}"] = state
            state.epoch = epoch
            state.ts = time.time()
            state.mono_ts = time.monotonic()
            state.digest = digest
            state.elements = rendered
            state.element_count = len(rendered)
            state.truncated = bool(scan.truncated or truncated)
            state.window = window.as_dict() if window is not None else {"hwnd": hwnd}
            state.note = scan.note
            state.dirty = False
            state.foreground_hwnd = 0
            self._reconcile_refs(refs, epoch, hwnd)
            # Keep the "focused" alias in step with the scanned window.
            self._scopes["focused"] = state
            self._cond.notify_all()
        return state

    def _render(
        self, elements: Sequence[RawElement], hwnd: int
    ) -> tuple[list[dict[str, Any]], bool, list[tuple[tuple, RawElement, str, dict[str, Any]]]]:
        """Assign/reuse refs and build the JSON element records."""
        records: list[dict[str, Any]] = []
        pending: list[tuple[tuple, RawElement, str, dict[str, Any]]] = []
        truncated = False
        with self._lock:
            sig_counts: dict[tuple, int] = {}
            for index, element in enumerate(elements):
                if len(records) >= MAX_ELEMENTS:
                    truncated = True
                    break
                key = self._element_key(hwnd, element, sig_counts)
                ref = self._keys.get(key)
                if ref is None:
                    self._next_ref += 1
                    ref = f"w{self._next_ref}"
                    self._keys[key] = ref
                record: dict[str, Any] = {
                    "ref": ref,
                    "role": element.role,
                    "name": element.name[:NAME_MAX],
                    "rect": list(element.rect),
                    "enabled": bool(element.enabled),
                    "actions": list(element.actions),
                    "focused": False,
                }
                if element.parent is not None and element.parent < len(records):
                    record["parent"] = records[element.parent]["ref"]
                records.append(record)
                pending.append((key, element, ref, record))
        return records, truncated, pending

    def _element_key(
        self, hwnd: int, element: RawElement, sig_counts: dict[tuple, int]
    ) -> tuple:
        if element.runtime_id:
            return ("rid", int(hwnd), element.runtime_id)
        base = ("sig", int(hwnd), element.control_type, element.name, element.rect)
        nth = sig_counts.get(base, 0)
        sig_counts[base] = nth + 1
        return base + (nth,)

    def _reconcile_refs(
        self,
        pending: Sequence[tuple[tuple, RawElement, str, dict[str, Any]]],
        epoch: int,
        hwnd: int,
    ) -> None:
        seen: set[str] = set()
        for key, element, ref, _record in pending:
            seen.add(ref)
            self._refs[ref] = RefEntry(
                ref=ref,
                key=key,
                hwnd=int(hwnd),
                runtime_id=element.runtime_id,
                element=element.element,
                rect=element.rect,
                role=element.role,
                name=element.name,
                enabled=bool(element.enabled),
                actions=element.actions,
                last_seen_epoch=epoch,
                misses=0,
            )
            self._refs.move_to_end(ref)
        for ref in list(self._refs.keys()):
            entry = self._refs[ref]
            if ref in seen or entry.hwnd != int(hwnd):
                continue
            entry.misses += 1
            if entry.misses >= REF_TTL_MISSES:
                self._drop_ref_locked(ref)
        while len(self._refs) > MAX_REFS:
            oldest = next(iter(self._refs))
            self._drop_ref_locked(oldest)

    def _drop_ref_locked(self, ref: str) -> None:
        entry = self._refs.pop(ref, None)
        if entry is not None:
            self._keys.pop(entry.key, None)

    # -- OCR pseudo-elements ---------------------------------------------
    #
    # OCR refs (``o1``..) live in their own table: they are not UIA elements,
    # so they never enter ``_refs``/``_keys`` and can never be invoked.  They
    # expire on the next observe or after ``OCR_REF_TTL_S``, whichever comes
    # first, so a stale ``o*`` ref answers ``stale_ref`` (sub plan §4.4).
    def _ocr_drop(self) -> None:
        self._ocr_refs.clear()

    def _ocr_remember(
        self, records: Sequence[Mapping[str, Any]], hwnd: int
    ) -> None:
        now = time.monotonic()
        self._ocr_refs.clear()
        for record in records:
            self._ocr_refs[str(record["ref"])] = {
                "hwnd": int(hwnd),
                "rect": list(record.get("rect") or [0, 0, 0, 0]),
                "name": record.get("name") or "",
                "ts": now,
            }

    def ocr_rect(self, ref: str, hwnd: int | None = None) -> tuple[int, int, int, int] | None:
        """Live rectangle of an ``o*`` pseudo-element (``None`` when stale)."""
        with self._lock:
            entry = self._ocr_refs.get(str(ref))
        if entry is None:
            return None
        if hwnd is not None and entry["hwnd"] != int(hwnd):
            return None
        if (time.monotonic() - float(entry["ts"])) > OCR_REF_TTL_S:
            with self._lock:
                self._ocr_refs.pop(str(ref), None)
            return None
        rect = entry["rect"]
        return (int(rect[0]), int(rect[1]), int(rect[2]), int(rect[3]))

    def _ocr_hwnd(self, ref: str) -> int:
        with self._lock:
            entry = self._ocr_refs.get(str(ref))
        return int(entry["hwnd"]) if entry else 0

    def drop_ref(self, ref: str) -> None:
        with self._lock:
            self._drop_ref_locked(ref)

    # -- observation ------------------------------------------------------
    def observe(
        self,
        *,
        scope: str = "focused",
        hwnd: int | None = None,
        since_epoch: int | None = None,
        wait_ms: int = 0,
        max_elements: int = DEFAULT_MAX_ELEMENTS,
        refresh: bool = False,
        ocr: str = "off",
    ) -> dict[str, Any]:
        self.ensure_started()
        budget = max(1, min(int(max_elements), MAX_ELEMENTS))
        mode = str(ocr or "off").strip().lower()
        if mode not in OCR_MODES:
            raise DesktopError("invalid_args", "ocr must be one of: off, auto, force")
        result = self._call(
            self._observe_job, scope, hwnd, since_epoch, bool(refresh), budget, DEFAULT_MAX_ELEMENTS
        )
        wait_ms = max(0, min(int(wait_ms), MAX_WAIT_MS))
        if wait_ms and not result.get("changed", True):
            deadline = time.monotonic() + wait_ms / 1000.0
            with self._cond:
                while time.monotonic() < deadline:
                    state = self._scopes.get(result.get("_key", ""))
                    if state is not None and state.epoch != result.get("epoch"):
                        break
                    remaining = deadline - time.monotonic()
                    if remaining <= 0:
                        break
                    self._cond.wait(min(remaining, 0.25))
            again = self._call(
                self._observe_job, scope, hwnd, since_epoch, False, budget, DEFAULT_MAX_ELEMENTS
            )
            if again.get("epoch") == result.get("epoch"):
                again["wait_timed_out"] = True
                again["changed"] = False
            result = again
        result.pop("_key", None)
        if mode != "off":
            self._apply_ocr(result, mode)
        else:
            # An ``off`` observe still invalidates previous OCR refs: they
            # belong to the previous observation.
            with self._lock:
                self._ocr_drop()
        if self._init_ms is not None:
            result["init_ms"] = round(self._init_ms, 1)
        return result

    # -- OCR augmentation (sub plan §4.3-4.4) ------------------------------
    def _apply_ocr(self, payload: dict[str, Any], mode: str) -> None:
        """Optionally add ``o*`` pseudo-elements to an observe payload.

        ``auto`` only runs OCR when UIA yielded zero actionable elements
        (``uia_empty: true``); ``force`` merges the pseudo-elements after the
        UIA list.  A missing OCR backend is reported honestly in
        ``ocr_error`` and never fails the observation.
        """
        from . import ocr as _ocr

        with self._lock:
            self._ocr_drop()
        elements = payload.get("elements") or []
        payload["ocr_mode"] = mode
        if mode == "auto" and elements:
            payload["ocr_used"] = False
            payload["uia_empty"] = False
            return
        if mode == "auto":
            payload["uia_empty"] = True
        window = payload.get("window") or {}
        rect = window.get("rect") if isinstance(window, Mapping) else None
        try:
            image = _capture_region(rect)
        except Exception as exc:
            payload["ocr_used"] = False
            payload["ocr_error"] = {
                "code": "ocr_capture_failed",
                "message": f"{type(exc).__name__}: {exc}",
            }
            return
        if image is None:
            payload["ocr_used"] = False
            payload["ocr_error"] = {
                "code": "ocr_capture_failed",
                "message": "no screen region was available for OCR",
            }
            return
        result = _ocr.ocr_elements(image, ref_start=1)
        if not result.get("ok"):
            payload["ocr_used"] = False
            payload["ocr_error"] = {
                "code": result.get("reason") or "dependency_missing",
                "message": (result.get("error") or {}).get("message")
                if isinstance(result.get("error"), Mapping)
                else str(result.get("reason") or ""),
                "fix": ((result.get("detail") or {}).get("fix")
                        if isinstance(result.get("detail"), Mapping) else None),
                "fallbacks": ((result.get("detail") or {}).get("fallbacks")
                              if isinstance(result.get("detail"), Mapping) else None),
            }
            return
        origin_x = int(rect[0]) if isinstance(rect, (list, tuple)) and len(rect) == 4 else 0
        origin_y = int(rect[1]) if isinstance(rect, (list, tuple)) and len(rect) == 4 else 0
        pseudo: list[dict[str, Any]] = []
        for element in result.get("elements") or []:
            record = dict(element)
            local = record.get("rect") or [0, 0, 0, 0]
            record["rect"] = [
                int(local[0]) + origin_x,
                int(local[1]) + origin_y,
                int(local[2]),
                int(local[3]),
            ]
            pseudo.append(record)
        payload["ocr_used"] = bool(pseudo)
        payload["ocr_backend"] = result.get("backend")
        payload["ocr_cache_hit"] = bool(result.get("cache_hit"))
        payload["ocr_ref_ttl_s"] = OCR_REF_TTL_S
        if not pseudo:
            payload["ocr_line_count"] = 0
            return
        payload["ocr_line_count"] = len(pseudo)
        if mode == "force":
            merged = list(elements) + pseudo
            payload["elements"] = merged
            payload["element_count"] = len(merged)
        else:
            payload["elements"] = pseudo
            payload["element_count"] = len(pseudo)
            payload["ocr_only"] = True
        hwnd_value = payload.get("hwnd")
        self._ocr_remember(pseudo, int(hwnd_value or 0))

    def _observe_job(
        self,
        scope: str,
        hwnd: int | None,
        since_epoch: int | None,
        refresh: bool,
        max_elements: int,
        _unused: int,
    ) -> dict[str, Any]:
        if scope == "desktop":
            return self._observe_desktop(since_epoch, refresh, max_elements)
        fg_before = 0
        if scope == "focused":
            fg_before = int(self._provider_call("foreground_hwnd") or 0)
            if not fg_before:
                raise DesktopError(
                    "desktop_unavailable",
                    "no foreground window: the session is locked or on the secure desktop",
                    hint="UIA cannot observe the lock screen or a UAC prompt; use screen_screenshot",
                )
            target = fg_before
        else:
            if hwnd is None:
                raise DesktopError("invalid_args", "hwnd is required for scope='window'")
            target = int(hwnd)
            if self._provider_call("window_info", target) is None:
                raise DesktopError("window_not_found", f"no window with hwnd {target}")
        key = f"hwnd:{target}"
        with self._lock:
            state = self._scopes.get(key)
            if (
                not refresh
                and since_epoch is not None
                and state is not None
                and state.epoch == since_epoch
                and not state.dirty
                and (time.monotonic() - state.mono_ts) < STALE_TTL_S
            ):
                return {
                    "ok": True,
                    "scope": scope,
                    "changed": False,
                    "epoch": state.epoch,
                    "ts": state.ts,
                    "hwnd": target,
                    "cache_hit": True,
                    "_key": key,
                }
        state = self._scan_window(target, max_elements)
        foreground_changed = False
        if scope == "focused":
            fg_after = int(self._provider_call("foreground_hwnd") or 0)
            foreground_changed = bool(fg_after and fg_after != fg_before)
        changed = self._changed_for(since_epoch, state)
        payload: dict[str, Any] = {
            "ok": True,
            "scope": scope,
            "changed": changed,
            "epoch": state.epoch,
            "ts": state.ts,
            "hwnd": target,
            "window": state.window,
            "elements": state.elements,
            "element_count": state.element_count,
            "truncated": state.truncated,
            "foreground_changed": foreground_changed,
            "_key": key,
        }
        if not state.elements:
            payload["empty"] = True
        if state.note:
            payload["note"] = state.note
        return payload

    def _observe_desktop(
        self, since_epoch: int | None, refresh: bool, max_elements: int
    ) -> dict[str, Any]:
        key = "desktop"
        with self._lock:
            state = self._scopes.get(key)
            if (
                not refresh
                and since_epoch is not None
                and state is not None
                and state.epoch == since_epoch
                and not state.dirty
                and (time.monotonic() - state.mono_ts) < STALE_TTL_S
            ):
                return {
                    "ok": True,
                    "scope": "desktop",
                    "changed": False,
                    "epoch": state.epoch,
                    "ts": state.ts,
                    "cache_hit": True,
                    "_key": key,
                }
        infos: list[WindowInfo] = list(self._provider_call("list_windows") or [])
        if not infos:
            raise DesktopError(
                "desktop_unavailable",
                "no visible top-level windows: the session is locked or on the secure desktop",
                hint="UIA cannot observe the lock screen; use screen_screenshot",
            )
        fg = int(self._provider_call("foreground_hwnd") or 0)
        infos.sort(key=lambda info: (0 if info.hwnd == fg else 1, info.z))
        budget = max_elements
        foreground_cap = max(1, min(budget, int(budget * 0.6))) if budget > 1 else 1
        windows_out: list[dict[str, Any]] = []
        all_records: list[dict[str, Any]] = []
        omitted = 0
        truncated_any = False
        remaining = budget - foreground_cap
        others = [info for info in infos if info.hwnd != fg]
        per_other = max(1, remaining // len(others)) if others and remaining > 0 else 0
        for info in infos:
            cap = foreground_cap if info.hwnd == fg else per_other
            record = info.as_dict()
            record["element_count"] = 0
            record["truncated"] = False
            record["elements"] = []
            if cap <= 0:
                record["truncated"] = True
                truncated_any = True
                windows_out.append(record)
                continue
            try:
                scan = self._provider_call(
                    "scan_window",
                    info.hwnd,
                    max_depth=MAX_DEPTH,
                    cap=cap,
                    max_visited=MAX_VISITED,
                )
            except DesktopError:
                record["truncated"] = True
                truncated_any = True
                windows_out.append(record)
                continue
            rendered, truncated, pending = self._render(scan.elements, info.hwnd)
            record["elements"] = rendered
            record["element_count"] = len(rendered)
            record["truncated"] = bool(scan.truncated or truncated)
            truncated_any = truncated_any or record["truncated"]
            windows_out.append(record)
            all_records.extend(rendered)
            with self._lock:
                self._seq += 1
                epoch = self._seq
                self._reconcile_refs(pending, epoch, info.hwnd)
                self._epoch_digest[epoch] = _digest(rendered)
                _trim(self._epoch_digest, 64)
        digest = _digest(
            [{"hwnd": w["hwnd"], "n": w["element_count"], "t": w["truncated"]} for w in windows_out]
            + all_records
        )
        with self._lock:
            self._seq += 1
            epoch = self._seq
            self._epoch_digest[epoch] = digest
            _trim(self._epoch_digest, 64)
            state = self._scopes.get(key) or ScopeState()
            self._scopes[key] = state
            state.epoch = epoch
            state.ts = time.time()
            state.mono_ts = time.monotonic()
            state.digest = digest
            state.windows = windows_out
            state.elements = all_records
            state.element_count = len(all_records)
            state.elements_omitted = omitted
            state.truncated = truncated_any
            state.foreground_hwnd = fg
            state.dirty = False
            self._cond.notify_all()
        return {
            "ok": True,
            "scope": "desktop",
            "changed": self._changed_for(since_epoch, state),
            "epoch": state.epoch,
            "ts": state.ts,
            "foreground_hwnd": fg,
            "windows": windows_out,
            "elements": all_records,
            "element_count": len(all_records),
            "elements_omitted": omitted,
            "truncated": truncated_any,
            "_key": key,
        }

    def _changed_for(self, since_epoch: int | None, state: ScopeState) -> bool:
        if since_epoch is None:
            return True
        if state.epoch == since_epoch:
            return False
        previous = self._epoch_digest.get(since_epoch)
        if previous is None:
            return True
        return previous != state.digest

    # -- clicking ---------------------------------------------------------
    def resolve(self, ref: str, hwnd: int | None = None) -> RefEntry | None:
        with self._lock:
            entry = self._refs.get(ref)
        if entry is None:
            return None
        if hwnd is not None and entry.hwnd != int(hwnd):
            return None
        return entry

    def plan_click(
        self, ref: str, *, hwnd: int | None = None, prefer: str = "invoke", force: bool = False
    ) -> ClickPlan:
        self.ensure_started()
        return self._call(self._plan_click_job, ref, hwnd, prefer, force)

    def _plan_click_job(
        self, ref: str, hwnd: int | None, prefer: str, force: bool
    ) -> ClickPlan:
        if is_ocr_ref(ref):
            # OCR pseudo-elements have no UIA element behind them: there is
            # nothing to invoke, only a rectangle to click at its centre.
            if prefer != "mouse":
                raise DesktopError(
                    "unsupported_for_source",
                    f"ref {ref} is an OCR pseudo-element (invoke_allowed:false)",
                    hint="pass prefer='mouse' to click its rectangle centre, or use screen_marks",
                )
            live = self.ocr_rect(ref, hwnd)
            if live is None:
                raise DesktopError(
                    "stale_ref",
                    f"OCR ref {ref} is unknown, expired or belongs to another window",
                    hint="call desktop_observe with ocr='auto' to refresh the pseudo-elements",
                )
            left, top, width, height = live
            return ClickPlan(
                action="mouse",
                ref=ref,
                hwnd=int(hwnd or 0) or self._ocr_hwnd(ref),
                rect=live,
                x=left + width // 2,
                y=top + height // 2,
                via="mouse",
            )
        entry = self.resolve(ref, hwnd)
        if entry is None:
            raise DesktopError(
                "stale_ref",
                f"ref {ref} is unknown or belongs to another window",
                hint="call desktop_observe to refresh the element list",
            )
        if not force and not entry.enabled:
            raise DesktopError(
                "element_disabled",
                f"ref {ref} reports enabled=false",
                hint="pass force=true to act on a disabled element anyway",
            )
        try:
            live = self._provider_call("live_rect", entry.element)
        except DesktopError:
            raise
        if live is None:
            self.drop_ref(ref)
            raise DesktopError(
                "stale_ref",
                f"ref {ref} no longer resolves to a live element",
                hint="call desktop_observe to refresh the element list",
            )
        entry.rect = live
        if prefer == "invoke" and "invoke" in entry.actions:
            try:
                self._provider_call("invoke", entry.element)
                return ClickPlan(
                    action="invoked", ref=ref, hwnd=entry.hwnd, rect=live, x=0, y=0, via="invoke"
                )
            except DesktopError as exc:
                if exc.reason == "stale_ref":
                    self.drop_ref(ref)
                    raise
                if exc.reason == "access_denied":
                    raise
                # pattern present but refused -> fall through to the mouse path
        left, top, width, height = live
        return ClickPlan(
            action="mouse",
            ref=ref,
            hwnd=entry.hwnd,
            rect=live,
            x=left + width // 2,
            y=top + height // 2,
            via="mouse",
        )


def _digest(records: Iterable[Mapping[str, Any]]) -> str:
    parts = []
    for record in records:
        parts.append(
            "|".join(
                str(record.get(key, ""))
                for key in ("ref", "role", "name", "rect", "enabled", "actions")
            )
            if "ref" in record
            else repr(sorted(record.items()))
        )
    return hashlib.sha1("\n".join(parts).encode("utf-8", "replace")).hexdigest()


def _trim(mapping: "OrderedDict[int, str]", limit: int) -> None:
    while len(mapping) > limit:
        mapping.popitem(last=False)


# ---------------------------------------------------------------------------
# Process-wide observer (lazy start, atexit shutdown)
# ---------------------------------------------------------------------------

_OBSERVER: DesktopObserver | None = None
_OBSERVER_OVERRIDE: DesktopObserver | None = None
_OBSERVER_LOCK = threading.Lock()


def set_observer_override(observer: DesktopObserver | None) -> None:
    """Test seam: inject an inline observer backed by a fake provider."""
    global _OBSERVER_OVERRIDE
    _OBSERVER_OVERRIDE = observer


def reset_observer() -> None:
    global _OBSERVER, _OBSERVER_OVERRIDE
    with _OBSERVER_LOCK:
        old, _OBSERVER, _OBSERVER_OVERRIDE = _OBSERVER, None, None
    if old is not None:
        try:
            old.stop()
        except Exception:
            pass


def get_observer() -> DesktopObserver:
    global _OBSERVER
    with _OBSERVER_LOCK:
        if _OBSERVER_OVERRIDE is not None:
            return _OBSERVER_OVERRIDE
        if _OBSERVER is None:
            _OBSERVER = DesktopObserver()
        _OBSERVER.ensure_started()
        return _OBSERVER


@atexit.register
def _shutdown() -> None:
    observer = _OBSERVER
    if observer is not None:
        try:
            observer.stop()
        except Exception:
            pass


# ---------------------------------------------------------------------------
# Tool entry point (registered in gerald_tools/__init__.py)
# ---------------------------------------------------------------------------


def desktop_observe(
    config: Any,
    scope: str = "focused",
    hwnd: int | None = None,
    since_epoch: int | None = None,
    wait_ms: int = 0,
    max_elements: int = DEFAULT_MAX_ELEMENTS,
    refresh: bool = False,
    ocr: str = "off",
) -> dict[str, Any]:
    """Read the live desktop UI tree (UIA) without a screenshot.

    Read-only pull model: a background STA thread keeps a per-scope element
    cache with stable refs (``w1``..``wN``), a global monotonic ``epoch`` and a
    digest-based ``changed`` flag; UIA structure/focus/geometry events only
    mark scopes dirty (debounced ~250 ms, 2 s ceiling) and the next pull
    rescans.  ``scope`` is ``focused`` (default: the foreground window),
    ``window`` (requires ``hwnd``) or ``desktop`` (window list + budgeted
    element expansion, foreground first then z-order).  ``since_epoch`` is the
    cursor from a previous response: an unchanged epoch answers
    ``changed:false`` with **no** UIA walk.  ``wait_ms`` (max 3000) long-polls
    for a change; ``refresh`` forces a rescan.  Element refs are stable across
    rescans and are accepted by ``input_mouse_click(ref=...)``, which prefers
    the element's own Invoke pattern.  ``ocr`` is ``off`` (default),
    ``auto`` (run OCR only when UIA yielded zero actionable elements —
    ``uia_empty:true``, ``ocr_used:true``) or ``force`` (merge OCR
    pseudo-elements after the UIA elements).  OCR pseudo-elements use
    ``o1``..``oN`` refs, carry ``source:"ocr"``, ``clickable:true``,
    ``invoke_allowed:false``, ``conf:null`` / ``conf_available:false`` (the
    Windows engine has no word confidence) and expire on the next observe or
    after 30 s; any invoke-style path on an ``o*`` ref answers
    ``unsupported_for_source``.  Honest failures: ``dependency_missing``
    (uiautomation absent / non-Windows), ``access_denied`` (elevated target),
    ``desktop_unavailable`` (locked session), ``window_not_found``,
    ``observe_unavailable``, ``observe_timeout``, ``unsupported_for_source``.
    """
    from .policy import PolicyError

    mode = str(scope or "focused").strip().lower()
    if mode not in SCOPES:
        raise PolicyError("invalid_args", "scope must be one of: focused, window, desktop")
    if mode == "window":
        if hwnd is None:
            raise PolicyError("invalid_args", "hwnd is required when scope='window'")
        try:
            hwnd = int(hwnd)
        except (TypeError, ValueError):
            raise PolicyError("invalid_args", "hwnd must be an integer") from None
    elif hwnd is not None:
        try:
            hwnd = int(hwnd)
        except (TypeError, ValueError):
            raise PolicyError("invalid_args", "hwnd must be an integer") from None
    if since_epoch is not None:
        try:
            since_epoch = int(since_epoch)
        except (TypeError, ValueError):
            raise PolicyError("invalid_args", "since_epoch must be an integer") from None
        if since_epoch < 0:
            raise PolicyError("invalid_args", "since_epoch must be >= 0")
    try:
        wait = int(wait_ms)
    except (TypeError, ValueError):
        raise PolicyError("invalid_args", "wait_ms must be an integer") from None
    if wait < 0 or wait > MAX_WAIT_MS:
        raise PolicyError("invalid_args", f"wait_ms must be between 0 and {MAX_WAIT_MS}")
    try:
        limit = int(max_elements)
    except (TypeError, ValueError):
        raise PolicyError("invalid_args", "max_elements must be an integer") from None
    if limit < 1:
        raise PolicyError("invalid_args", "max_elements must be >= 1")
    limit = min(limit, MAX_ELEMENTS)
    ocr_mode = str(ocr or "off").strip().lower()
    if ocr_mode not in OCR_MODES:
        raise PolicyError("invalid_args", "ocr must be one of: off, auto, force")
    try:
        observer = get_observer()
        if ocr_mode == "off":
            return observer.observe(
                scope=mode,
                hwnd=hwnd,
                since_epoch=since_epoch,
                wait_ms=wait,
                max_elements=limit,
                refresh=bool(refresh),
            )
        return observer.observe(
            scope=mode,
            hwnd=hwnd,
            since_epoch=since_epoch,
            wait_ms=wait,
            max_elements=limit,
            refresh=bool(refresh),
            ocr=ocr_mode,
        )
    except DependencyMissing as exc:
        raise PolicyError("dependency_missing", str(exc) or "uiautomation is required") from exc
    except DesktopError as exc:
        detail = exc.message if not exc.hint else f"{exc.message} ({exc.hint})"
        raise PolicyError(exc.reason, detail) from exc
    except Exception as exc:  # pragma: no cover - defensive
        raise PolicyError("observe_unavailable", f"{type(exc).__name__}: {exc}") from exc


__all__ = [
    "ClickPlan",
    "desktop_observe",
    "DEFAULT_MAX_ELEMENTS",
    "DEBOUNCE_S",
    "DependencyMissing",
    "DesktopError",
    "DesktopObserver",
    "MAX_ELEMENTS",
    "MAX_WAIT_MS",
    "OCR_MODES",
    "OCR_REF_TTL_S",
    "RawElement",
    "RefEntry",
    "SCOPES",
    "ScopeState",
    "UiaProvider",
    "WindowInfo",
    "WindowScan",
    "com_reason",
    "get_observer",
    "is_ocr_ref",
    "reset_observer",
    "set_observer_override",
]
