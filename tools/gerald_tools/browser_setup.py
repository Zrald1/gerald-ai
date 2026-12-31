"""One-time Gerald browser extension setup assistant.

Chrome/Edge cannot install an extension silently into a normal user profile
(and since Chrome 136 a default profile ignores ``--remote-debugging-port``),
so the only safe path in the default current-browser mode is a **one-time,
user-visible** install: load ``browser_extension/`` unpacked from the browser's
extensions page and paste the pairing token once.

This module automates everything Chrome safely allows:

* write a deterministic, **token-free** local HTML guide (``setup.html``) into
  the browser-bridge state directory (outside the MCP allowed roots);
* open that guide in the user's default browser;
* open the browser's extensions page (``chrome://extensions`` — Edge users use
  ``edge://extensions``, which the guide mentions);
* copy the resolved ``browser_extension`` folder path to the clipboard with a
  Windows-safe method (``clip.exe`` / pyperclip / ctypes) — never the token;
* open the bridge token file locally so the user can copy it by hand.

The pairing token value is never read, written, returned or logged here: only
the token file *path* is reported.  Opening things is best effort and reported
honestly (``opened`` / ``opened_extensions`` / ``opened_token_file`` /
``copied_extension_dir``); nothing raises on a failed launch.
"""

from __future__ import annotations

import atexit
import html
import logging
import os
import subprocess
import sys
import threading
import webbrowser
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from typing import Any, Callable, Mapping
from urllib.parse import urlsplit

from . import browser_bridge
from .policy import PolicyConfig, redact_text

_LOGGER = logging.getLogger("gerald.browser_setup")
_LOGGER.addHandler(logging.NullHandler())

#: Browser extensions pages (the default browser decides which one applies).
EXTENSIONS_URL_CHROME = "chrome://extensions"
EXTENSIONS_URL_EDGE = "edge://extensions"

#: Honest failure code when the unpacked extension folder cannot be found.
REASON_EXTENSION_NOT_FOUND = "extension_not_found"

#: URL path served by the transient loopback guide server (only this one).
GUIDE_SERVER_PATH = "/setup"
#: URL fragment key that carries the one-time pairing code to the extension.
PAIRING_FRAGMENT_KEY = "gerald-pair"
#: Only loopback may serve the guide (the browser must see an http://127.0.0.1
#: URL so the extension's ``tabs`` permission can observe the change).
GUIDE_SERVER_HOST = "127.0.0.1"
#: Lifetime of a pairing code used for the automatic (current-browser) pairing.
PAIRING_CODE_TTL_S = float(getattr(browser_bridge, "PAIRING_CODE_TTL_S", 90.0))
#: Extra time the transient guide server stays up after the code has expired.
GUIDE_SERVER_GRACE_S = 15.0

#: ``open_url(url) -> bool`` — open a URL in the user's default browser.
Opener = Callable[[str], bool]
#: ``open_path(path) -> bool`` — open a local file with its default handler.
PathOpener = Callable[[str], bool]
#: ``copy_text(text) -> bool`` — put text on the clipboard.
Copier = Callable[[str], bool]
#: ``bridge_lookup(config) -> bridge|None`` — the already-running loopback bridge.
BridgeLookup = Callable[[PolicyConfig], Any]
#: ``guide_server(html_text, ttl_s) -> (base_url, closer)|None`` — transient
#: loopback HTTP server for the token-free guide page.
GuideServer = Callable[[str, float], "tuple[str, Callable[[], None]] | None"]

_OPEN_URL: Opener | None = None
_OPEN_PATH: PathOpener | None = None
_COPY_TEXT: Copier | None = None
_BRIDGE_LOOKUP: BridgeLookup | None = None
_GUIDE_SERVER: GuideServer | None = None


def set_setup_seams(
    *,
    open_url: Opener | None = None,
    open_path: PathOpener | None = None,
    copy_text: Copier | None = None,
    bridge_lookup: BridgeLookup | None = None,
    guide_server: GuideServer | None = None,
) -> None:
    """Inject fakes for unit tests (``None`` restores the real seams)."""
    global _OPEN_URL, _OPEN_PATH, _COPY_TEXT, _BRIDGE_LOOKUP, _GUIDE_SERVER
    _OPEN_URL = open_url
    _OPEN_PATH = open_path
    _COPY_TEXT = copy_text
    _BRIDGE_LOOKUP = bridge_lookup
    _GUIDE_SERVER = guide_server


