"""Structured state-predicate waiting for Gerald (``browser_wait_state`` /
``desktop_wait_state``).

Wave C, lane ``ws_c_wait`` (merged plan §2 + sub plan §2, §8.4, §9).

Why this module exists
----------------------
``browser_wait_for`` is a one-shot *selector* long-poll on the bridge.  The
gaps it leaves:

* only one CSS/text selector per call, no conjunctions (``a AND b``);
* no "element is gone" / "button became enabled" / "URL matches" predicates;
* a single long bridge call (up to 60 s) is a fragile place to wait: a worker
  sleep or a socket hiccup loses the whole wait with no partial answer.

``wait_state`` is the **daemon-side poll loop**: each iteration asks the same
observe path ``browser_observe`` / ``desktop_observe`` already use for a fresh
snapshot (per-call bridge budget ``min(3000, remaining)``), evaluates a
structured predicate against it and sleeps ``poll_ms`` between polls.  The
wait is therefore always cancellable, always reports how many polls it took,
and never turns into one long unverifiable bridge call.

Predicates (state only — nothing here is an action)
---------------------------------------------------
Exactly one of these keys per predicate object:

``url_matches`` (browser only)   ``*`` = within a path segment, ``**`` = across
``window_title_matches`` (desktop only)   same glob rules
``element_present``              selector match list (see below)
``element_absent``               nothing matches
``text_present``                 ``{text, regex:false, scope:"visible"}``
``element_enabled``              ``{ref, expect:true}``
``all_of``                       2-4 atoms, depth 1 (atoms only, no nesting)

A wrong-domain atom answers ``ok:false, reason:"unsupported_predicate"``; a
schema error answers ``ok:false, reason:"invalid_predicate"`` naming the
offending key.  A wait that simply never matched answers
``ok:true, matched:false, reason:"wait_timeout"`` — a timeout is not an error.

Envelope
--------
``ok, matched, already, elapsed_ms, polls, matched_at, observed,
ref_refreshed, ref_new, epoch, clamped, reason`` plus ``error`` on failure.

Public contract used by other lanes
-----------------------------------
:func:`evaluate_predicate` is imported lazily by
``gerald_tools.macros._evaluate_predicate`` (``tools/gerald_tools/macros.py``
around line 591).  It accepts **both** predicate shapes — the structured
``{"text_present": {"text": "Done"}}`` and the permissive single-key
``{"text_present": "Done"}`` — normalizes them into one canonical form and
returns a dict ``{"matched": bool, "detail": {...}}``.  ``url_matches`` and
``window_title_matches`` are ``*``/``**`` **globs**, never regexes, so both
lanes agree by construction.
"""

from __future__ import annotations

import re
import time
from typing import Any, Callable, Mapping, Sequence

from .policy import PolicyConfig, PolicyError

# ---------------------------------------------------------------------------
# Tunables
# ---------------------------------------------------------------------------

#: ``timeout_ms`` bounds.  Above the cap the value is clamped and ``clamped``
#: is reported honestly; below the floor it is refused.
MIN_TIMEOUT_MS = 100
MAX_TIMEOUT_MS = 18_000
DEFAULT_TIMEOUT_MS = 5_000

#: ``poll_ms`` bounds — the floor keeps a hot loop from hammering the bridge.
MIN_POLL_MS = 100
MAX_POLL_MS = 2_000
DEFAULT_POLL_MS = 250

#: Per-iteration observe budget.  Never one long call: each poll asks the
#: observe path for at most this long, further capped by the wait's remaining
#: time.
MAX_OBSERVE_BUDGET_MS = 3_000

#: Predicate atoms, split by domain.
BROWSER_ATOMS: frozenset[str] = frozenset(
    {
        "url_matches",
        "element_present",
        "element_absent",
        "text_present",
        "element_enabled",
    }
)
DESKTOP_ATOMS: frozenset[str] = frozenset(
    {
        "window_title_matches",
        "element_present",
        "element_absent",
        "text_present",
        "element_enabled",
    }
)
#: ``all_of`` is accepted in both domains.
ALL_ATOMS: frozenset[str] = frozenset({"all_of"}) | BROWSER_ATOMS | DESKTOP_ATOMS

#: ``all_of`` arity + depth limits (depth 1: atoms only, no nested all_of).
ALL_OF_MIN = 2
ALL_OF_MAX = 4

#: Text matching caps.
MAX_TEXT_SCAN_BYTES = 200 * 1024
MAX_REGEX_CHARS = 200
MAX_GLOB_CHARS = 400
MAX_REF_CHARS = 80
MAX_SELECTOR_VALUE_CHARS = 200

#: Text scopes: ``visible`` = observed elements (what the model can see);
#: ``page`` = any element record plus the observe's own text blob.
TEXT_SCOPES: tuple[str, ...] = ("visible", "page")

#: Reasons only ever surfaced as ``ok:false``.
REASONS_INVALID_PREDICATE = "invalid_predicate"
REASON_UNSUPPORTED_PREDICATE = "unsupported_predicate"
REASON_STALE_REF = "stale_ref"
REASON_WAIT_TIMEOUT = "wait_timeout"
REASON_BRIDGE_UNAVAILABLE = "bridge_unavailable"
REASON_HWND_NOT_FOUND = "hwnd_not_found"

#: Selector keys understood by ``element_present``/``element_absent``/
#: ``element_enabled`` (a superset of ``macros.match_selector``'s keys so a
#: recorded symbolic selector can be reused verbatim as a predicate).
SELECTOR_KEYS: frozenset[str] = frozenset(
    {"role", "name", "tag", "ref", "automation_id", "automationId", "id", "text", "source"}
)

# Keys of a snapshot that a predicate may read.
_SNAPSHOT_KEYS: frozenset[str] = frozenset(
    {
        "url",
        "title",
        "window_title",
        "elements",
        "text",
        "epoch",
        "hwnd",
        "window",
        "windows",
        "tabId",
        "tab_id",
        "scope",
    }
)


# ---------------------------------------------------------------------------
# Errors
# ---------------------------------------------------------------------------


class PredicateError(Exception):
    """A predicate failed validation."""

    def __init__(self, reason: str, message: str, *, key: str | None = None) -> None:
        super().__init__(message)
        self.reason = reason
        self.message = message
        self.key = key

    def as_dict(self) -> dict[str, Any]:
        out: dict[str, Any] = {"reason": self.reason, "message": self.message}
        if self.key:
            out["key"] = self.key
        return out


