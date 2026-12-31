"""Pairing of the Gerald browser extension (current browser by default).

``ensure_paired`` has two targets, selected by ``GERALD_BROWSER_TARGET``:

**current** (the default, :data:`REASON_CURRENT_BROWSER_NOT_PAIRED` path)
    Drive the user's **current/default browser**.  Chrome 136+ ignores
    ``--remote-debugging-port`` for the default profile, and extensions cannot
    be installed silently into a normal profile, so this mode never launches a
    browser, never inspects executables, never opens CDP, never loads/unpacks
    an extension and never seeds storage.  It only starts/reuses the loopback
    :mod:`gerald_tools.browser_bridge`, waits briefly
    (:data:`CURRENT_BROWSER_WAIT_S`) for the Gerald extension already installed
    in the user's own browser to say hello, and reports ``paired``.  If nothing
    connects it reports ``current_browser_not_paired`` with a one-time
    manual-install hint (``chrome://extensions`` -> Developer mode -> Load
    unpacked -> Save & connect).  No failure cooldown is recorded or served in
    this mode: the user can load/connect the extension at any time.

**managed** (explicit fallback, ``GERALD_BROWSER_TARGET=managed``)
    The legacy provisioning path against a dedicated Gerald profile:

    1. Start/reuse the loopback :mod:`gerald_tools.browser_bridge`.
    2. Locate a Chromium-family executable (Chrome first, Edge as fallback).
    3. Launch it with ``--user-data-dir=<dedicated profile>``,
       ``--remote-debugging-port=<port>``,
       ``--remote-debugging-address=127.0.0.1`` and
       ``--enable-unsafe-extension-debugging`` (required by Chrome 137+ before
       the CDP ``Extensions`` domain is exposed).
    4. Call CDP ``Extensions.loadUnpacked`` with the stable ``browser_extension``
       folder (never a copy), after pruning every other Gerald-family unpacked
       extension in the managed profile (``Extensions.getExtensions`` +
       ``Extensions.uninstall``).  Two Gerald copies with their own storage both
       auto-connect and replace each other's bridge session, which loses pending
       reads.
    5. Seed ``chrome.storage.local.geraldSettings`` inside the extension's
       service worker with the bridge token, port and ``autoConnect: true``.
    6. Wait for a **new** bridge session and report it.

Security properties
-------------------

* In current mode nothing is launched, probed or written at all.  In managed
  mode only the dedicated Gerald profile is ever launched or attached to: a
  listener on the CDP port that is *not* provably Gerald's managed profile is
  never attached to — the next port is tried instead.
* The pairing token is read from :class:`BrowserBridge` through the narrow
  in-package ``_provisioning_token()`` accessor and is only ever written into
  the managed profile's extension storage over loopback CDP (current mode never
  reads it).  It never enters the result dict, a hint, a log line, an exception
  message or ``repr()``.
* Nothing here writes the token into the extension source/bundle.
* The kill switch (``chrome.storage.session.geraldState.paused``) is preserved:
  seeding only touches ``chrome.storage.local``, never ``session`` storage.
* Attempts are serialized by a module lock and re-checked after acquiring it, so
  concurrent tool calls can never spawn two browsers.  In managed mode a short
  failure cooldown keeps a broken environment from spawning a browser on every
  single tool call; it is bypassed when a browser for the managed profile is
  already running (or a managed CDP listener appeared), so a slow first launch
  is picked up instead of being hidden behind the cooldown, and a starting
  managed browser is never launched a second time.
* Every attempt writes a bounded, **token-safe** JSONL diagnostic trail to
  ``%LOCALAPPDATA%\\Gerald\\audit\\browser_autopair.jsonl``
  (``GERALD_BROWSER_PAIR_LOG``, disabled with ``GERALD_AUDIT_DISABLE``).  The
  path is reported as ``pair_log_path`` in the result; log write failures never
  break pairing.
"""

from __future__ import annotations

import json
import logging
import os
import socket
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request
from typing import Any, Callable, Iterable, Mapping, Sequence

from . import browser_bridge
from . import browser_setup
from .audit import append_jsonl, utc_now_iso
from .policy import (
    BROWSER_TARGET_CURRENT,
    BROWSER_TARGET_MANAGED,
    DEFAULT_BROWSER_CDP_PORT,
    PolicyConfig,
    normalize_browser_target,
    redact_text,
)

_LOGGER = logging.getLogger("gerald.browser_pairing")
_LOGGER.addHandler(logging.NullHandler())

#: Outcome when the extension was already connected before we did anything.
OUTCOME_ALREADY_CONNECTED = "already_connected"
OUTCOME_PAIRED = "paired"
OUTCOME_DISABLED = "disabled"
OUTCOME_FAILED = "failed"

#: True-ish outcomes (anything else means pairing did not happen).
SUCCESS_OUTCOMES: frozenset[str] = frozenset({OUTCOME_ALREADY_CONNECTED, OUTCOME_PAIRED})
#: How long to wait after ``loadUnpacked`` for a kept-profile extension to
#: reconnect on its own before we seed ``geraldSettings`` anyway.
SESSION_WAIT_AFTER_LOAD_S = 2.0

#: Failure codes (also used as ``reason`` in the result dict).
REASON_AUTO_PAIR_DISABLED = "auto_pair_disabled"
REASON_BROWSER_DISABLED = "browser_disabled"
REASON_BROWSER_NOT_FOUND = "browser_not_found"
REASON_EXTENSION_NOT_FOUND = "extension_not_found"
REASON_CDP_PORT_IN_USE = "cdp_port_in_use"
REASON_CDP_UNREACHABLE = "cdp_unreachable"
REASON_UNSUPPORTED_CHROME = "unsupported_chrome"
REASON_LOAD_FAILED = "load_failed"
REASON_EXTENSION_WORKER_NOT_FOUND = "extension_worker_not_found"
REASON_SEED_FAILED = "seed_failed"
REASON_CONNECT_TIMEOUT = "connect_timeout"
REASON_BRIDGE_UNAVAILABLE = "bridge_unavailable"
REASON_LAUNCH_FAILED = "launch_failed"
#: Default (current-browser) mode: no Gerald extension is connected from the
#: user's own browser.  Nothing is launched; the user installs/loads the
#: extension there once.
REASON_CURRENT_BROWSER_NOT_PAIRED = "current_browser_not_paired"

#: How long current-browser mode waits for an installed extension to connect
#: before reporting ``current_browser_not_paired`` (bounded by the attempt
#: budget).  No browser is ever launched in this mode.
CURRENT_BROWSER_WAIT_S = 2.5
#: Longer bounded wait used when the one-time setup helper was just opened: the
#: installed extension needs a moment to see the loopback guide URL, redeem the
#: one-time pairing code and say hello.  Still capped by the attempt budget.
CURRENT_BROWSER_SETUP_WAIT_S = 8.0

#: Bounded reconnect wait for an install that has paired at least once
#: (``paired_once.json`` sentinel): the extension is installed but the bridge
#: session dropped, so we wait for it to reconnect before giving up.  Capped by
#: ``GERALD_BROWSER_AUTO_PAIR_TIMEOUT_S - 5`` and at most 30 s.
RECONNECT_WAIT_S = 15.0
#: Poll interval inside the reconnect wait.
RECONNECT_POLL_MS = 500

#: How long a failed attempt is remembered before another one is allowed.
FAILURE_COOLDOWN_S = 8.0

#: In-process cooldown for the one-time setup assistant: it is opened at most
#: once per window in current-browser mode so repeated tool calls never spam
#: the user's desktop with guides/tabs.
SETUP_ASSIST_COOLDOWN_S = 120.0

#: Reason reported when an already-paired install's bridge is reconnecting.
REASON_BROWSER_RECONNECTING = "browser_reconnecting"

#: Safe setup-assist keys merged into a pairing result (projected by
#: ``gerald_tools.browser._auto_pair_view``).
_SETUP_RESULT_KEYS: tuple[str, ...] = (
    "setup_opened",
    "setup_guide_path",
    "setup_error",
    "setup",
)

#: Timeouts for the individual CDP steps (bounded; the whole attempt is capped
#: by ``timeout_s``).
_CDP_CALL_TIMEOUT_S = 6.0
_CDP_POLL_INTERVAL_S = 0.25
_LAUNCH_SETTLE_S = 0.4

#: Whole-attempt ceiling even when a caller passes a larger ``timeout_s``.
MAX_ATTEMPT_BUDGET_S = 30.0
#: Short ``Extensions.getExtensions`` timeout used while *identifying* a
#: listener.  A foreign or half-started browser must not eat 6s per port.
_OWNERSHIP_CDP_TIMEOUT_S = 1.5
#: Give up scanning the candidate CDP port span after this long: a safe launch
#: port found early is used instead of probing all 16 ports.
_PORT_SCAN_BUDGET_S = 4.0
#: Cap on how long the *ownership* phase (port scan + reuse proof) may take.
_OWNERSHIP_BUDGET_S = 7.0
#: Post-launch window for Chrome's DevTools endpoint to answer.  Chrome on a
#: cold profile can need 10-15s; the attempt budget still caps the whole run.
_POST_LAUNCH_WAIT_S = 20.0
#: After this much time on a reused/default port with a managed process alive
#: but no DevTools yet, check whether that process is also listening on another
#: candidate port (the profile keeps its first port in ``DevToolsActivePort``).
_ALT_PORT_CHECK_AFTER_S = 5.0
#: Time reserved after the CDP endpoint is ready for extension load, seeding
#: and the bridge hello, so a slow endpoint never starves the real work.
_RESERVED_AFTER_CDP_S = 6.0
#: Bounded stage records per diagnostic log file (the file is rotated once).
_PAIR_LOG_MAX_BYTES = 2 * 1024 * 1024
#: Keys that must never reach the diagnostic log, at any nesting depth.
_LOG_SECRET_KEYS = frozenset(
    {
        "token",
        "pairing_token",
        "geraldsettings",
        "gerald_settings",
        "settings",
        "authorization",
        "cookie",
        "cookies",
        "password",
        "passwd",
        "secret",
        "credential",
        "credentials",
        "pairing_code",
        "pairingcode",
        "pairing-code",
        "gerald-pair",
        "code",
    }
)

_HINTS: dict[str, str] = {
    REASON_BROWSER_RECONNECTING: (
        "the Gerald Browser extension has paired here before but is not "
        "connected right now; it is reconnecting — retry, or call browser_setup "
        "to re-pair"
    ),
    REASON_AUTO_PAIR_DISABLED: (
        "automatic pairing is turned off (GERALD_BROWSER_AUTO_PAIR=0); load the "
        "Gerald extension manually and paste the pairing token from the token "
        "file shown by browser_status"
    ),
    REASON_CURRENT_BROWSER_NOT_PAIRED: (
        "the Gerald Browser extension is not connected in the current/default "
        "browser; load it there once (chrome://extensions, Developer mode, Load "
        "unpacked) and press Save & connect; Gerald will not create a separate "
        "browser profile"
    ),
    REASON_BROWSER_DISABLED: (
        "browser tools are disabled (GERALD_BROWSER_DISABLE is set)"
    ),
    REASON_BROWSER_NOT_FOUND: (
        "no Chrome or Edge executable was found; install Chrome or set "
        "GERALD_BROWSER_EXECUTABLE to the browser path"
    ),
    REASON_EXTENSION_NOT_FOUND: (
        "the Gerald browser extension folder (browser_extension/manifest.json) "
        "was not found; set GERALD_BROWSER_EXTENSION_DIR"
    ),
    REASON_CDP_PORT_IN_USE: (
        "every candidate remote-debugging port is used by another browser or "
        "process; close it or set GERALD_BROWSER_CDP_PORT"
    ),
    REASON_CDP_UNREACHABLE: (
        "the managed browser was launched but its DevTools endpoint did not "
        "answer; close other Chrome windows started with the same profile and "
        "try again"
    ),
    REASON_UNSUPPORTED_CHROME: (
        "this Chromium build refuses the CDP Extensions domain; update Chrome "
        "to 137 or newer, or load the Gerald extension manually"
    ),
    REASON_LOAD_FAILED: (
        "the managed browser could not load the Gerald extension; check that "
        "the browser_extension folder is readable and has a valid manifest.json"
    ),
    REASON_EXTENSION_WORKER_NOT_FOUND: (
        "the Gerald extension loaded but its service worker never started; try "
        "again"
    ),
    REASON_SEED_FAILED: (
        "the Gerald extension was loaded but its pairing settings could not be "
        "written; try again or pair manually from the extension popup"
    ),
    REASON_CONNECT_TIMEOUT: (
        "the managed browser was launched and the extension loaded, but it did "
        "not connect to the bridge before the timeout; try again"
    ),
    REASON_BRIDGE_UNAVAILABLE: (
        "the browser bridge could not be started; check the Gerald daemon log"
    ),
    REASON_LAUNCH_FAILED: (
        "the managed browser process could not be started; check "
        "GERALD_BROWSER_EXECUTABLE"
    ),
}