# ---------------------------------------------------------------------------
# Real seams (all best effort; a failure returns False, never raises)
# ---------------------------------------------------------------------------


def _startfile(path: str) -> bool:
    """``os.startfile`` on Windows; False elsewhere / on failure."""
    starter = getattr(os, "startfile", None)
    if starter is None:
        return False
    try:
        starter(path)  # type: ignore[func-returns-value]
        return True
    except Exception:
        return False


def _default_open_url(url: str) -> bool:
    """Open *url* in the user's default browser.

    Uses ``os.startfile`` on Windows (which handles ``chrome://extensions``
    style protocol URLs through the registered protocol handler) and falls
    back to :mod:`webbrowser`.
    """
    if _startfile(url):
        return True
    try:
        return bool(webbrowser.open(url, new=2))
    except Exception:
        return False


def _default_open_path(path: str) -> bool:
    """Open a local file with its default handler (Notepad for ``.txt``)."""
    if not os.path.exists(path):
        return False
    if sys.platform.startswith("win"):
        if _startfile(path):
            return True
        try:
            subprocess.Popen(  # noqa: S606 - no shell, fixed argv
                ["notepad.exe", path],
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                close_fds=True,
            )
            return True
        except Exception:
            pass
    try:
        return bool(webbrowser.open("file://" + path, new=2))
    except Exception:
        return False


def _clipboard_via_clip_exe(text: str) -> bool:
    """Windows-safe clipboard write through ``clip.exe`` (UTF-16 input)."""
    if not sys.platform.startswith("win"):
        return False
    try:
        proc = subprocess.run(  # noqa: S603 - fixed argv, no shell
            ["clip.exe"],
            input=text.encode("utf-16-le"),
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=5,
            check=False,
        )
    except Exception:
        return False
    return proc.returncode == 0


def _clipboard_via_pyperclip(text: str) -> bool:
    try:
        import pyperclip  # type: ignore

        pyperclip.copy(text)
        return True
    except Exception:
        return False


def _clipboard_via_ctypes(text: str) -> bool:
    try:
        import ctypes

        kernel32 = ctypes.windll.kernel32
        user32 = ctypes.windll.user32
        user32.OpenClipboard.argtypes = [ctypes.c_void_p]
        user32.OpenClipboard.restype = ctypes.c_bool
        if not user32.OpenClipboard(None):
            return False
        try:
            if not user32.EmptyClipboard():
                return False
            data = text.encode("utf-16-le") + b"\x00\x00"
            kernel32.GlobalAlloc.argtypes = [ctypes.c_uint, ctypes.c_size_t]
            kernel32.GlobalAlloc.restype = ctypes.c_void_p
            kernel32.GlobalLock.argtypes = [ctypes.c_void_p]
            kernel32.GlobalLock.restype = ctypes.c_void_p
            kernel32.GlobalUnlock.argtypes = [ctypes.c_void_p]
            handle = kernel32.GlobalAlloc(0x0002, len(data))  # GMEM_MOVEABLE
            if not handle:
                return False
            pointer = kernel32.GlobalLock(handle)
            if not pointer:
                return False
            try:
                ctypes.memmove(pointer, data, len(data))
            finally:
                kernel32.GlobalUnlock(handle)
            user32.SetClipboardData.argtypes = [ctypes.c_uint, ctypes.c_void_p]
            user32.SetClipboardData.restype = ctypes.c_void_p
            return bool(user32.SetClipboardData(13, handle))  # CF_UNICODETEXT
        finally:
            user32.CloseClipboard()
    except Exception:
        return False


def _default_copy_text(text: str) -> bool:
    """Copy *text* to the clipboard using a Windows-safe method."""
    for method in (_clipboard_via_clip_exe, _clipboard_via_pyperclip, _clipboard_via_ctypes):
        try:
            if method(text):
                return True
        except Exception:
            continue
    return False


def _open_url(url: str) -> bool:
    seam = _OPEN_URL
    if seam is None:
        return _default_open_url(url)
    try:
        return bool(seam(url))
    except Exception:
        return False


def _open_path(path: str) -> bool:
    seam = _OPEN_PATH
    if seam is None:
        return _default_open_path(path)
    try:
        return bool(seam(path))
    except Exception:
        return False