# ---------------------------------------------------------------------------
# ``*`` / ``**`` glob matching (deterministic, no regex injection)
# ---------------------------------------------------------------------------

_GLOB_CACHE: dict[str, "re.Pattern[str]"] = {}


def _glob_to_regex(pattern: str, *, path_mode: bool = True) -> "re.Pattern[str]":
    """Compile a ``*``/``**`` glob into an anchored regex.

    ``*`` matches any run of characters **within** one segment (never a
    ``/``); ``**`` matches across segments (including ``/``).  In path mode a
    trailing ``/`` in the pattern is ignored so ``https://x/y/**`` and
    ``https://x/y/`` behave the same.  In non-path mode (window titles)
    segments are ``\\``-separated only conceptually, so ``*`` may match any
    character — titles have no segments.
    """
    cached = _GLOB_CACHE.get(f"{int(path_mode)}|{pattern}")
    if cached is not None:
        return cached
    out: list[str] = ["(?s)\\A"]
    i = 0
    n = len(pattern)
    while i < n:
        ch = pattern[i]
        # ``/**`` (a trailing segment wildcard) also matches the bare prefix,
        # so ``https://x/app/**`` matches ``https://x/app``.
        if path_mode and pattern.startswith("/**", i):
            out.append("(?:/.*)?")
            i += 3
            continue
        if ch == "*":
            if i + 1 < n and pattern[i + 1] == "*":
                out.append(".*")
                i += 2
                # ``**/`` should also match zero segments.
                if i < n and pattern[i] == "/":
                    out.append("/?")
                    i += 1
                continue
            out.append("[^/]*" if path_mode else ".*")
            i += 1
            continue
        if ch == "?" and not path_mode:
            out.append(".")
            i += 1
            continue
        out.append(re.escape(ch))
        i += 1
    out.append("\\Z")
    try:
        compiled = re.compile("".join(out))
    except re.error:  # pragma: no cover - defensive (escape() guarantees this)
        compiled = re.compile("(?s)\\A" + re.escape(pattern) + "\\Z")
    _GLOB_CACHE[f"{int(path_mode)}|{pattern}"] = compiled
    return compiled


def glob_match(pattern: str, value: str, *, path_mode: bool = True) -> bool:
    """True when *value* matches the ``*``/``**`` glob *pattern*.

    Case-insensitive for path/title matching (URLs and window titles are
    compared without case) and anchored at both ends.
    """
    if not isinstance(pattern, str):
        return False
    text = "" if value is None else str(value)
    candidate = pattern.strip()
    if not candidate:
        return False
    if path_mode and candidate.endswith("/"):
        candidate = candidate[:-1]
    regex = _glob_to_regex(candidate, path_mode=path_mode)
    return bool(regex.match(text))


# ---------------------------------------------------------------------------
# Predicate normalization + validation
# ---------------------------------------------------------------------------


def _is_mapping(value: Any) -> bool:
    return isinstance(value, Mapping)


def _text(value: Any, limit: int = MAX_SELECTOR_VALUE_CHARS) -> str:
    if not isinstance(value, str):
        return ""
    return value.strip()[:limit]


def _unknown_keys(mapping: Mapping[str, Any], allowed: Sequence[str] | frozenset[str], key: str) -> None:
    extra = [str(k) for k in mapping if str(k) not in set(allowed)]
    if extra:
        raise PredicateError(
            REASONS_INVALID_PREDICATE,
            f"{key} has unknown field(s): {', '.join(sorted(extra))}",
            key=key,
        )


def _normalize_selector(value: Any, key: str) -> dict[str, Any]:
    """Normalize a selector-ish atom payload into ``{field: value}``.

    Accepts a mapping of selector fields (``{"role": "button", "name": "Save"}``)
    or a bare string (treated as ``name``).  Every value must be a non-empty
    string (``source`` may be ``"ocr"``); at least one field is required.
    """
    if isinstance(value, str):
        name = _text(value)
        if not name:
            raise PredicateError(
                REASONS_INVALID_PREDICATE, f"{key} must be a selector object or a name", key=key
            )
        return {"name": name}
    if not _is_mapping(value):
        raise PredicateError(
            REASONS_INVALID_PREDICATE, f"{key} must be an object or a string", key=key
        )
    _unknown_keys(value, SELECTOR_KEYS, key)
    selector: dict[str, Any] = {}
    for raw_key, raw_value in value.items():
        name = str(raw_key)
        if raw_value is None:
            continue
        if not isinstance(raw_value, str):
            raise PredicateError(
                REASONS_INVALID_PREDICATE, f"{key}.{name} must be a string", key=key
            )
        cleaned = _text(raw_value)
        if not cleaned:
            continue
        if name == "ref" and len(cleaned) > MAX_REF_CHARS:
            raise PredicateError(
                REASONS_INVALID_PREDICATE, f"{key}.ref is too long", key=key
            )
        selector["automation_id" if name == "automationId" else name] = cleaned
    if not selector:
        raise PredicateError(
            REASONS_INVALID_PREDICATE, f"{key} needs at least one selector field", key=key
        )
    return selector


def _normalize_text_present(value: Any) -> dict[str, Any]:
    """Normalize ``text_present`` into ``{text, regex, scope}``.

    Accepts a bare string (the permissive shape ``{"text_present": "Done"}``)
    or an object ``{"text": "Done", "regex": false, "scope": "visible"}``.
    """
    if isinstance(value, str):
        payload: Mapping[str, Any] = {"text": value}
    elif _is_mapping(value):
        payload = value
    else:
        raise PredicateError(
            REASONS_INVALID_PREDICATE,
            "text_present must be a string or {text, regex, scope}",
            key="text_present",
        )
    _unknown_keys(payload, ("text", "regex", "scope"), "text_present")
    needle = payload.get("text")
    if not isinstance(needle, str) or not needle.strip():
        raise PredicateError(
            REASONS_INVALID_PREDICATE, "text_present.text must be a non-empty string",
            key="text_present",
        )
    needle = needle.strip()
    regex = payload.get("regex", False)
    if not isinstance(regex, bool):
        raise PredicateError(
            REASONS_INVALID_PREDICATE, "text_present.regex must be a boolean",
            key="text_present",
        )
    scope = payload.get("scope", "visible")
    if scope is None:
        scope = "visible"
    if not isinstance(scope, str) or scope.strip().lower() not in TEXT_SCOPES:
        raise PredicateError(
            REASONS_INVALID_PREDICATE,
            "text_present.scope must be one of: " + ", ".join(TEXT_SCOPES),
            key="text_present",
        )
    if regex:
        if len(needle) > MAX_REGEX_CHARS:
            raise PredicateError(
                REASONS_INVALID_PREDICATE,
                f"text_present regex pattern exceeds {MAX_REGEX_CHARS} characters",
                key="text_present",
            )
        try:
            re.compile(needle)
        except re.error as exc:
            raise PredicateError(
                REASONS_INVALID_PREDICATE,
                f"text_present regex does not compile: {exc}",
                key="text_present",
            ) from None
    return {"text": needle, "regex": regex, "scope": scope.strip().lower()}


