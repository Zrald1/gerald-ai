"""Canonical ``browser_*`` tools — Gerald driving the user's real browser.

Every function here is a thin, fail-closed wrapper around the loopback
:mod:`gerald_tools.browser_bridge`:

* URLs are validated against an allowlist (``http``, ``https`` and the literal
  ``about:blank``).  Embedded credentials and every other scheme
  (``javascript:``, ``data:``, ``file:``, ``chrome:``, …) are refused.
* Output is bounded (``browser_max_text``) and redacted before it reaches the
  model.  Screenshot bytes never travel as base64: they are decoded and written
  to a PNG inside an allowed root, and only the confined path is returned.
* ``browser_evaluate_script`` is disabled unless
  ``GERALD_BROWSER_ALLOW_EVAL=1``.
* Failures use the daemon envelope
  ``{"ok": false, "error": {"code", "message", "sent", "may_have_run"}}``.
  ``sent`` is ``false`` when the command never left this process, ``true`` when
  the extension answered, and ``"unknown"`` when the socket died or the
  deadline expired after a dispatch was attempted.  ``may_have_run`` is true
  for state-changing commands in that state, so a caller never retries blindly.
* Auto-pair: when a command (or ``browser_status``) finds no connected
  extension, Gerald asks ``gerald_tools.browser_pairing`` to pair.  The default
  ``GERALD_BROWSER_TARGET=current`` mode only waits briefly for the Gerald
  extension already installed in the user's own/default browser to connect
  (nothing is launched); ``GERALD_BROWSER_TARGET=managed`` keeps the legacy
  managed-profile/CDP auto-pair path as an explicit fallback.  The helper is
  imported lazily so the tools keep working when it is absent.  A command is
  retried **once**, and only when the first attempt was
  ``browser_not_connected`` with ``sent: false``.
* One-time setup helper: when current-browser pairing ends with
  ``current_browser_not_paired`` and ``GERALD_BROWSER_SETUP_ASSIST`` is on
  (default), pairing opens the local setup guide, the browser's extensions
  page and the token file once per cooldown and reports only safe setup
  metadata (``setup_opened`` / ``setup_guide_path`` / ``setup_error`` /
  ``setup``).  ``browser_setup`` opens the same helper on demand; it never
  copies, returns or logs the pairing token.
* Search: by default (``GERALD_BROWSER_SEARCH_URL=browser-default``) no
  ``url`` param is sent, so the extension uses ``chrome.search.query`` and the
  user's configured default provider.  A concrete template URL overrides it.
* Read-only recovery: a method in ``browser_bridge.READ_ONLY_METHODS`` whose
  envelope is ``browser_disconnected`` with ``may_have_run: false`` (the
  session that should have answered was replaced before the command was
  dispatched) is replayed once — directly when a newer session is connected,
  otherwise after the same auto-pair path.  Re-reading a page cannot change
  browser state; mutating methods and ``sent:"unknown"``/``may_have_run`` are
  never retried.
* The pairing token is never read, logged or returned here: in managed mode
  the value is seeded by the pairing helper directly into the extension's
  storage (current mode never reads it); this module only ever reports the
  token *file* path.
"""

from __future__ import annotations

import base64
import binascii
import os
import time
from typing import Any, Callable, Mapping, Sequence
from urllib.parse import parse_qsl, quote, urlencode, urlsplit, urlunsplit

from . import browser_bridge
from . import browser_setup as _browser_setup
from .browser_bridge import BrowserBridge, BrowserBridgeError, error_envelope, get_bridge
from .policy import (
    BROWSER_TARGET_MANAGED,
    DEFAULT_BROWSER_SEARCH_URL,
    MAX_BROWSER_MAX_TEXT,
    MIN_BROWSER_MAX_TEXT,
    PolicyConfig,
    PolicyError,
    is_default_browser_search_url,
    redact_text,
)
# ``browser_wait_state`` lives in ``wait_state.py`` (shared with the desktop
# wait) but is a canonical ``browser_*`` tool, so it is re-exported here: the
# browser tool table and every ``browser_*`` attribute live on this module.
from .wait_state import browser_wait_state

#: Per-method request budgets (seconds).  Each stays inside the MCP runtime's
#: own tool-call budget so a bridge timeout is reported honestly.
_TIMEOUTS: dict[str, float] = {
    "status": 8.0,
    "observe": 8.0,
    "list_tabs": 12.0,
    "get_active_tab": 10.0,
    "get_page_text": 20.0,
    "get_page_html": 20.0,
    "get_page_snapshot": 25.0,
    "find_elements": 15.0,
    "screenshot": 25.0,
    "wait_for": 60.0,
    "open_tab": 25.0,
    "navigate": 25.0,
    "search": 30.0,
    "switch_tab": 12.0,
    "scroll": 15.0,
    "click": 20.0,
    "type_text": 20.0,
    "press_key": 20.0,
    "close_tab": 12.0,
    "evaluate": 25.0,
    # Window / workspace control.
    "list_windows": 12.0,
    "get_window": 10.0,
    "tab_metrics": 10.0,
    "window_update": 15.0,
    "window_create": 20.0,
    "detach_tabs": 25.0,
    "move_tab": 15.0,
    "focus_window": 12.0,
    "restore_windows": 20.0,
    "window_close": 15.0,
    "workspace_arrange": 30.0,
}

MAX_TABS = 100
MAX_TITLES_CHARS = 300
MAX_URL_CHARS = 2000
MAX_MESSAGE_CHARS = 500
MAX_SELECTOR_CHARS = 500
MAX_KEY_CHARS = 40
MAX_QUERY_CHARS = 400
MAX_ELEMENTS = 100
#: ``browser_observe`` caps.  The extension emits at most 300 elements per tab;
#: the daemon truncates defensively at 500 and clamps ``wait_ms`` to 3000 ms
#: (the per-call bridge budget must exceed the wait — see ``_TIMEOUTS``).
MAX_OBSERVE_ELEMENTS = 500
MAX_OBSERVE_WAIT_MS = 3000
OBSERVE_SCOPES: tuple[str, ...] = ("tab", "all")
MAX_SCREENSHOT_BYTES = 8 * 1024 * 1024

#: Bounded ranges for window/tab identifiers and window geometry.  Chrome
#: window bounds are screen pixels; the upper bound is generous but finite so a
#: nonsense number can never leave the daemon.
MAX_WINDOW_ID = 2_147_483_647
MAX_TAB_ID = 2_147_483_647
MAX_COORD = 20_000
MIN_WINDOW_DIM = 200
MAX_WINDOW_DIM = 20_000
MAX_TAB_BATCH = 100

#: ``chrome.windows.update`` window states.  A state such as ``minimized`` can
#: never be combined with bounds in one call (the extension refuses it too).
WINDOW_STATES: tuple[str, ...] = ("normal", "minimized", "maximized", "fullscreen")
#: States that must not be combined with bounds.
EXCLUSIVE_WINDOW_STATES: frozenset[str] = frozenset(
    {"minimized", "maximized", "fullscreen"}
)
WINDOW_SIDES: frozenset[str] = frozenset({"left", "right"})

#: Result keys that carry a bounded screen point from browser pointer tools.
SCREEN_POINT_KEYS: tuple[str, ...] = ("screen_x", "screen_y", "screen_point_approx")

#: Result keys that must never reach the model even if the extension sends them.
_DROP_KEYS = frozenset(
    {
        "token",
        "pairing_token",
        "pairing_code",
        "pairingcode",
        "gerald-pair",
        "cookie",
        "cookies",
        "set-cookie",
        "authorization",
        "password",
        "passwd",
        "secret",
        "localstorage",
        "local_storage",
    }
)

_ALLOWED_SCHEMES = frozenset({"http", "https"})
_ALLOWED_LITERAL_URLS = frozenset({"about:blank"})

# ---------------------------------------------------------------------------
# Test seam: inject a fake bridge instead of starting the real WebSocket server
# ---------------------------------------------------------------------------

_BRIDGE_OVERRIDE: BrowserBridge | None = None


def set_bridge_override(bridge: BrowserBridge | None) -> None:
    """Inject a bridge implementation for tests (``None`` restores the default)."""
    global _BRIDGE_OVERRIDE
    _BRIDGE_OVERRIDE = bridge


def _resolve_bridge(config: PolicyConfig) -> BrowserBridge | None:
    if _BRIDGE_OVERRIDE is not None:
        return _BRIDGE_OVERRIDE
    if not config.browser_enabled:
        return None
    try:
        return get_bridge(config)
    except BrowserBridgeError as exc:
        if exc.code == "browser_disabled":
            return None
        raise


# ---------------------------------------------------------------------------
# Auto-pair seam
#
# ``gerald_tools.browser_pairing`` pairs the Gerald extension: by default
# (``GERALD_BROWSER_TARGET=current``) it only waits briefly for the extension
# installed in the user's own browser; ``managed`` is the explicit fallback
# that launches a dedicated profile, loads the extension there and seeds the
# pairing settings into that profile's extension storage.  It is imported
# lazily so these tools still work when the module is absent, and it is never
# allowed to leak the token: only the fixed, token-free projection below
# reaches tool output.
# ---------------------------------------------------------------------------

_PAIRING_OVERRIDE: Callable[..., Mapping[str, Any]] | None = None

#: Keys of ``ensure_paired``'s result that are safe to show the model.
_AUTO_PAIR_KEYS = (
    "outcome",
    "reason",
    "hint",
    "browser",
    "profile_dir",
    "extension_dir",
    "cdp_port",
    "extension_id",
    "pair_log_path",
    "elapsed_ms",
    # One-time setup assistant (current-browser mode, token-free metadata).
    "setup_opened",
    "setup_guide_path",
    "setup_error",
    "pairing_code_issued",
    "pairing_code_ttl_s",
    "setup",
)

#: Keys of the nested ``setup`` map that may reach the model.
_SETUP_MAP_KEYS = (
    "opened",
    "guide_path",
    "skipped",
    "error",
    "cooldown_remaining_s",
    "pairing_code_issued",
)

#: Outcomes that mean "the extension is connected now".
_PAIRED_OUTCOMES = frozenset({"paired", "already_connected"})


def set_pairing_override(ensure_paired: Callable[..., Mapping[str, Any]] | None) -> None:
    """Inject a pairing helper for tests (``None`` restores the default)."""
    global _PAIRING_OVERRIDE
    _PAIRING_OVERRIDE = ensure_paired


def _call_ensure_paired(
    config: PolicyConfig,
    *,
    force_refresh: bool = False,
    timeout_s: float | None = None,
) -> dict[str, Any]:
    """Invoke the pairing helper defensively and return a token-free result.

    Never raises and never includes exception text: only the exception type
    name is reported, so nothing the helper prints can carry a token into the
    tool result.
    """
    helper = _PAIRING_OVERRIDE
    if helper is None:
        try:
            from . import browser_pairing as _browser_pairing  # lazy: optional
        except Exception:
            _browser_pairing = None  # type: ignore[assignment]
        helper = getattr(_browser_pairing, "ensure_paired", None) if _browser_pairing else None
    if not callable(helper):
        return {
            "auto_paired": False,
            "outcome": "failed",
            "reason": "auto_pair_unavailable",
            "elapsed_ms": 0,
        }
    try:
        raw = helper(config, force_refresh=bool(force_refresh), timeout_s=timeout_s)
    except TypeError:
        # Tolerate a helper without the optional timeout_s keyword.
        try:
            raw = helper(config, force_refresh=bool(force_refresh))
        except Exception as exc:
            return {
                "auto_paired": False,
                "outcome": "failed",
                "reason": f"auto_pair_error:{type(exc).__name__}",
                "elapsed_ms": 0,
            }
    except Exception as exc:
        return {
            "auto_paired": False,
            "outcome": "failed",
            "reason": f"auto_pair_error:{type(exc).__name__}",
            "elapsed_ms": 0,
        }
    if not isinstance(raw, Mapping):
        return {
            "auto_paired": False,
            "outcome": "failed",
            "reason": "auto_pair_bad_result",
            "elapsed_ms": 0,
        }
    return dict(raw)


def _setup_map_view(raw: Any) -> dict[str, Any]:
    """Project the nested setup map onto its fixed, safe keys."""
    if not isinstance(raw, Mapping):
        return {}
    view: dict[str, Any] = {}
    for key in _SETUP_MAP_KEYS:
        if key not in raw:
            continue
        value = raw.get(key)
        if key == "opened":
            view[key] = bool(value)
        elif key == "guide_path":
            if isinstance(value, str) and value:
                view[key] = redact_text(value)[:260]
        elif key == "cooldown_remaining_s":
            try:
                view[key] = float(value)
            except (TypeError, ValueError):
                continue
        else:
            if isinstance(value, str) and value:
                view[key] = redact_text(value)[:64]
    return view