def _copy_text(text: str) -> bool:
    seam = _COPY_TEXT
    if seam is None:
        return _default_copy_text(text)
    try:
        return bool(seam(text))
    except Exception:
        return False


# ---------------------------------------------------------------------------
# Transient loopback guide server (current-browser auto-pair)
#
# The setup guide itself is token-free HTML.  Serving it over
# ``http://127.0.0.1:<ephemeral>/setup`` (instead of ``file://``) lets the
# installed Gerald extension observe the URL with its ``tabs`` permission and
# read the one-time pairing code from the URL *fragment*.  The fragment never
# reaches the server, so the served HTML and any request log stay code-free.
# ---------------------------------------------------------------------------


def _make_guide_handler(page_bytes: bytes) -> type[BaseHTTPRequestHandler]:
    class _GuideHandler(BaseHTTPRequestHandler):
        server_version = "GeraldSetupGuide"
        sys_version = ""

        def do_GET(self) -> None:  # noqa: N802 - http.server API
            path = urlsplit(self.path).path
            if path != GUIDE_SERVER_PATH:
                self.send_response(404)
                self.send_header("Content-Type", "text/plain; charset=utf-8")
                self.send_header("Cache-Control", "no-store")
                self.end_headers()
                self.wfile.write(b"not found")
                return
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(page_bytes)))
            self.send_header("Cache-Control", "no-store")
            self.send_header("Referrer-Policy", "no-referrer")
            self.end_headers()
            self.wfile.write(page_bytes)

        def do_HEAD(self) -> None:  # noqa: N802 - http.server API
            if urlsplit(self.path).path != GUIDE_SERVER_PATH:
                self.send_response(404)
                self.send_header("Content-Length", "0")
                self.end_headers()
                return
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(page_bytes)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()

        def log_message(self, *_args: Any) -> None:  # pragma: no cover - quiet
            """Never log request lines (the guide URL could carry a query)."""

    return _GuideHandler


class _TransientGuideServer:
    """One-shot loopback HTTP server for the setup guide (auto-shutdown)."""

    def __init__(self, page_bytes: bytes, lifetime_s: float) -> None:
        handler = _make_guide_handler(page_bytes)
        self._lifetime_s = max(1.0, float(lifetime_s))
        self._server = ThreadingHTTPServer((GUIDE_SERVER_HOST, 0), handler)
        self._server.daemon_threads = True
        self._closed = threading.Event()
        host, port = self._server.server_address[:2]
        self.base_url = f"http://{host}:{int(port)}{GUIDE_SERVER_PATH}"
        self._thread = threading.Thread(
            target=self._server.serve_forever,
            name="gerald-setup-guide",
            daemon=True,
        )
        self._timer = threading.Timer(self._lifetime_s, self.close)
        self._timer.daemon = True
        # Belt and braces: a process exit must never leave the port bound.
        atexit.register(self.close)
        self._thread.start()
        self._timer.start()

    def close(self) -> None:
        if self._closed.is_set():
            return
        self._closed.set()
        try:
            self._timer.cancel()
        except Exception:  # pragma: no cover - defensive
            pass
        try:
            self._server.shutdown()
        except Exception:  # pragma: no cover - defensive
            pass
        try:
            self._server.server_close()
        except Exception:  # pragma: no cover - defensive
            pass
        try:
            atexit.unregister(self.close)
        except Exception:  # pragma: no cover - defensive
            pass

    def __repr__(self) -> str:  # never include page content or a code
        return f"_TransientGuideServer(base_url={self.base_url!r}, closed={self._closed.is_set()})"


def _default_guide_server(
    page_html: str, lifetime_s: float
) -> tuple[str, Callable[[], None]] | None:
    """Bind the transient loopback guide server; ``None`` on any failure."""
    try:
        server = _TransientGuideServer(page_html.encode("utf-8"), lifetime_s)
    except Exception:
        return None
    return server.base_url, server.close


def _serve_guide(
    page_html: str, lifetime_s: float
) -> tuple[str, Callable[[], None]] | None:
    seam = _GUIDE_SERVER
    try:
        result = (
            seam(page_html, lifetime_s)
            if seam is not None
            else _default_guide_server(page_html, lifetime_s)
        )
    except Exception:
        return None
    if not isinstance(result, tuple) or len(result) != 2:
        return None
    base_url, closer = result
    if not isinstance(base_url, str) or not base_url:
        return None
    return base_url, closer if callable(closer) else (lambda: None)