def _normalize_element_enabled(value: Any, *, require_ref: bool = True) -> dict[str, Any]:
    """Normalize ``element_enabled`` into ``{ref?, selector?, expect}``.

    ``{"ref": "e4@1"}`` is the documented shape; a selector object (role/name)
    is accepted too so a predicate never needs a fragile ref.  ``expect``
    defaults to ``True`` (wait until enabled).
    """
    if isinstance(value, str):
        payload: Mapping[str, Any] = {"ref": value}
    elif _is_mapping(value):
        payload = value
    else:
        raise PredicateError(
            REASONS_INVALID_PREDICATE,
            "element_enabled must be {ref, expect} or a selector object",
            key="element_enabled",
        )
    selector_allowed = SELECTOR_KEYS | {"expect"}
    _unknown_keys(payload, selector_allowed, "element_enabled")
    expect = payload.get("expect", True)
    if not isinstance(expect, bool):
        raise PredicateError(
            REASONS_INVALID_PREDICATE, "element_enabled.expect must be a boolean",
            key="element_enabled",
        )
    selector_payload = {k: v for k, v in payload.items() if str(k) != "expect"}
    if not selector_payload:
        raise PredicateError(
            REASONS_INVALID_PREDICATE,
            "element_enabled needs a ref or a selector (role/name)",
            key="element_enabled",
        )
    selector = _normalize_selector(selector_payload, "element_enabled")
    if require_ref and "ref" in selector and len(selector) > 1:
        # A ref plus extra fields is fine; keep both (ref is authoritative).
        pass
    out: dict[str, Any] = {"expect": expect}
    out.update(selector)
    return out


def _normalize_glob_atom(value: Any, key: str) -> str:
    if not isinstance(value, str) or not value.strip():
        raise PredicateError(
            REASONS_INVALID_PREDICATE, f"{key} must be a non-empty glob string", key=key
        )
    pattern = value.strip()
    if len(pattern) > MAX_GLOB_CHARS:
        raise PredicateError(
            REASONS_INVALID_PREDICATE, f"{key} exceeds {MAX_GLOB_CHARS} characters", key=key
        )
    return pattern


def normalize_predicate(
    predicate: Any, domain: str = "browser", *, depth: int = 0
) -> dict[str, Any]:
    """Validate + canonicalize *predicate* for *domain* (``browser``/``desktop``).

    Returns a canonical dict with exactly one key.  Raises
    :class:`PredicateError` with the offending key named.  Both predicate
    shapes are accepted:

    ``{"text_present": {"text": "Done"}}``  (structured)
    ``{"text_present": "Done"}``           (permissive, macros fallback shape)
    """
    where = str(domain or "browser").strip().lower()
    if where not in ("browser", "desktop"):
        raise PredicateError(
            REASONS_INVALID_PREDICATE, "domain must be 'browser' or 'desktop'", key="predicate"
        )
    if not _is_mapping(predicate):
        raise PredicateError(
            REASONS_INVALID_PREDICATE,
            "predicate must be an object with exactly one predicate key",
            key="predicate",
        )
    if not predicate:
        raise PredicateError(
            REASONS_INVALID_PREDICATE, "predicate is empty", key="predicate"
        )
    keys = [str(k) for k in predicate if not str(k).startswith("_")]
    # A bare observe-shaped snapshot (e.g. passed by a caller reusing a
    # response) must not be mistaken for a predicate.
    if not keys:
        raise PredicateError(
            REASONS_INVALID_PREDICATE, "predicate has no predicate key", key="predicate"
        )
    unknown = [k for k in keys if k not in ALL_ATOMS]
    if unknown:
        raise PredicateError(
            REASONS_INVALID_PREDICATE,
            "unknown predicate key(s): " + ", ".join(sorted(unknown)),
            key=unknown[0],
        )
    if len(keys) > 1:
        raise PredicateError(
            REASONS_INVALID_PREDICATE,
            "predicate must carry exactly one of: " + ", ".join(sorted(ALL_ATOMS)),
            key=keys[1],
        )
    key = keys[0]
    value = predicate[key]

    # Domain check happens before schema detail: a wrong-domain predicate is
    # `unsupported_predicate`, never `invalid_predicate`.
    if key == "url_matches" and "url_matches" not in (
        BROWSER_ATOMS if where == "browser" else DESKTOP_ATOMS
    ):
        raise PredicateError(
            REASON_UNSUPPORTED_PREDICATE,
            "url_matches is a browser predicate; desktop waits use window_title_matches",
            key=key,
        )
    if key == "window_title_matches" and "window_title_matches" not in (
        BROWSER_ATOMS if where == "browser" else DESKTOP_ATOMS
    ):
        raise PredicateError(
            REASON_UNSUPPORTED_PREDICATE,
            "window_title_matches is a desktop predicate; browser waits use url_matches",
            key=key,
        )

    if key == "all_of":
        if depth >= 1:
            raise PredicateError(
                REASONS_INVALID_PREDICATE,
                "all_of cannot nest: depth 1 accepts atoms only",
                key="all_of",
            )
        if not isinstance(value, Sequence) or isinstance(value, (str, bytes)):
            raise PredicateError(
                REASONS_INVALID_PREDICATE, "all_of must be a list of atoms", key="all_of"
            )
        atoms = list(value)
        if len(atoms) < ALL_OF_MIN or len(atoms) > ALL_OF_MAX:
            raise PredicateError(
                REASONS_INVALID_PREDICATE,
                f"all_of takes {ALL_OF_MIN}-{ALL_OF_MAX} atoms (got {len(atoms)})",
                key="all_of",
            )
        normalized = [normalize_predicate(atom, where, depth=depth + 1) for atom in atoms]
        return {"all_of": normalized}

    if key == "url_matches":
        return {key: _normalize_glob_atom(value, key)}
    if key == "window_title_matches":
        return {key: _normalize_glob_atom(value, key)}
    if key in ("element_present", "element_absent"):
        return {key: _normalize_selector(value, key)}
    if key == "text_present":
        return {key: _normalize_text_present(value)}
    if key == "element_enabled":
        return {key: _normalize_element_enabled(value)}
    raise PredicateError(  # pragma: no cover - ALL_ATOMS check already covers this
        REASONS_INVALID_PREDICATE, f"unsupported predicate key: {key}", key=key
    )