def _auto_pair_view(raw: Mapping[str, Any]) -> dict[str, Any]:
    """Project a pairing result onto the fixed, model-safe key set."""
    view: dict[str, Any] = {}
    outcome = str(raw.get("outcome") or "failed")[:40]
    view["outcome"] = outcome
    for key in _AUTO_PAIR_KEYS:
        if key == "outcome" or key not in raw:
            continue
        value = raw.get(key)
        if key in {"cdp_port", "elapsed_ms"}:
            try:
                view[key] = int(value) if value is not None else None
            except (TypeError, ValueError):
                continue
        elif key in {"profile_dir", "extension_dir", "pair_log_path", "setup_guide_path"}:  # noqa: E501
            if isinstance(value, str) and value:
                text = redact_text(value)
                view[key] = text[:260]
        elif key == "hint":
            if isinstance(value, str) and value:
                view[key] = redact_text(value)[:300]
        elif key == "setup":
            setup_view = _setup_map_view(value)
            if setup_view:
                view[key] = setup_view
        elif key == "setup_opened":
            if isinstance(value, bool):
                view[key] = value
        else:
            if isinstance(value, str) and value:
                view[key] = redact_text(value)[:64]
    reported = raw.get("auto_paired")
    view["auto_paired"] = bool(reported) if isinstance(reported, bool) else outcome == "paired"
    return view


def _pair_failure_hint(pair: Mapping[str, Any]) -> str:
    """Model-safe sentence explaining why auto-pair did not connect."""
    outcome = str(pair.get("outcome") or "failed")
    reason = str(pair.get("reason") or "")
    if outcome == "disabled" or reason == "auto_pair_disabled":
        return (
            "automatic pairing is disabled (GERALD_BROWSER_AUTO_PAIR=0); open the "
            "Gerald Browser extension popup, load it unpacked if needed, and paste "
            "the pairing token from the bridge token file"
        )
    if reason == "current_browser_not_paired":
        # Keep this short: it is embedded in error messages and must survive
        # the hint clip in ``_auto_pair_view`` without being cut mid-sentence.
        # The extension folder is already reported as ``auto_pair.extension_dir``.
        if pair.get("setup_opened"):
            return (
                "the Gerald Browser extension is not connected in the current/"
                "default browser; the one-time setup helper was opened (guide, "
                "extensions page, token file) — load it there once and press "
                "Save & connect; Gerald will not create a separate browser profile"
            )
        return (
            "the Gerald Browser extension is not connected in the current/default "
            "browser; load it there once (chrome://extensions, Developer mode, Load "
            "unpacked) and press Save & connect; Gerald will not create a separate "
            "browser profile"
        )
    detail = f" ({reason})" if reason else ""
    log_path = pair.get("pair_log_path")
    log_hint = f" (diagnostics: {log_path})" if isinstance(log_path, str) and log_path else ""
    return (
        f"automatic browser pairing did not succeed{detail}{log_hint}; retry "
        "browser_pair, or open the Gerald Browser extension popup and connect it "
        "manually with the pairing token from the bridge token file"
    )


def _should_auto_pair_retry(envelope: Mapping[str, Any]) -> bool:
    """True only for an unsent ``browser_not_connected`` failure.

    Never true for timeouts, disconnects, send failures or any result with
    ``sent`` other than ``False`` (``sent ``unknown``/``may_have_run`` means the
    command may already have run and must not be replayed).
    """
    if envelope.get("ok"):
        return False
    error = envelope.get("error")
    if not isinstance(error, Mapping):
        return False
    if str(error.get("code") or "") != "browser_not_connected":
        return False
    if error.get("sent", False) is not False:
        return False
    if error.get("may_have_run"):
        return False
    return True


def _should_read_only_retry(method: str, envelope: Mapping[str, Any]) -> bool:
    """True when a *read-only* command may be safely replayed after a disconnect.

    Only methods in :data:`gerald_tools.browser_bridge.READ_ONLY_METHODS` are
    eligible: re-reading a page cannot change browser state.  The failure must
    be a ``browser_disconnected`` whose envelope proves the command never ran
    (``may_have_run`` false — the session that should have answered was
    replaced or dropped before it dispatched the call).  Mutating methods,
    ``sent:"unknown"`` and ``may_have_run:true`` are never retried.
    """
    if method not in browser_bridge.READ_ONLY_METHODS:
        return False
    if envelope.get("ok"):
        return False
    error = envelope.get("error")
    if not isinstance(error, Mapping):
        return False
    if str(error.get("code") or "") != "browser_disconnected":
        return False
    may_have_run = error.get("may_have_run")
    if may_have_run is not False:
        return False
    return True


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------


def _error(code: str, message: str, *, sent: bool | str = False, may_have_run: bool = False) -> dict[str, Any]:
    return error_envelope(code, message, sent=sent, may_have_run=may_have_run)


def _bound(value: str, limit: int) -> tuple[str, bool]:
    """Clip *value* so the returned text never exceeds *limit* characters."""
    limit = max(1, int(limit))
    if len(value) <= limit:
        return value, False
    return value[: limit - 1] + "…", True


def _max_text(config: PolicyConfig) -> int:
    try:
        limit = int(config.browser_max_text)
    except (TypeError, ValueError):
        limit = MIN_BROWSER_MAX_TEXT
    return max(MIN_BROWSER_MAX_TEXT, min(limit, MAX_BROWSER_MAX_TEXT))


def _scrub_url(url: str) -> str:
    """Drop userinfo and redact secret-looking query parameter values."""
    try:
        parts = urlsplit(url)
    except ValueError:
        return redact_text(url)
    netloc = parts.netloc
    if "@" in netloc:
        netloc = netloc.rsplit("@", 1)[-1]
    query = parts.query
    if query:
        pairs = []
        for key, value in parse_qsl(query, keep_blank_values=True):
            lowered = key.lower()
            if any(
                marker in lowered
                for marker in (
                    "token",
                    "secret",
                    "password",
                    "passwd",
                    "key",
                    "auth",
                    "sig",
                    "gerald-pair",
                    "pairing",
                )
            ):
                pairs.append((key, "***"))
            else:
                pairs.append((key, redact_text(value)))
        query = urlencode(pairs)
    fragment = parts.fragment
    if fragment and "gerald-pair" in fragment.lower():
        # The one-time auto-pair code lives in the guide URL fragment; it must
        # never reach the model, a log or a tool result.
        fragment = ""
    try:
        cleaned = urlunsplit((parts.scheme, netloc, parts.path, query, fragment))
    except ValueError:  # pragma: no cover - defensive
        cleaned = url
    return redact_text(cleaned)


def _redact_value(
    value: Any, *, depth: int = 0, max_string: int = 4000, list_limit: int = 200
) -> Any:
    """Recursively redact/bound a value coming from the extension."""
    if depth > 6:
        return None
    if isinstance(value, str):
        text = redact_text(value)
        if len(text) > max_string:
            text = text[: max(1, max_string - 1)] + "…"
        return text
    if isinstance(value, bool) or isinstance(value, (int, float)) or value is None:
        return value
    if isinstance(value, Mapping):
        out: dict[str, Any] = {}
        for key, item in list(value.items())[:200]:
            name = str(key)
            if name.lower() in _DROP_KEYS:
                continue
            out[name] = _redact_value(
                item, depth=depth + 1, max_string=max_string, list_limit=list_limit
            )
        return out
    if isinstance(value, (list, tuple)):
        return [
            _redact_value(item, depth=depth + 1, max_string=max_string, list_limit=list_limit)
            for item in list(value)[: max(1, int(list_limit))]
        ]
    return redact_text(str(value))[:max_string]


def _sanitize_result(
    result: Mapping[str, Any] | None, *, max_string: int, list_limit: int = 200
) -> dict[str, Any]:
    if not isinstance(result, Mapping):
        return {}
    cleaned = _redact_value(dict(result), max_string=max_string, list_limit=list_limit)
    return cleaned if isinstance(cleaned, dict) else {}


def _clamp_coord(value: Any) -> int | None:
    """Coerce a finite numeric coordinate into ``-MAX_COORD..MAX_COORD``."""
    if isinstance(value, bool) or value is None:
        return None
    if not isinstance(value, (int, float)):
        if not isinstance(value, str) or not value.strip():
            return None
        try:
            value = float(value.strip())
        except ValueError:
            return None
    try:
        number = float(value)
    except (TypeError, ValueError):
        return None
    if number != number or number in (float("inf"), float("-inf")):
        return None
    return max(-MAX_COORD, min(int(round(number)), MAX_COORD))


def _screen_point_projection(result: Mapping[str, Any]) -> dict[str, Any]:
    """Keep only bounded numeric screen coordinates from a pointer result.

    Browser pointer tools (``click``, selector-driven ``scroll``/``type_text``)
    may return the approximate screen point of the action so the overlay cursor
    can land there.  Only the three numeric keys below are copied; nothing else
    from the result (selectors, URLs, text) is touched or forwarded.
    """
    x = _clamp_coord(result.get("screen_x"))
    y = _clamp_coord(result.get("screen_y"))
    if x is None or y is None:
        return {}
    projection: dict[str, Any] = {"screen_x": x, "screen_y": y}
    if result.get("screen_point_approx") is True:
        projection["screen_point_approx"] = True
    return projection


def _attach_screen_point(result: dict[str, Any]) -> dict[str, Any]:
    """Normalize a pointer result's bounded screen point in place.

    Only ``screen_x``/``screen_y`` (clamped to ``±MAX_COORD`` integers) and the
    boolean ``screen_point_approx`` survive; any other value under those keys
    is removed rather than passed to the model.
    """
    projection = _screen_point_projection(result)
    for key in SCREEN_POINT_KEYS:
        result.pop(key, None)
    result.update(projection)
    return result


def _int_arg(name: str, value: Any, *, low: int, high: int) -> int:
    """Validate one bounded integer argument (``invalid_argument`` on failure)."""
    if isinstance(value, bool):
        raise PolicyError("invalid_argument", f"{name} must be an integer")
    try:
        number = int(value)
    except (TypeError, ValueError):
        raise PolicyError("invalid_argument", f"{name} must be an integer") from None
    if isinstance(value, float) and not value.is_integer():
        raise PolicyError("invalid_argument", f"{name} must be an integer")
    if number < low or number > high:
        raise PolicyError("invalid_argument", f"{name} must be between {low} and {high}")
    return number


def _opt_int_arg(name: str, value: Any, *, low: int, high: int) -> int | None:
    if value is None:
        return None
    return _int_arg(name, value, low=low, high=high)


def _enum_arg(name: str, value: Any, allowed: Sequence[str]) -> str:
    if not isinstance(value, str) or not value.strip():
        raise PolicyError("invalid_argument", f"{name} must be a string")
    candidate = value.strip().lower()
    if candidate not in allowed:
        raise PolicyError(
            "invalid_argument",
            f"{name} must be one of: " + ", ".join(allowed),
        )
    return candidate


def validate_browser_url(url: object, *, allow_blank: bool = True) -> str:
    """Validate a browser URL against the Gerald allowlist.

    Only ``http``/``https`` with a host, and the literal ``about:blank`` (when
    *allow_blank*), are accepted.  Credentials embedded in the URL are refused
    because they would be echoed back into the conversation.
    """
    if not isinstance(url, str) or not url.strip():
        raise PolicyError("invalid_argument", "url must be a non-empty string")
    candidate = url.strip()
    if len(candidate) > MAX_URL_CHARS:
        raise PolicyError("invalid_argument", f"url exceeds {MAX_URL_CHARS} characters")
    if any(ch in candidate for ch in ("\x00", "\n", "\r")):
        raise PolicyError("invalid_argument", "url contains control characters")
    if allow_blank and candidate in _ALLOWED_LITERAL_URLS:
        return candidate
    try:
        parts = urlsplit(candidate)
    except ValueError as exc:
        raise PolicyError("invalid_argument", f"url could not be parsed: {exc}") from exc
    scheme = (parts.scheme or "").lower()
    if scheme not in _ALLOWED_SCHEMES:
        raise PolicyError(
            "url_scheme_not_allowed",
            f"only http, https and about:blank URLs are allowed (got {scheme or 'no scheme'!r})",
        )
    if not parts.netloc:
        raise PolicyError("invalid_argument", "url must include a host")
    if parts.username or parts.password:
        raise PolicyError("invalid_argument", "urls with embedded credentials are not allowed")
    return candidate


def _search_url(config: PolicyConfig, query: str) -> str | None:
    """Concrete search URL, or ``None`` for the browser's own default provider.

    ``GERALD_BROWSER_SEARCH_URL`` defaults to the ``browser-default`` sentinel
    (also ``default`` / ``chrome-default`` / ``browser_default``): then no
    ``url`` param is sent and the extension uses ``chrome.search.query`` — the
    user's configured default provider.  A concrete template URL overrides it.
    """
    raw = getattr(config, "browser_search_url", None) or DEFAULT_BROWSER_SEARCH_URL
    if is_default_browser_search_url(raw):
        return None
    template = str(raw).strip()
    encoded = quote(query, safe="")
    if "{q}" in template:
        url = template.replace("{q}", encoded)
    else:
        joiner = "&" if "?" in template else "?"
        url = f"{template}{joiner}q={encoded}"
    return validate_browser_url(url, allow_blank=False)