def _lookup_running_bridge(config: PolicyConfig) -> Any | None:
    """Return the already-running bridge for *config* (never starts one)."""
    seam = _BRIDGE_LOOKUP
    try:
        if seam is not None:
            bridge = seam(config)
        else:
            bridge = browser_bridge.lookup_bridge(config)
    except Exception:
        return None
    return bridge


def _issue_pairing_code(bridge: Any) -> str | None:
    """Ask the running bridge for a one-time pairing code (never logged)."""
    issuer = getattr(bridge, "issue_pairing_code", None)
    if not callable(issuer):
        return None
    try:
        code = issuer(PAIRING_CODE_TTL_S)
    except Exception:
        return None
    if not isinstance(code, str) or not code:
        return None
    return code


def _guide_url(base_url: str, code: str) -> str:
    """Loopback guide URL whose *fragment* carries the one-time code."""
    return f"{base_url}#{PAIRING_FRAGMENT_KEY}={code}"


# ---------------------------------------------------------------------------
# Guide HTML (token-free by construction: only paths and static steps)
# ---------------------------------------------------------------------------


def build_setup_guide_html(
    *,
    extension_dir: str | None,
    token_file: str,
    guide_path: str,
    auto_pair: bool = False,
) -> str:
    """Return the token-free setup guide HTML page.

    Only file *paths* and static instructions go in: never the pairing token,
    the one-time pairing code, cookies, profile data, history or page content.
    With *auto_pair* the guide also explains that the extension pairs itself
    when this page opens in the current/default browser (manual paste stays as
    the fallback).
    """
    ext_display = extension_dir or "(extension folder not found)"
    token_display = token_file or "(token file path unknown)"
    ext_html = html.escape(ext_display)
    token_html = html.escape(token_display)
    guide_html = html.escape(guide_path)
    auto_pair_note = (
        "<p>If the Gerald Browser Bridge extension is already installed in this "
        "browser, it detects this guide and pairs automatically &mdash; no token "
        "needs to be copied. The manual steps below remain as a fallback.</p>"
        if auto_pair
        else ""
    )
    if extension_dir:
        extension_step = (
            "In the Extensions page turn on <strong>Developer mode</strong>, click "
            "<strong>Load unpacked</strong> and select this folder "
            f"(its path is copied to your clipboard):<br><code>{ext_html}</code>"
        )
    else:
        extension_step = (
            "In the Extensions page turn on <strong>Developer mode</strong> and click "
            "<strong>Load unpacked</strong>. The Gerald extension folder "
            "(<code>browser_extension/</code>) was not found automatically; set "
            "<code>GERALD_BROWSER_EXTENSION_DIR</code> to its location:<br>"
            f"<code>{ext_html}</code>"
        )
    return f"""<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<title>Gerald Browser Setup</title>
<style>
  body {{ font-family: "Segoe UI", Arial, sans-serif; margin: 24px; color: #1b1b1f; }}
  h1 {{ font-size: 20px; }}
  main {{ max-width: 760px; }}
  li {{ margin: 12px 0; }}
  code {{ background: #f2f2f5; padding: 2px 4px; border-radius: 3px; word-break: break-all; }}
</style>
</head>
<body>
<main>
<h1>Gerald Browser Setup (one time)</h1>
<p>This local guide was written by Gerald. It contains no secrets: only paths and
static steps.</p>
{auto_pair_note}
<ol>
  <li>Chrome and Edge do <strong>not</strong> allow silent extension installation
      into your normal browser profile. You load the Gerald Browser Bridge
      extension yourself, once.</li>
  <li>Open the browser's extensions page (<code>chrome://extensions</code>; on
      Edge use <code>edge://extensions</code>). {extension_step}</li>
  <li>Open the <strong>Gerald Browser Bridge</strong> extension popup, paste the
      pairing token from the token file Gerald opened
      (<code>{token_html}</code>), then press <strong>Save &amp; connect</strong>.</li>
  <li>After that Gerald will use your current/default browser and its normal tabs
      — no separate Gerald browser profile is created.</li>
</ol>
<p>Guide file: <code>{guide_html}</code></p>
</main>
</body>
</html>
"""


# ---------------------------------------------------------------------------
# Tool entry point
# ---------------------------------------------------------------------------