# ---------------------------------------------------------------------------
# Module state: serialization + failure cooldown
# ---------------------------------------------------------------------------

_STATE_LOCK = threading.Lock()
_PAIR_LOCK = threading.Lock()
#: `(monotonic_ts, reason)` of the last failed attempt (short cooldown).
_LAST_FAILURE: tuple[float, str] | None = None
#: Test seam: an explicit sentinel path (``None`` derives it from the token).
_PAIRED_ONCE_PATH_OVERRIDE: str | None = None
#: `(monotonic_ts, cdp_port)` of a successful attempt (fast path).
_LAST_SUCCESS: tuple[float, int] | None = None
#: Monotonic timestamp of the last automatic setup-assistant opening.
_LAST_SETUP_ASSIST: float | None = None


def reset_auto_pair_state() -> None:
    """Forget serialization/cooldown state (used by tests)."""
    global _LAST_FAILURE, _LAST_SUCCESS, _LAST_SETUP_ASSIST
    with _STATE_LOCK:
        _LAST_FAILURE = None
        _LAST_SUCCESS = None
        _LAST_SETUP_ASSIST = None


def set_paired_once_path(path: str | None) -> None:
    """Test seam: force the sentinel path (``None`` restores the token dir)."""
    global _PAIRED_ONCE_PATH_OVERRIDE
    _PAIRED_ONCE_PATH_OVERRIDE = path


def reset_setup_assist_state() -> None:
    """Forget the setup-assistant cooldown (used by tests)."""
    global _LAST_SETUP_ASSIST
    with _STATE_LOCK:
        _LAST_SETUP_ASSIST = None


def _monotonic() -> float:
    return time.monotonic()


# ---------------------------------------------------------------------------
# "This install has paired at least once" sentinel
#
# Stored next to the pairing token file as ``paired_once.json``.  It carries
# ONLY timestamps — never the token, never token-derived material — and it is
# the only thing the reconnect wait path consults: a previously-paired install
# must never be sent back through the one-time setup guide just because its
# bridge socket dropped.
# ---------------------------------------------------------------------------


def paired_once_path(config: PolicyConfig | None = None) -> str | None:
    """Sentinel file path next to the token file (``None`` when unknown).

    The ``set_paired_once_path`` test seam wins over the config-derived path:
    a configured token file must never leak the developer machine's real
    ``paired_once.json`` into a test.  Outside tests the override is ``None``
    and the sentinel sits next to the token file as before.
    """
    if _PAIRED_ONCE_PATH_OVERRIDE is not None:
        return _PAIRED_ONCE_PATH_OVERRIDE
    token_path: str | None = None
    if config is not None:
        try:
            token_path = config.browser_token_path()
        except Exception:
            token_path = None
    if not token_path:
        return None
    return browser_bridge.paired_once_path_for(token_path)


def has_ever_paired(config: PolicyConfig | None = None) -> bool:
    """True when an extension has completed at least one accepted ``hello``."""
    path = paired_once_path(config)
    if not path:
        return False
    return bool(browser_bridge._read_paired_once(path))


def mark_paired_once(config: PolicyConfig | None = None) -> None:
    """Record an accepted hello (atomic tmp+replace, token-free, best effort)."""
    path = paired_once_path(config)
    if not path:
        return
    previous = browser_bridge._read_paired_once(path)
    now = time.time()
    browser_bridge._write_paired_once(
        path,
        {"first_hello_at": previous.get("first_hello_at") or now, "last_hello_at": now},
    )


def clear_paired_once(config: PolicyConfig | None = None) -> None:
    """Forget the sentinel (token rotation or a rejected hello)."""
    path = paired_once_path(config)
    if not path:
        return
    try:
        os.remove(path)
    except OSError:
        pass


def _reconnect_wait_budget(config: PolicyConfig) -> float:
    """Bounded reconnect-wait budget (honours the auto-pair timeout)."""
    try:
        budget = float(config.browser_auto_pair_timeout())
    except Exception:
        budget = 30.0
    return max(0.0, min(RECONNECT_WAIT_S, budget - 5.0, 30.0))


def wait_for_bridge_connected(
    config: PolicyConfig,
    bridge: Any = None,
    *,
    timeout_s: float | None = None,
    poll_ms: int = RECONNECT_POLL_MS,
) -> dict[str, Any]:
    """Wait (bounded) for an already-paired extension to reconnect.

    Never acquires the pairing lock, never touches ``_LAST_FAILURE``, never
    reads or returns the token and never opens the setup helper.  Returns
    ``{connected, waited, elapsed_ms, polls}`` where ``connected`` means a live
    (non-zombie) session is connected now.
    """
    started = _monotonic()
    budget = _reconnect_wait_budget(config) if timeout_s is None else max(0.0, float(timeout_s))
    target = bridge if bridge is not None else _lookup_bridge(config)
    if target is None:
        target = _resolve_bridge(config)
    if target is None:
        return {
            "connected": False,
            "waited": False,
            "elapsed_ms": _elapsed_ms(started),
            "polls": 0,
            "reason": REASON_BRIDGE_UNAVAILABLE,
        }
    if budget <= 0:
        return {
            "connected": bool(_bridge_connected(target)),
            "waited": False,
            "elapsed_ms": _elapsed_ms(started),
            "polls": 0,
        }
    waiter = getattr(target, "wait_for_connected", None)
    if callable(waiter):
        connected, waited_ms = waiter(budget, poll_ms=poll_ms)
        return {
            "connected": bool(connected),
            "waited": True,
            "elapsed_ms": _elapsed_ms(started),
            "polls": max(1, int(round(max(0, waited_ms) / max(1, poll_ms)))),
        }
    # Fallback for a bridge double without ``wait_for_connected``: poll the
    # documented ``status()`` surface.
    deadline = started + budget
    poll_s = max(0.02, min(poll_ms / 1000.0, 1.0))
    polls = 0
    while True:
        polls += 1
        if _bridge_connected(target):
            return {
                "connected": True,
                "waited": True,
                "elapsed_ms": _elapsed_ms(started),
                "polls": polls,
            }
        if _monotonic() >= deadline:
            return {
                "connected": False,
                "waited": True,
                "elapsed_ms": _elapsed_ms(started),
                "polls": polls,
            }
        time.sleep(min(poll_s, max(0.0, deadline - _monotonic())))


def _get_failure() -> tuple[float, str] | None:
    with _STATE_LOCK:
        return _LAST_FAILURE


def _set_failure(reason: str) -> None:
    global _LAST_FAILURE
    with _STATE_LOCK:
        _LAST_FAILURE = (float(_monotonic()), str(reason))


def _clear_failure() -> None:
    global _LAST_FAILURE
    with _STATE_LOCK:
        _LAST_FAILURE = None


def _last_success() -> int | None:
    with _STATE_LOCK:
        if _LAST_SUCCESS is None:
            return None
        return _LAST_SUCCESS[1]


def _record_success(port: int) -> None:
    global _LAST_SUCCESS
    with _STATE_LOCK:
        _LAST_SUCCESS = (float(_monotonic()), int(port))


# ---------------------------------------------------------------------------
# Result helpers (never carry the token)
# ---------------------------------------------------------------------------


def _base_result(elapsed_ms: int) -> dict[str, Any]:
    return {"auto_paired": False, "outcome": OUTCOME_FAILED, "elapsed_ms": elapsed_ms}


def _with_details(
    result: dict[str, Any],
    *,
    browser: str | None = None,
    profile_dir: str | Mapping[str, Any] | None = None,
    extension_dir: str | Mapping[str, Any] | None = None,
    cdp_port: int | Mapping[str, Any] | None = None,
    extension_id: str | Mapping[str, Any] | None = None,
    pair_log_path: str | Mapping[str, Any] | None = None,
) -> dict[str, Any]:
    """Attach optional, model-safe detail keys (skip ``None``)."""
    details = {
        "browser": browser,
        "profile_dir": profile_dir,
        "extension_dir": extension_dir,
        "cdp_port": cdp_port,
        "extension_id": extension_id,
        "pair_log_path": pair_log_path,
    }
    for key, value in details.items():
        if value is not None:
            result[key] = value
    return result


def _fail(elapsed_ms: int, reason: str, hint: str | None = None) -> dict[str, Any]:
    result = _base_result(elapsed_ms)
    result["outcome"] = OUTCOME_FAILED
    result["reason"] = reason
    result["hint"] = hint or _HINTS.get(reason, "automatic pairing failed")
    return result


def _disabled(elapsed_ms: int) -> dict[str, Any]:
    result = _base_result(elapsed_ms)
    result["outcome"] = OUTCOME_DISABLED
    result["reason"] = REASON_AUTO_PAIR_DISABLED
    result["hint"] = _HINTS[REASON_AUTO_PAIR_DISABLED]
    return result


# ---------------------------------------------------------------------------
# Token-safe diagnostic log
#
# A persistent JSONL trail (``%LOCALAPPDATA%\Gerald\audit\browser_autopair.jsonl``)
# is what makes a failed live pairing debuggable after the fact.  It is written
# through :func:`gerald_tools.audit.append_jsonl`, so a log write can never break
# pairing, and every record goes through :func:`_log_sanitize`, which drops
# secret-named keys, redacts secret-shaped strings and clips long values.
# ---------------------------------------------------------------------------


def _log_sanitize(value: Any, *, depth: int = 0) -> Any:
    """Return a JSON-safe, bounded, secret-free copy of *value*."""
    if depth > 3:
        return "..."
    if value is None or isinstance(value, (bool, int, float)):
        return value
    if isinstance(value, str):
        return redact_text(value)[:400]
    if isinstance(value, Mapping):
        clean: dict[str, Any] = {}
        for key in list(value)[:24]:
            name = str(key)
            if name.lower() in _LOG_SECRET_KEYS:
                continue
            clean[name[:60]] = _log_sanitize(value[key], depth=depth + 1)
        return clean
    if isinstance(value, (list, tuple)):
        return [_log_sanitize(item, depth=depth + 1) for item in list(value)[:24]]
    return redact_text(str(value))[:200]


class _PairingLog:
    """Per-attempt diagnostic recorder; a no-op when logging is off."""

    def __init__(self, path: str | None) -> None:
        self.path = path
        self.records = 0
        if self.path:
            # Keep the file bounded: one rotation per oversized log.
            try:
                if os.path.getsize(self.path) > _PAIR_LOG_MAX_BYTES:
                    os.replace(self.path, self.path + ".1")
            except Exception:
                pass

    def stage(self, event: str, **fields: Any) -> None:
        if not self.path:
            return
        record: dict[str, Any] = {"ts": utc_now_iso(), "event": str(event)[:60]}
        for key, value in fields.items():
            if str(key).lower() in _LOG_SECRET_KEYS:
                continue
            record[str(key)[:60]] = _log_sanitize(value)
        if append_jsonl(self.path, record):
            self.records += 1


def _context(config: PolicyConfig, key: str) -> Any:
    """Read a config attribute without ever raising."""
    try:
        return getattr(config, key)
    except Exception:
        return None


def _pair_log_path(config: PolicyConfig) -> str | None:
    """Absolute diagnostic log path for *config* (``None`` when disabled)."""
    try:
        path = config.browser_pair_log()
    except Exception:
        return None
    return path or None


def _open_log(config: PolicyConfig) -> _PairingLog:
    return _PairingLog(_pair_log_path(config))


# ---------------------------------------------------------------------------
# Seams (injected in tests; real implementations below)
# ---------------------------------------------------------------------------

#: ``launch(argv, env) -> handle``; the handle is only used for logging.
Launcher = Callable[[Sequence[str], Mapping[str, str]], Any]
#: ``http_get_json(url, timeout_s) -> (status, payload)``; ``None`` on error.
HttpGetter = Callable[[str, float], tuple[int, Any] | None]
#: ``cdp_call(ws_url, messages, timeout_s) -> list[dict]``.
CdpCall = Callable[[str, Sequence[Mapping[str, Any]], float], list[dict[str, Any]]]
#: ``cdp_session_call(ws_url, target_id, messages, timeout_s) -> info dict``.
#: Opens **one** WebSocket, attaches to *target_id* (``flatten: true``) and
#: routes *messages* on that attachment's ``sessionId`` over the same socket.
CdpSessionCall = Callable[[str, str, Sequence[Mapping[str, Any]], float], dict[str, Any]]
#: ``listener_owner(port) -> (pid, cmdline)`` or ``None`` when unknown.
ListenerOwner = Callable[[int], tuple[int | None, tuple[str, ...]] | None]
#: ``process_lister() -> [(pid, cmdline), ...]`` for every live process.
ProcessLister = Callable[[], list[tuple[int, tuple[str, ...]]]]