def _bridge_call(
    config: PolicyConfig,
    method: str,
    params: Mapping[str, Any] | None = None,
    *,
    timeout_s: float | None = None,
) -> dict[str, Any]:
    """Dispatch one command through the bridge and return its envelope.

    When the first attempt fails with an unsent ``browser_not_connected``, the
    pairing helper is asked once to pair the Gerald extension in the user's
    current/default browser (``GERALD_BROWSER_TARGET=managed`` is the explicit
    managed-profile CDP fallback) and the original request is replayed exactly
    once if pairing succeeded.
    """
    try:
        bridge = _resolve_bridge(config)
    except BrowserBridgeError as exc:
        return _error(
            exc.code or "browser_bridge_error",
            f"{exc.message}; call browser_pair to retry once the bridge can start",
            sent=False,
        )
    if bridge is None:
        return _error(
            "browser_disabled",
            "browser tools are disabled (GERALD_BROWSER_DISABLE is set)",
            sent=False,
        )
    budget = timeout_s if timeout_s is not None else _TIMEOUTS.get(method, 20.0)
    payload = dict(params or {})
    if method in _SILENT_WIRE_METHODS and "silent" not in payload:
        # Always send the resolved boolean so the extension needs no env
        # knowledge of its own (per-call param > session override > env).
        payload["silent"] = _resolve_silent(config)
    try:
        envelope = bridge.request_sync(method, payload, timeout_s=budget)
    except BrowserBridgeError as exc:
        return _error(exc.code, exc.message, sent=False)
    except Exception as exc:  # pragma: no cover - defensive
        return _error("browser_bridge_error", f"{type(exc).__name__}: {exc}", sent=False)
    if not _should_auto_pair_retry(envelope):
        if _should_read_only_retry(method, envelope):
            return _retry_read_only_after_disconnect(
                config, bridge, method, payload, budget, envelope
            )
        return envelope
    # First failure was an unsent `browser_not_connected`: try auto-pair once
    # and replay the original request exactly once when pairing succeeded.
    pair = _auto_pair_view(_call_ensure_paired(config))
    outcome = str(pair.get("outcome") or "failed")
    if outcome not in _PAIRED_OUTCOMES:
        # Auto-pair failed/disabled: keep the original failure honest (nothing
        # was sent) and append an actionable, token-free explanation.
        error = dict(envelope.get("error") or {})
        original = str(error.get("message") or "no browser extension is connected")
        error["message"] = f"{original}; {_pair_failure_hint(pair)}"[:MAX_MESSAGE_CHARS]
        error["sent"] = False
        error["may_have_run"] = False
        return {"ok": False, "error": error}
    retry_bridge = _resolve_bridge(config)
    if retry_bridge is None:  # pragma: no cover - pairing succeeded without a bridge
        return envelope
    try:
        return retry_bridge.request_sync(method, payload, timeout_s=budget)
    except BrowserBridgeError as exc:
        return _error(exc.code, exc.message, sent=False)
    except Exception as exc:  # pragma: no cover - defensive
        return _error("browser_bridge_error", f"{type(exc).__name__}: {exc}", sent=False)


def _bridge_connected(bridge: BrowserBridge | None) -> bool:
    """Best-effort ``connected`` flag from the bridge status (never raises)."""
    if bridge is None:
        return False
    try:
        status = bridge.status()
    except Exception:
        return False
    if not isinstance(status, Mapping):
        return False
    return bool(status.get("connected"))


def _retry_read_only_after_disconnect(
    config: PolicyConfig,
    bridge: BrowserBridge,
    method: str,
    payload: Mapping[str, Any],
    budget: float,
    envelope: Mapping[str, Any],
) -> dict[str, Any]:
    """Replay one read-only command once after a safe session disconnect.

    Only reached through :func:`_should_read_only_retry`: the method is
    read-only and the envelope proved the command never ran
    (``may_have_run`` false), so re-running it cannot change browser state.

    When the bridge already has a newer session the read is replayed straight
    away.  When nothing is connected, the existing auto-pair path is used and
    the read is replayed once only if pairing reported a connected outcome;
    otherwise the original failure is returned unchanged.
    """
    retry_bridge = bridge
    if not _bridge_connected(retry_bridge):
        pair = _auto_pair_view(_call_ensure_paired(config))
        if str(pair.get("outcome") or "failed") not in _PAIRED_OUTCOMES:
            # Pairing failed/disabled: keep the original disconnect honest.
            return dict(envelope)
        try:
            retry_bridge = _resolve_bridge(config) or bridge
        except BrowserBridgeError:  # pragma: no cover - bridge vanished
            return dict(envelope)
    try:
        return retry_bridge.request_sync(method, dict(payload), timeout_s=budget)
    except BrowserBridgeError as exc:
        return _error(exc.code, exc.message, sent=False)
    except Exception as exc:  # pragma: no cover - defensive
        return _error("browser_bridge_error", f"{type(exc).__name__}: {exc}", sent=False)


def _ok_result(
    config: PolicyConfig,
    raw: Mapping[str, Any],
    *,
    max_string: int | None = None,
) -> dict[str, Any]:
    """Wrap a bridge envelope into the tool result, or pass the failure through."""
    if not raw.get("ok"):
        err = raw.get("error") or {}
        return _error(
            str(err.get("code") or "browser_error"),
            str(err.get("message") or "the browser command failed")[:MAX_MESSAGE_CHARS],
            sent=err.get("sent", False),
            may_have_run=bool(err.get("may_have_run", False)),
        )
    result = _sanitize_result(raw.get("result"), max_string=max_string or _max_text(config))
    return {"ok": True, "result": result}


# ---------------------------------------------------------------------------
# Silent operation (no focus/screen theft)
# ---------------------------------------------------------------------------

#: Reason returned when an operation cannot be performed silently.
REASON_SILENT_UNSUPPORTED = "silent_unsupported"

#: Window/workspace operations that make no sense against a headless
#: (silent, managed) browser: there is no window to create, focus, arrange,
#: move or close.
_SILENT_MANAGED_UNSUPPORTED: frozenset[str] = frozenset(
    {"window_create", "focus_window", "workspace_arrange", "window_update", "window_close"}
)


def _silent_refusal(method: str, *, silent: bool, headless: bool) -> dict[str, Any] | None:
    """Honest ``silent_unsupported`` envelope, or ``None`` when the call may run.

    Two cases are refused:

    * a window/workspace mutation (``window_create``/``focus_window``/
      ``workspace_arrange``/``window_update``/``window_close``) against a
      **headless** managed browser — silent mode has no window to act on;
    * an explicit per-call ``silent: false`` while the running managed browser
      is headless — a live browser cannot be un-headlessed in place (use the
      ``browser_silent`` tool with ``restart_managed: true``).
    """
    if not headless:
        return None
    if method in _SILENT_MANAGED_UNSUPPORTED and silent:
        return _silent_unsupported(f"{method} needs a visible browser window")
    if method in _SILENT_MANAGED_UNSUPPORTED and not silent:
        return _silent_unsupported(
            f"{method} is not available while the managed browser runs headless; "
            "call browser_silent with restart_managed=true to relaunch it visibly"
        )
    return None


def _guard_silent(
    config: PolicyConfig, method: str, call_param: Any = None
) -> dict[str, Any] | None:
    """Refuse a window mutation that silent/headless mode cannot honour."""
    return _silent_refusal(
        method, silent=_resolve_silent(config, call_param), headless=managed_headless(config)
    )


def _silent_unsupported(detail: str) -> dict[str, Any]:
    """``{ok:false, reason:'silent_unsupported'}`` envelope (nothing was sent)."""
    return {
        "ok": False,
        "reason": REASON_SILENT_UNSUPPORTED,
        "error": {
            "code": REASON_SILENT_UNSUPPORTED,
            "message": f"{detail} (silent browser operation); nothing was sent",
            "sent": False,
            "may_have_run": False,
        },
    }


#: Bridge methods that carry the resolved ``silent`` boolean on the wire.
#: The extension uses it to route agent tabs into its dedicated minimized
#: window with ``active:false`` (current-browser mode).  The remaining window
#: mutators refuse outright in headless managed mode instead of forwarding.
_SILENT_WIRE_METHODS: frozenset[str] = frozenset(
    {
        "open_tab",
        "search",
        "restore_windows",
        # Silent wire-gap fix: these four already resolved a per-call/session
        # ``silent`` flag and then dropped it before the wire.  The extension
        # honours ``params.silent`` (never raise/focus for Gerald-owned tabs).
        "navigate",
        "switch_tab",
        "detach_tabs",
        "move_tab",
    }
)


def _managed_headless_probe(config: PolicyConfig) -> bool:
    """Seam: ask the pairing module whether the managed browser is headless."""
    try:
        from . import browser_pairing as _bp

        probe = getattr(_bp, "_managed_browser_headless", None)
        if callable(probe):
            return bool(probe(config))
    except Exception:
        return False
    return False


def managed_headless(config: PolicyConfig) -> bool:
    """True when Gerald's managed browser process is running headless.

    Only the ``managed`` target can ever be headless, so ``current`` (the
    default) answers ``False`` without touching the process table.
    """
    try:
        if config.effective_browser_target() != BROWSER_TARGET_MANAGED:
            return False
    except Exception:
        return False
    return _managed_headless_probe(config)


def _resolve_silent(config: PolicyConfig, call_param: Any = None) -> bool:
    """Resolved silent boolean for one call (per-call > session > env)."""
    return bool(effective_silent(config, call_param)[0])


def effective_silent(config: PolicyConfig, call_param: Any = None) -> tuple[bool, str]:
    """Resolve ``(silent, source)`` for one browser tool call."""
    env_default = bool(getattr(config, "browser_silent", True))
    override = browser_bridge.get_session_silent_override()
    param = call_param if isinstance(call_param, bool) else None
    return browser_bridge.resolve_browser_silent_with_source(param, override, env_default)


def silent_block(config: PolicyConfig) -> dict[str, Any]:
    """Model-safe ``silent`` status block for ``browser_status``/``browser_pair``."""
    enabled, source = effective_silent(config)
    return {
        "enabled": bool(enabled),
        "source": source,
        "managed_headless": bool(managed_headless(config)),
        "target": config.effective_browser_target(),
    }


# ---------------------------------------------------------------------------
# Read-only tools
# ---------------------------------------------------------------------------


def browser_status(config: PolicyConfig) -> dict[str, Any]:
    """Report the bridge/extension connection state.

    ``connected: false`` is a **successful** answer (`ok: true`), never an
    error.  When the extension is not connected this first asks Gerald's
    pairing helper to wait briefly for the Gerald extension installed in the
    user's current/default browser (``GERALD_BROWSER_TARGET=managed`` selects
    the explicit managed-profile CDP fallback), then reports the bounded,
    model-safe ``auto_pair`` outcome so the caller can tell a paired session
    from a failed or disabled one.
    """
    if not config.browser_enabled:
        return {
            "ok": True,
            "enabled": False,
            "connected": False,
            "bridge": None,
            "note": "browser tools are disabled (GERALD_BROWSER_DISABLE is set)",
        }
    bridge: BrowserBridge | None = None
    bridge_error: str | None = None
    try:
        bridge = _resolve_bridge(config)
    except BrowserBridgeError as exc:
        bridge_error = str(exc.message)[:200]
    status = bridge.status() if bridge is not None else {}
    payload: dict[str, Any] = {
        "ok": True,
        "enabled": True,
        "connected": bool(status.get("connected")),
        "bridge": (
            {
                "host": status.get("host"),
                "port": status.get("port"),
                "bridge_version": status.get("bridge_version"),
                "running": bool(status.get("running")),
                "inflight": status.get("inflight"),
                "session": status.get("session"),
                # Only the *path* of the pairing token file is reported so the
                # user can copy the token by hand; the token value never leaves
                # the bridge.
                "token_file": status.get("token_file"),
            }
            if bridge is not None
            else None
        ),
        "eval_enabled": bool(config.browser_allow_eval),
        # Silent operation: resolved boolean, which layer decided it, and
        # whether the live managed browser is actually running headless.
        "silent": silent_block(config),
    }
    if bridge_error:
        payload["bridge_error"] = bridge_error
    if not payload["connected"]:
        pair = _auto_pair_view(_call_ensure_paired(config))
        payload["auto_pair"] = pair
        if str(pair.get("outcome")) in _PAIRED_OUTCOMES:
            # Pairing succeeded: refresh the bridge/status view before reporting.
            refreshed: BrowserBridge | None = None
            try:
                refreshed = _resolve_bridge(config)
            except BrowserBridgeError as exc:  # pragma: no cover - bridge vanished
                bridge_error = str(exc.message)[:200]
            if refreshed is not None:
                bridge = refreshed
                status = refreshed.status()
                payload["connected"] = bool(status.get("connected"))
                payload["bridge"] = {
                    "host": status.get("host"),
                    "port": status.get("port"),
                    "bridge_version": status.get("bridge_version"),
                    "running": bool(status.get("running")),
                    "inflight": status.get("inflight"),
                    "session": status.get("session"),
                    "token_file": status.get("token_file"),
                }
                payload.pop("bridge_error", None)
        if payload["connected"] and bridge is not None:
            payload["note"] = (
                "the Gerald Browser extension is connected in your browser "
                f"(auto_pair={pair.get('outcome')}): browser commands are ready to use"
            )
        else:
            note = (
                "no browser extension is connected: "
                + _pair_failure_hint(pair)
                + "; connected=false is still an ok:true answer"
            )
            if bridge_error:
                note += f" (bridge error: {bridge_error})"
            payload["note"] = note
            return payload
    probe = bridge.request_sync("status", {}, timeout_s=_TIMEOUTS["status"])
    if probe.get("ok"):
        payload["extension"] = _sanitize_result(probe.get("result"), max_string=1000)
    else:
        payload["extension_error"] = {
            "code": (probe.get("error") or {}).get("code"),
            "message": (probe.get("error") or {}).get("message"),
        }
    return payload