def _safe_path(value: Any, limit: int = 260) -> str | None:
    if not isinstance(value, str) or not value:
        return None
    return redact_text(value)[:limit]


def _extension_dir(config: PolicyConfig) -> tuple[str | None, str | None]:
    """Return ``(resolved_extension_dir, display_path)``.

    ``resolved_extension_dir`` is ``None`` when the folder (with a readable
    ``manifest.json``) is missing; ``display_path`` is still a safe path to
    report (the configured one, or a placeholder when unknown).
    """
    try:
        resolved = config.browser_extension_path()
    except Exception:
        resolved = None
    if resolved:
        return resolved, resolved
    configured = getattr(config, "browser_extension_dir", None)
    if isinstance(configured, str) and configured.strip():
        return None, os.path.abspath(configured.strip().strip('"'))
    return None, None


def perform_setup(config: PolicyConfig) -> dict[str, Any]:
    """Open the one-time setup helper; return the tool envelope.

    Never returns, reads or logs the pairing token (or the one-time pairing
    code).  When a loopback :class:`~gerald_tools.browser_bridge.BrowserBridge`
    is already running for *config*, a short-lived single-use pairing code is
    issued and the same token-free guide is served briefly from
    ``http://127.0.0.1:<ephemeral>/setup``; the code travels only in the URL
    *fragment* (``#gerald-pair=<code>``) so the installed Gerald extension can
    pair automatically.  Only the already-running bridge is used
    (:func:`browser_bridge.lookup_bridge`) — setup never binds a port itself.
    Any failure falls back to today's file-guide/manual flow.  When the
    extension folder is missing the result is an honest ``ok:false`` with reason
    ``extension_not_found`` plus the safe paths that do exist.
    """
    extension_dir, extension_display = _extension_dir(config)
    try:
        token_file = config.browser_token_path()
    except Exception:
        token_file = ""
    try:
        guide_path = config.browser_setup_guide()
    except Exception:
        guide_path = ""

    extensions_url = EXTENSIONS_URL_CHROME
    opened_extensions = False
    opened_token_file = False
    copied_extension_dir = False
    opened = False
    guide_written = False
    guide_error: str | None = None
    pairing_code_issued = False
    pairing_code_ttl_s: float | None = None
    guide_served = False

    # Automatic pairing (current-browser mode) only when a loopback bridge is
    # already running.  Nothing here ever starts a bridge or binds its port.
    bridge = _lookup_running_bridge(config)
    guide_html = build_setup_guide_html(
        extension_dir=extension_display,
        token_file=token_file,
        guide_path=guide_path,
        auto_pair=bridge is not None,
    )

    if guide_path:
        try:
            os.makedirs(os.path.dirname(guide_path), exist_ok=True)
            with open(guide_path, "w", encoding="utf-8") as handle:
                handle.write(guide_html)
            guide_written = True
        except OSError as exc:
            guide_error = f"{type(exc).__name__}: {exc}"

    if bridge is not None:
        code = _issue_pairing_code(bridge)
        if code:
            served = _serve_guide(guide_html, PAIRING_CODE_TTL_S + GUIDE_SERVER_GRACE_S)
            if served is not None:
                base_url, closer = served
                url = _guide_url(base_url, code)
                if _open_url(url):
                    pairing_code_issued = True
                    pairing_code_ttl_s = float(PAIRING_CODE_TTL_S)
                    guide_served = True
                else:
                    # The URL could not be opened: release the listener, the
                    # single-use code simply expires unredeemed.
                    try:
                        closer()
                    except Exception:
                        pass

    if not guide_served and guide_written:
        try:
            from pathlib import Path

            guide_uri = Path(guide_path).as_uri()
        except Exception:
            guide_uri = guide_path
        opened = _open_url(guide_uri)
        if not opened:
            opened = _open_path(guide_path)
    if guide_served:
        opened = True
    opened_extensions = _open_url(extensions_url)
    # Only copy a folder path that actually resolves (the user must be able to
    # paste it into Chrome's "Load unpacked" dialog).
    if extension_dir:
        copied_extension_dir = _copy_text(extension_dir)
    token_exists = bool(token_file) and os.path.isfile(token_file)
    if token_exists:
        opened_token_file = _open_path(token_file)

    safe_extension = _safe_path(extension_display)
    safe_token_file = _safe_path(token_file)
    safe_guide = _safe_path(guide_path)

    auto_pair_keys: dict[str, Any] = {"pairing_code_issued": bool(pairing_code_issued)}
    if pairing_code_issued and pairing_code_ttl_s is not None:
        auto_pair_keys["pairing_code_ttl_s"] = round(float(pairing_code_ttl_s), 1)

    if extension_dir is None:
        message = (
            "the Gerald browser extension folder (browser_extension/manifest.json) "
            "was not found; set GERALD_BROWSER_EXTENSION_DIR and call browser_setup again"
        )
        return {
            "ok": False,
            "error": {"code": REASON_EXTENSION_NOT_FOUND, "message": message},
            "result": {
                "opened": bool(opened or opened_extensions),
                "guide_path": safe_guide,
                "extensions_url": extensions_url,
                "extension_dir": safe_extension,
                "token_file": safe_token_file,
                "copied_extension_dir": copied_extension_dir,
                "opened_extensions": opened_extensions,
                "opened_token_file": opened_token_file,
                **auto_pair_keys,
                "note": (
                    "the Gerald extension folder was not found; the guide, "
                    "extensions page and token file paths that do exist were "
                    "still opened"
                ),
            },
        }

    note_parts = [
        "one-time setup helper opened: load the Gerald extension unpacked from "
        "the folder whose path was copied to the clipboard, then paste the token "
        "from the opened token file into the extension popup and press Save & connect",
    ]
    if pairing_code_issued:
        note_parts.append(
            "a one-time pairing code was issued to the already-installed Gerald "
            "extension through a short-lived loopback guide page; if the extension "
            "is loaded it pairs automatically and the manual token paste above is "
            "not needed"
        )
    if guide_error:
        note_parts.append(f"guide could not be written ({guide_error})")
    if not copied_extension_dir:
        note_parts.append("the extension folder path could not be copied to the clipboard")
    if not opened_extensions:
        note_parts.append(
            "the extensions page could not be opened automatically; open "
            "chrome://extensions (Edge: edge://extensions) yourself"
        )
    if not token_exists:
        note_parts.append(
            "the bridge token file does not exist yet; start the browser bridge "
            "(browser_status) and call browser_setup again"
        )
    return {
        "ok": True,
        "result": {
            "opened": bool(opened or opened_extensions),
            "guide_path": safe_guide,
            "extensions_url": extensions_url,
            "extension_dir": safe_extension,
            "token_file": safe_token_file,
            "copied_extension_dir": copied_extension_dir,
            "opened_extensions": opened_extensions,
            "opened_token_file": opened_token_file,
            **auto_pair_keys,
            "note": "; ".join(note_parts),
        },
    }