def predicate_keys(predicate: Any) -> list[str]:
    """Atom keys referenced by a predicate (flat list, order preserved)."""
    if not isinstance(predicate, Mapping):
        return []
    atoms = predicate.get("all_of")
    if isinstance(atoms, Sequence) and not isinstance(atoms, (str, bytes)):
        out: list[str] = []
        for atom in atoms:
            if isinstance(atom, Mapping):
                out.extend(str(k) for k in atom)
        return out
    return [str(k) for k in predicate]


# ---------------------------------------------------------------------------
# Observation helpers
# ---------------------------------------------------------------------------


def _elements_of(snapshot: Mapping[str, Any]) -> list[dict[str, Any]]:
    """Flatten the element records of any observe snapshot shape.

    Understands a browser ``observe`` result (``elements`` at top level), a
    desktop ``observe`` result (``elements``; ``windows[].elements`` for
    ``scope="desktop"``), and the tool envelope wrappers (``{"result": {...}}``
    and the MCP content-block list shape ``{"structuredContent": ...}`` is not
    needed — only the dict shapes are).
    """
    if not isinstance(snapshot, Mapping):
        return []
    candidates: list[Mapping[str, Any]] = [snapshot]
    nested = snapshot.get("result")
    if isinstance(nested, Mapping):
        candidates.append(nested)
    out: list[dict[str, Any]] = []
    for candidate in candidates:
        for key in ("elements",):
            value = candidate.get(key)
            if isinstance(value, Sequence) and not isinstance(value, (str, bytes)):
                for item in value:
                    if isinstance(item, Mapping):
                        out.append(dict(item))
        tabs = candidate.get("tabs")
        if isinstance(tabs, Sequence) and not isinstance(tabs, (str, bytes)):
            for tab in tabs:
                if isinstance(tab, Mapping):
                    elements = tab.get("elements")
                    if isinstance(elements, Sequence) and not isinstance(elements, (str, bytes)):
                        for item in elements:
                            if isinstance(item, Mapping):
                                out.append(dict(item))
        windows = candidate.get("windows")
        if isinstance(windows, Sequence) and not isinstance(windows, (str, bytes)):
            for window in windows:
                if isinstance(window, Mapping):
                    elements = window.get("elements")
                    if isinstance(elements, Sequence) and not isinstance(elements, (str, bytes)):
                        for item in elements:
                            if isinstance(item, Mapping):
                                out.append(dict(item))
        if out:
            break
    return out


def _element_enabled(element: Mapping[str, Any]) -> bool:
    """Is *element* enabled?  Desktop records carry ``enabled``; browser
    records carry ``disabled: true`` when disabled (and no ``enabled`` key)."""
    if "enabled" in element:
        return bool(element.get("enabled"))
    return not bool(element.get("disabled"))


def _match_selector(selector: Mapping[str, Any], elements: Sequence[Mapping[str, Any]]) -> list[dict[str, Any]]:
    """All element records matching *selector*.

    ``role``/``name``/``tag``/``ref``/``automation_id``/``id``/``text`` are
    compared case-insensitively after whitespace collapse (mirrors
    ``macros.match_selector`` so a recorded selector behaves identically here).
    """
    want: dict[str, str] = {}
    for key, value in selector.items():
        name = str(key)
        normalized = " ".join(str(value or "").split()).strip().lower()
        if normalized:
            want["automation_id" if name == "automationId" else name] = normalized
    hits: list[dict[str, Any]] = []
    for element in elements or ():
        if not isinstance(element, Mapping):
            continue
        ok = True
        for key, wanted in want.items():
            if key == "text":
                haystack = " ".join(
                    str(element.get(field) or "")
                    for field in ("name", "text", "value", "label")
                )
            elif key == "automation_id":
                haystack = str(
                    element.get("automation_id") or element.get("automationId") or ""
                )
            elif key == "id":
                haystack = str(element.get("id") or element.get("automation_id") or "")
            else:
                haystack = str(element.get(key) or "")
            have = " ".join(haystack.split()).strip().lower()
            if key in ("name", "role", "tag", "ref", "automation_id", "id"):
                if have != wanted:
                    ok = False
                    break
            elif wanted not in have:
                ok = False
                break
        if ok:
            hits.append(dict(element))
    return hits


def _text_blob(snapshot: Mapping[str, Any], elements: Sequence[Mapping[str, Any]], scope: str) -> str:
    """Bounded text corpus for ``text_present`` (<= 200 KB)."""
    parts: list[str] = []
    for element in elements:
        for field in ("name", "value", "text", "label"):
            value = element.get(field)
            if isinstance(value, str) and value:
                parts.append(value)
    if scope != "visible":
        # `page` scope also folds the snapshot's own text/title/url blob.
        for field in ("text", "body_text", "title", "url"):
            value = snapshot.get(field)
            if isinstance(value, str) and value:
                parts.append(value)
        nested = snapshot.get("result")
        if isinstance(nested, Mapping):
            for field in ("text", "snapshot", "title", "url"):
                value = nested.get(field)
                if isinstance(value, str) and value:
                    parts.append(value)
    blob = "\n".join(parts)
    encoded = blob.encode("utf-8", "replace")
    if len(encoded) > MAX_TEXT_SCAN_BYTES:
        blob = encoded[:MAX_TEXT_SCAN_BYTES].decode("utf-8", "replace")
    return blob


def _snapshot_url(snapshot: Mapping[str, Any]) -> str:
    for source in (snapshot, snapshot.get("result") if _is_mapping(snapshot.get("result")) else {}):
        if not _is_mapping(source):
            continue
        value = source.get("url")
        if isinstance(value, str) and value:
            return value
        tabs = source.get("tabs")
        if isinstance(tabs, Sequence) and not isinstance(tabs, (str, bytes)):
            for tab in tabs:
                if isinstance(tab, Mapping) and isinstance(tab.get("url"), str) and tab.get("url"):
                    return str(tab["url"])
    return ""


