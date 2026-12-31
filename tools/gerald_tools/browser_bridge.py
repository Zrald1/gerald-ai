"""Loopback WebSocket bridge between the Gerald MCP daemon and the browser extension.

Architecture (Gerald-owned, no Node dependency)::

    MCP client (Gerald app)
      -> stdio JSON-RPC
      -> gerald_mcp_server.py (FastMCP)
      -> browser_* tools (browser.py)
      -> BrowserBridge (this module, asyncio loop in a daemon thread)
      -> ws://127.0.0.1:<port>  (default 43839)
      -> Gerald Browser extension (MV3) -> Chrome / Edge APIs

Security properties
-------------------

* The listener binds **only** to ``127.0.0.1``.  There is no host override and
  connections from a non-loopback peer are dropped.
* Every connection must authenticate within ``hello_timeout_s`` by sending a
  first frame ``{"type": "hello", "token": "<pairing token>"}``.  The token is
  compared with :func:`hmac.compare_digest` against a 256-bit random value read
  from a user-local file **outside** the MCP allowed roots, so the tool surface
  can never read it.
* The token is never logged, never returned in a tool result, never written to
  the audit log and never placed in an error message.  Only a boolean
  "paired/unpaired" state is exposed.
* Only one extension session is active at a time; a new valid session replaces
  the old one and pending calls of the old session are answered honestly.
* In-flight requests are bounded (``max_inflight``).

Envelope contract (identical to browser-mcp's proven shape)::

    -> {"id": "...", "method": "navigate", "tool": "browser_navigate",
        "params": {...}, "deadlineMs": 25000}
    <- {"id": "...", "ok": true,  "result": {...}}
    <- {"id": "...", "ok": false, "error": {"code": "...", "message": "...",
                                            "sent": false|true|"unknown",
                                            "may_have_run": false|true}}

``sent`` semantics:

* ``false``    - the command never left this process; a retry is safe.
* ``true``     - the extension received it and answered.
* ``"unknown"``- the socket died or the deadline expired after a send was
  attempted.  ``may_have_run`` is true for mutating methods in that state, so a
  caller must not blindly repeat the command.
"""

from __future__ import annotations

import asyncio
import hmac
import json
import logging
import os
import secrets
import threading
import time
from dataclasses import dataclass, field
from typing import Any, Callable, Mapping

from .policy import (
    BROWSER_HOST,
    DEFAULT_BROWSER_PORT,
    PolicyConfig,
)

BRIDGE_VERSION = 1

#: Default wait for the pairing ``hello`` frame.
HELLO_TIMEOUT_S = 5.0
#: Default per-request budget for one browser command.
DEFAULT_REQUEST_TIMEOUT_S = 20.0
#: Maximum simultaneous in-flight commands.
MAX_INFLIGHT = 16
#: Hard cap on a single inbound frame (extension -> daemon).
MAX_MESSAGE_BYTES = 8 * 1024 * 1024
#: Default lifetime of a one-time pairing code (current-browser auto-pair).
PAIRING_CODE_TTL_S = 90.0
#: Name of the "this install has paired at least once" sentinel, stored next to
#: the token file.  It carries **no** token material — only timestamps — and is
#: what lets the daemon wait for a reconnect instead of re-opening the setup
#: guide for an install that is provably already paired.
PAIRED_ONCE_FILENAME = "paired_once.json"
#: Maximum number of outstanding (unredeemed, unexpired) pairing codes.
MAX_OUTSTANDING_PAIRING_CODES = 8

#: Extension-facing methods that change browser state.  A command that may have
#: reached the extension for one of these must never be retried blindly.
MUTATING_METHODS: frozenset[str] = frozenset(
    {
        "navigate",
        "go_back",
        "go_forward",
        "reload",
        "open_tab",
        "close_tab",
        "switch_tab",
        "search",
        "scroll",
        "click",
        "type_text",
        "press_key",
        "evaluate",
        # Window / workspace control (chrome.windows + chrome.tabs mutations).
        # Every one of these can move, resize, create or close a user-visible
        # browser window, so a `sent: "unknown"` answer must never be retried.
        "window_update",
        "window_create",
        "window_close",
        "detach_tabs",
        "move_tab",
        "focus_window",
        "restore_windows",
        "workspace_arrange",
    }
)

#: Every method the bridge is allowed to forward (mirrors
#: ``browser_extension/config.js`` ``allowedMethods``).
READ_ONLY_METHODS: frozenset[str] = frozenset(
    {
        "status",
        "list_tabs",
        "get_active_tab",
        "get_page_text",
        "get_page_html",
        "get_page_snapshot",
        "find_elements",
        "screenshot",
        "read_console",
        "read_network",
        "wait_for",
        # Real-time indexed observation (read-only snapshot/diff of the page).
        "observe",
        # Window/tab inspection (bounded numeric geometry only).
        "list_windows",
        "get_window",
        "tab_metrics",
    }
)

ALL_METHODS: frozenset[str] = READ_ONLY_METHODS | MUTATING_METHODS

#: Sources reported for a resolved silent decision.
SILENT_SOURCE_CALL = "call"
SILENT_SOURCE_SESSION = "session"
SILENT_SOURCE_ENV = "env"
SILENT_SOURCES: tuple[str, ...] = (
    SILENT_SOURCE_CALL,
    SILENT_SOURCE_SESSION,
    SILENT_SOURCE_ENV,
)