def browser_pair(config: PolicyConfig, force: bool = False) -> dict[str, Any]:
    """Make sure the Gerald extension is paired and connected in the user's browser.

    In the default current-browser mode this only waits briefly for the
    extension already installed in the user's own browser; nothing is launched.
    ``GERALD_BROWSER_TARGET=managed`` provisions the explicit managed-profile
    CDP fallback.  ``force=True`` re-reports/reloads only in managed mode.

    Handled locally: it never dispatches through ``BrowserBridge.request_sync``
    (there is no extension command for pairing).  Returns the model-safe
    ``auto_pair`` outcome; an honest error envelope (never a token) when the
    pairing helper is disabled, missing or failed.
    """
    if not config.browser_enabled:
        return _error(
            "browser_disabled",
            "browser tools are disabled (GERALD_BROWSER_DISABLE is set)",
            sent=False,
        )
    raw = _call_ensure_paired(config, force_refresh=bool(force))
    pair = _auto_pair_view(raw)
    outcome = str(pair.get("outcome") or "failed")
    if outcome in _PAIRED_OUTCOMES:
        return {
            "ok": True,
            "connected": True,
            "auto_pair": pair,
            "silent": silent_block(config),
            "note": (
                "the Gerald Browser extension is connected in your browser "
                f"(auto_pair={outcome}); browser tools can be called directly"
            ),
        }
    if outcome == "disabled" or pair.get("reason") == "auto_pair_disabled":
        failure = _error("auto_pair_disabled", _pair_failure_hint(pair), sent=False)
    elif pair.get("reason") == "auto_pair_unavailable":
        failure = _error(
            "auto_pair_unavailable",
            "automatic browser pairing is not available in this build; "
            + _pair_failure_hint(pair),
            sent=False,
        )
    else:
        failure = _error("auto_pair_failed", _pair_failure_hint(pair), sent=False)
    failure["auto_pair"] = pair
    failure["silent"] = silent_block(config)
    return failure


def browser_setup(config: PolicyConfig) -> dict[str, Any]:
    """Open the one-time browser extension setup helper.

    Chrome/Edge cannot install an extension silently into a normal profile, so
    this opens everything the user needs for the one-time manual install: a
    token-free local guide page, the browser's extensions page, the resolved
    ``browser_extension`` folder path copied to the clipboard, and the bridge
    token file (so the user can copy the token into the extension popup by
    hand).  The pairing token value is never read, returned or logged.

    Handled locally: it never dispatches through ``BrowserBridge`` (there is no
    extension command for setup).  Answers honest ``ok:false`` with
    ``extension_not_found`` when the unpacked extension folder is missing.
    """
    if not config.browser_enabled:
        return _error(
            "browser_disabled",
            "browser tools are disabled (GERALD_BROWSER_DISABLE is set)",
            sent=False,
        )
    return _browser_setup.perform_setup(config)


def browser_silent(
    config: PolicyConfig,
    silent: bool | None = None,
    restart_managed: bool = False,
) -> dict[str, Any]:
    """Read or change Gerald's silent-browser mode (no focus/screen theft).

    * no arguments: report the resolved mode — ``{ok, silent, source}`` where
      ``source`` is ``call``/``session``/``env`` — plus the honest capability map.
    * ``silent: true|false``: store a per-session override.  Live for the
      extension-side behaviour immediately; a *managed* browser that is already
      running keeps the headless (or visible) state it was launched with, so
      the answer is ``applied: "restart_required"`` until it is relaunched —
      unless ``restart_managed=true`` was passed.
    * ``restart_managed: true``: tear down and relaunch the dedicated managed
      browser honoring the pairing lock (``applied: "restarted"``, or
      ``{ok: false, reason: "pairing_locked"}`` when another pairing attempt
      currently holds it).  Only Gerald's managed profile processes are ever
      signalled and only the managed launch command line is reused.

    Handled locally: nothing is dispatched through the bridge.
    """
    desired: bool | None = silent if isinstance(silent, bool) else None
    managed = config.effective_browser_target() == BROWSER_TARGET_MANAGED
    if desired is not None:
        browser_bridge.set_session_silent_override(desired)
    enabled, source = effective_silent(config)
    payload: dict[str, Any] = {
        "ok": True,
        "silent": bool(enabled),
        "source": source,
        "override": browser_bridge.get_session_silent_override(),
        "target": config.effective_browser_target(),
        "managed_headless": bool(managed_headless(config)),
        "env_default": bool(getattr(config, "browser_silent", True)),
    }
    if desired is None and not restart_managed:
        return payload
    if not managed:
        # Current-browser mode has no separate process to relaunch: the
        # extension honours the resolved boolean on the very next command.
        payload["applied"] = "live"
        return payload
    if restart_managed:
        try:
            from . import browser_pairing as _bp
        except Exception:
            _bp = None  # type: ignore[assignment]
        restarter = getattr(_bp, "restart_managed_browser", None)
        if not callable(restarter):
            payload["ok"] = False
            payload["reason"] = "pairing_unavailable"
            payload["error"] = {
                "code": "pairing_unavailable",
                "message": "managed browser restart is not available in this build",
                "sent": False,
                "may_have_run": False,
            }
            return payload
        try:
            restarted = restarter(config)
        except Exception as exc:  # pragma: no cover - defensive
            restarted = {"ok": False, "reason": f"restart_failed:{type(exc).__name__}"}
        if restarted.get("ok"):
            payload["applied"] = "restarted"
            payload["stopped_processes"] = int(restarted.get("stopped") or 0)
            payload["managed_headless"] = bool(managed_headless(config))
            return payload
        reason = str(restarted.get("reason") or "restart_failed")[:64]
        if reason == "pairing_locked":
            payload["ok"] = False
            payload["reason"] = "pairing_locked"
            payload["error"] = {
                "code": "pairing_locked",
                "message": (
                    "another pairing attempt is running; nothing was killed — "
                    "retry browser_silent with restart_managed=true when it finishes"
                ),
                "sent": False,
                "may_have_run": False,
            }
            return payload
        payload["ok"] = False
        payload["reason"] = reason
        payload["applied"] = "failed"
        payload["error"] = {
            "code": reason,
            "message": f"the managed browser could not be relaunched ({reason})",
            "sent": False,
            "may_have_run": False,
        }
        return payload
    # A managed browser is already up: its headless/visible state is fixed at
    # launch, so report honestly that a restart is needed.
    if _managed_process_running(config):
        payload["applied"] = "restart_required"
        payload["note"] = (
            "a managed browser is already running; call browser_silent with "
            "restart_managed=true to relaunch it with the new silent setting"
        )
    else:
        payload["applied"] = "live"
    return payload


def _managed_process_running(config: PolicyConfig) -> bool:
    """True when a Gerald-managed browser process is alive (best effort)."""
    try:
        from . import browser_pairing as _bp

        lister = getattr(_bp, "_managed_browser_processes", None)
        if callable(lister):
            return bool(lister(config.browser_profile_path()))
    except Exception:
        return False
    return False


def browser_observe(
    config: PolicyConfig,
    tab_id: int | None = None,
    scope: str = "tab",
    since_epoch: int | None = None,
    wait_ms: int = 0,
    refresh: bool = True,
) -> dict[str, Any]:
    """Return the real-time indexed observation of the observed tab(s).

    Read-only pull: the extension keeps a per-tab live snapshot (elements with
    stable per-tab refs ``e<k>@<epoch>``) and answers instantly.  ``scope`` is
    ``tab`` (default, one tab) or ``all`` (every agent-owned tab, folding the
    old tab-list context into this tool).  ``since_epoch`` is the cursor from a
    previous call: when the epoch is unchanged only a diff is reported
    (``changed: false`` is a normal answer, not an error).  ``wait_ms`` (capped
    at 3000) long-polls for a page change before answering.  ``refresh`` asks
    for a synchronous in-page rescan instead of the debounced cache.

    Honest failures pass through unchanged: ``observe_unavailable`` (page
    cannot be injected: ``chrome://``, web store, …), ``stale_ref`` (the ref
    you are holding belongs to an older epoch) and ``not_agent_tab``.
    Sensitive values are never returned: the snapshot never carries
    ``input.value``/``textarea.value`` text (password fields are flagged
    ``sensitive: true`` with no value).
    """
    mode = _enum_arg("scope", scope, OBSERVE_SCOPES)
    params: dict[str, Any] = {"scope": mode}
    if tab_id is not None:
        params["tab_id"] = _int_arg("tab_id", tab_id, low=0, high=MAX_TAB_ID)
    if since_epoch is not None:
        params["since_epoch"] = _int_arg("since_epoch", since_epoch, low=0, high=MAX_TAB_ID)
    try:
        wait = max(0, min(int(wait_ms), MAX_OBSERVE_WAIT_MS))
    except (TypeError, ValueError):
        raise PolicyError("invalid_argument", "wait_ms must be an integer") from None
    if wait:
        params["wait_ms"] = wait
    params["refresh"] = bool(refresh)
    raw = _bridge_call(
        config, "observe", params, timeout_s=_TIMEOUTS["observe"] + (wait / 1000.0)
    )
    if not raw.get("ok"):
        # Honest failure passthrough (observe_unavailable / stale_ref / …).
        return _ok_result(config, raw)
    raw_result = raw.get("result") if isinstance(raw.get("result"), Mapping) else {}
    raw_elements = (
        len(raw_result.get("elements") or [])
        if isinstance(raw_result, Mapping) and isinstance(raw_result.get("elements"), list)
        else 0
    )
    result = _sanitize_result(
        raw.get("result"),
        max_string=_max_text(config),
        list_limit=MAX_OBSERVE_ELEMENTS,
    )
    tabs = result.get("tabs")
    if isinstance(tabs, list):
        bounded_tabs = []
        for entry in tabs[:MAX_TABS]:
            bounded_tabs.append(_bound_observe_tab(entry))
        result["tabs"] = bounded_tabs
        result["count"] = len(bounded_tabs)
        if len(tabs) > len(bounded_tabs):
            result["truncated"] = True
    else:
        result = _bound_observe_tab(result)
        if raw_elements > MAX_OBSERVE_ELEMENTS:
            result["truncated"] = True
    return {"ok": True, "result": result}


def _bound_observe_tab(entry: Any) -> dict[str, Any]:
    """Bound one observation record (elements + strings) before it reaches the model."""
    if not isinstance(entry, Mapping):
        return {}
    record = dict(entry)
    if isinstance(record.get("url"), str):
        record["url"] = _scrub_url(record["url"])
    if isinstance(record.get("title"), str):
        record["title"] = _bound(record["title"], MAX_TITLES_CHARS)[0]
    elements = record.get("elements")
    if isinstance(elements, list):
        bounded: list[dict[str, Any]] = []
        # Bound explicitly: ``_sanitize_result`` clips every list at 200, so the
        # observation budget (500) is applied here on the already-sanitised data.
        for item in elements[:MAX_OBSERVE_ELEMENTS]:
            if not isinstance(item, Mapping):
                continue
            element = dict(item)
            # Defensive: an element record must never carry a value field.
            element.pop("value", None)
            if isinstance(element.get("name"), str):
                element["name"] = _bound(element["name"], MAX_TITLES_CHARS)[0]
            if isinstance(element.get("ref"), str):
                element["ref"] = element["ref"][:80]
            bounded.append(element)
        record["elements"] = bounded
        if len(elements) > len(bounded):
            record["truncated"] = True
    return record