_LAUNCHER: Launcher | None = None
_HTTP_GETTER: HttpGetter | None = None
_CDP_CALL: CdpCall | None = None
_CDP_SESSION_CALL: CdpSessionCall | None = None
_LISTENER_OWNER: ListenerOwner | None = None
_PORT_FREE: Callable[[int], bool] | None = None
_PROCESS_LISTER: ProcessLister | None = None


def set_pairing_seams(
    *,
    launcher: Launcher | None = None,
    http_getter: HttpGetter | None = None,
    cdp_call: CdpCall | None = None,
    cdp_session_call: CdpSessionCall | None = None,
    listener_owner: ListenerOwner | None = None,
    port_free: Callable[[int], bool] | None = None,
    process_lister: ProcessLister | None = None,
) -> None:
    """Inject fakes for unit tests (``None`` restores the real seams)."""
    global _LAUNCHER, _HTTP_GETTER, _CDP_CALL, _CDP_SESSION_CALL, _LISTENER_OWNER
    global _PORT_FREE, _PROCESS_LISTER
    _LAUNCHER = launcher
    _HTTP_GETTER = http_getter
    _CDP_CALL = cdp_call
    _CDP_SESSION_CALL = cdp_session_call
    _LISTENER_OWNER = listener_owner
    _PORT_FREE = port_free
    _PROCESS_LISTER = process_lister


# ---------------------------------------------------------------------------
# Real seams
# ---------------------------------------------------------------------------


def _default_launch(argv: Sequence[str], env: Mapping[str, str]) -> Any:
    """Start the managed browser detached (no console window, no wait)."""
    creationflags = 0
    if os.name == "nt":
        # DETACHED_PROCESS | CREATE_NEW_PROCESS_GROUP
        creationflags = 0x00000008 | 0x00000200
    return subprocess.Popen(  # noqa: S603 - argv is built by this module
        list(argv),
        env=dict(env),
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        creationflags=creationflags,
        close_fds=True,
    )


def _default_http_get_json(url: str, timeout_s: float) -> tuple[int, Any] | None:
    """GET a loopback JSON endpoint; returns ``(status, payload)`` or ``None``."""
    request = urllib.request.Request(url, headers={"Accept": "application/json"})
    try:
        with urllib.request.urlopen(request, timeout=timeout_s) as response:  # noqa: S310
            body = response.read(2 * 1024 * 1024)
            status = int(getattr(response, "status", 200))
    except urllib.error.HTTPError as exc:  # pragma: no cover - defensive
        try:
            body = exc.read(64 * 1024)
        except Exception:
            body = b""
        try:
            payload = json.loads(body.decode("utf-8"))
        except Exception:
            payload = {"error": str(exc)}
        return (int(exc.code), payload)
    except Exception:
        return None
    try:
        payload = json.loads(body.decode("utf-8"))
    except Exception:
        return (status, None)
    return (status, payload)


def _import_websockets_sync_client():
    """Return the sync ``websockets`` client for the installed version."""
    try:
        from websockets.sync.client import connect  # type: ignore

        return connect
    except Exception:
        return None


def _open_cdp_websocket(ws_url: str, timeout_s: float) -> Any:
    """Open one loopback CDP WebSocket using the sync ``websockets`` client."""
    connect = _import_websockets_sync_client()
    if connect is None:
        raise browser_bridge.BrowserBridgeError(
            "dependency_missing",
            "the 'websockets' package is required for browser provisioning",
        )
    kwargs: dict[str, Any] = {
        "open_timeout": timeout_s,
        "close_timeout": min(timeout_s, 2.0),
        "max_size": 32 * 1024 * 1024,
    }
    try:
        # ``proxy=None`` keeps the loopback connection off any system proxy.
        return connect(ws_url, **kwargs)
    except TypeError:  # pragma: no cover - websockets 12 without proxy kwarg
        return connect(ws_url, open_timeout=timeout_s, max_size=32 * 1024 * 1024)


def _cdp_exchange(
    ws: Any, message: Mapping[str, Any], request_id: int, timeout_s: float
) -> dict[str, Any]:
    """Send one CDP *message* and read until its reply (events are ignored)."""
    try:
        ws.send(json.dumps(message))
    except Exception as exc:
        return {"id": request_id, "error": {"code": -32000, "message": str(exc)}}
    deadline = time.monotonic() + max(0.1, timeout_s)
    while time.monotonic() < deadline:
        remaining = max(0.05, deadline - time.monotonic())
        try:
            raw = ws.recv(timeout=remaining)
        except Exception as exc:
            return {"id": request_id, "error": {"code": -32000, "message": str(exc)}}
        try:
            frame = json.loads(raw)
        except Exception:
            continue
        if not isinstance(frame, Mapping):
            continue
        if frame.get("id") != request_id:
            # A CDP event (or a stale reply): ignore and keep reading.
            continue
        return dict(frame)
    return {
        "id": request_id,
        "error": {"code": -32000, "message": "no CDP reply before timeout"},
    }


def _default_cdp_call(
    ws_url: str, messages: Sequence[Mapping[str, Any]], timeout_s: float
) -> list[dict[str, Any]]:
    """Send CDP commands over one WebSocket and collect the replies.

    Uses the installed ``websockets`` sync client (already a dependency of the
    bridge).  Returns one reply dict per request, in order; a timeout or
    transport failure yields an ``{"error": {...}}`` entry instead of raising.
    """
    replies: list[dict[str, Any]] = []
    with _open_cdp_websocket(ws_url, timeout_s) as ws:
        for index, message in enumerate(messages):
            request_id = int(message.get("id", index + 1))
            replies.append(_cdp_exchange(ws, message, request_id, timeout_s))
    return replies


def _default_cdp_session_call(
    ws_url: str,
    target_id: str,
    messages: Sequence[Mapping[str, Any]],
    timeout_s: float,
) -> dict[str, Any]:
    """Attach to *target_id* and route *messages* over **one** connection.

    A flattened CDP ``sessionId`` is scoped to the browser connection that
    created it: attaching on one WebSocket and evaluating on another fails with
    ``-32001 Session with given id not found``.  This helper therefore keeps
    ``Target.attachToTarget`` and every routed target command on the same
    socket and returns a plain info dict::

        {
          "attach_ok": bool,              # attach reply carried a session id
          "session_id_present": bool,
          "attach_error_code": int|None,
          "attach_error_message": str,
          "replies": [ {CDP reply}, ... ] # one per routed message
          "exception_details": bool,      # attach/evaluate reported an exception
        }

    Transport failures are reported through the same fields (and
    ``exception_details``) instead of raising, so the caller can log honest,
    secret-free subdiagnostics.  The info dict never contains the commands
    themselves (a seed expression carries the pairing token).
    """
    info: dict[str, Any] = {
        "attach_ok": False,
        "session_id_present": False,
        "attach_error_code": None,
        "attach_error_message": "",
        "replies": [],
        "exception_details": False,
    }
    try:
        connection = _open_cdp_websocket(ws_url, timeout_s)
    except Exception as exc:
        info["exception_details"] = True
        info["attach_error_message"] = f"connect failed: {type(exc).__name__}"
        return info
    with connection as ws:
        attach_reply = _cdp_exchange(
            ws,
            {
                "id": 1,
                "method": "Target.attachToTarget",
                "params": {"targetId": target_id, "flatten": True},
            },
            1,
            timeout_s,
        )
        attach_error = attach_reply.get("error")
        if isinstance(attach_error, Mapping):
            info["attach_error_code"] = attach_error.get("code")
            info["attach_error_message"] = str(attach_error.get("message") or "")[:200]
        attach_result = attach_reply.get("result")
        session_id = ""
        if isinstance(attach_result, Mapping):
            session_id = str(attach_result.get("sessionId") or "").strip()
        info["session_id_present"] = bool(session_id)
        info["attach_ok"] = bool(session_id)
        if not session_id:
            if not info["attach_error_message"] and not isinstance(attach_error, Mapping):
                info["attach_error_message"] = "attach reply carried no sessionId"
            return info
        replies: list[dict[str, Any]] = []
        for index, message in enumerate(messages):
            request_id = int(message.get("id", index + 2))
            routed = dict(message)
            routed["id"] = request_id
            routed["sessionId"] = session_id
            reply = _cdp_exchange(ws, routed, request_id, timeout_s)
            result = reply.get("result")
            if isinstance(result, Mapping) and result.get("exceptionDetails"):
                info["exception_details"] = True
            replies.append(reply)
        info["replies"] = replies
    return info


def _default_listener_owner(port: int) -> tuple[int | None, tuple[str, ...]] | None:
    """Identify the process listening on ``127.0.0.1:<port>`` (best effort)."""
    try:
        import psutil  # type: ignore
    except Exception:
        return None
    try:
        for conn in psutil.net_connections(kind="tcp"):
            local = getattr(conn, "laddr", None)
            if not local:
                continue
            host, lport = local[0], local[1]
            if int(lport) != int(port):
                continue
            if host not in {"127.0.0.1", "::1", "0.0.0.0", "::"}:
                continue
            if not getattr(conn, "status", "").startswith("LISTEN"):
                continue
            pid = getattr(conn, "pid", None)
            if not pid:
                continue
            try:
                proc = psutil.Process(pid)
                cmdline = tuple(proc.cmdline())
            except Exception:
                cmdline = ()
            return (int(pid), cmdline)
    except Exception:
        return None
    return None


def _default_process_lister() -> list[tuple[int, tuple[str, ...]]]:
    """``[(pid, cmdline), ...]`` for every live process (best effort)."""
    try:
        import psutil  # type: ignore
    except Exception:
        return []
    listing: list[tuple[int, tuple[str, ...]]] = []
    try:
        for proc in psutil.process_iter(attrs=["pid", "cmdline"]):
            try:
                info = proc.info
                cmdline = info.get("cmdline") or ()
                pid = int(info.get("pid") or 0)
            except Exception:
                continue
            listing.append((pid, tuple(str(part) for part in cmdline)))
    except Exception:
        return listing
    return listing


def _process_lister() -> list[tuple[int, tuple[str, ...]]]:
    if _PROCESS_LISTER is not None:
        try:
            return list(_PROCESS_LISTER())
        except Exception:
            return []
    return _default_process_lister()


def _launch(argv: Sequence[str], env: Mapping[str, str]) -> Any:
    if _LAUNCHER is not None:
        return _LAUNCHER(argv, env)
    return _default_launch(argv, env)


def _http_get_json(url: str, timeout_s: float) -> tuple[int, Any] | None:
    if _HTTP_GETTER is not None:
        return _HTTP_GETTER(url, timeout_s)
    return _default_http_get_json(url, timeout_s)


def _cdp_call(
    ws_url: str, messages: Sequence[Mapping[str, Any]], timeout_s: float
) -> list[dict[str, Any]]:
    if _CDP_CALL is not None:
        return _CDP_CALL(ws_url, messages, timeout_s)
    return _default_cdp_call(ws_url, messages, timeout_s)


def _cdp_session_call(
    ws_url: str,
    target_id: str,
    messages: Sequence[Mapping[str, Any]],
    timeout_s: float,
) -> dict[str, Any]:
    """Attach + route on one connection (see :func:`_default_cdp_session_call`)."""
    if _CDP_SESSION_CALL is not None:
        return _CDP_SESSION_CALL(ws_url, target_id, messages, timeout_s)
    return _default_cdp_session_call(ws_url, target_id, messages, timeout_s)


def _listener_owner(port: int) -> tuple[int | None, tuple[str, ...]] | None:
    if _LISTENER_OWNER is not None:
        return _LISTENER_OWNER(port)
    return _default_listener_owner(port)


# ---------------------------------------------------------------------------
# Executable discovery
# ---------------------------------------------------------------------------

_BROWSER_LABELS = ("chrome", "edge")


_CHROME_NAMES = ("chrome", "chrome.exe", "google-chrome", "google-chrome-stable")
_EDGE_NAMES = ("msedge", "msedge.exe", "microsoft-edge", "microsoft-edge-stable")


def _walk_path(names: Sequence[str], env: Mapping[str, str]) -> list[str]:
    """Every ``<PATH entry>/<name>`` that exists on disk."""
    found: list[str] = []
    for entry in env.get("PATH", "").split(os.pathsep):
        entry = entry.strip().strip('"')
        if not entry:
            continue
        for name in names:
            candidate = os.path.join(entry, name)
            if os.path.isfile(candidate):
                found.append(candidate)
    return found