def _snapshot_title(snapshot: Mapping[str, Any]) -> str:
    """Window/page title of the snapshot (desktop: ``window.title``)."""
    if not isinstance(snapshot, Mapping):
        return ""
    sources: list[Mapping[str, Any]] = [snapshot]
    nested = snapshot.get("result")
    if isinstance(nested, Mapping):
        sources.insert(0, nested)
    for source in sources:
        for key in ("window_title", "title"):
            value = source.get(key)
            if isinstance(value, str) and value:
                return value
        window = source.get("window")
        if isinstance(window, Mapping):
            for key in ("title", "name"):
                value = window.get(key)
                if isinstance(value, str) and value:
                    return value
        windows = source.get("windows")
        if isinstance(windows, Sequence) and not isinstance(windows, (str, bytes)):
            for entry in windows:
                if isinstance(entry, Mapping) and entry.get("focused"):
                    title = entry.get("title")
                    if isinstance(title, str) and title:
                        return title
            for entry in windows:
                if isinstance(entry, Mapping) and isinstance(entry.get("title"), str) and entry.get("title"):
                    return str(entry["title"])
    return ""


def _snapshot_epoch(snapshot: Mapping[str, Any]) -> int | None:
    if not isinstance(snapshot, Mapping):
        return None
    for source in (snapshot, snapshot.get("result")):
        if not _is_mapping(source):
            continue
        value = source.get("epoch")
        if isinstance(value, bool):
            continue
        try:
            return int(value)
        except (TypeError, ValueError):
            continue
    return None


# ---------------------------------------------------------------------------
# Evaluation (public: macros.py imports this)
# ---------------------------------------------------------------------------


def _eval_atom(atom: Mapping[str, Any], snapshot: Mapping[str, Any]) -> tuple[bool, dict[str, Any]]:
    key = next(iter(atom))
    value = atom[key]
    elements = _elements_of(snapshot)
    if key == "url_matches":
        url = _snapshot_url(snapshot)
        return glob_match(str(value), url, path_mode=True), {"url": url, "pattern": value}
    if key == "window_title_matches":
        title = _snapshot_title(snapshot)
        return glob_match(str(value), title, path_mode=False), {"title": title, "pattern": value}
    if key == "element_present":
        hits = _match_selector(value, elements)
        return bool(hits), {"matches": len(hits)}
    if key == "element_absent":
        hits = _match_selector(value, elements)
        return not hits, {"matches": len(hits)}
    if key == "element_enabled":
        expect = bool(value.get("expect", True))
        # ``expect`` is not a selector field: match on the selector part only.
        selector = {k: v for k, v in value.items() if str(k) != "expect"}
        hits = _match_selector(selector, elements)
        if not hits:
            return False, {"matches": 0, "expect": expect}
        actual = [_element_enabled(hit) for hit in hits]
        matched = all(state is expect for state in actual)
        return matched, {"matches": len(hits), "enabled": actual, "expect": expect}
    if key == "text_present":
        needle = str(value.get("text") or "")
        scope = str(value.get("scope") or "visible")
        blob = _text_blob(snapshot, elements, scope)
        if bool(value.get("regex")):
            try:
                matched = re.search(needle, blob, re.IGNORECASE | re.MULTILINE) is not None
            except re.error:  # pragma: no cover - validated at normalize time
                matched = False
        else:
            matched = needle.lower() in blob.lower()
        return matched, {"text": needle, "regex": bool(value.get("regex")), "scope": scope}
    return False, {"unsupported": key}


def evaluate_predicate(
    predicate: Mapping[str, Any], snapshot: Mapping[str, Any], *, domain: str | None = None
) -> dict[str, Any]:
    """Evaluate *predicate* against an observe *snapshot*.

    Public contract (``macros._evaluate_predicate`` lazy-imports this):

    ``evaluate_predicate(predicate, snapshot) -> {"matched": bool, "detail": {...}}``

    *predicate* may use either the structured shape
    (``{"text_present": {"text": "Done"}}``) or the permissive single-key
    shape (``{"text_present": "Done"}``); both normalize to the same canonical
    form here.  *snapshot* is any observe result: ``{url?, title?,
    window_title?, elements: [...]}`` (a ``{"result": {...}}`` wrapper and
    desktop ``windows[].elements`` / browser ``tabs[].elements`` are unwrapped).

    ``url_matches`` / ``window_title_matches`` are ``*``/``**`` globs (never
    regexes).  A schema problem never raises: it returns
    ``{"matched": False, "detail": {"reason": "invalid_predicate", ...}}`` so a
    caller mid-loop can report honestly.
    """
    where = domain
    if where is None:
        keys = set(predicate_keys(predicate))
        where = "desktop" if "window_title_matches" in keys else "browser"
    try:
        canonical = normalize_predicate(predicate, where)
    except PredicateError as exc:
        return {"matched": False, "detail": exc.as_dict(), "reason": exc.reason}
    if not isinstance(snapshot, Mapping):
        snapshot = {}
    if "all_of" in canonical:
        details: list[dict[str, Any]] = []
        for atom in canonical["all_of"]:
            inner = evaluate_predicate(atom, snapshot, domain=where)
            details.append(inner.get("detail") or {})
            if not inner.get("matched"):
                return {
                    "matched": False,
                    "detail": {"atom": next(iter(atom)), "atoms": details},
                }
        return {"matched": True, "detail": {"atoms": details}}
    matched, detail = _eval_atom(canonical, snapshot)
    return {"matched": bool(matched), "detail": detail}


# ---------------------------------------------------------------------------
# Ref pinning (predicate refs resolve to descriptors, never reused blindly)
# ---------------------------------------------------------------------------


def _refs_in(predicate: Mapping[str, Any]) -> list[str]:
    out: list[str] = []
    atoms = predicate.get("all_of")
    items: Sequence[Any] = atoms if isinstance(atoms, Sequence) and not isinstance(atoms, (str, bytes)) else [predicate]
    for atom in items:
        if not isinstance(atom, Mapping):
            continue
        if "element_enabled" in atom:
            payload = atom.get("element_enabled")
            if isinstance(payload, Mapping) and isinstance(payload.get("ref"), str):
                out.append(str(payload["ref"]))
        for key in ("element_present", "element_absent"):
            payload = atom.get(key)
            if isinstance(payload, Mapping) and isinstance(payload.get("ref"), str):
                out.append(str(payload["ref"]))
    return out