def browser_list_tabs(config: PolicyConfig) -> dict[str, Any]:
    """List the user's open browser tabs (bounded)."""
    raw = _bridge_call(config, "list_tabs", {}, timeout_s=_TIMEOUTS["list_tabs"])
    envelope = _ok_result(config, raw, max_string=MAX_TITLES_CHARS)
    if not envelope.get("ok"):
        return envelope
    result = envelope["result"]
    tabs = result.get("tabs")
    if isinstance(tabs, list):
        bounded: list[dict[str, Any]] = []
        for entry in tabs[:MAX_TABS]:
            if not isinstance(entry, Mapping):
                continue
            url = str(entry.get("url") or "")
            title, _ = _bound(str(entry.get("title") or ""), MAX_TITLES_CHARS)
            bounded.append(
                {
                    "id": entry.get("id"),
                    "title": title,
                    "url": _scrub_url(url),
                    "active": bool(entry.get("active")),
                    "pinned": bool(entry.get("pinned")),
                    "windowId": entry.get("windowId"),
                    "groupId": entry.get("groupId"),
                }
            )
        result["tabs"] = bounded
        result["count"] = len(bounded)
        result["truncated"] = len(tabs) > len(bounded)
    return {"ok": True, "result": result}


def browser_get_active_tab(config: PolicyConfig) -> dict[str, Any]:
    """Return metadata for the tab the browser extension considers active."""
    raw = _bridge_call(config, "get_active_tab", {}, timeout_s=_TIMEOUTS["get_active_tab"])
    envelope = _ok_result(config, raw)
    if not envelope.get("ok"):
        return envelope
    tab = envelope["result"].get("tab")
    if isinstance(tab, Mapping):
        envelope["result"]["tab"] = {
            "id": tab.get("id"),
            "title": _bound(str(tab.get("title") or ""), MAX_TITLES_CHARS)[0],
            "url": _scrub_url(str(tab.get("url") or "")),
            "active": bool(tab.get("active", True)),
            "windowId": tab.get("windowId"),
        }
    return envelope


def browser_get_page_content(
    config: PolicyConfig,
    format: str = "text",
    selector: str | None = None,
    max_chars: int | None = None,
) -> dict[str, Any]:
    """Read the current page as bounded text, HTML or an element snapshot."""
    fmt = (format or "text").strip().lower()
    if fmt not in {"text", "html", "snapshot"}:
        raise PolicyError("invalid_argument", "format must be one of: text, html, snapshot")
    if selector is not None:
        if not isinstance(selector, str) or not selector.strip():
            raise PolicyError("invalid_argument", "selector must be a non-empty string")
        if len(selector) > MAX_SELECTOR_CHARS:
            raise PolicyError("invalid_argument", "selector is too long")
        selector = selector.strip()
    limit = _max_text(config)
    if max_chars is not None:
        try:
            limit = max(200, min(int(max_chars), limit))
        except (TypeError, ValueError):
            raise PolicyError("invalid_argument", "max_chars must be an integer") from None

    method = {
        "text": "get_page_text",
        "html": "get_page_html",
        "snapshot": "get_page_snapshot",
    }[fmt]
    params: dict[str, Any] = {"max_chars": limit}
    if selector:
        params["selector"] = selector
    raw = _bridge_call(config, method, params, timeout_s=_TIMEOUTS[method])
    # Clip loosely at the redaction stage so the explicit, honest `truncated`
    # flag below is what actually bounds the payload.
    envelope = _ok_result(config, raw, max_string=max(limit * 2, limit + 2_000))
    if not envelope.get("ok"):
        return envelope
    result = envelope["result"]
    # Normalise the main payload field and make truncation explicit.
    for key in ("text", "html", "snapshot"):
        value = result.get(key)
        if isinstance(value, str):
            bounded, was_cut = _bound(value, limit)
            result[key] = bounded
            result.setdefault("total_chars", len(value))
            if was_cut:
                result["truncated"] = True
    result["format"] = fmt
    return {"ok": True, "result": result}


def browser_find_elements(
    config: PolicyConfig,
    query: str,
    by: str = "css",
) -> dict[str, Any]:
    """Find elements by CSS selector, visible text or ARIA role."""
    if not isinstance(query, str) or not query.strip():
        raise PolicyError("invalid_argument", "query must be a non-empty string")
    if len(query) > MAX_SELECTOR_CHARS:
        raise PolicyError("invalid_argument", "query is too long")
    mode = (by or "css").strip().lower()
    if mode not in {"css", "text", "role", "label"}:
        raise PolicyError("invalid_argument", "by must be one of: css, text, role, label")
    raw = _bridge_call(
        config,
        "find_elements",
        {"query": query.strip(), "by": mode},
        timeout_s=_TIMEOUTS["find_elements"],
    )
    envelope = _ok_result(config, raw)
    if not envelope.get("ok"):
        return envelope
    elements = envelope["result"].get("elements")
    if isinstance(elements, list):
        bounded = []
        for item in elements[:MAX_ELEMENTS]:
            if not isinstance(item, Mapping):
                continue
            entry = dict(item)
            if isinstance(entry.get("ref"), str):
                entry["ref"] = entry["ref"][:80]
            if isinstance(entry.get("text"), str):
                entry["text"] = _bound(entry["text"], MAX_TITLES_CHARS)[0]
            bounded.append(entry)
        envelope["result"]["elements"] = bounded
        envelope["result"]["count"] = len(bounded)
        envelope["result"]["truncated"] = len(elements) > len(bounded)
    return envelope


def browser_screenshot(config: PolicyConfig, path: str | None = None) -> dict[str, Any]:
    """Capture the visible area of the current tab and save it as a PNG.

    The extension returns PNG bytes (base64); they are decoded here and written
    to a policy-confined path inside an allowed root.  The base64 payload is
    discarded and never returned to the model.
    """
    if path:
        target = config.resolve_path(path, allow_missing_leaf=True)
        if not target.lower().endswith(".png"):
            target = target + ".png"
        target = config.resolve_path(target, allow_missing_leaf=True)
    else:
        base = config.screenshot_dir or os.path.join(os.path.expanduser("~"), "Pictures", "Gerald")
        stamp = time.strftime("%Y%m%dT%H%M%S", time.localtime())
        target = config.resolve_path(
            os.path.join(base, f"browser_{stamp}.png"), allow_missing_leaf=True
        )

    raw = _bridge_call(config, "screenshot", {}, timeout_s=_TIMEOUTS["screenshot"])
    if not raw.get("ok"):
        err = raw.get("error") or {}
        return _error(
            str(err.get("code") or "browser_error"),
            str(err.get("message") or "the screenshot failed")[:MAX_MESSAGE_CHARS],
            sent=err.get("sent", False),
            may_have_run=bool(err.get("may_have_run", False)),
        )
    result = raw.get("result") or {}
    data = result.get("data")
    if not isinstance(data, str) or not data:
        return _error(
            "browser_screenshot_empty",
            "the extension returned no screenshot data",
            sent=True,
        )
    if data.startswith("data:") and "," in data:
        data = data.split(",", 1)[1]
    try:
        blob = base64.b64decode(data, validate=True)
    except (binascii.Error, ValueError):
        return _error("browser_screenshot_invalid", "the screenshot payload was not valid base64", sent=True)
    if not blob:
        return _error("browser_screenshot_empty", "the screenshot payload was empty", sent=True)
    if len(blob) > MAX_SCREENSHOT_BYTES:
        return _error(
            "browser_screenshot_too_large",
            f"the screenshot exceeds {MAX_SCREENSHOT_BYTES} bytes",
            sent=True,
        )
    if not blob.startswith(b"\x89PNG\r\n\x1a\n"):
        return _error(
            "browser_screenshot_invalid", "the screenshot payload is not a PNG image", sent=True
        )
    try:
        os.makedirs(os.path.dirname(target), exist_ok=True)
        with open(target, "wb") as handle:
            handle.write(blob)
    except OSError as exc:
        raise PolicyError("os_error", f"could not write the screenshot: {exc}") from exc
    return {
        "ok": True,
        "result": {
            "path": target,
            "bytes": len(blob),
            "format": "png",
            "width": result.get("width"),
            "height": result.get("height"),
            "url": _scrub_url(str(result.get("url") or "")) if result.get("url") else None,
        },
    }


def browser_wait_for(
    config: PolicyConfig,
    selector: str,
    state: str = "visible",
    timeout_ms: int = 15000,
) -> dict[str, Any]:
    """Wait (bounded) for an element/text to reach a state on the page."""
    if not isinstance(selector, str) or not selector.strip():
        raise PolicyError("invalid_argument", "selector must be a non-empty string")
    if len(selector) > MAX_SELECTOR_CHARS:
        raise PolicyError("invalid_argument", "selector is too long")
    state = (state or "visible").strip().lower()
    if state not in {"visible", "attached", "hidden", "detached", "text"}:
        raise PolicyError(
            "invalid_argument", "state must be one of: visible, attached, hidden, detached, text"
        )
    try:
        budget_ms = max(100, min(int(timeout_ms), 55_000))
    except (TypeError, ValueError):
        raise PolicyError("invalid_argument", "timeout_ms must be an integer") from None
    timeout_s = min(_TIMEOUTS["wait_for"], budget_ms / 1000.0 + 5.0)
    raw = _bridge_call(
        config,
        "wait_for",
        {"selector": selector.strip(), "state": state, "timeout": budget_ms},
        timeout_s=timeout_s,
    )
    return _ok_result(config, raw)


# ---------------------------------------------------------------------------
# Guarded write tools
# ---------------------------------------------------------------------------


def browser_open_tab(
    config: PolicyConfig,
    url: str,
    active: bool = True,
    silent: bool | None = None,
) -> dict[str, Any]:
    """Open an allowlisted http/https URL in a Gerald-owned tab.

    In silent mode (the default) the extension opens the tab in the background
    (``active:false``) inside Gerald's dedicated minimized window, so the user's
    screen and focus are never touched.  ``silent=false`` overrides the session
    and ``GERALD_BROWSER_SILENT`` defaults for this one call.
    """
    target = validate_browser_url(url)
    effective = _resolve_silent(config, silent)
    raw = _bridge_call(
        config,
        "open_tab",
        {"url": target, "active": bool(active), "silent": bool(effective)},
        timeout_s=_TIMEOUTS["open_tab"],
    )
    return _ok_result(config, raw)


def browser_navigate(
    config: PolicyConfig,
    url: str | None = None,
    action: str = "navigate",
    tab_id: int | None = None,
    silent: bool | None = None,
) -> dict[str, Any]:
    """Navigate a Gerald-owned tab: open a URL, or reload/go back/go forward.

    ``action`` is one of ``navigate`` (default), ``reload``, ``back`` or
    ``forward``.  Exactly one navigation is dispatched per call.
    """
    mode = (action or "navigate").strip().lower()
    if mode not in {"navigate", "reload", "back", "forward"}:
        raise PolicyError("invalid_argument", "action must be one of: navigate, reload, back, forward")
    if mode == "navigate" and not url:
        raise PolicyError("invalid_argument", "url is required when action is 'navigate'")
    method_map = {
        "navigate": "navigate",
        "reload": "reload",
        "back": "go_back",
        "forward": "go_forward",
    }
    method = method_map[mode]
    params: dict[str, Any] = {}
    if mode == "navigate":
        params["url"] = validate_browser_url(url)
    if tab_id is not None:
        try:
            params["tab_id"] = int(tab_id)
        except (TypeError, ValueError):
            raise PolicyError("invalid_argument", "tab_id must be an integer") from None
    # Silent resolution: the resolved boolean travels on the wire so the
    # extension never raises/focuses a window for a Gerald-owned tab.
    params["silent"] = _resolve_silent(config, silent)
    raw = _bridge_call(config, method, params, timeout_s=_TIMEOUTS.get(method, 25.0))
    return _ok_result(config, raw)


def browser_search(
    config: PolicyConfig,
    query: str,
    max_chars: int | None = None,
    silent: bool | None = None,
) -> dict[str, Any]:
    """Run a real browser search for *query* and return bounded result text.

    By default (``GERALD_BROWSER_SEARCH_URL=browser-default``) no ``url`` param
    is sent, so the extension uses ``chrome.search.query`` — the user's own
    configured default search provider.  A concrete ``GERALD_BROWSER_SEARCH_URL``
    template overrides that and supplies ``url``.  There is no hidden provider
    web-search API: the extension opens the search page and reads it back.
    """
    if not isinstance(query, str) or not query.strip():
        raise PolicyError("invalid_argument", "query must be a non-empty string")
    if len(query) > MAX_QUERY_CHARS:
        raise PolicyError("invalid_argument", f"query exceeds {MAX_QUERY_CHARS} characters")
    query = query.strip()
    url = _search_url(config, query)
    limit = _max_text(config)
    if max_chars is not None:
        try:
            limit = max(200, min(int(max_chars), limit))
        except (TypeError, ValueError):
            raise PolicyError("invalid_argument", "max_chars must be an integer") from None
    params: dict[str, Any] = {
        "query": query,
        "max_chars": limit,
        "site": urlsplit(url).netloc if url else "browser-default",
    }
    if url:
        # Concrete template configured: the extension navigates this URL.
        # Otherwise the param is omitted so chrome.search.query is used.
        params["url"] = url
    params["silent"] = _resolve_silent(config, silent)
    raw = _bridge_call(config, "search", params, timeout_s=_TIMEOUTS["search"])
    envelope = _ok_result(config, raw, max_string=max(limit * 2, limit + 2_000))
    if not envelope.get("ok"):
        return envelope
    result = envelope["result"]
    for key in ("text", "results"):
        value = result.get(key)
        if isinstance(value, str):
            bounded, was_cut = _bound(value, limit)
            result[key] = bounded
            if was_cut:
                result["truncated"] = True
    result["query"] = query
    return {"ok": True, "result": result}