def _windows_install_paths() -> tuple[list[str], list[str]]:
    """Standard Windows install locations for Chrome and Edge."""
    env = os.environ
    local = env.get("LOCALAPPDATA", "")
    pf = env.get("PROGRAMFILES", r"C:\Program Files")
    pf86 = env.get("PROGRAMFILES(X86)", r"C:\Program Files (x86)")
    chrome = [
        os.path.join(pf, "Google", "Chrome", "Application", "chrome.exe"),
        os.path.join(pf86, "Google", "Chrome", "Application", "chrome.exe"),
        os.path.join(local, "Google", "Chrome", "Application", "chrome.exe"),
    ]
    edge = [
        os.path.join(pf86, "Microsoft", "Edge", "Application", "msedge.exe"),
        os.path.join(pf, "Microsoft", "Edge", "Application", "msedge.exe"),
        os.path.join(local, "Microsoft", "Edge", "Application", "msedge.exe"),
    ]
    return chrome, edge


def _candidate_executables(config: PolicyConfig) -> list[tuple[str, str]]:
    """Return ``(label, path)`` candidates, Chrome first then Edge."""
    candidates: list[tuple[str, str]] = []
    override = (config.browser_executable or "").strip().strip('"')
    if override:
        candidates.append((_label_for_path(override), override))

    env = os.environ
    chrome_found: list[str] = []
    edge_found: list[str] = []
    if os.name == "nt":
        win_chrome, win_edge = _windows_install_paths()
        chrome_found.extend(win_chrome)
        edge_found.extend(win_edge)
    chrome_found.extend(_walk_path(_CHROME_NAMES, env))
    edge_found.extend(_walk_path(_EDGE_NAMES, env))

    candidates.extend(("chrome", path) for path in chrome_found)
    candidates.extend(("edge", path) for path in edge_found)

    # De-duplicate while keeping order.
    seen: set[str] = set()
    ordered: list[tuple[str, str]] = []
    for label, path in candidates:
        key = os.path.normcase(os.path.abspath(path))
        if key in seen:
            continue
        seen.add(key)
        ordered.append((label, path))
    return ordered


def _label_for_path(path: str) -> str:
    lowered = os.path.basename(path).lower()
    if "edge" in lowered or "msedge" in lowered:
        return "edge"
    return "chrome"


def _locate_browser(config: PolicyConfig) -> tuple[str, str] | None:
    """Resolve the browser executable (``browser_executable`` is authoritative).

    An explicit ``GERALD_BROWSER_EXECUTABLE``/``browser_executable`` always wins
    over anything discovered on the machine: if it points at a missing file we
    report ``browser_not_found`` rather than silently launching some other
    browser the user did not ask for.
    """
    override = (config.browser_executable or "").strip().strip('"')
    if override:
        if os.path.isfile(override):
            return (_label_for_path(override), override)
        return None
    for label, path in _candidate_executables(config):
        if os.path.isfile(path):
            return (label, path)
    return None


# ---------------------------------------------------------------------------
# CDP helpers
# ---------------------------------------------------------------------------


def _cdp_http_base(port: int) -> str:
    return f"http://127.0.0.1:{int(port)}"


def _cdp_probe(port: int, timeout_s: float = 1.5) -> dict[str, Any] | None:
    """Return ``/json/version`` when a CDP endpoint answers, else ``None``."""
    reply = _http_get_json(_cdp_http_base(port) + "/json/version", timeout_s)
    if not reply:
        return None
    status, payload = reply
    if status != 200 or not isinstance(payload, Mapping):
        return None
    return dict(payload)


def _cdp_ws_url(port: int) -> str | None:
    reply = _http_get_json(_cdp_http_base(port) + "/json/version", 1.5)
    if not reply:
        return None
    status, payload = reply
    if status != 200 or not isinstance(payload, Mapping):
        return None
    ws_url = str(payload.get("webSocketDebuggerUrl") or "").strip()
    if not ws_url:
        return None
    if not ws_url.startswith("ws://127.0.0.1:") and not ws_url.startswith("ws://localhost:"):
        # Never talk CDP to anything but loopback.
        return None
    return ws_url


def _cdp_browser_version(port: int, timeout_s: float = 1.5) -> str | None:
    """``Browser`` string from ``/json/version`` (diagnostics only, no secrets)."""
    payload = _cdp_probe(port, timeout_s)
    if not payload:
        return None
    version = str(payload.get("Browser") or "").strip()
    return version or None


def _cdp_endpoint_ready(port: int, timeout_s: float = 1.2) -> tuple[bool, str | None]:
    """Whether a DevTools endpoint answers on *port*, plus its browser string.

    Used by :func:`_wait_for_cdp` and diagnostics; ``/json/version`` without a
    ``Browser`` field still counts as ready (Chrome always sends it).
    """
    payload = _cdp_probe(port, timeout_s)
    if payload is None:
        return (False, None)
    return (True, str(payload.get("Browser") or "").strip() or None)


def _probe_port_free(port: int) -> bool:
    """Seam wrapper around :func:`_port_is_free` (tests inject a fake)."""
    if _PORT_FREE is not None:
        return bool(_PORT_FREE(port))
    return _port_is_free(port)


def _port_is_free(port: int) -> bool:
    """True when nothing is listening on the loopback port."""
    sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    sock.settimeout(0.35)
    try:
        return sock.connect_ex(("127.0.0.1", int(port))) != 0
    except Exception:
        return False
    finally:
        try:
            sock.close()
        except Exception:
            pass


def _cdp_extension_list(port: int, timeout_s: float = _CDP_CALL_TIMEOUT_S) -> list[dict] | None:
    """``Extensions.getExtensions`` — the list of unpacked extensions, or None."""
    ws_url = _cdp_ws_url(port)
    if not ws_url:
        return None
    try:
        replies = _cdp_call(
            ws_url,
            [{"id": 1, "method": "Extensions.getExtensions", "params": {}}],
            timeout_s,
        )
    except Exception:
        return None
    if not replies:
        return None
    first = replies[0]
    if not isinstance(first, Mapping) or "error" in first:
        return None
    result = first.get("result")
    if not isinstance(result, Mapping):
        return None
    extensions = result.get("extensions")
    if not isinstance(extensions, list):
        return []
    return [dict(item) for item in extensions if isinstance(item, Mapping)]


def _is_gerald_extension_entry(entry: Mapping[str, Any], extension_dir: str) -> bool:
    path = str(entry.get("path") or "")
    if not path:
        return False
    try:
        return os.path.normcase(os.path.realpath(path)) == os.path.normcase(
            os.path.realpath(extension_dir)
        )
    except Exception:
        return False


#: The Gerald extension's manifest name.  A managed profile copied or seeded
#: from a different folder (source tree vs packaged ``data/browser_extension``)
#: holds two unpacked copies with different ids and separate storage; both can
#: auto-connect and replace each other's bridge session, so only the configured
#: copy may stay installed.
GERALD_EXTENSION_NAME = "Gerald Browser Bridge"


def _expected_extension_name(extension_dir: str) -> str:
    """``name`` from the configured ``manifest.json`` (literal fallback)."""
    try:
        with open(os.path.join(extension_dir, "manifest.json"), encoding="utf-8") as handle:
            manifest = json.load(handle)
    except Exception:
        return GERALD_EXTENSION_NAME
    name = manifest.get("name") if isinstance(manifest, Mapping) else None
    name = str(name or "").strip()
    return name or GERALD_EXTENSION_NAME


def _is_gerald_family_entry(
    entry: Mapping[str, Any], extension_dir: str, expected_name: str = GERALD_EXTENSION_NAME
) -> bool:
    """True for any unpacked copy of the Gerald extension.

    Conservative: the configured path always matches, and an entry whose
    manifest ``name`` equals the configured extension's name matches too (that
    is how a second, differently-located copy is recognised).  Anything else —
    unrelated extensions — is never matched.
    """
    if _is_gerald_extension_entry(entry, extension_dir):
        return True
    name = str(entry.get("name") or "").strip().casefold()
    wanted = str(expected_name or "").strip().casefold()
    if not name or not wanted:
        return False
    return name == wanted


def _port_belongs_to_gerald(port: int, profile_dir: str, extension_dir: str) -> bool:
    """Prove that the CDP listener on *port* is Gerald's managed browser.

    Two independent proofs are accepted:

    * the owning process command line carries ``--user-data-dir=<profile_dir>``
      (cheap, and true even while the extension is not loaded yet); or
    * the browser reports a loaded unpacked extension whose path is exactly the
      Gerald ``browser_extension`` folder (already paired, so reuse is safe).

    The command-line proof is checked first: the CDP ownership query uses a
    short timeout (:data:`_OWNERSHIP_CDP_TIMEOUT_S`) so a foreign or
    half-started listener can never eat the whole auto-pair budget.

    Anything else (the user's normal Chrome, another automation tool, an
    unknown listener) is *not* Gerald's and must never be attached to.
    """
    owner = _listener_owner(port)
    if owner:
        _pid, cmdline = owner
        if cmdline and _browser_argv_is_managed(cmdline, profile_dir):
            return True
    extensions = _cdp_extension_list(port, _OWNERSHIP_CDP_TIMEOUT_S)
    if extensions:
        for entry in extensions:
            if _is_gerald_extension_entry(entry, extension_dir):
                return True
    return False


#: Chrome's NEW headless mode (``--headless=new``) runs MV3 service workers and
#: content scripts for real and still accepts CDP ``Extensions.loadUnpacked``
#: (the ``--load-extension`` switch is dead since Chrome 137).  Appending it to
#: the managed launch keeps the dedicated Gerald profile invisible: no window,
#: no focus stealing.
SILENT_HEADLESS_FLAG = "--headless=new"


def managed_launch_args(config: PolicyConfig, silent: bool = True) -> list[str]:
    """Pure argument builder for the dedicated Gerald-managed browser launch.

    Returns exactly the historical managed command line, plus
    :data:`SILENT_HEADLESS_FLAG` when *silent* is true.  Nothing else changes:
    the CDP port, the profile dir, ``--enable-unsafe-extension-debugging`` and
    the ``about:blank`` startup tab are kept verbatim so ownership proofs,
    ``_wait_for_cdp`` and ``Extensions.loadUnpacked`` keep working unchanged.
    """
    executable = str(getattr(config, "browser_executable", None) or "").strip() or ""
    profile_dir = config.browser_profile_path()
    cdp_port = int(getattr(config, "browser_cdp_port", DEFAULT_BROWSER_CDP_PORT))
    try:
        extension_dir = config.browser_extension_path() or ""
    except Exception:
        extension_dir = ""
    return _managed_command_line(
        executable, profile_dir, cdp_port, extension_dir, silent=bool(silent)
    )


def _managed_command_line(
    executable: str,
    profile_dir: str,
    cdp_port: int,
    extension_dir: str,
    *,
    silent: bool = False,
) -> list[str]:
    """Arguments for the dedicated Gerald-managed browser launch."""
    argv = [
        executable,
        f"--user-data-dir={profile_dir}",
        f"--remote-debugging-port={int(cdp_port)}",
        "--remote-debugging-address=127.0.0.1",
        "--enable-unsafe-extension-debugging",
        "--no-first-run",
        "--no-default-browser-check",
        "--disable-features=DialMediaRouteProvider",
        # Extensions.loadUnpacked loads the Gerald extension from its stable
        # source/packaged folder; --load-extension alone is ignored on Chrome 137+.
        "--no-startup-window",
        "about:blank",
    ]
    if silent:
        argv.insert(1, SILENT_HEADLESS_FLAG)
    return argv


def effective_managed_silent(config: PolicyConfig) -> bool:
    """Silent decision for a managed launch: session override > env default."""
    override = browser_bridge.get_session_silent_override()
    env_default = bool(getattr(config, "browser_silent", True))
    return browser_bridge.resolve_browser_silent(None, override, env_default)


def _managed_browser_headless(config: PolicyConfig) -> bool:
    """True when the live managed browser process was launched headless."""
    try:
        profile_dir = config.browser_profile_path()
    except Exception:
        return False
    for _pid, cmdline in _managed_browser_processes(profile_dir):
        for arg in cmdline:
            if isinstance(arg, str) and arg.startswith("--headless"):
                return True
    return False


def stop_managed_browser(config: PolicyConfig) -> int:
    """Terminate every live Gerald-managed browser process (best effort).

    Only processes whose command line carries ``--user-data-dir=<managed
    profile>`` are touched — the user's own browser is never signalled.  Used
    by the ``browser_silent`` tool's ``restart_managed`` path.  Returns the
    number of processes a termination was requested for.
    """
    try:
        profile_dir = config.browser_profile_path()
    except Exception:
        return 0
    stopped = 0
    for pid, _cmdline in _managed_browser_processes(profile_dir):
        try:
            _terminate_process(int(pid))
            stopped += 1
        except Exception:
            continue
    return stopped