def _pin_refs(
    predicate: Mapping[str, Any], snapshot: Mapping[str, Any]
) -> tuple[dict[str, dict[str, Any]], list[str]]:
    """Resolve every ref in *predicate* to a descriptor.

    Returns ``(descriptors, missing)`` — a ref's element record from the entry
    snapshot becomes ``{role, name, rect, epoch, ref}`` and is used for every
    later poll, so a ref is never reused against a changed element list.
    """
    elements = _elements_of(snapshot)
    epoch = _snapshot_epoch(snapshot)
    descriptors: dict[str, dict[str, Any]] = {}
    missing: list[str] = []
    for ref in _refs_in(predicate):
        for element in elements:
            if str(element.get("ref")) == ref:
                descriptors[ref] = {
                    "role": str(element.get("role") or ""),
                    "name": str(element.get("name") or ""),
                    "rect": list(element.get("rect") or []),
                    "epoch": epoch,
                    "ref": ref,
                }
                break
        else:
            missing.append(ref)
    return descriptors, missing


def _substitute_descriptors(predicate: Mapping[str, Any], descriptors: Mapping[str, Mapping[str, Any]]) -> dict[str, Any]:
    """Rewrite a canonical predicate so pinned refs match by descriptor.

    The ref is replaced by its stable descriptor (``role``/``name``) so a
    changed ref for the same element still matches, while a *different*
    element can never satisfy the original ref.
    """
    if "all_of" in predicate:
        return {
            "all_of": [_substitute_descriptors(atom, descriptors) for atom in predicate["all_of"]]
        }
    key = next(iter(predicate))
    value = predicate[key]
    if key in ("element_enabled", "element_present", "element_absent") and isinstance(value, Mapping):
        ref = value.get("ref")
        descriptor = descriptors.get(str(ref)) if ref is not None else None
        if descriptor:
            rebuilt = {k: v for k, v in value.items() if k != "ref"}
            if descriptor.get("role") and "role" not in rebuilt:
                rebuilt["role"] = descriptor["role"]
            if descriptor.get("name") and "name" not in rebuilt:
                rebuilt["name"] = descriptor["name"]
            return {key: rebuilt}
    return {key: value}


def _ref_for_descriptor(descriptor: Mapping[str, Any], snapshot: Mapping[str, Any]) -> str | None:
    """Fresh ref of the element matching a pinned descriptor, if visible."""
    selector = {k: descriptor[k] for k in ("role", "name") if descriptor.get(k)}
    if not selector:
        return None
    hits = _match_selector(selector, _elements_of(snapshot))
    for hit in hits:
        ref = hit.get("ref")
        if ref:
            return str(ref)
    return None


# ---------------------------------------------------------------------------
# Poll loop (daemon-side; never one long observe call)
# ---------------------------------------------------------------------------


def _clamp_timeout(timeout_ms: Any) -> tuple[int, bool]:
    if isinstance(timeout_ms, bool):
        raise PolicyError("invalid_argument", "timeout_ms must be an integer")
    try:
        value = int(timeout_ms)
    except (TypeError, ValueError):
        raise PolicyError("invalid_argument", "timeout_ms must be an integer") from None
    if value < MIN_TIMEOUT_MS:
        raise PolicyError(
            "invalid_argument", f"timeout_ms must be >= {MIN_TIMEOUT_MS}"
        )
    if value > MAX_TIMEOUT_MS:
        return MAX_TIMEOUT_MS, True
    return value, False


def _clamp_poll(poll_ms: Any) -> int:
    if isinstance(poll_ms, bool):
        raise PolicyError("invalid_argument", "poll_ms must be an integer")
    try:
        value = int(poll_ms)
    except (TypeError, ValueError):
        raise PolicyError("invalid_argument", "poll_ms must be an integer") from None
    if value < 1:
        raise PolicyError("invalid_argument", "poll_ms must be positive")
    return max(MIN_POLL_MS, min(value, MAX_POLL_MS))


def poll_wait_state(
    predicate: Mapping[str, Any],
    observe: Callable[..., Mapping[str, Any]],
    *,
    domain: str,
    timeout_ms: int = DEFAULT_TIMEOUT_MS,
    poll_ms: int = DEFAULT_POLL_MS,
    sleep: Callable[[float], None] | None = None,
    clock: Callable[[], float] | None = None,
) -> dict[str, Any]:
    """Run the daemon-side poll loop and build the wait envelope.

    *observe* is called once per poll with ``wait_ms`` (for the loop's own
    change-detection) and returns an observe snapshot.  Each observe call's
    own bridge budget is the caller's concern; this function guarantees the
    loop itself never asks for more than ``min(3000, remaining)`` ms of wait
    and stops as soon as the timeout budget is spent.
    """
    sleeper = sleep or time.sleep
    now = clock or time.monotonic
    start = now()
    deadline = start + timeout_ms / 1000.0
    polls = 0
    entry_polls: list[dict[str, Any]] = []
    last_snapshot: dict[str, Any] = {}
    epoch: int | None = None
    observed: dict[str, Any] = {}
    matched_at: str | None = None
    ref_refreshed = False
    ref_new: str | None = None
    descriptors: dict[str, dict[str, Any]] = {}
    canonical = predicate  # already canonical, or rewritten below
    effective = predicate

    while True:
        remaining_ms = int(max(0, (deadline - now()) * 1000))
        # Per-iteration observe wait: at most 3000 ms and never more than the
        # remaining wait budget.
        budget_ms = max(0, min(MAX_OBSERVE_BUDGET_MS, remaining_ms))
        snapshot = observe(wait_ms=budget_ms) or {}
        if not isinstance(snapshot, Mapping):
            snapshot = {}
        polls += 1
        last_snapshot = dict(snapshot)
        current_epoch = _snapshot_epoch(snapshot)
        if current_epoch is not None:
            epoch = current_epoch
        if polls == 1:
            descriptors, missing = _pin_refs(canonical, snapshot)
            if missing:
                return {
                    "ok": False,
                    "matched": False,
                    "already": False,
                    "elapsed_ms": _elapsed(now, start),
                    "polls": polls,
                    "matched_at": None,
                    "observed": _observed_block(snapshot),
                    "ref_refreshed": False,
                    "ref_new": None,
                    "epoch": epoch,
                    "clamped": False,
                    "reason": REASON_STALE_REF,
                    "error": {
                        "code": REASON_STALE_REF,
                        "message": f"ref(s) {', '.join(missing)} are not in the observation",
                    },
                    "hint": "call browser_observe/desktop_observe and retry with a fresh ref",
                }
            effective = _substitute_descriptors(canonical, descriptors)
        if descriptors and not ref_refreshed:
            # Ref churn: a pinned descriptor now resolves to a different ref.
            # Checked *before* evaluating so a wait that matches on the very
            # poll the refs moved still reports ref_refreshed/ref_new.
            for ref, descriptor in descriptors.items():
                fresh = _ref_for_descriptor(descriptor, snapshot)
                if fresh and fresh != ref:
                    ref_refreshed = True
                    ref_new = fresh
                    break
        result = evaluate_predicate(effective, snapshot, domain=domain)
        observed = _observed_block(snapshot)
        if result.get("matched"):
            matched_at = "poll_0" if polls == 1 else "poll_n"
            elapsed = _elapsed(now, start)
            payload: dict[str, Any] = {
                "ok": True,
                "matched": True,
                "already": polls == 1,
                "elapsed_ms": elapsed,
                "polls": polls,
                "matched_at": matched_at,
                "observed": observed,
                "ref_refreshed": ref_refreshed,
                "ref_new": ref_new,
                "epoch": epoch,
                "clamped": False,
            }
            if entry_polls:
                payload["entry_polls"] = entry_polls
            return payload
        remaining_ms = int(max(0, (deadline - now()) * 1000))
        if remaining_ms <= 0:
            payload = {
                "ok": True,
                "matched": False,
                "already": False,
                "elapsed_ms": _elapsed(now, start),
                "polls": polls,
                "matched_at": None,
                "observed": observed,
                "ref_refreshed": ref_refreshed,
                "ref_new": ref_new,
                "epoch": epoch,
                "clamped": False,
                "reason": REASON_WAIT_TIMEOUT,
            }
            if entry_polls:
                payload["entry_polls"] = entry_polls
            return payload
        sleeper(min(poll_ms, remaining_ms) / 1000.0)