def browser_switch_tab(
    config: PolicyConfig, tab_id: int, silent: bool | None = None
) -> dict[str, Any]:
    """Activate a Gerald-owned tab by id (silent mode keeps the window unfocused)."""
    try:
        tab = int(tab_id)
    except (TypeError, ValueError):
        raise PolicyError("invalid_argument", "tab_id must be an integer") from None
    raw = _bridge_call(
        config,
        "switch_tab",
        {"tab_id": tab, "silent": _resolve_silent(config, silent)},
        timeout_s=_TIMEOUTS["switch_tab"],
    )
    return _ok_result(config, raw)


def browser_scroll(
    config: PolicyConfig,
    direction: str = "down",
    amount: int = 500,
    selector: str | None = None,
    ref: str | None = None,
    trusted: bool = False,
) -> dict[str, Any]:
    """Scroll the page (or a selector/ref into view) by a bounded amount.

    ``ref`` is the opaque ``e<k>@<epoch>`` reference from ``browser_observe``
    (mutually exclusive with ``selector``).  ``trusted=true`` scrolls through
    trusted CDP input (brief debugging infobar); the default scrolls in-page.
    """
    params: dict[str, Any] = {}
    if trusted:
        params["trusted"] = True
    if ref is not None:
        if selector is not None:
            raise PolicyError("invalid_argument", "give either selector or ref, not both")
        if not isinstance(ref, str) or not ref.strip() or len(ref) > 80:
            raise PolicyError("invalid_argument", "ref must be a short element reference")
        params["ref"] = ref.strip()
        raw = _bridge_call(config, "scroll", params, timeout_s=_TIMEOUTS["scroll"])
        envelope = _ok_result(config, raw)
        if envelope.get("ok"):
            _attach_screen_point(envelope["result"])
        return envelope
    if selector is None:
        mode = (direction or "down").strip().lower()
        if mode not in {"up", "down", "left", "right", "top", "bottom"}:
            raise PolicyError(
                "invalid_argument", "direction must be one of: up, down, left, right, top, bottom"
            )
        try:
            pixels = max(1, min(int(amount), 5000))
        except (TypeError, ValueError):
            raise PolicyError("invalid_argument", "amount must be an integer") from None
        if mode in {"up", "left"}:
            pixels = -pixels
        params["direction"] = mode
        params["amount"] = pixels
    else:
        if not isinstance(selector, str) or not selector.strip():
            raise PolicyError("invalid_argument", "selector must be a non-empty string")
        if len(selector) > MAX_SELECTOR_CHARS:
            raise PolicyError("invalid_argument", "selector is too long")
        params["selector"] = selector.strip()
    raw = _bridge_call(config, "scroll", params, timeout_s=_TIMEOUTS["scroll"])
    envelope = _ok_result(config, raw)
    if envelope.get("ok") and selector is not None:
        _attach_screen_point(envelope["result"])
    return envelope


# ---------------------------------------------------------------------------
# High-risk tools (approval is enforced by the Dart policy layer)
# ---------------------------------------------------------------------------


# ---------------------------------------------------------------------------
# Real-OS-mouse clicking (calibrated physical screen conversion)
# ---------------------------------------------------------------------------

def _dwm_frame_rect(hwnd: int) -> tuple[int, int, int, int]:
    """Visible frame bounds (left, top, width, height) of *hwnd* via DWM.

    DWMWA_EXTENDED_FRAME_BOUNDS excludes the invisible resize borders that
    GetWindowRect includes, so the result measures the same visible frame the
    browser itself reports as outerWidth/outerHeight.
    """
    import ctypes
    from ctypes import wintypes

    rect = wintypes.RECT()
    hr = ctypes.windll.dwmapi.DwmGetWindowAttribute(
        wintypes.HWND(int(hwnd)),
        wintypes.DWORD(9),  # DWMWA_EXTENDED_FRAME_BOUNDS
        ctypes.byref(rect),
        wintypes.DWORD(ctypes.sizeof(rect)),
    )
    if hr != 0:
        raise PolicyError("os_error", "DwmGetWindowAttribute failed for the browser window")
    return int(rect.left), int(rect.top), int(rect.right - rect.left), int(rect.bottom - rect.top)


def _find_browser_window(tab_title: str) -> int:
    """HWND of the single visible browser window titled for *tab_title*."""
    import win32gui

    needle = (tab_title or "").strip()[:48]
    matches: list[int] = []

    def _cb(hwnd: int, _extra) -> None:
        try:
            if not win32gui.IsWindowVisible(hwnd):
                return
            cls = win32gui.GetClassName(hwnd) or ""
            if not (cls.startswith("Chrome_WidgetWin") or cls.startswith("MozillaWindowClass")):
                return
            title = win32gui.GetWindowText(hwnd) or ""
            if needle and needle in title:
                matches.append(int(hwnd))
        except Exception:
            return

    win32gui.EnumWindows(_cb, None)
    if len(matches) == 1:
        return matches[0]
    if len(matches) > 1:
        raise PolicyError(
            "ambiguous_browser_window",
            f"{len(matches)} browser windows show a tab titled like '{needle}'; focus one and retry",
        )
    raise PolicyError(
        "browser_window_not_found",
        f"no visible browser window matches the tab title '{needle}'",
    )


def _viewport_to_physical(
    hwnd: int, metrics: dict[str, Any], vx: float, vy: float
) -> tuple[int, int, dict[str, Any]]:
    """Convert viewport CSS point (*vx*, *vy*) to physical screen coordinates.

    Self-calibrating: the browser window's visible frame is measured through
    Win32 in the exact coordinate space the OS cursor uses, while the page
    reports its own outer/inner sizes in CSS pixels.  The measured ratio
    converts every CSS measurement uniformly, so OS DPI scaling, browser zoom
    and window chrome all cancel out of the final arithmetic.  Window-relative
    offsets only are scaled - the window position itself comes from Win32, so
    screenX/screenY inaccuracies never enter the result.
    """
    left, top, fw, fh = _dwm_frame_rect(hwnd)
    try:
        ow = float(metrics["outerWidth"])
        oh = float(metrics["outerHeight"])
        iw = float(metrics["innerWidth"])
        ih = float(metrics["innerHeight"])
    except (KeyError, TypeError, ValueError) as exc:
        raise PolicyError("conversion_failed", f"page metrics incomplete: {exc}") from exc
    if ow < 50 or oh < 50 or fw < 50 or fh < 50:
        raise PolicyError(
            "conversion_failed",
            f"implausible window metrics (css {ow}x{oh}, frame {fw}x{fh})",
        )
    rx = fw / ow
    ry = fh / oh
    rel_x = max(0.0, (ow - iw) / 2.0) + float(vx)
    rel_y = max(0.0, oh - ih) + float(vy)
    cx = int(round(left + rel_x * rx))
    cy = int(round(top + rel_y * ry))
    diag = {
        "ratio_x": round(rx, 4),
        "ratio_y": round(ry, 4),
        "frame": [left, top, fw, fh],
        "device_pixel_ratio": metrics.get("devicePixelRatio"),
    }
    return cx, cy, diag


def _browser_click_real_mouse(
    config: PolicyConfig, params: dict[str, Any], mark_resolved: dict[str, Any] | None
) -> dict[str, Any]:
    """Click through the real OS cursor at the element's measured screen point."""
    raw = _bridge_call(config, "resolve_screen", params, timeout_s=_TIMEOUTS["click"])
    if not isinstance(raw, dict) or raw.get("ok") is not True:
        return _ok_result(config, raw)
    result = raw.get("result") or raw
    metrics = result.get("metrics") or {}
    vx = result.get("viewport_x")
    vy = result.get("viewport_y")
    if vx is None or vy is None:
        raise PolicyError("conversion_failed", "the bridge returned no viewport point")
    hwnd = _find_browser_window(str(result.get("tab_title") or ""))
    cx, cy, diag = _viewport_to_physical(hwnd, metrics, float(vx), float(vy))

    import win32con
    import win32gui

    from . import desktop as _desktop

    try:
        if win32gui.IsIconic(hwnd):
            win32gui.ShowWindow(hwnd, getattr(win32con, "SW_RESTORE", 9))
        win32gui.SetForegroundWindow(hwnd)
    except Exception:
        pass  # foreground is best effort; the belongs-to hit test stays authoritative

    import time

    time.sleep(0.15)
    hit = _desktop._window_from_point(cx, cy)
    if hit and not _desktop._belongs_to(hwnd, hit):
        raise PolicyError(
            "target_obstructed",
            f"the target point ({cx},{cy}) is covered by hwnd {hit}, not the browser window "
            f"{hwnd}; nothing was clicked - bring the browser forward and retry",
        )
    click_result = _desktop.input_mouse_click(config, x=cx, y=cy)
    out = {
        "ok": True,
        "method": "os_mouse",
        "trusted": True,
        "sent": True,
        "x": cx,
        "y": cy,
        "hwnd": hwnd,
        "viewport_x": vx,
        "viewport_y": vy,
        "resolved_by": result.get("resolved_by"),
        "tab_title": result.get("tab_title"),
        **diag,
    }
    if isinstance(click_result, dict):
        out["mouse"] = {k: click_result[k] for k in ("x", "y") if k in click_result}
    return out


def browser_click(
    config: PolicyConfig,
    selector: str | None = None,
    ref: str | None = None,
    x: int | None = None,
    y: int | None = None,
    trusted: bool = False,
    real_mouse: bool = False,
    mark: int | None = None,
    marks_id: str | None = None,
) -> dict[str, Any]:
    """Click an element by selector, ref (from browser_observe) or viewport (x, y).

    ``ref`` is the opaque per-tab reference ``e<k>@<epoch>`` returned by
    ``browser_observe`` and is forwarded verbatim; a stale ref answers
    ``stale_ref`` (nothing was dispatched).  By default (``trusted=false``) the
    click is dispatched in the page (DOM click): no Chrome debugging banner,
    but the event is untrusted, so a site that checks ``event.isTrusted`` may
    ignore it — the envelope then reports ``possibly_ignored: true`` and the
    retry is ``trusted=true``, which attaches the debugger briefly (Chrome
    shows its debugging infobar while attached).

    ``mark`` (+ ``marks_id``) targets a number from ``screen_marks`` instead
    of a selector/ref/coordinate: the mark table resolves to the element ref
    (``via: "mark_ref"``) when one is still recorded, otherwise the click
    falls back to the recorded rectangle centre (``via:
    "mark_rect_fallback"`` with ``ref_stale: true``).  ``mark`` is mutually
    exclusive with ``selector``/``ref``/``x``/``y``.
    ``real_mouse=true`` is the final escalation rung: the element is resolved
    like a normal click, but the press is delivered by the operating system's
    real cursor at the element's physically measured screen position -
    indistinguishable from the user's own hand, so no site can ignore it and
    no debugging banner ever appears.  Use it when a click reports
    ``possibly_ignored`` or a control visibly refuses to react.  The browser
    window must be visible and unobstructed; honest errors otherwise
    (``browser_window_not_found`` / ``ambiguous_browser_window`` /
    ``target_obstructed``) mean nothing was clicked.
    """
    params: dict[str, Any] = {}
    mark_resolved: dict[str, Any] | None = None
    if mark is not None or marks_id is not None:
        if selector or ref or x is not None or y is not None:
            raise PolicyError(
                "invalid_argument",
                "give either mark+marks_id or selector/ref/x/y, not both",
            )
        if mark is None or marks_id is None:
            raise PolicyError("invalid_argument", "mark and marks_id must be given together")
        from . import marks as _marks

        mark_resolved = _marks.resolve_mark("browser", str(marks_id), mark)
        if not mark_resolved.get("ok"):
            # unknown_mark / wrong_domain: nothing was dispatched.
            return mark_resolved
        target_ref = mark_resolved.get("ref")
        if target_ref:
            params["ref"] = str(target_ref)[:80]
        else:
            point = mark_resolved.get("point") or {}
            if point.get("x") is None or point.get("y") is None:
                raise PolicyError("invalid_argument", "the mark has neither a ref nor a point")
            params["x"] = int(point["x"])
            params["y"] = int(point["y"])
    if trusted:
        params["trusted"] = True
    if selector:
        if not isinstance(selector, str) or len(selector) > MAX_SELECTOR_CHARS:
            raise PolicyError("invalid_argument", "selector must be a non-empty string")
        params["selector"] = selector.strip()
    if ref:
        if not isinstance(ref, str) or len(ref) > 80:
            raise PolicyError("invalid_argument", "ref must be a short element reference")
        params["ref"] = ref.strip()
    if x is not None or y is not None:
        if x is None or y is None:
            raise PolicyError("invalid_argument", "both x and y are required for a coordinate click")
        try:
            params["x"] = int(x)
            params["y"] = int(y)
        except (TypeError, ValueError):
            raise PolicyError("invalid_argument", "x and y must be integers") from None
    if not params:
        raise PolicyError("invalid_argument", "provide a selector, a ref, or both x and y")
    if real_mouse:
        return _browser_click_real_mouse(config, params, mark_resolved)
    raw = _bridge_call(config, "click", params, timeout_s=_TIMEOUTS["click"])
    envelope = _ok_result(config, raw)
    if envelope.get("ok"):
        _attach_screen_point(envelope["result"])
        if mark_resolved is not None:
            result = envelope.setdefault("result", {})
            if isinstance(result, dict):
                via_ref = bool(mark_resolved.get("ref"))
                result["via"] = "mark_ref" if via_ref else "mark_rect_fallback"
                result["mark"] = mark_resolved.get("mark")
                result["marks_id"] = mark_resolved.get("marks_id")
                if via_ref:
                    result.setdefault("ref", mark_resolved.get("ref"))
                else:
                    result["ref_stale"] = True
    return envelope