def _terminate_process(pid: int) -> None:
    """Ask one process to terminate (psutil when available, else ``os.kill``)."""
    try:
        import psutil  # type: ignore

        psutil.Process(pid).terminate()
        return
    except ImportError:
        pass
    except Exception:
        raise
    os.kill(pid, 15)


def restart_managed_browser(config: PolicyConfig) -> dict[str, Any]:
    """Tear down and relaunch the managed browser honoring the pairing lock.

    Returns ``{"ok": True, "stopped": n, "silent": bool}`` after a bounded
    re-pair, or ``{"ok": False, "reason": "pairing_locked"}`` when another
    pairing attempt currently holds the pairing lock (nothing is killed then).
    """
    if not _PAIR_LOCK.acquire(blocking=False):
        return {"ok": False, "reason": "pairing_locked"}
    try:
        stopped = stop_managed_browser(config)
        silent = effective_managed_silent(config)
        result = ensure_paired(config, force_refresh=True)
        return {
            "ok": str(result.get("outcome")) in set(SUCCESS_OUTCOMES),
            "stopped": stopped,
            "silent": bool(silent),
            "outcome": result.get("outcome"),
            "reason": result.get("reason"),
        }
    finally:
        _PAIR_LOCK.release()


def _browser_argv_is_managed(argv: Sequence[str], profile_dir: str) -> bool:
    wanted = os.path.normcase(os.path.abspath(profile_dir))
    for arg in argv:
        if not isinstance(arg, str) or not arg.startswith("--user-data-dir="):
            continue
        value = arg.split("=", 1)[1].strip().strip('"')
        try:
            if os.path.normcase(os.path.abspath(value)) == wanted:
                return True
        except Exception:
            continue
    return False


def _argv_cdp_port(argv: Sequence[str]) -> int | None:
    """``--remote-debugging-port=<n>`` from a command line, when present."""
    for arg in argv:
        if not isinstance(arg, str) or not arg.startswith("--remote-debugging-port="):
            continue
        raw = arg.split("=", 1)[1].strip().strip('"')
        try:
            port = int(raw)
        except (TypeError, ValueError):
            continue
        if 1024 <= port <= 65535:
            return port
    return None


def _managed_browser_processes(profile_dir: str) -> list[tuple[int, tuple[str, ...]]]:
    """Every live process started with ``--user-data-dir=<profile_dir>``."""
    if not profile_dir:
        return []
    found: list[tuple[int, tuple[str, ...]]] = []
    for pid, cmdline in _process_lister():
        if not cmdline:
            continue
        if _browser_argv_is_managed(cmdline, profile_dir):
            found.append((int(pid), tuple(cmdline)))
    return found


def _managed_browser_running(profile_dir: str) -> bool:
    """True when a browser for the dedicated Gerald profile is alive.

    Best effort (psutil).  Used to (a) bypass the failure cooldown when a slow
    first launch finally came up and (b) avoid launching a *second* managed
    browser while the first one is still starting.
    """
    return bool(_managed_browser_processes(profile_dir))


def _managed_browser_cdp_port(profile_dir: str) -> int | None:
    """CDP port of a live managed browser, from its own command line."""
    for _pid, cmdline in _managed_browser_processes(profile_dir):
        port = _argv_cdp_port(cmdline)
        if port is not None:
            return port
    return None


# ---------------------------------------------------------------------------
# The seeding expression
# ---------------------------------------------------------------------------

_SEED_TEMPLATE = """
(async () => {
  const settings = %s;
  const current = (await chrome.storage.local.get(['geraldSettings'])).geraldSettings || {};
  const merged = Object.assign({}, current, {
    token: settings.token,
    port: settings.port,
    autoConnect: true
  });
  await chrome.storage.local.set({ geraldSettings: merged });
  return JSON.stringify({
    port: merged.port,
    autoConnect: merged.autoConnect,
    hasToken: !!merged.token
  });
})()
"""


def _seed_expression(token: str, port: int) -> str:
    # The token is JSON-encoded; the result of the expression never echoes it.
    payload = json.dumps({"token": str(token), "port": int(port)})
    return _SEED_TEMPLATE % payload


# ---------------------------------------------------------------------------
# Bridge helpers
# ---------------------------------------------------------------------------


def _resolve_bridge(config: PolicyConfig) -> Any | None:
    """Return the config's bridge (started lazily), or ``None``."""
    if not config.browser_enabled:
        return None
    try:
        return browser_bridge.get_bridge(config)
    except Exception:
        return None


def _lookup_bridge(config: PolicyConfig) -> Any | None:
    try:
        return browser_bridge.lookup_bridge(config)
    except Exception:
        return None


def _bridge_connected(bridge: Any) -> bool:
    if bridge is None:
        return False
    try:
        return bool(bridge.connected)
    except Exception:
        return False


def _bridge_generation(bridge: Any) -> int:
    try:
        return int(bridge.session_generation())
    except Exception:
        return 0


def _bridge_extension_id(bridge: Any) -> str | None:
    """Best-effort extension/build id from the bridge session (no token)."""
    try:
        status = bridge.status()
    except Exception:
        return None
    session = status.get("session") if isinstance(status, Mapping) else None
    if not isinstance(session, Mapping):
        return None
    browser = str(session.get("browser") or "").strip()
    return browser or None


# ---------------------------------------------------------------------------
# CDP: load the extension + seed settings
# ---------------------------------------------------------------------------


def _uninstall_failures(
    replies: Sequence[Mapping[str, Any]], request_ids: Mapping[int, str]
) -> list[dict[str, Any]]:
    """Uninstall replies that did not remove their extension.

    ``Extensions.uninstall`` for an extension that is already gone is treated
    as success (the goal — one Gerald copy — is reached).  A missing reply or
    any other error is reported so the caller can fail honestly instead of
    leaving two competing copies behind.
    """
    by_id: dict[Any, Mapping[str, Any]] = {}
    for reply in replies:
        if isinstance(reply, Mapping) and reply.get("id") is not None:
            by_id.setdefault(reply.get("id"), reply)
    failures: list[dict[str, Any]] = []
    for request_id, ext_id in request_ids.items():
        reply = by_id.get(request_id)
        if reply is None:
            failures.append({"id": ext_id, "error": "no reply"})
            continue
        error = reply.get("error")
        if not isinstance(error, Mapping):
            continue
        message = str(error.get("message") or "")
        lowered = message.lower()
        if "not found" in lowered or "no such" in lowered or "already" in lowered:
            continue
        failures.append({"id": ext_id, "error": _safe_diag_text(message, "")})
    return failures


def _load_unpacked(
    cdp_port: int,
    extension_dir: str,
    *,
    force_refresh: bool,
    timeout_s: float,
    log: _PairingLog | None = None,
) -> tuple[str | None, str | None]:
    """Ensure the configured unpacked Gerald extension is the only one loaded.

    Returns ``(extension_id, failure_reason)``.  A managed profile can hold
    several unpacked copies of the same extension (a source folder and a
    packaged one, each with its own id, storage and ``autoConnect`` flag);
    two copies that both connect to the bridge replace each other's session and
    lose pending reads.  Every Gerald-family copy whose path is not the
    configured ``extension_dir`` is therefore uninstalled, even when the
    configured copy is already loaded and ``force_refresh`` is false.

    On ``force_refresh`` the configured copy is uninstalled too and loaded
    again (``chrome.runtime.reload()`` can leave the extension disabled,
    ``uninstall`` + ``loadUnpacked`` does not).
    """
    ws_url = _cdp_ws_url(cdp_port)
    if not ws_url:
        return (None, REASON_CDP_UNREACHABLE)
    messages: list[dict[str, Any]] = []
    request_id = 0

    expected_name = _expected_extension_name(extension_dir)
    existing = _cdp_extension_list(cdp_port, timeout_s) or []
    configured_id: str | None = None
    duplicates: list[dict[str, Any]] = []
    for entry in existing:
        ext_id = str(entry.get("id") or "").strip()
        if not ext_id:
            continue
        if _is_gerald_extension_entry(entry, extension_dir):
            if configured_id is None:
                configured_id = ext_id
            continue
        if _is_gerald_family_entry(entry, extension_dir, expected_name):
            duplicates.append(entry)

    def _uninstall_message(ext_id: str) -> dict[str, Any]:
        nonlocal request_id
        request_id += 1
        return {
            "id": request_id,
            "method": "Extensions.uninstall",
            "params": {"id": ext_id},
        }

    duplicate_requests: dict[int, str] = {}
    pruned: list[dict[str, str]] = []
    for entry in duplicates:
        ext_id = str(entry.get("id") or "").strip()
        if not ext_id:
            continue
        message = _uninstall_message(ext_id)
        duplicate_requests[int(message["id"])] = ext_id
        pruned.append({"id": ext_id, "path": str(entry.get("path") or "")[:260]})
        messages.append(message)

    configured_uninstalled = False
    if configured_id and force_refresh:
        messages.append(_uninstall_message(configured_id))
        configured_uninstalled = True

    def _log_pruned(**extra: Any) -> None:
        log_stage(
            log,
            "extensions_pruned",
            kept_id=configured_id,
            kept_path=None if not configured_id else os.path.abspath(extension_dir),
            pruned_count=len(pruned),
            pruned_ids=[item["id"] for item in pruned],
            pruned_paths=[item["path"] for item in pruned],
            force_refresh=bool(force_refresh),
            **extra,
        )

    if configured_id and not force_refresh:
        # Already loaded in this browser session: loading it again would be a
        # no-op error ("already loaded").  Reuse the stable extension id — but
        # still prune every duplicate Gerald copy so only one can connect.
        if not messages:
            _log_pruned(ok=True, uninstalled_count=0, failed_count=0, reused=True)
            return (configured_id, None)
        try:
            replies = _cdp_call(ws_url, messages, timeout_s)
        except browser_bridge.BrowserBridgeError:
            return (None, REASON_CDP_UNREACHABLE)
        except Exception:
            return (None, REASON_LOAD_FAILED)
        failures = _uninstall_failures(replies, duplicate_requests)
        _log_pruned(
            ok=not failures,
            uninstalled_count=len(duplicate_requests) - len(failures),
            failed_count=len(failures),
            failures=failures,
            reused=True,
        )
        if failures:
            # A competing copy survived: fail honestly instead of leaving two
            # Gerald extensions fighting over the bridge session.
            return (None, REASON_LOAD_FAILED)
        return (configured_id, None)

    request_id += 1
    load_id = request_id
    messages.append(
        {
            "id": load_id,
            "method": "Extensions.loadUnpacked",
            "params": {"path": os.path.abspath(extension_dir)},
        }
    )
    try:
        replies = _cdp_call(ws_url, messages, timeout_s)
    except browser_bridge.BrowserBridgeError:
        return (None, REASON_CDP_UNREACHABLE)
    except Exception:
        return (None, REASON_LOAD_FAILED)
    failures = _uninstall_failures(replies, duplicate_requests)
    _log_pruned(
        ok=not failures,
        uninstalled_count=len(duplicate_requests) - len(failures),
        failed_count=len(failures),
        failures=failures,
        reused=False,
        configured_uninstalled=configured_uninstalled,
    )
    if failures:
        return (None, REASON_LOAD_FAILED)
    load_reply: Mapping[str, Any] | None = None
    for reply in replies:
        if isinstance(reply, Mapping) and reply.get("id") == load_id:
            load_reply = reply
            break
    if load_reply is None:
        return (None, REASON_LOAD_FAILED)
    error = load_reply.get("error")
    if isinstance(error, Mapping):
        message = str(error.get("message") or "").lower()
        if "not found" in message or "unsupported" in message or "not available" in message:
            if "extension" in message and ("domain" in message or "method" in message):
                return (None, REASON_UNSUPPORTED_CHROME)
        if "unsafe" in message or "enable-unsafe-extension-debugging" in message:
            return (None, REASON_UNSUPPORTED_CHROME)
        if "already" in message and "loaded" in message:
            # Already loaded (e.g. previous run in the same browser session):
            # fall through to look it up.
            existing = _cdp_extension_list(cdp_port, timeout_s) or []
            for entry in existing:
                if _is_gerald_extension_entry(entry, extension_dir):
                    return (str(entry.get("id") or "") or None, None)
        return (None, REASON_LOAD_FAILED)
    result = load_reply.get("result")
    extension_id = None
    if isinstance(result, Mapping):
        extension_id = str(result.get("id") or "").strip() or None
    if not extension_id:
        existing = _cdp_extension_list(cdp_port, timeout_s) or []
        for entry in existing:
            if _is_gerald_extension_entry(entry, extension_dir):
                extension_id = str(entry.get("id") or "").strip() or None
                break
    if not extension_id:
        return (None, REASON_LOAD_FAILED)
    return (extension_id, None)