def _elapsed(now: Callable[[], float], start: float) -> int:
    return int(round(max(0.0, now() - start) * 1000))


def _observed_block(snapshot: Mapping[str, Any]) -> dict[str, Any]:
    """Small, model-safe summary of the last observation."""
    elements = _elements_of(snapshot)
    block: dict[str, Any] = {
        "element_count": len(elements),
        "url": _snapshot_url(snapshot) or None,
        "title": _snapshot_title(snapshot) or None,
    }
    epoch = _snapshot_epoch(snapshot)
    if epoch is not None:
        block["epoch"] = epoch
    return block


# ---------------------------------------------------------------------------
# Tool entry points
# ---------------------------------------------------------------------------


def _observe_browser(
    config: PolicyConfig,
    *,
    tab_id: int | None,
    wait_ms: int,
    scope: str = "tab",
) -> dict[str, Any]:
    """One poll of the browser observe path (same wire method as
    ``browser_observe``, read-only, with a bounded ``wait_ms``)."""
    from . import browser as _browser  # local import: avoid an import cycle

    budget = max(0, min(int(wait_ms), MAX_OBSERVE_BUDGET_MS))
    envelope = _browser.browser_observe(
        config,
        tab_id=tab_id,
        scope=scope,
        wait_ms=budget,
        refresh=True,
    )
    if not isinstance(envelope, Mapping):
        return {}
    if envelope.get("ok"):
        result = envelope.get("result")
        return dict(result) if isinstance(result, Mapping) else {}
    return {"_error": dict(envelope.get("error") or {}), "_ok": False}


def _observe_desktop(
    config: PolicyConfig, *, hwnd: int | None, wait_ms: int
) -> dict[str, Any]:
    """One poll of the desktop observe path (``desktop_observe``'s observer)."""
    from . import desktop_observe as _observe

    budget = max(0, min(int(wait_ms), MAX_OBSERVE_BUDGET_MS))
    try:
        observer = _observe.get_observer()
        snapshot = observer.observe(
            scope="window" if hwnd is not None else "focused",
            hwnd=hwnd,
            wait_ms=budget,
            refresh=True,
        )
    except _observe.DependencyMissing as exc:
        return {"_error": {"code": "dependency_missing", "message": str(exc)}, "_ok": False}
    except _observe.DesktopError as exc:
        detail = exc.message if not exc.hint else f"{exc.message} ({exc.hint})"
        return {"_error": {"code": exc.reason, "message": detail}, "_ok": False}
    except Exception as exc:  # pragma: no cover - defensive
        return {
            "_error": {"code": "observe_unavailable", "message": f"{type(exc).__name__}: {exc}"},
            "_ok": False,
        }
    return dict(snapshot) if isinstance(snapshot, Mapping) else {}


def _error_envelope(
    reason: str,
    message: str,
    *,
    key: str | None = None,
    domain: str,
    extra: Mapping[str, Any] | None = None,
) -> dict[str, Any]:
    payload: dict[str, Any] = {
        "ok": False,
        "matched": False,
        "already": False,
        "domain": domain,
        "reason": reason,
        "error": {"code": reason, "message": message},
        "hint": _HINTS.get(reason, "fix the predicate/arguments and retry"),
    }
    if key:
        payload["error"]["key"] = key
        payload["key"] = key
    if extra:
        payload.update(dict(extra))
    return payload


_HINTS: dict[str, str] = {
    REASONS_INVALID_PREDICATE: "the predicate object is malformed; see error.key",
    REASON_UNSUPPORTED_PREDICATE: "use a predicate the domain supports (browser: url_matches; desktop: window_title_matches)",
    REASON_STALE_REF: "call browser_observe / desktop_observe and retry with a fresh ref",
    REASON_BRIDGE_UNAVAILABLE: "start the browser extension bridge (browser_pair) and retry",
    REASON_HWND_NOT_FOUND: "call desktop_observe or win_list for a valid hwnd",
}