#: Process-wide session override set by the ``browser_silent`` tool.  ``None``
#: means "no override yet" so the ``GERALD_BROWSER_SILENT`` env default applies.
_SESSION_SILENT_OVERRIDE: bool | None = None
_SILENT_LOCK = threading.Lock()


def get_session_silent_override() -> bool | None:
    """Current per-session silent override (``None`` when unset)."""
    with _SILENT_LOCK:
        return _SESSION_SILENT_OVERRIDE


def set_session_silent_override(value: bool | None) -> bool | None:
    """Set (or clear, with ``None``) the per-session silent override."""
    global _SESSION_SILENT_OVERRIDE
    with _SILENT_LOCK:
        _SESSION_SILENT_OVERRIDE = None if value is None else bool(value)
        return _SESSION_SILENT_OVERRIDE


def resolve_browser_silent(
    call_param: bool | None = None,
    session_override: bool | None = None,
    env_default: bool = True,
) -> bool:
    """Resolve silent operation: per-call param > session override > env default.

    Each layer only wins when it is a real boolean; ``None`` falls through.
    """
    if isinstance(call_param, bool):
        return call_param
    if isinstance(session_override, bool):
        return session_override
    if isinstance(env_default, bool):
        return env_default
    return True


def resolve_browser_silent_with_source(
    call_param: bool | None = None,
    session_override: bool | None = None,
    env_default: bool = True,
) -> tuple[bool, str]:
    """Like :func:`resolve_browser_silent` but also reports which layer won."""
    if isinstance(call_param, bool):
        return call_param, SILENT_SOURCE_CALL
    if isinstance(session_override, bool):
        return session_override, SILENT_SOURCE_SESSION
    return resolve_browser_silent(None, None, env_default), SILENT_SOURCE_ENV

_LOGGER = logging.getLogger("gerald.browser_bridge")
_LOGGER.addHandler(logging.NullHandler())


# ---------------------------------------------------------------------------
# Envelopes
# ---------------------------------------------------------------------------


def error_envelope(
    code: str,
    message: str,
    *,
    sent: bool | str = False,
    may_have_run: bool = False,
) -> dict[str, Any]:
    """Build the ``{ok:false,error:{...}}`` envelope used across the daemon."""
    error: dict[str, Any] = {
        "code": code,
        "message": message,
        "sent": sent,
        "may_have_run": bool(may_have_run),
    }
    return {"ok": False, "error": error}


def ok_envelope(result: Mapping[str, Any] | None = None) -> dict[str, Any]:
    payload: dict[str, Any] = {"ok": True}
    if result is not None:
        payload["result"] = dict(result)
    return payload


def paired_once_path_for(token_path: str | None) -> str | None:
    """Sentinel path next to the token file (``None`` when unknown)."""
    if not token_path:
        return None
    directory = os.path.dirname(os.path.abspath(token_path))
    if not directory:
        return None
    return os.path.join(directory, PAIRED_ONCE_FILENAME)


def _read_paired_once(path: str | None) -> dict[str, Any]:
    if not path:
        return {}
    try:
        with open(path, "r", encoding="utf-8") as handle:
            payload = json.load(handle)
    except (OSError, ValueError):
        return {}
    return payload if isinstance(payload, dict) else {}


def _write_paired_once(path: str | None, payload: Mapping[str, Any]) -> None:
    """Atomic tmp+replace write of the token-free sentinel (best effort)."""
    if not path:
        return
    try:
        os.makedirs(os.path.dirname(path), exist_ok=True)
        tmp = f"{path}.tmp"
        with open(tmp, "w", encoding="utf-8") as handle:
            json.dump(dict(payload), handle)
        os.replace(tmp, path)
    except OSError:
        pass


class BrowserBridgeError(Exception):
    """Raised for bridge configuration/startup problems (never carries a token)."""

    def __init__(self, code: str, message: str) -> None:
        super().__init__(message)
        self.code = code
        self.message = message


# ---------------------------------------------------------------------------
# Pairing token
# ---------------------------------------------------------------------------


class PairingToken:
    """Reads (and lazily creates) the bridge pairing token.

    The token lives in a user-local file OUTSIDE the MCP allowed roots, so no
    MCP tool can read it.  Only :meth:`value` exposes it, and only to this
    module; nothing else in the daemon ever sees the plaintext.
    """

    def __init__(self, path: str, *, create: bool = True, value: str | None = None) -> None:
        self._path = os.path.abspath(path) if path else ""
        self._create = create
        self._inline = value
        self._lock = threading.Lock()
        self._cached: str | None = None

    @property
    def path(self) -> str:
        return self._path

    def value(self) -> str:
        with self._lock:
            if self._cached:
                return self._cached
            if self._inline is not None:
                self._cached = self._inline
                return self._cached
            token = self._read_file()
            if token is None and self._create:
                token = self._write_new_file()
            if token is None:
                raise BrowserBridgeError(
                    "browser_token_missing",
                    "the browser bridge pairing token file is missing; start the "
                    "bridge once or set GERALD_BROWSER_TOKEN_FILE",
                )
            self._cached = token
            return token

    def exists(self) -> bool:
        return bool(self._path) and os.path.isfile(self._path)

    def _read_file(self) -> str | None:
        if not self._path:
            return None
        try:
            with open(self._path, "r", encoding="utf-8") as handle:
                token = handle.read().strip()
        except OSError:
            return None
        return token or None

    def _write_new_file(self) -> str | None:
        token = secrets.token_urlsafe(32)  # 256 bits
        # A (re)generated token invalidates any earlier pairing: forget the
        # "has paired before" sentinel so the one-time setup guide may run once
        # again for the new token.
        sentinel = paired_once_path_for(self._path)
        if sentinel:
            try:
                os.remove(sentinel)
            except OSError:
                pass
        try:
            os.makedirs(os.path.dirname(self._path), exist_ok=True)
            with open(self._path, "w", encoding="utf-8") as handle:
                handle.write(token + "\n")
            try:
                os.chmod(self._path, 0o600)
            except OSError:  # pragma: no cover - best effort on Windows
                pass
        except OSError:
            return None
        return token

    def matches(self, candidate: object) -> bool:
        """Constant-time comparison of a supplied token against the real one."""
        if not isinstance(candidate, str):
            return False
        try:
            expected = self.value()
        except BrowserBridgeError:
            return False
        return hmac.compare_digest(expected.encode("utf-8"), candidate.encode("utf-8"))

    def __repr__(self) -> str:  # never print the token
        return f"PairingToken(path={self._path!r})"