def browser_type_text(
    config: PolicyConfig,
    text: str,
    selector: str | None = None,
    ref: str | None = None,
    clear: bool = False,
    submit: bool = False,
    trusted: bool = False,
) -> dict[str, Any]:
    """Focus an element (optionally) and type *text* into the page.

    The typed text is never echoed back in the result or the audit log — only
    a character count.  ``ref`` is the opaque ``e<k>@<epoch>`` reference from
    ``browser_observe``.  ``trusted=false`` (default) types through the page
    (no debugging banner, untrusted events — a site may ignore them and report
    ``possibly_ignored: true``); ``trusted=true`` uses trusted CDP input and
    briefly shows Chrome's debugging infobar.
    """
    if not isinstance(text, str):
        raise PolicyError("invalid_argument", "text must be a string")
    if len(text) > 4000:
        raise PolicyError("invalid_argument", "text exceeds 4000 characters")
    params: dict[str, Any] = {
        "text": text,
        "clear": bool(clear),
        "submit": bool(submit),
    }
    if trusted:
        params["trusted"] = True
    if selector:
        if not isinstance(selector, str) or len(selector) > MAX_SELECTOR_CHARS:
            raise PolicyError("invalid_argument", "selector must be a non-empty string")
        params["selector"] = selector.strip()
    if ref:
        if not isinstance(ref, str) or len(ref) > 80:
            raise PolicyError("invalid_argument", "ref must be a short element reference")
        params["ref"] = ref.strip()
    raw = _bridge_call(config, "type_text", params, timeout_s=_TIMEOUTS["type_text"])
    envelope = _ok_result(config, raw)
    if envelope.get("ok"):
        envelope["result"].setdefault("typed_chars", len(text))
        if selector or ref:
            # Selector/ref-driven typing focuses an element, so the extension
            # can report the approximate screen point it clicked.
            _attach_screen_point(envelope["result"])
    return envelope


def browser_press_key(
    config: PolicyConfig,
    key: str,
    modifiers: Sequence[str] | None = None,
    trusted: bool = False,
) -> dict[str, Any]:
    """Press a single key with optional modifier keys (ctrl/alt/shift/meta).

    ``trusted=false`` (default) dispatches synthetic key events in the page (no
    debugging banner; synthetic events do not trigger browser default actions
    such as Enter submitting a form); ``trusted=true`` uses trusted CDP key
    input and briefly shows Chrome's debugging infobar.
    """
    if not isinstance(key, str) or not key.strip() or len(key) > MAX_KEY_CHARS:
        raise PolicyError("invalid_argument", "key must be a short non-empty string")
    allowed = {"ctrl", "alt", "shift", "meta", "control"}
    mods: list[str] = []
    for item in modifiers or []:
        if not isinstance(item, str):
            raise PolicyError("invalid_argument", "modifiers must be strings")
        name = item.strip().lower()
        if name not in allowed:
            raise PolicyError("invalid_argument", f"unsupported modifier: {name!r}")
        mods.append("ctrl" if name == "control" else name)
    params: dict[str, Any] = {"key": key.strip(), "modifiers": mods}
    if trusted:
        params["trusted"] = True
    raw = _bridge_call(config, "press_key", params, timeout_s=_TIMEOUTS["press_key"])
    return _ok_result(config, raw)


def browser_close_tab(config: PolicyConfig, tab_id: int) -> dict[str, Any]:
    """Close a Gerald-owned tab by id (the extension refuses foreign tabs)."""
    try:
        tab = int(tab_id)
    except (TypeError, ValueError):
        raise PolicyError("invalid_argument", "tab_id must be an integer") from None
    raw = _bridge_call(config, "close_tab", {"tab_id": tab}, timeout_s=_TIMEOUTS["close_tab"])
    return _ok_result(config, raw)


def browser_evaluate_script(config: PolicyConfig, code: str) -> dict[str, Any]:
    """Evaluate a JavaScript expression in the page (disabled by default).

    Requires ``GERALD_BROWSER_ALLOW_EVAL=1``.  The Dart policy layer keeps this
    tool at high risk, so the user must approve every single call.
    """
    if not config.browser_allow_eval:
        return _error(
            "browser_eval_disabled",
            "browser_evaluate_script is disabled; set GERALD_BROWSER_ALLOW_EVAL=1 to enable it",
            sent=False,
        )
    if not isinstance(code, str) or not code.strip():
        raise PolicyError("invalid_argument", "code must be a non-empty string")
    if len(code) > 8000:
        raise PolicyError("invalid_argument", "code exceeds 8000 characters")
    raw = _bridge_call(config, "evaluate", {"code": code}, timeout_s=_TIMEOUTS["evaluate"])
    return _ok_result(config, raw, max_string=min(_max_text(config), 8000))


# ---------------------------------------------------------------------------
# Browser window / tab geometry tools
# ---------------------------------------------------------------------------

#: Result keys that are bounded window bounds, copied through the read-only
#: window projections below.
_WINDOW_BOUND_KEYS: tuple[str, ...] = ("left", "top", "width", "height")


def _window_summary(raw: Any) -> dict[str, Any] | None:
    """Project one extension window summary onto bounded geometry only.

    No tab titles, URLs or other page content are ever copied: only ids,
    numeric bounds, state flags and Gerald-owned tab counts.
    """
    if not isinstance(raw, Mapping):
        return None
    summary: dict[str, Any] = {}
    for key in ("id", "window_id", "windowId"):
        if key in raw:
            coord = _clamp_coord(raw.get(key))
            if coord is not None and coord >= 0:
                summary["id"] = coord
            break
    for key in _WINDOW_BOUND_KEYS:
        if key in raw:
            value = _clamp_coord(raw.get(key))
            if value is not None:
                summary[key] = value
    state = raw.get("state")
    if isinstance(state, str) and state:
        summary["state"] = state[:24]
    if "type" in raw and isinstance(raw.get("type"), str):
        summary["type"] = str(raw["type"])[:24]
    for flag in ("focused", "incognito", "alwaysOnTop"):
        if flag in raw:
            summary[flag] = bool(raw.get(flag))
    for count_key in ("tab_count", "tabCount", "gerald_tab_count", "geraldTabCount"):
        if count_key in raw:
            value = _clamp_coord(raw.get(count_key))
            if value is not None and value >= 0:
                summary[count_key] = value
    tab_ids = raw.get("tab_ids") if "tab_ids" in raw else raw.get("tabIds")
    if isinstance(tab_ids, list):
        bounded_ids: list[int] = []
        for item in tab_ids[:MAX_TABS]:
            coord = _clamp_coord(item)
            if coord is not None and coord >= 0:
                bounded_ids.append(coord)
        summary["tab_ids"] = bounded_ids
    return summary


def _windows_projection(envelope: Mapping[str, Any]) -> dict[str, Any]:
    """Rewrite ``result.windows`` into bounded window summaries in place."""
    result = envelope["result"]
    windows = result.get("windows")
    if isinstance(windows, list):
        bounded = [w for w in (_window_summary(item) for item in windows[:MAX_TABS]) if w is not None]
        result["windows"] = bounded
        result["count"] = len(bounded)
        result["truncated"] = len(windows) > len(bounded)
    return envelope


def _resolve_work_area(
    config: PolicyConfig,
    left: Any,
    top: Any,
    width: Any,
    height: Any,
) -> dict[str, int]:
    """Work-area bounds for an arrangement: explicit args, else the desktop's."""
    explicit = {
        "left": _opt_int_arg("work_left", left, low=-MAX_COORD, high=MAX_COORD),
        "top": _opt_int_arg("work_top", top, low=-MAX_COORD, high=MAX_COORD),
        "width": _opt_int_arg("work_width", width, low=1, high=MAX_WINDOW_DIM),
        "height": _opt_int_arg("work_height", height, low=1, high=MAX_WINDOW_DIM),
    }
    if all(explicit[key] is not None for key in ("left", "top", "width", "height")):
        return {key: int(explicit[key]) for key in ("left", "top", "width", "height")}  # type: ignore[arg-type]
    try:
        from . import desktop as _desktop

        area = _desktop.screen_work_area(config)
    except PolicyError as exc:
        if exc.code in {"dependency_missing", "unsupported_platform"}:
            # No desktop geometry available: let the extension fall back to the
            # original window's own bounds (it does so when work_* is absent).
            return {}
        raise
    except Exception:
        return {}
    if not isinstance(area, Mapping):
        return {}
    resolved: dict[str, int] = {}
    for key in ("left", "top", "width", "height"):
        if explicit[key] is not None:
            resolved[key] = int(explicit[key])  # type: ignore[arg-type]
        else:
            value = _clamp_coord(area.get(key))
            if value is None:
                return {}
            resolved[key] = value
    if resolved["width"] <= 0 or resolved["height"] <= 0:
        return {}
    return resolved


def browser_list_windows(config: PolicyConfig) -> dict[str, Any]:
    """List the browser's normal windows with bounded geometry and Gerald tab counts."""
    raw = _bridge_call(config, "list_windows", {}, timeout_s=_TIMEOUTS["list_windows"])
    envelope = _ok_result(config, raw, max_string=MAX_TITLES_CHARS)
    if not envelope.get("ok"):
        return envelope
    return _windows_projection(envelope)


def browser_get_window(config: PolicyConfig, window_id: int | None = None) -> dict[str, Any]:
    """Return one browser window summary (bounds, state, Gerald tab counts)."""
    params: dict[str, Any] = {}
    if window_id is not None:
        params["window_id"] = _int_arg("window_id", window_id, low=0, high=MAX_WINDOW_ID)
    raw = _bridge_call(config, "get_window", params, timeout_s=_TIMEOUTS["get_window"])
    envelope = _ok_result(config, raw, max_string=MAX_TITLES_CHARS)
    if not envelope.get("ok"):
        return envelope
    result = envelope["result"]
    for key in ("window", "summary"):
        if isinstance(result.get(key), Mapping):
            summary = _window_summary(result[key])
            if summary is not None:
                result[key] = summary
    return envelope


def browser_get_tab_metrics(
    config: PolicyConfig,
    tab_id: int | None = None,
    window_id: int | None = None,
) -> dict[str, Any]:
    """Return bounded numeric tab/window/viewport metrics (no page content)."""
    params: dict[str, Any] = {}
    if tab_id is not None:
        params["tab_id"] = _int_arg("tab_id", tab_id, low=0, high=MAX_TAB_ID)
    if window_id is not None:
        params["window_id"] = _int_arg("window_id", window_id, low=0, high=MAX_WINDOW_ID)
    raw = _bridge_call(config, "tab_metrics", params, timeout_s=_TIMEOUTS["tab_metrics"])
    envelope = _ok_result(config, raw, max_string=200)
    if not envelope.get("ok"):
        return envelope
    result = envelope["result"]
    bounded: dict[str, Any] = {}
    for key, value in result.items():
        if isinstance(value, bool):
            bounded[str(key)[:48]] = value
        elif isinstance(value, (int, float)):
            coord = _clamp_coord(value)
            if coord is not None:
                bounded[str(key)[:48]] = coord
        elif isinstance(value, str) and key in {"tab_id", "window_id", "note", "code"}:
            bounded[str(key)[:48]] = value[:120]
    envelope["result"] = bounded
    return envelope