def _run_wait(
    *,
    domain: str,
    predicate: Any,
    observe: Callable[..., Mapping[str, Any]],
    timeout_ms: Any,
    poll_ms: Any,
    include_observe: bool,
    sleep: Callable[[float], None] | None = None,
    clock: Callable[[], float] | None = None,
) -> dict[str, Any]:
    try:
        timeout, clamped = _clamp_timeout(timeout_ms)
        poll = _clamp_poll(poll_ms)
        canonical = normalize_predicate(predicate, domain)
    except PolicyError as exc:
        return _error_envelope(exc.code, exc.message, domain=domain)
    except PredicateError as exc:
        return _error_envelope(exc.reason, exc.message, key=exc.key, domain=domain)

    def _observe_once(*, wait_ms: int) -> Mapping[str, Any]:
        envelope = observe(wait_ms=wait_ms)
        if isinstance(envelope, Mapping) and envelope.get("_ok") is False:
            error = envelope.get("_error") or {}
            raise _ObserveFailure(str(error.get("code") or "observe_unavailable"), str(error.get("message") or ""))
        return envelope

    try:
        result = poll_wait_state(
            canonical,
            _observe_once,
            domain=domain,
            timeout_ms=timeout,
            poll_ms=poll,
            sleep=sleep,
            clock=clock,
        )
    except _ObserveFailure as exc:
        reason = exc.code
        if domain == "browser":
            reason = REASON_BRIDGE_UNAVAILABLE if exc.code in (
                "browser_not_connected",
                "bridge_unavailable",
                "no_active_tab",
            ) else exc.code
        elif exc.code == "window_not_found":
            reason = REASON_HWND_NOT_FOUND
        return _error_envelope(reason, exc.message, domain=domain)

    result["domain"] = domain
    result["clamped"] = clamped
    if clamped:
        result["timeout_ms"] = timeout
    result["predicate"] = canonical
    if not include_observe:
        result.pop("observed", None)
    return result


class _ObserveFailure(Exception):
    def __init__(self, code: str, message: str) -> None:
        super().__init__(message or code)
        self.code = code
        self.message = message or code


def browser_wait_state(
    config: PolicyConfig,
    predicate: dict[str, Any],
    timeout_ms: int = DEFAULT_TIMEOUT_MS,
    poll_ms: int = DEFAULT_POLL_MS,
    include_observe: bool = False,
    tab_id: int | None = None,
) -> dict[str, Any]:
    """Wait (bounded, daemon-side poll loop) until a browser predicate holds.

    ``predicate`` is a state predicate object with exactly one key:
    ``url_matches`` (``*`` within a segment, ``**`` across segments),
    ``element_present``, ``element_absent``, ``text_present``
    (``{text, regex:false, scope:"visible"}``), ``element_enabled``
    (``{ref, expect:true}``) or ``all_of`` (2-4 atoms, depth 1).

    Each poll asks the same observe path ``browser_observe`` uses (per-call
    bridge budget ``min(3000, remaining)``) — never one long bridge call.
    ``timeout_ms`` is 100-18000 (above the cap it is clamped and ``clamped``
    is set); ``poll_ms`` is 100-2000.  Predicate refs are pinned to
    descriptors at entry: a vanished ref answers ``ok:false``
    ``reason:"stale_ref"``, and a ref that resolves to a new element ref
    reports ``ref_refreshed:true, ref_new:"..."``.

    ``ok:true, matched:false, reason:"wait_timeout"`` is a normal answer, not
    an error — the state simply did not hold in time.  The only other
    non-ok reasons are ``invalid_predicate``, ``unsupported_predicate``,
    ``stale_ref``, ``bridge_unavailable``.
    """
    if tab_id is not None:
        try:
            tab_id = int(tab_id)
        except (TypeError, ValueError):
            return _error_envelope(
                "invalid_predicate", "tab_id must be an integer", key="tab_id", domain="browser"
            )
    return _run_wait(
        domain="browser",
        predicate=predicate,
        observe=lambda *, wait_ms: _observe_browser(
            config, tab_id=tab_id, wait_ms=wait_ms
        ),
        timeout_ms=timeout_ms,
        poll_ms=poll_ms,
        include_observe=bool(include_observe),
    )


def desktop_wait_state(
    config: PolicyConfig,
    predicate: dict[str, Any],
    timeout_ms: int = DEFAULT_TIMEOUT_MS,
    poll_ms: int = DEFAULT_POLL_MS,
    include_observe: bool = False,
    hwnd: int | None = None,
) -> dict[str, Any]:
    """Wait (bounded, daemon-side poll loop) until a desktop predicate holds.

    Same envelope and poll loop as :func:`browser_wait_state`, on the
    ``desktop_observe`` observer.  ``window_title_matches`` replaces
    ``url_matches`` (same ``*``/``**`` glob rules); ``hwnd`` pins the wait to
    one window (default: the foreground window).  Desktop element records
    carry a real ``enabled`` flag, so ``element_enabled`` reads it directly.
    """
    if hwnd is not None:
        try:
            hwnd = int(hwnd)
        except (TypeError, ValueError):
            return _error_envelope(
                REASON_HWND_NOT_FOUND, "hwnd must be an integer", key="hwnd", domain="desktop"
            )
    return _run_wait(
        domain="desktop",
        predicate=predicate,
        observe=lambda *, wait_ms: _observe_desktop(config, hwnd=hwnd, wait_ms=wait_ms),
        timeout_ms=timeout_ms,
        poll_ms=poll_ms,
        include_observe=bool(include_observe),
    )


__all__ = [
    "ALL_OF_MAX",
    "ALL_OF_MIN",
    "ALL_ATOMS",
    "BROWSER_ATOMS",
    "DEFAULT_POLL_MS",
    "DEFAULT_TIMEOUT_MS",
    "DESKTOP_ATOMS",
    "MAX_OBSERVE_BUDGET_MS",
    "MAX_POLL_MS",
    "MAX_TEXT_SCAN_BYTES",
    "MAX_TIMEOUT_MS",
    "MIN_POLL_MS",
    "MIN_TIMEOUT_MS",
    "PredicateError",
    "REASON_BRIDGE_UNAVAILABLE",
    "REASON_HWND_NOT_FOUND",
    "REASON_STALE_REF",
    "REASON_UNSUPPORTED_PREDICATE",
    "REASON_WAIT_TIMEOUT",
    "REASONS_INVALID_PREDICATE",
    "TEXT_SCOPES",
    "browser_wait_state",
    "desktop_wait_state",
    "evaluate_predicate",
    "glob_match",
    "normalize_predicate",
    "poll_wait_state",
    "predicate_keys",
]