# ---------------------------------------------------------------------------
# Session / pending request bookkeeping
# ---------------------------------------------------------------------------


@dataclass
class ExtensionSession:
    session_id: str
    ws: Any
    extension_version: str = ""
    browser: str = ""
    capabilities: tuple[str, ...] = ()
    connected_at: float = 0.0
    last_seen: float = 0.0
    hello: Mapping[str, Any] = field(default_factory=dict)

    def describe(self) -> dict[str, Any]:
        """JSON-safe session description (never includes the token)."""
        return {
            "session_id": self.session_id,
            "extension_version": self.extension_version,
            "browser": self.browser,
            "capabilities": list(self.capabilities),
            "connected_seconds": None,
        }


@dataclass
class _Pending:
    request_id: str
    method: str
    session_id: str
    future: "asyncio.Future[dict[str, Any]]"
    mutating: bool
    sent: bool = False
    dispatched_at: float = 0.0


# ---------------------------------------------------------------------------
# Bridge
# ---------------------------------------------------------------------------


class BrowserBridge:
    """Asyncio WebSocket server running in a daemon thread.

    Construct one directly (tests) or get the process-wide singleton through
    :func:`get_bridge`.
    """

    def __init__(
        self,
        *,
        token: str | None = None,
        token_file: str | None = None,
        host: str = BROWSER_HOST,
        port: int = DEFAULT_BROWSER_PORT,
        max_inflight: int = MAX_INFLIGHT,
        hello_timeout_s: float = HELLO_TIMEOUT_S,
        max_message_bytes: int = MAX_MESSAGE_BYTES,
        clock: Callable[[], float] | None = None,
        logger: logging.Logger | None = None,
    ) -> None:
        if host not in {"127.0.0.1", "localhost", "::1"}:
            raise BrowserBridgeError(
                "browser_bind_rejected",
                "the browser bridge may only bind to the loopback interface",
            )
        self.host = "127.0.0.1" if host != "::1" else host
        self._port = int(port)
        self.bound_port: int | None = None
        self._max_inflight = max(1, int(max_inflight))
        self._hello_timeout_s = max(0.1, float(hello_timeout_s))
        self._max_message_bytes = max(4096, int(max_message_bytes))
        self._clock = clock or time.monotonic
        self._log = logger or _LOGGER

        if token is not None:
            # Tests and embedders may inject a token directly; it is never read
            # from or written to disk in that case.
            self._token = PairingToken("", create=False, value=token)
        else:
            self._token = PairingToken(
                token_file
                or os.path.join(os.path.expanduser("~"), ".gerald", "browser_bridge", "token.txt")
            )

        self._loop: asyncio.AbstractEventLoop | None = None
        self._thread: threading.Thread | None = None
        self._server: Any = None
        self._ready = threading.Event()
        self._stop_requested = threading.Event()
        # `_state_lock` must exist before the Condition that wraps it.
        self._state_lock = threading.Lock()
        # Wakes waiters whenever a new session is accepted or one is dropped.
        self._session_changed = threading.Condition(self._state_lock)
        self._start_lock = threading.Lock()
        self._start_error: BrowserBridgeError | None = None

        # Shared mutable state (touched only from the loop thread, read under
        # ``_state_lock`` from caller threads).
        self._session: ExtensionSession | None = None
        self._pending: dict[str, _Pending] = {}
        self._request_counter = 0
        self._session_counter = 0
        self._generation = 0
        self._rejected_connections = 0
        # One-time pairing codes for current-browser auto-pair: code -> expiry
        # (in ``self._clock()`` seconds).  Guarded by ``_state_lock``.  Codes are
        # never logged, never returned from ``status()`` and never stored on a
        # session or in ``repr()``.
        self._pairing_codes: dict[str, float] = {}
        self._pairing_code_max_outstanding = MAX_OUTSTANDING_PAIRING_CODES

    # ------------------------------------------------------------- lifecycle
    @property
    def port(self) -> int:
        return self.bound_port or self._port

    @property
    def token_path(self) -> str:
        return self._token.path

    @property
    def is_running(self) -> bool:
        thread = self._thread
        return bool(thread and thread.is_alive() and self._loop is not None)

    @property
    def connected(self) -> bool:
        with self._state_lock:
            return self._session is not None

    # ------------------------------------------------- paired-once sentinel
    @property
    def paired_once_path(self) -> str | None:
        return paired_once_path_for(self.token_path)

    def _mark_paired_once(self) -> None:
        """Record that an extension just completed an accepted ``hello``."""
        path = self.paired_once_path
        if not path:
            return
        previous = _read_paired_once(path)
        now = time.time()
        payload = {
            "first_hello_at": previous.get("first_hello_at") or now,
            "last_hello_at": now,
        }
        _write_paired_once(path, payload)

    def _clear_paired_once(self) -> None:
        """Forget the sentinel (token rotation / rejected hello)."""
        path = self.paired_once_path
        if not path:
            return
        try:
            os.remove(path)
        except OSError:
            pass

    def has_ever_paired(self) -> bool:
        """True when this install has completed at least one accepted hello."""
        return bool(_read_paired_once(self.paired_once_path))

    def evict_zombie_sessions(self) -> bool:
        """Drop a session whose socket is provably closed (zombie) — cheap.

        ``last_seen`` alone is not evidence (an idle extension is silent), so
        this only looks at the websocket's own state: a connection object that
        reports a close code, or a non-OPEN state, is a zombie.  Returns True
        when a session was evicted.
        """
        session = self._session
        if session is None:
            return False
        ws = session.ws
        dead = False
        close_code = getattr(ws, "close_code", None)
        if close_code is not None:
            dead = True
        state = getattr(ws, "state", None)
        state_name = str(getattr(state, "name", state) or "")
        if state_name and state_name.upper() not in {"OPEN", "1"}:
            dead = True
        if not dead:
            return False
        self._drop_session(session)
        if self._session is session:
            with self._state_lock:
                if self._session is session:
                    self._session = None
        return True

    def wait_for_connected(
        self, timeout_s: float = 15.0, *, poll_ms: int = 500
    ) -> tuple[bool, int]:
        """Block (bounded) until a live extension session is connected.

        Returns ``(connected, elapsed_ms)``.  Zombie sockets are evicted first
        so a dead connection can never satisfy the wait.  Safe from any
        thread: it waits on the bridge's own condition, never on the loop.
        """
        started = time.monotonic()
        deadline = started + max(0.0, float(timeout_s))
        poll_s = max(0.02, min(float(poll_ms) / 1000.0, 1.0))
        while True:
            self.evict_zombie_sessions()
            with self._state_lock:
                if self._session is not None:
                    return True, int(round((time.monotonic() - started) * 1000.0))
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    return False, int(round((time.monotonic() - started) * 1000.0))
                try:
                    self._session_changed.wait(timeout=min(remaining, poll_s))
                except Exception:  # pragma: no cover - defensive
                    return self._session is not None, int(
                        round((time.monotonic() - started) * 1000.0)
                    )

    def session_generation(self) -> int:
        """Monotonic counter incremented every time a new session is accepted.

        Auto-pair records this *before* provisioning and then waits for it to
        advance, so it can tell a genuinely new extension connection from the
        session that was already there.
        """
        with self._state_lock:
            return self._generation

    def start(self, timeout_s: float = 10.0) -> None:
        """Start the loop thread and bind the listener (idempotent)."""
        with self._start_lock:
            if self.is_running:
                return
            # Resolve (creating when needed) before the thread starts so a
            # failure is reported synchronously and never half-starts.
            self._token.value()
            self._ready.clear()
            self._stop_requested.clear()
            self._start_error = None
            self._thread = threading.Thread(
                target=self._thread_main, name="gerald-browser-bridge", daemon=True
            )
            self._thread.start()
        if not self._ready.wait(timeout_s):
            raise BrowserBridgeError(
                "browser_bridge_timeout", "the browser bridge did not start in time"
            )
        if self._start_error is not None:
            raise self._start_error
        if not self._stop_requested.is_set() and not self.bound_port:
            raise BrowserBridgeError(
                "browser_bridge_failed", "the browser bridge failed to bind a port"
            )

    def stop(self, timeout_s: float = 5.0) -> None:
        """Stop the listener; pending calls resolve honestly (idempotent)."""
        self._stop_requested.set()
        loop = self._loop
        thread = self._thread
        if loop is not None and loop.is_running():
            try:
                asyncio.run_coroutine_threadsafe(self._shutdown_async(), loop).result(
                    timeout=timeout_s
                )
            except Exception:  # pragma: no cover - shutdown must never raise
                pass
            try:
                loop.call_soon_threadsafe(loop.stop)
            except Exception:  # pragma: no cover
                pass
        if thread is not None and thread.is_alive():
            thread.join(timeout=timeout_s)
        self._thread = None
        self._loop = None
        self._server = None
        self.bound_port = None

    # ------------------------------------------------------------- threading
    def _thread_main(self) -> None:
        loop = asyncio.new_event_loop()
        asyncio.set_event_loop(loop)
        self._loop = loop
        try:
            loop.run_until_complete(self._start_server())
            self._ready.set()
            loop.run_forever()
        except BrowserBridgeError as exc:
            self._start_error = exc
            self._ready.set()
        except OSError as exc:
            self._start_error = BrowserBridgeError(
                "browser_bind_failed", f"could not bind {self.host}:{self._port}: {exc}"
            )
            self._ready.set()
        except Exception as exc:  # pragma: no cover - defensive
            self._start_error = BrowserBridgeError(
                "browser_bridge_failed", f"{type(exc).__name__}: {exc}"
            )
            self._ready.set()
        finally:
            try:
                pending = loop.run_until_complete(self._shutdown_async())
                del pending
            except Exception:  # pragma: no cover
                pass
            try:
                loop.close()
            except Exception:  # pragma: no cover
                pass

    async def _start_server(self) -> None:
        serve = _import_websockets_serve()
        server = await serve(
            self._handle_connection,
            self.host,
            self._port,
            max_size=self._max_message_bytes,
            compression=None,
            # The pairing token authenticates the extension; Chrome extension
            # origins (`chrome-extension://<id>`) are not known in advance.
            origins=None,
            ping_interval=20,
            ping_timeout=20,
        )
        self._server = server
        sockets = getattr(server, "sockets", None) or []
        if sockets:
            self.bound_port = int(sockets[0].getsockname()[1])
        else:  # pragma: no cover - defensive
            self.bound_port = self._port if self._port else None

    async def _shutdown_async(self) -> None:
        # 1. Answer every pending request honestly before the socket goes away.
        self._fail_all_pending(
            "browser_disconnected",
            "the browser bridge shut down before the extension answered",
        )
        # 2. Close the active extension socket.
        session = self._session
        self._session = None
        if session is not None:
            try:
                await session.ws.close(code=1001, reason="bridge shutdown")
            except Exception:
                pass
        # 3. Stop listening.
        server = self._server
        self._server = None
        if server is not None:
            try:
                server.close()
                await server.wait_closed()
            except Exception:  # pragma: no cover
                pass

    # -------------------------------------------------------------- token
    def _token_matches(self, candidate: object) -> bool:
        return self._token.matches(candidate)

    def _provisioning_token(self) -> str:
        """Return the pairing token for in-package provisioning only.

        Used by :mod:`gerald_tools.browser_pairing` to seed the extension's
        ``chrome.storage.local.geraldSettings`` inside the managed profile.
        The leading underscore marks it as package-internal: it must never be
        returned from ``status()``, an envelope, a tool result, a log line or
        ``repr()``.  Raises :class:`BrowserBridgeError` when no token exists.
        """
        token = self._token.value()
        if not token:
            raise BrowserBridgeError(
                "browser_token_missing",
                "the browser bridge pairing token is empty; refusing to seed it",
            )
        return token

    # ------------------------------------------------------- pairing codes
    def _purge_pairing_codes_locked(self) -> None:
        """Drop expired pairing codes (caller holds ``_state_lock``)."""
        now = self._clock()
        expired = [code for code, expiry in self._pairing_codes.items() if expiry <= now]
        for code in expired:
            self._pairing_codes.pop(code, None)

    def issue_pairing_code(self, ttl_s: float = PAIRING_CODE_TTL_S) -> str:
        """Mint a short-lived, single-use pairing code (current-browser mode).

        The code is a 32-hex-character random string with a bounded TTL.  It is
        NOT the durable bridge token: redeeming it once over the loopback
        WebSocket handshake returns the durable token inside that handshake
        reply only.  Codes are never logged, never returned from
        :meth:`status` and never stored in a session/repr.
        """
        ttl = max(1.0, min(float(ttl_s), PAIRING_CODE_TTL_S))
        with self._state_lock:
            self._purge_pairing_codes_locked()
            # Bound the registry: drop the oldest entries (dicts keep insertion
            # order, and every code is freshly minted) before adding a new one.
            limit = max(1, int(self._pairing_code_max_outstanding))
            while len(self._pairing_codes) >= limit:
                oldest = next(iter(self._pairing_codes))
                self._pairing_codes.pop(oldest, None)
            code = secrets.token_hex(16)
            self._pairing_codes[code] = self._clock() + ttl
        return code

    def _redeem_pairing_code(self, code: object) -> bool:
        """Consume *code* if it is outstanding and unexpired (single use).

        Constant-time comparison against every stored code (no early exit on a
        length or prefix mismatch) so a caller cannot probe the registry.
        """
        if not isinstance(code, str) or not code:
            return False
        candidate = code.encode("utf-8", errors="ignore")
        matched: str | None = None
        with self._state_lock:
            self._purge_pairing_codes_locked()
            for stored in self._pairing_codes:
                if hmac.compare_digest(stored.encode("utf-8"), candidate):
                    matched = stored
            if matched is not None:
                self._pairing_codes.pop(matched, None)
        return matched is not None

    def _pairing_codes_outstanding(self) -> int:
        """Count of unexpired, unredeemed pairing codes (never the codes)."""
        with self._state_lock:
            self._purge_pairing_codes_locked()
            return len(self._pairing_codes)

    # ---------------------------------------------------------- connections
    async def _handle_connection(self, ws: Any, *_legacy: Any) -> None:
        remote = getattr(ws, "remote_address", None)
        if remote and not _is_loopback(remote[0]):
            self._rejected_connections += 1
            await _safe_close(ws, 1008, "loopback only")
            return

        try:
            raw = await asyncio.wait_for(ws.recv(), timeout=self._hello_timeout_s)
        except (asyncio.TimeoutError, Exception):
            self._rejected_connections += 1
            await _safe_close(ws, 1008, "hello timeout")
            return
        hello = _decode_json(raw)
        if not isinstance(hello, dict) or hello.get("type") != "hello":
            self._rejected_connections += 1
            await _safe_close(ws, 1008, "expected hello")
            return
        code_authenticated = False
        if "pairingCode" in hello and hello.get("pairingCode") is not None:
            # One-time pairing code (current-browser auto-pair): shorter-lived,
            # single-use, and redeemed atomically.  Only this path receives the
            # durable token back inside the loopback ``hello_ok`` reply.
            if self._redeem_pairing_code(hello.get("pairingCode")):
                code_authenticated = True
            elif not self._token_matches(hello.get("token")):
                self._rejected_connections += 1
                self._log.warning(
                    "browser bridge rejected an extension with a bad pairing code"
                )
                # A rejected hello proves an extension is installed with a stale
                # token/code: clear the sentinel so the one-time guide may open.
                self._clear_paired_once()
                await _safe_send(ws, {"type": "hello_error", "code": "bad_pairing_code"})
                await _safe_close(ws, 1008, "bad pairing code")
                return
        elif not self._token_matches(hello.get("token")):
            self._rejected_connections += 1
            self._log.warning("browser bridge rejected an extension with a bad pairing token")
            self._clear_paired_once()
            await _safe_send(ws, {"type": "hello_error", "code": "bad_token"})
            await _safe_close(ws, 1008, "bad token")
            return

        session = self._accept_session(ws, hello)
        # Accepted hello: this install is provably paired (token-free sentinel).
        self._mark_paired_once()
        reply: dict[str, Any] = {
            "type": "hello_ok",
            "sessionId": session.session_id,
            "bridgeVersion": BRIDGE_VERSION,
            "maxInflight": self._max_inflight,
        }
        if code_authenticated:
            # The durable token travels only in this one-time loopback reply to
            # the extension context that just redeemed the pairing code.
            try:
                reply["token"] = self._provisioning_token()
            except BrowserBridgeError:
                self._drop_session(session)
                await _safe_send(ws, {"type": "hello_error", "code": "token_unavailable"})
                await _safe_close(ws, 1008, "token unavailable")
                return
        try:
            await ws.send(json.dumps(reply))
        except Exception:
            self._drop_session(session)
            return

        try:
            async for raw_message in ws:
                session.last_seen = self._clock()
                self._handle_extension_frame(session, raw_message)
        except Exception:
            pass
        finally:
            self._drop_session(session)

    def _accept_session(self, ws: Any, hello: Mapping[str, Any]) -> ExtensionSession:
        """Replace any existing session with a freshly authenticated one."""
        now = self._clock()
        with self._state_lock:
            old = self._session
            self._session_counter += 1
            session = ExtensionSession(
                session_id=f"s{self._session_counter:08x}{secrets.token_hex(4)}",
                ws=ws,
                extension_version=str(hello.get("extensionVersion") or "")[:64],
                browser=str(hello.get("browser") or "")[:64],
                capabilities=tuple(
                    str(item)[:64] for item in (hello.get("capabilities") or []) or []
                )
                if isinstance(hello.get("capabilities"), (list, tuple))
                else (),
                connected_at=now,
                last_seen=now,
                hello={
                    k: v
                    for k, v in hello.items()
                    if k in {"type", "extensionVersion", "browser", "capabilities"}
                },
            )
            self._generation += 1
            self._session = session
            try:
                self._session_changed.notify_all()
            except Exception:  # pragma: no cover - defensive
                pass
        if old is not None and old.ws is not ws:
            self._fail_pending_for_session(
                old.session_id,
                "browser_disconnected",
                "a newer extension session replaced this one before it answered",
            )
            try:
                asyncio.get_running_loop().create_task(
                    _safe_close(old.ws, 1001, "replaced by a newer session")
                )
            except RuntimeError:  # pragma: no cover
                pass
        return session

    def _drop_session(self, session: ExtensionSession) -> None:
        with self._state_lock:
            if self._session is session:
                self._session = None
                try:
                    self._session_changed.notify_all()
                except Exception:  # pragma: no cover - defensive
                    pass
        self._fail_pending_for_session(
            session.session_id,
            "browser_disconnected",
            "the extension disconnected before answering",
        )

    def _handle_extension_frame(self, session: ExtensionSession, raw: Any) -> None:
        frame = _decode_json(raw)
        if not isinstance(frame, dict):
            return
        # Extension-initiated frames that are not replies are ignored: the bridge
        # never trusts unsolicited state from the browser.
        if frame.get("type") in {"pong", "heartbeat"}:
            return
        request_id = frame.get("id")
        if not isinstance(request_id, str):
            return
        with self._state_lock:
            pending = self._pending.pop(request_id, None)
        if pending is None:
            return
        if pending.session_id != session.session_id:
            return
        pending.future.set_result(_envelope_from_extension_reply(frame, pending))

    # --------------------------------------------------------------- state
    def status(self) -> dict[str, Any]:
        """Bridge/session status; never contains the pairing token."""
        with self._state_lock:
            session = self._session
            inflight = len(self._pending)
            now = self._clock()
            session_info = None
            if session is not None:
                session_info = {
                    "session_id": session.session_id,
                    "extension_version": session.extension_version,
                    "browser": session.browser,
                    "capabilities": list(session.capabilities),
                    "connected_seconds": round(max(0.0, now - session.connected_at), 1),
                }
        with self._state_lock:
            self._purge_pairing_codes_locked()
            pairing_codes_outstanding = len(self._pairing_codes)
        return {
            "running": self.is_running,
            "host": self.host,
            "port": self.port,
            "connected": session_info is not None,
            "bridge_version": BRIDGE_VERSION,
            "session": session_info,
            "inflight": inflight,
            "max_inflight": self._max_inflight,
            "token_file": self.token_path,
            "rejected_connections": self._rejected_connections,
            "session_generation": self._generation,
            # Count only: pairing codes themselves are never exposed.
            "pairing_codes_outstanding": pairing_codes_outstanding,
        }

    def wait_for_session(
        self, *, after_generation: int = 0, timeout_s: float = 20.0
    ) -> bool:
        """Block until a session newer than *after_generation* is connected.

        Returns ``True`` when a session with a higher generation is live,
        ``False`` on timeout.  Bounded and safe to call from the tool thread:
        it waits on the bridge's own condition variable, never on the loop.
        """
        deadline = time.monotonic() + max(0.0, float(timeout_s))
        with self._state_lock:
            while True:
                if self._session is not None and self._generation > after_generation:
                    return True
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    return False
                self._session_changed.wait(timeout=min(remaining, 0.25))

    def _fail_all_pending(self, code: str, message: str) -> None:
        with self._state_lock:
            pending = list(self._pending.values())
            self._pending.clear()
        for item in pending:
            self._resolve_failure(item, code, message)

    def _fail_pending_for_session(self, session_id: str, code: str, message: str) -> None:
        with self._state_lock:
            ids = [
                rid for rid, item in self._pending.items() if item.session_id == session_id
            ]
            pending = [self._pending.pop(rid) for rid in ids]
        for item in pending:
            self._resolve_failure(item, code, message)

    def _resolve_failure(self, item: _Pending, code: str, message: str) -> None:
        if item.future.done():
            return
        if item.sent:
            sent: bool | str = "unknown"
            may_have_run = item.mutating
        else:
            sent = False
            may_have_run = False
        item.future.set_result(
            error_envelope(code, message, sent=sent, may_have_run=may_have_run)
        )

    # -------------------------------------------------------------- request
    def request_sync(
        self,
        method: str,
        params: Mapping[str, Any] | None = None,
        *,
        timeout_s: float = DEFAULT_REQUEST_TIMEOUT_S,
    ) -> dict[str, Any]:
        """Send one command to the connected extension and wait for its reply.

        Returns the daemon envelope: ``{"ok": True, "result": {...}}`` or
        ``{"ok": False, "error": {"code", "message", "sent", "may_have_run"}}``.
        Never raises for transport problems — every failure is an envelope.
        """
        if method not in ALL_METHODS:
            return error_envelope(
                "invalid_argument", f"unknown browser bridge method: {method!r}", sent=False
            )
        timeout_s = max(0.1, float(timeout_s))
        if method == "wait_for":
            # The extension's own wait budget sits inside our request budget.
            timeout_s = min(timeout_s, 65.0)
        if not self.is_running:
            return error_envelope(
                "browser_not_connected",
                "the browser bridge is not running (no browser extension can be reached)",
                sent=False,
            )
        loop = self._loop
        if loop is None or not loop.is_running():
            return error_envelope(
                "browser_not_connected", "the browser bridge event loop is not running", sent=False
            )
        future = asyncio.run_coroutine_threadsafe(
            self._dispatch(method, dict(params or {}), timeout_s), loop
        )
        try:
            return future.result(timeout=timeout_s + 5.0)
        except Exception as exc:  # pragma: no cover - defensive
            return error_envelope(
                "browser_bridge_error", f"{type(exc).__name__}: {exc}", sent=False
            )

    async def _dispatch(
        self, method: str, params: dict[str, Any], timeout_s: float
    ) -> dict[str, Any]:
        mutating = method in MUTATING_METHODS
        with self._state_lock:
            session = self._session
            if session is None:
                return error_envelope(
                    "browser_not_connected",
                    "no browser extension is connected to the Gerald bridge; open the "
                    "extension popup and pair it with the token file",
                    sent=False,
                )
            if len(self._pending) >= self._max_inflight:
                return error_envelope(
                    "browser_busy",
                    f"the browser bridge already has {self._max_inflight} commands in flight",
                    sent=False,
                )
            self._request_counter += 1
            request_id = f"{session.session_id}-{self._request_counter}"
            pending = _Pending(
                request_id=request_id,
                method=method,
                session_id=session.session_id,
                future=self._loop.create_future(),  # type: ignore[union-attr]
                mutating=mutating,
            )
            self._pending[request_id] = pending

        frame = {
            "id": request_id,
            "method": method,
            "tool": f"browser_{method}",
            "params": params,
            "deadlineMs": int(timeout_s * 1000),
        }
        try:
            await session.ws.send(json.dumps(frame, ensure_ascii=False, default=str))
        except Exception as exc:
            with self._state_lock:
                self._pending.pop(request_id, None)
            if not pending.future.done():
                pending.future.cancel()
            return error_envelope(
                "browser_send_failed",
                f"could not send the command to the extension: {type(exc).__name__}",
                sent="unknown",
                may_have_run=mutating,
            )
        pending.sent = True
        pending.dispatched_at = self._clock()

        try:
            reply = await asyncio.wait_for(pending.future, timeout=timeout_s)
        except asyncio.TimeoutError:
            with self._state_lock:
                self._pending.pop(request_id, None)
            return error_envelope(
                "browser_timeout",
                f"the chrome extension did not answer browser_{method} within "
                f"{round(timeout_s, 1)}s",
                sent="unknown",
                may_have_run=mutating,
            )
        except asyncio.CancelledError:  # pragma: no cover - bridge shutdown
            with self._state_lock:
                self._pending.pop(request_id, None)
            return error_envelope(
                "browser_cancelled",
                "the browser command was cancelled while waiting for an answer",
                sent="unknown",
                may_have_run=mutating,
            )
        finally:
            with self._state_lock:
                self._pending.pop(request_id, None)
        return reply