#: Model-safe subset of the ``perform_setup`` result used by pairing results.
def setup_summary(result: Mapping[str, Any] | None) -> dict[str, Any]:
    """Project a setup result onto the safe fields for pairing output/logs."""
    if not isinstance(result, Mapping):
        return {"setup_opened": False, "setup_error": "setup_unavailable"}
    ok = bool(result.get("ok"))
    body = result.get("result")
    if not isinstance(body, Mapping):
        body = {}
    summary: dict[str, Any] = {"setup_opened": bool(body.get("opened"))}
    guide = body.get("guide_path")
    if isinstance(guide, str) and guide:
        summary["setup_guide_path"] = redact_text(guide)[:260]
    issued = body.get("pairing_code_issued")
    if isinstance(issued, bool) and issued:
        summary["pairing_code_issued"] = True
        ttl = body.get("pairing_code_ttl_s")
        if isinstance(ttl, (int, float)):
            summary["pairing_code_ttl_s"] = round(float(ttl), 1)
    if not ok:
        error = result.get("error")
        code = error.get("code") if isinstance(error, Mapping) else None
        summary["setup_error"] = redact_text(str(code or "setup_failed"))[:64]
    return summary


__all__ = [
    "EXTENSIONS_URL_CHROME",
    "EXTENSIONS_URL_EDGE",
    "GUIDE_SERVER_PATH",
    "PAIRING_CODE_TTL_S",
    "PAIRING_FRAGMENT_KEY",
    "REASON_EXTENSION_NOT_FOUND",
    "build_setup_guide_html",
    "perform_setup",
    "set_setup_seams",
    "setup_summary",
]