def _find_service_worker_target(
    cdp_port: int, extension_id: str, timeout_s: float
) -> str | None:
    """Return the CDP targetId of the extension's service worker."""
    ws_url = _cdp_ws_url(cdp_port)
    if not ws_url:
        return None
    try:
        replies = _cdp_call(
            ws_url,
            [{"id": 1, "method": "Target.getTargets", "params": {}}],
            timeout_s,
        )
    except Exception:
        return None
    if not replies:
        return None
    first = replies[0]
    if not isinstance(first, Mapping) or "error" in first:
        return None
    result = first.get("result")
    if not isinstance(result, Mapping):
        return None
    targets = result.get("targetInfos")
    if not isinstance(targets, list):
        return None
    prefix = f"chrome-extension://{extension_id}"
    fallback = None
    for target in targets:
        if not isinstance(target, Mapping):
            continue
        url = str(target.get("url") or "")
        if not url.startswith(prefix):
            continue
        target_type = str(target.get("type") or "")
        target_id = str(target.get("targetId") or "")
        if not target_id:
            continue
        if target_type == "service_worker":
            return target_id
        if fallback is None:
            fallback = target_id
    return fallback


def _safe_diag_text(value: Any, token: str, *, limit: int = 160) -> str:
    """Short, secret-free text for the diagnostic log."""
    text = redact_text(str(value or ""))
    if token:
        text = text.replace(str(token), "***")
    return text[:limit]


def _exception_summary(details: Any) -> str:
    """One-line summary of a CDP ``exceptionDetails`` payload."""
    if not isinstance(details, Mapping):
        return ""
    parts: list[str] = []
    text = details.get("text")
    if text:
        parts.append(str(text))
    exception = details.get("exception")
    if isinstance(exception, Mapping):
        description = exception.get("description") or exception.get("value")
        if description:
            parts.append(str(description))
    return " ".join(parts)[:200]


def _seed_has_token(value: Any) -> tuple[bool, bool]:
    """Interpret the seed expression's return value -> ``(ok, has_token)``."""
    if isinstance(value, str):
        if "hasToken" not in value:
            return (False, False)
        try:
            parsed = json.loads(value)
        except Exception:
            return (True, False)
        if isinstance(parsed, Mapping):
            return (bool(parsed.get("hasToken")), bool(parsed.get("hasToken")))
        return (True, False)
    if isinstance(value, Mapping):
        return (bool(value.get("hasToken")), bool(value.get("hasToken")))
    return (False, False)


def _seed_settings(
    cdp_port: int,
    extension_id: str,
    token: str,
    bridge_port: int,
    *,
    timeout_s: float,
) -> tuple[bool, str | None, dict[str, Any]]:
    """Write ``chrome.storage.local.geraldSettings`` in the extension worker.

    Only ``chrome.storage.local`` is touched; ``chrome.storage.session``
    (which owns the ``paused`` kill switch) is never written.

    Returns ``(seeded, failure_reason, diagnostics)``.  ``diagnostics`` holds
    only non-secret subdiagnostic flags/text for the ``seed`` log stage; it
    never contains the token or the seed expression body.
    """
    diag: dict[str, Any] = {
        "target_found": False,
        "attach_ok": False,
        "session_id_present": False,
        "exception_details": False,
    }
    ws_url = _cdp_ws_url(cdp_port)
    if not ws_url:
        return (False, REASON_CDP_UNREACHABLE, diag)
    target_id = _find_service_worker_target(cdp_port, extension_id, timeout_s)
    if not target_id:
        return (False, REASON_EXTENSION_WORKER_NOT_FOUND, diag)
    diag["target_found"] = True
    expression = _seed_expression(token, bridge_port)
    evaluate_message: dict[str, Any] = {
        "id": 2,
        "method": "Runtime.evaluate",
        "params": {
            "expression": expression,
            "awaitPromise": True,
            "returnByValue": True,
            "userGesture": False,
        },
    }
    # A flattened CDP ``sessionId`` is scoped to the browser connection that
    # created it, so ``Target.attachToTarget`` and the session-routed
    # ``Runtime.evaluate`` MUST go over the same WebSocket (attaching on one
    # connection and evaluating on another fails with ``-32001 Session with
    # given id not found``).
    try:
        info = _cdp_session_call(ws_url, target_id, [evaluate_message], timeout_s)
    except Exception as exc:
        diag["exception_details"] = True
        diag["exception_type"] = type(exc).__name__
        return (False, REASON_SEED_FAILED, diag)
    if not isinstance(info, Mapping):
        diag["exception_details"] = True
        return (False, REASON_SEED_FAILED, diag)
    diag["attach_ok"] = bool(info.get("attach_ok"))
    diag["session_id_present"] = bool(info.get("session_id_present"))
    attach_code = info.get("attach_error_code")
    if attach_code is not None:
        diag["attach_error_code"] = attach_code
    attach_message = info.get("attach_error_message")
    if attach_message:
        diag["attach_error_message"] = _safe_diag_text(attach_message, token)
    if info.get("exception_details"):
        diag["exception_details"] = True
    if not diag["attach_ok"] or not diag["session_id_present"]:
        # Without an attach there is no session to evaluate on.
        if not attach_message and attach_code is None:
            diag["attach_error_message"] = "attach reply carried no sessionId"
        return (False, REASON_SEED_FAILED, diag)
    evaluate_ok = False
    evaluate_seen = False
    for reply in info.get("replies") or ():
        if not isinstance(reply, Mapping):
            continue
        if reply.get("id") != 2:
            continue
        evaluate_seen = True
        error = reply.get("error")
        if isinstance(error, Mapping):
            diag["evaluate_error_code"] = error.get("code")
            diag["evaluate_error_message"] = _safe_diag_text(error.get("message"), token)
            return (False, REASON_SEED_FAILED, diag)
        if "error" in reply:
            diag["evaluate_error_message"] = _safe_diag_text(reply.get("error"), token)
            return (False, REASON_SEED_FAILED, diag)
        result = reply.get("result")
        if not isinstance(result, Mapping):
            diag["evaluate_error_message"] = "evaluate reply carried no result"
            return (False, REASON_SEED_FAILED, diag)
        if result.get("exceptionDetails"):
            diag["exception_details"] = True
            summary = _exception_summary(result.get("exceptionDetails"))
            if summary:
                diag["evaluate_exception"] = _safe_diag_text(summary, token)
            return (False, REASON_SEED_FAILED, diag)
        remote = result.get("result")
        if isinstance(remote, Mapping):
            remote_type = remote.get("type")
            if isinstance(remote_type, str) and remote_type:
                diag["remote_type"] = remote_type[:40]
            ok, has_token = _seed_has_token(remote.get("value"))
            diag["has_token"] = has_token
            if ok:
                evaluate_ok = True
        else:
            evaluate_ok = True
    if not evaluate_seen:
        diag["evaluate_error_message"] = "no evaluate reply on the attached session"
    if not evaluate_ok:
        return (False, REASON_SEED_FAILED, diag)
    return (True, None, diag)


# ---------------------------------------------------------------------------
# Public entry point
# ---------------------------------------------------------------------------


def ensure_paired(
    config: PolicyConfig,
    *,
    force_refresh: bool = False,
    timeout_s: float | None = None,
) -> dict[str, Any]:
    """Make sure the Gerald browser extension is paired; return a model-safe dict.

    Serialized, idempotent and bounded.  The result never contains the pairing
    token.  See the module docstring for the strategy and the security
    properties.  ``outcome`` is one of ``already_connected`` / ``paired`` /
    ``disabled`` / ``failed``.
    """
    started = _monotonic()
    budget = float(
        timeout_s if timeout_s is not None else config.browser_auto_pair_timeout()
    )
    budget = max(1.0, min(budget, MAX_ATTEMPT_BUDGET_S))
    log = _open_log(config)
    log_path = log.path

    if not config.browser_enabled:
        log.stage("attempt_start", force_refresh=bool(force_refresh), budget_s=budget)
        result = _fail(_elapsed_ms(started), REASON_BROWSER_DISABLED)
        result["outcome"] = OUTCOME_DISABLED
        log.stage("outcome", outcome=OUTCOME_DISABLED, reason=REASON_BROWSER_DISABLED)
        if log_path:
            result.setdefault("pair_log_path", log_path)
        return result
    if not bool(config.browser_auto_pair):
        log.stage("attempt_start", force_refresh=bool(force_refresh), budget_s=budget)
        result = _disabled(_elapsed_ms(started))
        log.stage("outcome", outcome=OUTCOME_DISABLED, reason=REASON_AUTO_PAIR_DISABLED)
        if log_path:
            result.setdefault("pair_log_path", log_path)
        return result

    with _PAIR_LOCK:
        elapsed = _elapsed_ms(started)
        target = normalize_browser_target(_context(config, "browser_target"))
        start_fields: dict[str, Any] = {
            "force_refresh": bool(force_refresh),
            "budget_s": budget,
            "target": target,
            "extension_dir": config.browser_extension_path(),
        }
        if target == BROWSER_TARGET_MANAGED:
            # Managed-profile diagnostics only: current-browser mode never
            # touches a profile directory or a CDP port.
            start_fields["profile_dir"] = config.browser_profile_path()
            start_fields["cdp_port"] = _context(config, "browser_cdp_port")
        log.stage("attempt_start", **start_fields)
        bridge = _lookup_bridge(config)
        if bridge is None:
            bridge = _resolve_bridge(config)
        if bridge is None:
            log.stage("bridge_state", available=False)
            result = _fail(elapsed, REASON_BRIDGE_UNAVAILABLE)
            log.stage("outcome", outcome=OUTCOME_FAILED, reason=REASON_BRIDGE_UNAVAILABLE)
            if log_path:
                result.setdefault("pair_log_path", log_path)
            return result
        log.stage(
            "bridge_state",
            available=True,
            connected=_bridge_connected(bridge),
            session_generation=_bridge_generation(bridge),
            port=int(getattr(bridge, "port", 0) or 0),
        )

        current_mode = target != BROWSER_TARGET_MANAGED
        if _bridge_connected(bridge) and not force_refresh:
            result = _base_result(elapsed)
            result["outcome"] = OUTCOME_ALREADY_CONNECTED
            result["auto_paired"] = True
            log.stage("outcome", outcome=OUTCOME_ALREADY_CONNECTED, target=target)
            if current_mode:
                # Current-browser mode: never report a managed profile/CDP port.
                result = _with_details(
                    result,
                    browser=_bridge_extension_id(bridge),
                    extension_dir=config.browser_extension_path(),
                )
            else:
                result = _with_details(
                    result,
                    browser=_bridge_extension_id(bridge),
                    profile_dir=config.browser_profile_path(),
                    extension_dir=config.browser_extension_path(),
                    cdp_port=_last_success(),
                )
            if log_path:
                result.setdefault("pair_log_path", log_path)
            return result

        if current_mode:
            # Current-browser mode (the default): never inspect executables,
            # launch Chrome, open CDP, load/unpack extensions or seed storage.
            # The user's own browser must already have the Gerald extension
            # installed; wait briefly for it to say hello.  The failure
            # cooldown is neither served nor recorded: a user-installed
            # extension can connect at any time.
            outcome = _current_browser_outcome(
                config,
                bridge,
                force_refresh=bool(force_refresh),
                budget=budget,
                log=log,
            )
            outcome["elapsed_ms"] = _elapsed_ms(started)
            log.stage(
                "outcome",
                outcome=outcome.get("outcome"),
                reason=outcome.get("reason"),
                target=BROWSER_TARGET_CURRENT,
                elapsed_ms=outcome.get("elapsed_ms"),
            )
            if log_path:
                outcome.setdefault("pair_log_path", log_path)
            return outcome

        failure = _get_failure()
        if (
            not force_refresh
            and failure is not None
            and (_monotonic() - failure[0]) < FAILURE_COOLDOWN_S
        ):
            # A recent attempt failed; do not spawn browsers on every call —
            # unless the managed browser came up since then.  A slow first
            # launch must be picked up instead of hidden behind the cooldown.
            managed_alive = _managed_browser_alive(config)
            log.stage(
                "cooldown",
                hit=not managed_alive,
                managed_process=managed_alive,
                reason=failure[1],
                elapsed_s=round(max(0.0, _monotonic() - failure[0]), 2),
            )
            if not managed_alive:
                result = _fail(elapsed, failure[1])
                log.stage("outcome", outcome=OUTCOME_FAILED, reason=failure[1], cooldown_hit=True)
                if log_path:
                    result.setdefault("pair_log_path", log_path)
                return result

        outcome = _provision(
            config, bridge, force_refresh=force_refresh, budget=budget, log=log
        )
        outcome["elapsed_ms"] = _elapsed_ms(started)
        if outcome.get("outcome") == OUTCOME_FAILED:
            _set_failure(str(outcome.get("reason") or REASON_LAUNCH_FAILED))
        else:
            _clear_failure()
        log.stage(
            "outcome",
            outcome=outcome.get("outcome"),
            reason=outcome.get("reason"),
            cdp_port=outcome.get("cdp_port"),
            extension_id=outcome.get("extension_id"),
            elapsed_ms=outcome.get("elapsed_ms"),
        )
        if log_path:
            outcome.setdefault("pair_log_path", log_path)
        return outcome