def _envelope_from_extension_reply(frame: Mapping[str, Any], pending: _Pending) -> dict[str, Any]:
    """Normalise an extension reply into the daemon envelope."""
    ok = frame.get("ok")
    if ok is True:
        result = frame.get("result")
        return ok_envelope(result if isinstance(result, Mapping) else {"value": result})
    raw_error = frame.get("error")
    if isinstance(raw_error, Mapping):
        code = str(raw_error.get("code") or "browser_error")[:80]
        message = str(raw_error.get("message") or "the browser extension reported an error")[:600]
        sent = raw_error.get("sent", True)
        if sent not in (True, False, "unknown"):
            sent = True
        may_have_run = raw_error.get("may_have_run")
        if not isinstance(may_have_run, bool):
            may_have_run = pending.mutating and sent != False  # noqa: E712
    else:
        code = "browser_error"
        message = str(raw_error or "the browser extension reported an error")[:600]
        sent = True
        may_have_run = pending.mutating
    return error_envelope(code, message, sent=sent, may_have_run=may_have_run)


def _decode_json(raw: Any) -> Any:
    if isinstance(raw, (bytes, bytearray)):
        try:
            raw = raw.decode("utf-8")
        except UnicodeDecodeError:
            return None
    if not isinstance(raw, str):
        return None
    if len(raw) > MAX_MESSAGE_BYTES * 2:  # pragma: no cover - guarded by max_size
        return None
    try:
        return json.loads(raw)
    except (ValueError, TypeError):
        return None