def browser_window_update(
    config: PolicyConfig,
    window_id: int,
    left: int | None = None,
    top: int | None = None,
    width: int | None = None,
    height: int | None = None,
    state: str | None = None,
    focused: bool | None = None,
    silent: bool | None = None,
) -> dict[str, Any]:
    """Move/resize/minimize/maximize a browser window (bounds and state never combined)."""
    refusal = _guard_silent(config, "window_update", silent)
    if refusal is not None:
        return refusal
    params: dict[str, Any] = {"window_id": _int_arg("window_id", window_id, low=0, high=MAX_WINDOW_ID)}
    bounds_requested = False
    for name, value, low, high in (
        ("left", left, -MAX_COORD, MAX_COORD),
        ("top", top, -MAX_COORD, MAX_COORD),
        ("width", width, 1, MAX_WINDOW_DIM),
        ("height", height, 1, MAX_WINDOW_DIM),
    ):
        if value is None:
            continue
        params[name] = _int_arg(name, value, low=low, high=high)
        bounds_requested = True
    if state is not None:
        params["state"] = _enum_arg("state", state, WINDOW_STATES)
    if focused is not None:
        params["focused"] = bool(focused)
    if bounds_requested and params.get("state") in EXCLUSIVE_WINDOW_STATES:
        raise PolicyError(
            "invalid_argument",
            "window state "
            f"{params['state']!r} cannot be combined with left/top/width/height; "
            "call once to restore ('normal') and again for the bounds",
        )
    if not params.keys() - {"window_id"}:
        raise PolicyError(
            "invalid_argument",
            "provide at least one of left, top, width, height, state, focused",
        )
    raw = _bridge_call(config, "window_update", params, timeout_s=_TIMEOUTS["window_update"])
    envelope = _ok_result(config, raw, max_string=MAX_TITLES_CHARS)
    if not envelope.get("ok"):
        return envelope
    result = envelope["result"]
    for key in ("window", "summary"):
        if isinstance(result.get(key), Mapping):
            summary = _window_summary(result[key])
            if summary is not None:
                result[key] = summary
    return envelope


def browser_window_create(
    config: PolicyConfig,
    url: str | None = None,
    left: int | None = None,
    top: int | None = None,
    width: int | None = None,
    height: int | None = None,
    focused: bool = True,
    silent: bool | None = None,
) -> dict[str, Any]:
    """Create a normal browser window (optional allowlisted URL and bounds).

    Refused with ``silent_unsupported`` while the managed browser runs headless:
    a headless browser has no window to create.  In silent current-browser mode
    the extension keeps the new window unfocused.
    """
    refusal = _guard_silent(config, "window_create", silent)
    if refusal is not None:
        return refusal
    params: dict[str, Any] = {"focused": bool(focused)}
    if url is not None:
        params["url"] = validate_browser_url(url)
    for name, value, low, high in (
        ("left", left, -MAX_COORD, MAX_COORD),
        ("top", top, -MAX_COORD, MAX_COORD),
        ("width", width, 1, MAX_WINDOW_DIM),
        ("height", height, 1, MAX_WINDOW_DIM),
    ):
        if value is not None:
            params[name] = _int_arg(name, value, low=low, high=high)
    raw = _bridge_call(config, "window_create", params, timeout_s=_TIMEOUTS["window_create"])
    envelope = _ok_result(config, raw, max_string=MAX_TITLES_CHARS)
    if not envelope.get("ok"):
        return envelope
    result = envelope["result"]
    for key in ("window", "summary"):
        if isinstance(result.get(key), Mapping):
            summary = _window_summary(result[key])
            if summary is not None:
                result[key] = summary
    return envelope


def browser_detach_tabs(
    config: PolicyConfig,
    tab_ids: Sequence[int] | None = None,
    silent: bool | None = None,
) -> dict[str, Any]:
    """Move Gerald-owned tabs into the dedicated Gerald browser window."""
    params: dict[str, Any] = {}
    if tab_ids is not None:
        if not isinstance(tab_ids, (list, tuple)):
            raise PolicyError("invalid_argument", "tab_ids must be a list of integers")
        if len(tab_ids) > MAX_TAB_BATCH:
            raise PolicyError("invalid_argument", f"tab_ids exceeds {MAX_TAB_BATCH} entries")
        params["tab_ids"] = [_int_arg("tab_ids", value, low=0, high=MAX_TAB_ID) for value in tab_ids]
    params["silent"] = _resolve_silent(config, silent)
    raw = _bridge_call(config, "detach_tabs", params, timeout_s=_TIMEOUTS["detach_tabs"])
    return _ok_result(config, raw, max_string=MAX_TITLES_CHARS)


def browser_move_tab(
    config: PolicyConfig,
    tab_id: int,
    window_id: int | None = None,
    index: int | None = None,
    silent: bool | None = None,
) -> dict[str, Any]:
    """Move one Gerald-owned tab into a Gerald window (foreign tabs refused)."""
    params: dict[str, Any] = {"tab_id": _int_arg("tab_id", tab_id, low=0, high=MAX_TAB_ID)}
    if window_id is not None:
        params["window_id"] = _int_arg("window_id", window_id, low=0, high=MAX_WINDOW_ID)
    if index is not None:
        params["index"] = _int_arg("index", index, low=-1, high=MAX_TAB_BATCH)
    params["silent"] = _resolve_silent(config, silent)
    raw = _bridge_call(config, "move_tab", params, timeout_s=_TIMEOUTS["move_tab"])
    return _ok_result(config, raw, max_string=MAX_TITLES_CHARS)


def browser_focus_window(
    config: PolicyConfig,
    window_id: int | None = None,
    silent: bool | None = None,
) -> dict[str, Any]:
    """Focus a Gerald browser window (or a supplied normal window id).

    Refused with ``silent_unsupported`` when the managed browser is headless
    (there is no window to focus); in silent current-browser mode the extension
    never raises/focuses a window.
    """
    refusal = _guard_silent(config, "focus_window", silent)
    if refusal is not None:
        return refusal
    params: dict[str, Any] = {}
    if window_id is not None:
        params["window_id"] = _int_arg("window_id", window_id, low=0, high=MAX_WINDOW_ID)
    raw = _bridge_call(config, "focus_window", params, timeout_s=_TIMEOUTS["focus_window"])
    return _ok_result(config, raw, max_string=MAX_TITLES_CHARS)


def browser_restore_windows(
    config: PolicyConfig, silent: bool | None = None
) -> dict[str, Any]:
    """Best-effort restore of the last Gerald workspace arrangement."""
    params = {"silent": _resolve_silent(config, silent)}
    raw = _bridge_call(config, "restore_windows", params, timeout_s=_TIMEOUTS["restore_windows"])
    return _ok_result(config, raw, max_string=MAX_TITLES_CHARS)


def browser_window_close(
    config: PolicyConfig,
    window_id: int,
    allow_foreign: bool = False,
    silent: bool | None = None,
) -> dict[str, Any]:
    """Close a browser window that contains Gerald-owned tabs (or with explicit opt-in)."""
    refusal = _guard_silent(config, "window_close", silent)
    if refusal is not None:
        return refusal
    params: dict[str, Any] = {
        "window_id": _int_arg("window_id", window_id, low=0, high=MAX_WINDOW_ID),
    }
    if allow_foreign:
        params["allow_foreign"] = True
    raw = _bridge_call(config, "window_close", params, timeout_s=_TIMEOUTS["window_close"])
    return _ok_result(config, raw, max_string=MAX_TITLES_CHARS)


def browser_workspace_arrange(
    config: PolicyConfig,
    side: str = "left",
    split: float = 0.5,
    source_window_id: int | None = None,
    work_left: int | None = None,
    work_top: int | None = None,
    work_width: int | None = None,
    work_height: int | None = None,
    silent: bool | None = None,
) -> dict[str, Any]:
    """Arrange Gerald's browser on one side and the user's original window on the other.

    Gerald-owned tabs are isolated into their own window on ``side`` (default
    ``left``); the user's original browser window is placed on the opposite
    side of the split.  Nothing is closed or minimized.  The work area comes
    from explicit ``work_*`` arguments when given, otherwise from the desktop's
    primary work area, and is passed to the extension as explicit numbers.

    Refused with ``silent_unsupported`` while the managed browser runs headless
    (a headless browser has no windows to arrange).
    """
    refusal = _guard_silent(config, "workspace_arrange", silent)
    if refusal is not None:
        return refusal
    chosen_side = _enum_arg("side", side, ("left", "right"))
    try:
        ratio = float(split)
    except (TypeError, ValueError):
        raise PolicyError("invalid_argument", "split must be a number") from None
    if ratio != ratio or ratio in (float("inf"), float("-inf")):
        raise PolicyError("invalid_argument", "split must be a finite number")
    ratio = max(0.25, min(ratio, 0.75))
    params: dict[str, Any] = {"side": chosen_side, "split": ratio}
    if source_window_id is not None:
        params["source_window_id"] = _int_arg(
            "source_window_id", source_window_id, low=0, high=MAX_WINDOW_ID
        )
    work_area = _resolve_work_area(config, work_left, work_top, work_width, work_height)
    if work_area:
        params["work_left"] = work_area["left"]
        params["work_top"] = work_area["top"]
        params["work_width"] = work_area["width"]
        params["work_height"] = work_area["height"]
    raw = _bridge_call(
        config, "workspace_arrange", params, timeout_s=_TIMEOUTS["workspace_arrange"]
    )
    envelope = _ok_result(config, raw, max_string=MAX_TITLES_CHARS)
    if not envelope.get("ok"):
        return envelope
    result = envelope["result"]
    for key in ("gerald_window", "original_window"):
        if isinstance(result.get(key), Mapping):
            summary = _window_summary(result[key])
            if summary is not None:
                result[key] = summary
    moved = result.get("moved_tabs")
    if isinstance(moved, list):
        result["moved_tabs"] = [
            value for value in (_clamp_coord(item) for item in moved[:MAX_TAB_BATCH]) if value is not None
        ]
    return envelope


# ---------------------------------------------------------------------------
# Method table (used by the registry and by tests)
# ---------------------------------------------------------------------------

BROWSER_TOOL_METHODS: dict[str, str] = {
    "browser_status": "status",
    "browser_observe": "observe",
    "browser_list_tabs": "list_tabs",
    "browser_get_active_tab": "get_active_tab",
    "browser_get_page_content": "get_page_text",
    "browser_find_elements": "find_elements",
    "browser_screenshot": "screenshot",
    "browser_wait_for": "wait_for",
    "browser_open_tab": "open_tab",
    "browser_navigate": "navigate",
    "browser_search": "search",
    "browser_switch_tab": "switch_tab",
    "browser_scroll": "scroll",
    "browser_click": "click",
    "browser_type_text": "type_text",
    "browser_press_key": "press_key",
    "browser_close_tab": "close_tab",
    "browser_evaluate_script": "evaluate",
    # Window / tab geometry.
    "browser_list_windows": "list_windows",
    "browser_get_window": "get_window",
    "browser_get_tab_metrics": "tab_metrics",
    "browser_window_update": "window_update",
    "browser_window_create": "window_create",
    "browser_detach_tabs": "detach_tabs",
    "browser_move_tab": "move_tab",
    "browser_focus_window": "focus_window",
    "browser_restore_windows": "restore_windows",
    "browser_window_close": "window_close",
    "browser_workspace_arrange": "workspace_arrange",
}

#: Local browser tools that are answered in-process and never dispatched
#: through the bridge (so they have no bridge method).
LOCAL_BROWSER_TOOLS: frozenset[str] = frozenset(
    {"browser_pair", "browser_setup", "browser_silent", "browser_wait_state"}
)

BROWSER_TOOLS: tuple[str, ...] = tuple(BROWSER_TOOL_METHODS) + tuple(sorted(LOCAL_BROWSER_TOOLS))

__all__ = [
    "BROWSER_TOOLS",
    "BROWSER_TOOL_METHODS",
    "LOCAL_BROWSER_TOOLS",
    "REASON_SILENT_UNSUPPORTED",
    "WINDOW_STATES",
    "effective_silent",
    "managed_headless",
    "silent_block",
    "browser_click",
    "browser_close_tab",
    "browser_detach_tabs",
    "browser_evaluate_script",
    "browser_find_elements",
    "browser_focus_window",
    "browser_get_active_tab",
    "browser_get_page_content",
    "browser_get_tab_metrics",
    "browser_get_window",
    "browser_list_tabs",
    "browser_list_windows",
    "browser_move_tab",
    "browser_navigate",
    "browser_observe",
    "browser_open_tab",
    "browser_pair",
    "browser_press_key",
    "browser_restore_windows",
    "browser_screenshot",
    "browser_scroll",
    "browser_search",
    "browser_setup",
    "browser_silent",
    "browser_status",
    "browser_switch_tab",
    "browser_type_text",
    "browser_wait_for",
    "browser_wait_state",
    "browser_window_close",
    "browser_window_create",
    "browser_window_update",
    "browser_workspace_arrange",
    "set_bridge_override",
    "set_pairing_override",
    "validate_browser_url",
]