def _setup_assist_enabled(config: PolicyConfig) -> bool:
    try:
        raw = getattr(config, "browser_setup_assist", True)
    except Exception:
        return False
    if isinstance(raw, str):
        return raw.strip().lower() not in {"0", "false", "no", "off"}
    return bool(raw)


def _setup_assist_cooldown_remaining() -> float:
    with _STATE_LOCK:
        last = _LAST_SETUP_ASSIST
    if last is None:
        return 0.0
    return max(0.0, SETUP_ASSIST_COOLDOWN_S - (_monotonic() - last))


def _mark_setup_assist() -> None:
    global _LAST_SETUP_ASSIST
    with _STATE_LOCK:
        _LAST_SETUP_ASSIST = float(_monotonic())


def _maybe_setup_assist(config: PolicyConfig, log: Any = None) -> dict[str, Any]:
    """Open the one-time setup helper once per cooldown; never raises.

    Returns the safe setup summary keys merged into the pairing result:
    ``setup_opened`` / ``setup_guide_path`` / ``setup_error`` plus a small
    ``setup`` map.  ``GERALD_BROWSER_SETUP_ASSIST=0`` (or the in-process
    cooldown) only suppresses this *automatic* opening — an explicit
    ``browser_setup`` call always works.  Nothing here ever touches the token
    value: the helper only reports paths.
    """
    summary_keys = (
        "setup_opened",
        "setup_guide_path",
        "setup_error",
        "pairing_code_issued",
        "pairing_code_ttl_s",
    )
    if not _setup_assist_enabled(config):
        log_stage(log, "setup_assist", attempted=False, enabled=False, setup_opened=False)
        return {
            "setup_opened": False,
            "setup": {"opened": False, "skipped": "disabled"},
            "setup_error": "setup_assist_disabled",
        }
    remaining = _setup_assist_cooldown_remaining()
    if remaining > 0:
        log_stage(
            log,
            "setup_assist",
            attempted=False,
            enabled=True,
            cooldown_hit=True,
            cooldown_remaining_s=round(remaining, 1),
            setup_opened=False,
        )
        return {
            "setup_opened": False,
            "setup": {
                "opened": False,
                "skipped": "cooldown",
                "cooldown_remaining_s": round(remaining, 1),
            },
        }
    # Mark before opening so a crash cannot lead to a retry storm.
    _mark_setup_assist()
    try:
        outcome = browser_setup.perform_setup(config)
    except Exception as exc:
        outcome = {
            "ok": False,
            "error": {"code": "setup_failed", "message": f"{type(exc).__name__}"},
        }
    summary = browser_setup.setup_summary(outcome)
    body: dict[str, Any] = {"opened": bool(summary.get("setup_opened"))}
    guide = summary.get("setup_guide_path")
    if guide:
        body["guide_path"] = guide
    if summary.get("pairing_code_issued"):
        # Safe boolean flag only; the code value never reaches any output.
        body["pairing_code_issued"] = True
    if not outcome.get("ok"):
        body["error"] = summary.get("setup_error") or "setup_failed"
    summary["setup"] = body
    log_stage(
        log,
        "setup_assist",
        attempted=True,
        enabled=True,
        cooldown_hit=False,
        setup_opened=bool(summary.get("setup_opened")),
        guide_path=summary.get("setup_guide_path"),
        setup_error=summary.get("setup_error"),
        # Boolean only: the pairing code itself is never logged.
        pairing_code_issued=bool(summary.get("pairing_code_issued")),
    )
    # Keep only the fixed, safe keys.
    return {key: summary[key] for key in summary if key in summary_keys or key == "setup"}


def _setup_result_fields(config: PolicyConfig, log: Any = None) -> dict[str, Any]:
    """Safe setup-assist fields for a ``current_browser_not_paired`` result."""
    try:
        return _maybe_setup_assist(config, log)
    except Exception:  # pragma: no cover - defensive: never break pairing
        return {"setup_opened": False}


def _current_browser_outcome(
    config: PolicyConfig,
    bridge: Any,
    *,
    force_refresh: bool,
    budget: float,
    log: _PairingLog | None = None,
) -> dict[str, Any]:
    """Current-browser mode: wait briefly for an installed extension.

    Never inspects executables, launches a browser, opens CDP, loads an
    unpacked extension or seeds storage.  The user's current/default browser
    must already have the Gerald extension installed and paired; if it connects
    while we wait, we report ``paired``.  Otherwise the result is
    ``current_browser_not_paired`` with a one-time manual-install hint.

    ``force_refresh`` does not provision anything here: in current-browser mode
    there is nothing Gerald may reload or launch, so it only re-reports the
    extension state (waiting once more for a session).
    """
    started = _monotonic()
    deadline = started + max(0.0, float(budget))
    try:
        extension_dir = config.browser_extension_path()
    except Exception:
        extension_dir = None
    log_stage(
        log,
        "target",
        target=BROWSER_TARGET_CURRENT,
        force_refresh=bool(force_refresh),
        extension_dir=extension_dir,
        managed_profile=False,
    )
    generation_before = _bridge_generation(bridge)
    already_connected = _bridge_connected(bridge)
    setup_fields: dict[str, Any] = {}
    setup_opened = False
    if not already_connected and has_ever_paired(config):
        # Previously-paired install: the extension is there, the bridge socket
        # just dropped.  Wait (bounded) for it to reconnect instead of sending
        # the user back through the one-time setup guide.  Nothing is opened
        # here and the setup-assist cooldown is untouched.
        waited = wait_for_bridge_connected(config, bridge)
        log_stage(
            log,
            "reconnect_wait",
            waited=waited.get("waited"),
            connected=waited.get("connected"),
            elapsed_ms=waited.get("elapsed_ms"),
        )
        if waited.get("connected"):
            _clear_failure()
            result = _base_result(_elapsed_ms(started))
            result["outcome"] = OUTCOME_PAIRED
            result["auto_paired"] = True
            result["reconnected"] = True
            result["elapsed_ms"] = _elapsed_ms(started)
            _with_details(
                result,
                browser=_bridge_extension_id(bridge),
                extension_dir=extension_dir,
                pair_log_path=log.path if log is not None else None,
            )
            return result
        result = _fail(
            _elapsed_ms(started),
            REASON_BROWSER_RECONNECTING,
            hint=(
                "the Gerald Browser extension has paired here before but is not "
                "connected right now; it is reconnecting — retry, or call "
                "browser_setup to re-pair"
            ),
        )
        result["elapsed_ms"] = _elapsed_ms(started)
        result["waited_ms"] = int(waited.get("elapsed_ms") or 0)
        _with_details(
            result,
            extension_dir=extension_dir,
            pair_log_path=log.path if log is not None else None,
        )
        # Deliberately no setup-assist opening on this path.
        result["setup_opened"] = False
        return result
    if already_connected:
        # The user's browser extension is already connected.  Current-browser
        # mode never reloads or relaunches anything (not even on
        # force_refresh), so there is nothing to open or wait for.
        wait_s = 0.0
    else:
        # Open the one-time setup assistant *before* waiting: when a loopback
        # bridge is running it issues a single-use pairing code and opens the
        # guide URL whose fragment carries it, so the already-installed
        # extension can pair without any manual token paste.  Cooldown/disable
        # semantics are unchanged and the guide is never opened twice.
        setup_fields = _setup_result_fields(config, log)
        setup_opened = bool(setup_fields.get("setup_opened"))
        target_wait = CURRENT_BROWSER_SETUP_WAIT_S if setup_opened else CURRENT_BROWSER_WAIT_S
        # Leave a small margin so the wait never overruns the attempt budget.
        remaining = max(0.0, deadline - _monotonic() - 0.2)
        wait_s = max(0.0, min(target_wait, remaining))
    log_stage(
        log,
        "current_browser_wait",
        wait_s=round(wait_s, 2),
        connected=already_connected,
        setup_opened=setup_opened,
        generation_before=generation_before,
    )
    if already_connected:
        paired = True
    elif wait_s > 0:
        paired = _wait_for_new_session(bridge, generation_before, wait_s)
    else:
        paired = False
    connected_now = _bridge_connected(bridge)
    log_stage(
        log,
        "session",
        phase="current_browser",
        generation=_bridge_generation(bridge),
        generation_before=generation_before,
        connected=connected_now,
        paired=bool(paired),
    )
    if paired:
        _clear_failure()
        result = _base_result(_elapsed_ms(started))
        result["outcome"] = OUTCOME_PAIRED
        result["auto_paired"] = True
        _with_details(
            result,
            browser=_bridge_extension_id(bridge),
            extension_dir=extension_dir,
            pair_log_path=log.path if log is not None else None,
        )
        result.update(setup_fields)
        return result
    result = _fail(_elapsed_ms(started), REASON_CURRENT_BROWSER_NOT_PAIRED)
    _with_details(
        result,
        extension_dir=extension_dir,
        pair_log_path=log.path if log is not None else None,
    )
    # The setup assistant was already opened above (once per cooldown); report
    # its safe fields without opening it a second time.
    result.update(setup_fields)
    return result


def _managed_browser_alive(config: PolicyConfig) -> bool:
    """True when a managed browser profile process (or its CDP) is around.

    Best effort and never raises: used only to decide whether the failure
    cooldown may be bypassed.  Works with or without ``psutil``:

    * a live process whose command line carries ``--user-data-dir=<profile>``;
    * a CDP endpoint on the managed port that reports the Gerald extension;
    * the last port that worked, if its CDP endpoint answers again.
    """
    try:
        profile_dir = config.browser_profile_path()
    except Exception:
        return False
    try:
        if _managed_browser_running(profile_dir):
            return True
    except Exception:
        pass
    try:
        port = _managed_browser_cdp_port(profile_dir)
        if port is not None and _cdp_probe(port, 1.0) is not None:
            return True
    except Exception:
        pass
    try:
        extension_dir = config.browser_extension_path()
    except Exception:
        extension_dir = None
    if extension_dir:
        for port in config.browser_cdp_ports(span=2):
            try:
                if _cdp_probe(port, 0.6) is None:
                    continue
                extensions = _cdp_extension_list(port, _OWNERSHIP_CDP_TIMEOUT_S) or []
            except Exception:
                continue
            if any(_is_gerald_extension_entry(item, extension_dir) for item in extensions):
                return True
    return False


def _elapsed_ms(started: float) -> int:
    return max(0, int(round((_monotonic() - started) * 1000.0)))