def _is_loopback(host: Any) -> bool:
    if not isinstance(host, str):
        return False
    return host in {"127.0.0.1", "::1", "localhost"} or host.startswith("127.")


async def _safe_close(ws: Any, code: int, reason: str) -> None:
    try:
        await ws.close(code=code, reason=reason)
    except Exception:
        pass


async def _safe_send(ws: Any, payload: Mapping[str, Any]) -> None:
    try:
        await ws.send(json.dumps(payload))
    except Exception:
        pass


def _import_websockets_serve():
    """Return the ``websockets`` server entry point for the installed version.

    websockets >= 13 exposes ``websockets.asyncio.server.serve`` with a
    one-argument handler; websockets 12 only has the legacy ``serve`` whose
    handler receives ``(ws, path)``.  Our handler accepts ``*args`` so either
    signature works.
    """
    try:
        from websockets.asyncio.server import serve  # type: ignore

        return serve
    except Exception:
        pass
    try:
        from websockets import serve  # type: ignore

        return serve
    except Exception as exc:  # pragma: no cover - dependency missing
        raise BrowserBridgeError(
            "dependency_missing",
            f"the 'websockets' package is required for browser tools: {exc}",
        ) from exc


# ---------------------------------------------------------------------------
# Process-wide bridge registry
# ---------------------------------------------------------------------------

_BRIDGES: dict[tuple[str, int, str], BrowserBridge] = {}
_BRIDGES_LOCK = threading.Lock()


def get_bridge(config: PolicyConfig) -> BrowserBridge:
    """Return the process-wide bridge for *config* (started lazily)."""
    if not config.browser_enabled:
        raise BrowserBridgeError(
            "browser_disabled",
            "browser tools are disabled (GERALD_BROWSER_DISABLE is set)",
        )
    port = int(config.browser_port)
    token_path = os.path.abspath(config.browser_token_path())
    key = (BROWSER_HOST, port, token_path)
    with _BRIDGES_LOCK:
        bridge = _BRIDGES.get(key)
        if bridge is None:
            bridge = BrowserBridge(token_file=token_path, host=BROWSER_HOST, port=port)
            _BRIDGES[key] = bridge
    bridge.start()
    return bridge


def lookup_bridge(config: PolicyConfig) -> BrowserBridge | None:
    """Return the bridge for *config* only when one is already running."""
    key = (BROWSER_HOST, int(config.browser_port), os.path.abspath(config.browser_token_path()))
    with _BRIDGES_LOCK:
        bridge = _BRIDGES.get(key)
    if bridge is not None and bridge.is_running:
        return bridge
    return None


def stop_all_bridges() -> None:
    """Stop and forget every bridge (used by tests and daemon shutdown)."""
    with _BRIDGES_LOCK:
        bridges = list(_BRIDGES.values())
        _BRIDGES.clear()
    for bridge in bridges:
        try:
            bridge.stop()
        except Exception:  # pragma: no cover - shutdown must never raise
            pass


__all__ = [
    "ALL_METHODS",
    "BRIDGE_VERSION",
    "BrowserBridge",
    "BrowserBridgeError",
    "DEFAULT_REQUEST_TIMEOUT_S",
    "ExtensionSession",
    "HELLO_TIMEOUT_S",
    "MAX_INFLIGHT",
    "MAX_MESSAGE_BYTES",
    "MAX_OUTSTANDING_PAIRING_CODES",
    "MUTATING_METHODS",
    "PAIRED_ONCE_FILENAME",
    "PAIRING_CODE_TTL_S",
    "PairingToken",
    "READ_ONLY_METHODS",
    "SILENT_SOURCES",
    "SILENT_SOURCE_CALL",
    "SILENT_SOURCE_ENV",
    "SILENT_SOURCE_SESSION",
    "error_envelope",
    "get_session_silent_override",
    "resolve_browser_silent",
    "resolve_browser_silent_with_source",
    "set_session_silent_override",
    "get_bridge",
    "lookup_bridge",
    "ok_envelope",
    "paired_once_path_for",
    "stop_all_bridges",
]