def _provision(
    config: PolicyConfig,
    bridge: Any,
    *,
    force_refresh: bool,
    budget: float,
    log: _PairingLog | None = None,
) -> dict[str, Any]:
    """Do the actual work; caller holds ``_PAIR_LOCK``."""
    started = _monotonic()
    deadline = started + budget
    profile_dir = config.browser_profile_path()
    extension_dir = config.browser_extension_path()
    if not extension_dir:
        log_stage(log, "config", extension_found=False)
        return _fail(_elapsed_ms(started), REASON_EXTENSION_NOT_FOUND)
    log_stage(
        log,
        "config",
        extension_found=True,
        extension_dir=extension_dir,
        profile_dir=profile_dir,
    )

    located = _locate_browser(config)
    if located is None:
        log_stage(log, "executable", found=False)
        return _fail(_elapsed_ms(started), REASON_BROWSER_NOT_FOUND)
    browser_label, executable = located
    log_stage(log, "executable", found=True, browser=browser_label, path=executable)

    reuse_port, free_port = _select_ports(
        config, profile_dir, extension_dir, deadline=deadline, log=log
    )
    cdp_port: int
    if reuse_port is not None:
        # A running browser already proven to be Gerald's managed profile.
        cdp_port = reuse_port
        log_stage(log, "reuse", port=cdp_port)
    else:
        # A managed browser that is already starting must never be joined by a
        # second one: wait for its DevTools endpoint instead of launching.
        starting_port = _managed_browser_cdp_port(profile_dir)
        if starting_port is not None:
            cdp_port = starting_port
            log_stage(log, "managed_process_wait", port=cdp_port)
            if not _await_port(
                cdp_port,
                deadline,
                started,
                profile_dir=profile_dir,
                log=log,
                allow_alt_ports=True,
            ):
                return _fail(_elapsed_ms(started), REASON_CDP_UNREACHABLE)
        else:
            # Never attach to a listener that is not provably Gerald's; a free
            # port is used to launch the dedicated Gerald profile instead.
            if free_port is None:
                return _fail(_elapsed_ms(started), REASON_CDP_PORT_IN_USE)
            cdp_port = free_port
            silent = effective_managed_silent(config)
            argv = _managed_command_line(
                executable, profile_dir, cdp_port, extension_dir, silent=silent
            )
            try:
                handle = _launch(argv, _launch_env(config))
            except Exception:
                log_stage(log, "launch", ok=False, port=cdp_port, argv=argv)
                return _fail(_elapsed_ms(started), REASON_LAUNCH_FAILED)
            log_stage(
                log,
                "launch",
                ok=True,
                port=cdp_port,
                argv=argv,
                pid=int(getattr(handle, "pid", 0) or 0),
            )
            if not _await_port(
                cdp_port,
                deadline,
                started,
                profile_dir=profile_dir,
                log=log,
                allow_alt_ports=True,
            ):
                return _fail(_elapsed_ms(started), REASON_CDP_UNREACHABLE)

    # Record where we are on the bridge *before* the extension (re)loads:
    # Chrome may already have read the stored settings and pair by itself.
    generation_before = _bridge_generation(bridge)
    log_stage(
        log,
        "session",
        phase="before_load",
        generation=generation_before,
        connected=_bridge_connected(bridge),
    )

    extension_id, load_reason = _load_unpacked(
        cdp_port,
        extension_dir,
        force_refresh=force_refresh,
        timeout_s=max(0.5, min(_CDP_CALL_TIMEOUT_S, deadline - _monotonic())),
        log=log,
    )
    log_stage(
        log,
        "extension_load",
        ok=bool(extension_id),
        extension_id=extension_id,
        reason=load_reason,
        force_refresh=bool(force_refresh),
    )
    if not extension_id:
        return _fail(_elapsed_ms(started), load_reason or REASON_LOAD_FAILED)

    # A kept profile remembers geraldSettings, so a reload with an unchanged
    # token can reconnect without any seeding.  Give the extension a short
    # grace window; if it comes up on its own we skip the storage write.
    grace = min(SESSION_WAIT_AFTER_LOAD_S, max(0.0, deadline - _monotonic()))
    paired_in_grace = (
        _wait_for_new_session(bridge, generation_before, grace) if grace > 0 else False
    )
    if not paired_in_grace:
        try:
            token = bridge._provisioning_token()  # noqa: SLF001 - in-package seam
        except Exception:
            return _fail(_elapsed_ms(started), REASON_BRIDGE_UNAVAILABLE)
        seeded, seed_reason, seed_diag = _seed_settings(
            cdp_port,
            extension_id,
            token,
            int(bridge.port),
            timeout_s=max(0.5, min(_CDP_CALL_TIMEOUT_S, deadline - _monotonic())),
        )
        log_stage(
            log,
            "seed",
            ok=bool(seeded),
            reason=seed_reason,
            **(seed_diag or {}),
        )
        if not seeded:
            return _fail(_elapsed_ms(started), seed_reason or REASON_SEED_FAILED)
    else:
        log_stage(log, "seed", ok=True, skipped=True, reason="connected_without_seed")

    # Wait for the extension's hello on the bridge (a new session generation).
    remaining = max(0.5, deadline - _monotonic())
    connected = paired_in_grace or _wait_for_new_session(bridge, generation_before, remaining)
    log_stage(
        log,
        "session",
        phase="after_seed",
        generation=_bridge_generation(bridge),
        generation_before=generation_before,
        connected=connected,
        waited_s=round(max(0.0, deadline - _monotonic()), 2),
    )
    if not connected:
        # The extension took the storage write but never said hello.
        return _fail(_elapsed_ms(started), REASON_CONNECT_TIMEOUT)

    _record_success(cdp_port)
    result = _base_result(_elapsed_ms(started))
    result["outcome"] = OUTCOME_PAIRED
    result["auto_paired"] = True
    return _with_details(
        result,
        browser=browser_label,
        profile_dir=profile_dir,
        extension_dir=extension_dir,
        cdp_port=cdp_port,
        extension_id=extension_id,
        pair_log_path=log.path if log is not None else None,
    )


def log_stage(log: _PairingLog | None, event: str, **fields: Any) -> None:
    """Write one diagnostic stage record (no-op when logging is off)."""
    if log is not None:
        log.stage(event, **fields)


def _cdp_wait_deadline(started: float, deadline: float) -> float:
    """How long ``_wait_for_cdp`` may wait for a just-launched browser.

    Gives the endpoint a real post-launch window (Chrome on a cold profile can
    need 10-15s) while reserving :data:`_RESERVED_AFTER_CDP_S` of the attempt
    budget for extension load, seeding and the bridge hello.
    """
    wait_until = min(started + _POST_LAUNCH_WAIT_S, deadline)
    reserved = deadline - _RESERVED_AFTER_CDP_S
    if reserved > started:
        wait_until = min(wait_until, reserved)
    return max(started, wait_until)


def _await_port(
    port: int,
    deadline: float,
    started: float,
    *,
    profile_dir: str = "",
    log: _PairingLog | None = None,
    allow_alt_ports: bool = False,
) -> bool:
    """Wait for *port*'s CDP endpoint, falling back to the managed port.

    Bounded by :func:`_cdp_wait_deadline`.  When the managed profile process is
    alive but the chosen port stays silent (a continuation launch can make
    Chrome reuse the port recorded in the profile's ``DevToolsActivePort``
    file), the port the managed browser actually reports is tried before giving
    up.
    """
    wait_deadline = _cdp_wait_deadline(started, deadline)
    if _wait_for_cdp(port, wait_deadline, log=log):
        return True
    if not allow_alt_ports or not profile_dir or _monotonic() >= wait_deadline:
        return False
    try:
        alt_port = _managed_browser_cdp_port(profile_dir)
    except Exception:
        alt_port = None
    if alt_port is None or int(alt_port) == int(port):
        return False
    log_stage(log, "cdp_alt_port", port=alt_port, tried_port=port)
    return _wait_for_cdp(alt_port, wait_deadline, log=log)


def _launch_env(config: PolicyConfig) -> dict[str, str]:
    """Minimal environment for the launched browser (no secret-bearing vars)."""
    keys = (
        "PATH",
        "SYSTEMROOT",
        "SYSTEMDRIVE",
        "WINDIR",
        "COMSPEC",
        "PATHEXT",
        "TEMP",
        "TMP",
        "USERPROFILE",
        "HOMEDRIVE",
        "HOMEPATH",
        "USERNAME",
        "USERDOMAIN",
        "COMPUTERNAME",
        "PROCESSOR_ARCHITECTURE",
        "NUMBER_OF_PROCESSORS",
        "OS",
        "LANG",
        "LOCALAPPDATA",
        "APPDATA",
        "ProgramFiles",
        "ProgramFiles(x86)",
    )
    env: dict[str, str] = {}
    for key in keys:
        value = os.environ.get(key)
        if value:
            env[key] = value
    return env


def _select_ports(
    config: PolicyConfig,
    profile_dir: str,
    extension_dir: str,
    *,
    deadline: float | None = None,
    log: _PairingLog | None = None,
) -> tuple[int | None, int | None]:
    """Return ``(reuse_port, free_port)`` over the bounded candidate span.

    ``reuse_port`` is set only when a listener is *proven* to be Gerald's
    managed profile (its ``--user-data-dir`` or its extension path).  A listener
    that is not proven — the user's normal Chrome, another automation tool — is
    skipped and never attached to.  ``free_port`` is the first loopback port
    with nothing listening on it.

    The scan itself is bounded: see :data:`_PORT_SCAN_BUDGET_S`.  Stops early
    as soon as a proven Gerald listener is found or a free launch port is known.
    """
    chosen: tuple[int | None, int | None] | None = None
    free_port: int | None = None
    answered_ports: list[int] = []
    candidates = tuple(config.browser_cdp_ports())
    scan_started = _monotonic()
    scan_deadline = scan_started + _PORT_SCAN_BUDGET_S
    if deadline is not None:
        scan_deadline = min(scan_deadline, deadline)
    try:
        for port in candidates:
            answered_cdp = _cdp_probe(port) is not None
            if answered_cdp:
                answered_ports.append(port)
            if not answered_cdp and free_port is None and _probe_port_free(port):
                free_port = port
            if answered_cdp and _port_belongs_to_gerald(port, profile_dir, extension_dir):
                chosen = (port, free_port)
                break
            if free_port is not None and _monotonic() >= scan_deadline:
                # A safe launch port is known and the scan budget is spent:
                # stop probing ports instead of burning the whole attempt.
                break
        if chosen is None:
            chosen = (None, free_port)
    finally:
        if log is not None:
            log.stage(
                "ports_scanned",
                candidates=list(candidates),
                cdp_answered=answered_ports,
                reuse_port=chosen[0] if chosen else None,
                free_port=chosen[1] if chosen else None,
                elapsed_ms=_elapsed_ms(scan_started),
            )
    return chosen


def _wait_for_cdp(port: int, deadline: float, *, log: _PairingLog | None = None) -> bool:
    """Poll ``/json/version`` on *port* until *deadline*."""
    started = _monotonic()
    if log is not None:
        log.stage("cdp_wait_start", port=int(port), budget_s=round(max(0.0, deadline - started), 2))
    probes = 0
    while True:
        now = _monotonic()
        if now >= deadline:
            break
        probes += 1
        payload = _cdp_probe(port, 1.2)
        if payload is not None:
            version = str(payload.get("Browser") or "").strip() or None
            if log is not None:
                log.stage(
                    "cdp_ready",
                    port=int(port),
                    probes=probes,
                    waited_ms=_elapsed_ms(started),
                    browser_version=version,
                )
            return True
        if log is not None and probes % 8 == 0:
            log.stage("cdp_probe", port=int(port), probes=probes, waited_ms=_elapsed_ms(started))
        time.sleep(_CDP_POLL_INTERVAL_S)
    if log is not None:
        log.stage("cdp_wait_timeout", port=int(port), probes=probes, waited_ms=_elapsed_ms(started))
    return False


def _wait_for_new_session(bridge: Any, generation_before: int, timeout_s: float) -> bool:
    waiter = getattr(bridge, "wait_for_session", None)
    if callable(waiter):
        try:
            return bool(waiter(after_generation=generation_before, timeout_s=timeout_s))
        except Exception:
            return False
    # Fallback for a fake bridge without the waiter: bounded polling.
    deadline = _monotonic() + max(0.0, timeout_s)
    while _monotonic() < deadline:
        if _bridge_connected(bridge) and _bridge_generation(bridge) > generation_before:
            return True
        time.sleep(0.1)
    return False


__all__ = [
    "FAILURE_COOLDOWN_S",
    "MAX_ATTEMPT_BUDGET_S",
    "OUTCOME_ALREADY_CONNECTED",
    "OUTCOME_DISABLED",
    "OUTCOME_FAILED",
    "OUTCOME_PAIRED",
    "REASON_AUTO_PAIR_DISABLED",
    "REASON_BRIDGE_UNAVAILABLE",
    "REASON_BROWSER_DISABLED",
    "REASON_BROWSER_NOT_FOUND",
    "REASON_CDP_PORT_IN_USE",
    "REASON_CDP_UNREACHABLE",
    "REASON_CONNECT_TIMEOUT",
    "REASON_CURRENT_BROWSER_NOT_PAIRED",
    "CURRENT_BROWSER_SETUP_WAIT_S",
    "CURRENT_BROWSER_WAIT_S",
    "REASON_EXTENSION_NOT_FOUND",
    "REASON_EXTENSION_WORKER_NOT_FOUND",
    "REASON_LAUNCH_FAILED",
    "REASON_LOAD_FAILED",
    "REASON_SEED_FAILED",
    "REASON_UNSUPPORTED_CHROME",
    "SETUP_ASSIST_COOLDOWN_S",
    "SILENT_HEADLESS_FLAG",
    "SUCCESS_OUTCOMES",
    "effective_managed_silent",
    "ensure_paired",
    "managed_launch_args",
    "restart_managed_browser",
    "stop_managed_browser",
    "reset_auto_pair_state",
    "reset_setup_assist_state",
    "set_pairing_seams",
]
