"""Record/replay macros for Gerald (``toolforge_record`` / ``toolforge_replay``).

A macro is a *data* artifact: a JSON list of tool steps recorded from real
calls, with refs rewritten to symbolic selectors and secret-looking arguments
replaced by ``{{var:<i>.<arg>}}`` placeholders.  Replay is a trusted executor
that walks the JSON and dispatches through a single injected ``execute``
callable; no Python is generated or compiled from recorded content.

Shape of ``tools/gerald_tools/dynamic/macros/<name>.macro.json``::

    {
      "version": 1,
      "name": "login_and_open_report",
      "created_at": "2026-01-01T00:00:00Z",
      "requires_approval": true,
      "fragile_steps": [2],
      "preconditions": [{"predicate": {...}}],
      "checkpoints": [{"after_step": 1, "predicate": {...}}],
      "steps": [
        {"i": 0, "tool": "browser_navigate", "args": {"url": "https://x"},
         "selector": null, "verify": {"kind": "ok"}, "fragile": false,
         "observe_generation": 4, "duration_ms": 12.5}
      ]
    }

Fail-closed rules:

* Replay never reuses a recorded ref: a step that had a ref carries a
  symbolic ``selector`` and is resolved to a **fresh** ref at replay time
  (0 matches -> ``selector_not_found``, >1 -> ``selector_ambiguous``).
* Every step must carry ``verify`` (from the recorded ``post_check`` or the
  recorded ``ok``); a macro without it is rejected as ``macro_invalid``.
* Preconditions and ``vars`` are validated **before** any step runs, so
  ``precondition_failed`` / ``missing_redacted_arg`` have zero side effects.

Two index spaces, both documented so they cannot be confused:

* ``step["i"]`` is the **execution position** in the compiled artifact (the
  observe calls are dropped, so the artifact is compact).  Replay halts
  (``step_index``), ``checkpoints.after_step`` and ``fragile_steps`` all speak
  this space.
* A ``{{var:<n>.<arg>}}`` placeholder prefix ``n`` is the **recorded call
  sequence number** (plan §5.3), which also counts the observe calls compile
  drops, so the key a caller passes in ``vars`` is the same number the model
  saw while recording.  ``step["redacted_args"]`` (e.g. ``["1.text"]``) names
  the keys a step needs.
"""

from __future__ import annotations

import contextvars
import datetime as _dt
import fnmatch
import json
import os
import re
import time
from typing import Any, Callable, Iterable, Mapping, Sequence

# ---------------------------------------------------------------------------
# Constants
# ---------------------------------------------------------------------------

ENV_MACRO_DIR = "GERALD_MACRO_DIR"
MACRO_SUFFIX = ".macro.json"
MACRO_VERSION = 1
#: Where compiled macros live (override: env var above).
MACRO_DIR = os.path.join(
    os.path.dirname(os.path.abspath(__file__)), "dynamic", "macros"
)

NAME_RE = re.compile(r"^[a-z0-9_]{3,40}$")
MAX_STEPS_DEFAULT = 50
MAX_STEPS_HARD = 200
VAR_PLACEHOLDER_RE = re.compile(r"^\{\{var:(\d+)\.([A-Za-z0-9_]+)\}\}$")
#: Argument keys that never reach the artifact.
SENSITIVE_KEY_RE = re.compile(
    r"(?i)^(pass|passwd|password|secret|token|apikey|api_key|otp|pin|code|cvv)$"
)
#: Element roles that mean "a password field" (its text is redacted).
PASSWORD_ROLES = frozenset({"password", "passwd", "input_password"})

#: Tools that require explicit user approval.  ``toolforge_record`` and
#: ``toolforge_create`` share this ONE group constant: a macro inherits
#: ``requires_approval`` when any of its recorded tools is a member.
APPROVAL_GATED_TOOLS: frozenset[str] = frozenset(
    {
        "browser_click",
        "browser_type_text",
        "browser_press_key",
        "browser_close_tab",
        "browser_evaluate_script",
        "browser_window_close",
        "browser_workspace_arrange",
        "input_mouse_move",
        "input_mouse_click",
        "input_mouse_scroll",
        "input_type_text",
        "input_press_key",
        "input_hotkey",
        "win_focus",
        "win_close",
        "win_move_resize",
        "win_show_state",
        "win_snap",
        "win_move_to_monitor",
        "desktop_arrange",
        "fs_delete_path",
        "shell_run_command",
        "proc_kill",
        "devin_send_message",
        "toolforge_create",
        "toolforge_remove",
        "toolforge_record",
    }
)

#: Tools whose recorded refs are OCR/mark derived and therefore fragile.
OCR_REF_PREFIX = "o"
MARK_TOOLS = frozenset({"browser_click", "desktop_click"})


def _utc_now_iso() -> str:
    return _dt.datetime.now(_dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def macro_dir() -> str:
    override = (os.environ.get(ENV_MACRO_DIR) or "").strip().strip('"')
    return os.path.abspath(override) if override else MACRO_DIR


def macro_path(name: str) -> str:
    return os.path.join(macro_dir(), f"{name}{MACRO_SUFFIX}")


def _error_envelope(reason: str, message: str, **extra: Any) -> dict[str, Any]:
    payload: dict[str, Any] = {
        "ok": False,
        "reason": reason,
        "error": {"code": reason, "message": message},
    }
    payload.update(extra)
    return payload


# ---------------------------------------------------------------------------
# Redaction
# ---------------------------------------------------------------------------


def _tool_sensitive_arguments() -> Mapping[str, frozenset[str]]:
    """``_TOOL_SENSITIVE_ARGUMENTS`` from the package, or an empty mapping."""
    try:
        from . import _TOOL_SENSITIVE_ARGUMENTS  # type: ignore[attr-defined]

        return _TOOL_SENSITIVE_ARGUMENTS
    except Exception:  # pragma: no cover - defensive
        return {}


def _is_sensitive_key(key: str) -> bool:
    return bool(SENSITIVE_KEY_RE.match(str(key).strip()))


def _element_is_password(element: Mapping[str, Any]) -> bool:
    role = str(element.get("role") or "").strip().lower()
    if role in PASSWORD_ROLES:
        return True
    if element.get("is_password") is True:
        return True
    html_type = element.get("htmlType") or element.get("html_type") or element.get("type")
    if isinstance(html_type, str) and html_type.strip().lower() == "password":
        return True
    return element.get("sensitive") is True


def _redact_value(value: Any) -> Any:
    if isinstance(value, Mapping):
        out: dict[str, Any] = {}
        for key, item in value.items():
            if _is_sensitive_key(str(key)):
                out[str(key)] = "***"
            else:
                out[str(key)] = _redact_value(item)
        return out
    if isinstance(value, (list, tuple)):
        return [_redact_value(item) for item in value]
    return value


def redact_args(
    tool: str,
    args: Mapping[str, Any],
    *,
    step_index: int = 0,
    password_target: bool = False,
) -> tuple[dict[str, Any], list[str]]:
    """Redact *args*; returns ``(args, var_keys)``.

    Sensitive values are replaced by ``{{var:<i>.<key>}}`` placeholders that
    ``toolforge_replay(vars=...)`` fills in; the plaintext never reaches the
    artifact.
    """
    sensitive_tool_args = _tool_sensitive_arguments().get(tool, frozenset())
    redacted: dict[str, Any] = {}
    var_keys: list[str] = []
    for key, value in args.items():
        name = str(key)
        var_key = f"{step_index}.{name}"
        if (
            _is_sensitive_key(name)
            or name in sensitive_tool_args
            or (password_target and name == "text")
        ):
            redacted[name] = "{{var:%s}}" % var_key
            var_keys.append(var_key)
            continue
        redacted[name] = _redact_value(value)
    return redacted, var_keys


# ---------------------------------------------------------------------------
# Selector capture
# ---------------------------------------------------------------------------


def selector_from_element(element: Mapping[str, Any]) -> dict[str, Any] | None:
    """Build a symbolic selector from one observed element record."""
    if not isinstance(element, Mapping):
        return None
    selector: dict[str, Any] = {}
    for key in ("role", "name", "tag", "automation_id", "automationId", "id", "html"):
        value = element.get(key)
        if isinstance(value, str) and value.strip():
            selector["automation_id" if key == "automationId" else key] = value.strip()
    if element.get("is_password") is True:
        selector["is_password"] = True
    if element.get("source") == "ocr" or str(element.get("ref") or "").startswith(OCR_REF_PREFIX):
        selector["source"] = "ocr"
    return selector or None


def match_selector(selector: Mapping[str, Any], elements: Sequence[Mapping[str, Any]]) -> list[dict[str, Any]]:
    """All elements matching *selector* (callers fail closed on 0 or >1)."""
    want_role = str(selector.get("role") or "").strip().lower()
    want_name = " ".join(str(selector.get("name") or "").split()).lower()
    want_auto = str(
        selector.get("automation_id") or selector.get("automationId") or ""
    ).strip()
    want_tag = str(selector.get("tag") or "").strip().lower()
    hits: list[dict[str, Any]] = []
    for element in elements or ():
        if not isinstance(element, Mapping):
            continue
        if want_role and str(element.get("role") or "").strip().lower() != want_role:
            continue
        if want_name:
            have = " ".join(str(element.get("name") or "").split()).lower()
            if have != want_name:
                continue
        if want_auto:
            have_auto = str(
                element.get("automation_id") or element.get("automationId") or ""
            ).strip()
            if have_auto != want_auto:
                continue
        if want_tag and str(element.get("tag") or "").strip().lower() != want_tag:
            continue
        hits.append(dict(element))
    return hits


# ---------------------------------------------------------------------------
# Recorder (ContextVar-scoped, zero overhead when inactive)
# ---------------------------------------------------------------------------

_RECORDER: contextvars.ContextVar["Recorder | None"] = contextvars.ContextVar(
    "gerald_macro_recorder", default=None
)

#: Latest observe table, so a recorded ref can be resolved to a selector.
_OBSERVED_ELEMENTS: dict[str, dict[str, Any]] = {}
_OBSERVE_GENERATION: int | None = None
_LOCK_LAST: dict[str, Any] = {}


class Recorder:
    """Collects tool calls while a recording session is armed."""

    def __init__(self, name: str | None = None, max_steps: int = MAX_STEPS_DEFAULT) -> None:
        self.name = name
        self.max_steps = max(1, min(int(max_steps), MAX_STEPS_HARD))
        self.steps: list[dict[str, Any]] = []
        self.elements: dict[str, dict[str, Any]] = dict(_OBSERVED_ELEMENTS)
        self.observe_generation: int | None = _OBSERVE_GENERATION
        self.started_at = _utc_now_iso()
        self.limit_hit = False
        #: Recorded-call sequence number for ``vars`` keys.  Counts **every**
        #: recorded call, including the observe steps that compile drops
        #: (``skip_on_replay``), so a minted ``{{var:<k>.<arg>}}`` key never
        #: shifts when the artifact is rebuilt.
        self._seq = 0

    # -- observation table ------------------------------------------------
    def note_observe(self, elements: Iterable[Mapping[str, Any]], generation: int | None = None) -> None:
        for element in elements or ():
            if isinstance(element, Mapping) and element.get("ref"):
                record = dict(element)
                self.elements[str(record["ref"])] = record
        if generation is not None:
            self.observe_generation = generation
            global _OBSERVE_GENERATION
            _OBSERVE_GENERATION = generation

    def remaining(self) -> int:
        return self.max_steps - len(self.steps)

    def _next_seq(self) -> int:
        """Consume one recorded-call sequence number (``vars`` key prefix).

        The sequence counts **every** recorded call, including the observe
        steps compile drops, so ``{{var:<seq>.<arg>}}`` placeholders and the
        ``vars`` keys a caller passes are minted from one stable numbering:
        the plan's recorded step indices (§5.3).  The artifact's ``i`` field
        stays the *execution* position so replay halts and
        ``checkpoints.after_step`` line up with what actually ran.
        """
        value = self._seq
        self._seq += 1
        return value

    # -- recording --------------------------------------------------------
    def record(
        self,
        tool: str,
        args: Mapping[str, Any],
        result_meta: Mapping[str, Any] | None = None,
    ) -> dict[str, Any] | None:
        meta = dict(result_meta or {})
        elements = meta.get("elements")
        if isinstance(elements, list):
            self.note_observe(elements, meta.get("observe_generation"))
        if len(self.steps) >= self.max_steps:
            self.limit_hit = True
            return None
        # ``i`` is the execution position in the compiled artifact; ``seq`` is
        # the recorded-call number that mints ``{{var:<seq>.<arg>}}`` keys and
        # counts the observe steps compile drops.
        index = len(self.steps)
        seq = self._next_seq()
        raw_args = dict(args or {})
        ref = raw_args.get("ref")
        mark = raw_args.get("mark")
        element = self.elements.get(str(ref)) if ref is not None else None
        selector = selector_from_element(element) if element else None
        fragile = bool(
            mark is not None
            or (selector or {}).get("source") == "ocr"
            or (isinstance(ref, str) and ref.startswith(OCR_REF_PREFIX))
        )
        if mark is not None and selector is None:
            selector = {"mark": mark}
        password_target = bool(element and _element_is_password(element))
        clean_args = {k: v for k, v in raw_args.items() if k not in {"ref", "mark"}} if selector else raw_args
        redacted, var_keys = redact_args(
            tool, clean_args, step_index=seq, password_target=password_target
        )
        ok = bool(meta.get("ok", True))
        post_check = meta.get("post_check")
        verify: dict[str, Any] = {"kind": "ok"}
        if isinstance(post_check, Mapping) and post_check:
            verify = {"kind": "post_check", "post_check": dict(post_check)}
        elif post_check is not None and post_check != {}:
            verify = {"kind": "post_check", "post_check": post_check}
        elif not ok:
            verify = {"kind": "ok"}
        step: dict[str, Any] = {
            "i": index,
            "seq": seq,
            "tool": str(tool),
            "args": redacted,
            "ok": ok,
            "verify": verify,
            "fragile": fragile,
            "duration_ms": round(float(meta.get("duration_ms") or 0.0), 3),
            "observe_generation": meta.get("observe_generation", self.observe_generation),
        }
        if selector:
            step["selector"] = selector
            step["recorded_ref"] = ref if ref is not None else mark
        if var_keys:
            step["redacted_args"] = var_keys
        if meta.get("possibly_ignored"):
            step["possibly_ignored"] = True
        if not ok:
            step["error"] = str(meta.get("error") or meta.get("reason") or "error")
        if isinstance(meta.get("checkpoint"), Mapping):
            step["checkpoint"] = dict(meta["checkpoint"])
        self.steps.append(step)
        return step


def current_recorder() -> Recorder | None:
    return _RECORDER.get()


def start_recording(name: str | None = None, max_steps: int = MAX_STEPS_DEFAULT) -> Recorder:
    recorder = Recorder(name=name, max_steps=max_steps)
    _RECORDER.set(recorder)
    return recorder


def stop_recording() -> Recorder | None:
    recorder = _RECORDER.get()
    _RECORDER.set(None)
    return recorder


def record_step(tool: str, args: Mapping[str, Any], result_meta: Mapping[str, Any] | None = None) -> None:
    """Dispatch-chokepoint hook: one call records the step, zero cost when idle."""
    recorder = _RECORDER.get()
    if recorder is None:
        return
    if tool in {"toolforge_record", "toolforge_replay", "browser_observe", "desktop_observe"}:
        if tool.endswith("_observe"):
            elements = (result_meta or {}).get("elements")
            if isinstance(elements, list):
                recorder.note_observe(elements, (result_meta or {}).get("observe_generation"))
            # An observe is a recorded step in the plan's numbering (§5.3:
            # ``{"i":0,"tool":"browser_observe","skip_on_replay":true}``).  It
            # is dropped from the compiled artifact, but it still consumes a
            # sequence number so ``{{var:<n>.<arg>}}`` keys keep the recorded
            # indices a caller sees.
            recorder._next_seq()
        return
    recorder.record(tool, args, result_meta)


def install_recorder_hook(target: Any | None = None) -> Callable[..., None]:
    """Wire :func:`record_step` into the dispatch chokepoint.

    The registration lane calls this once (or stores the returned callable as
    the chokepoint's recorder hook).  It never raises.
    """
    if target is not None:
        setter = getattr(target, "set_recorder_hook", None)
        if callable(setter):
            setter(record_step)
            return record_step
        try:
            setattr(target, "_RECORDER_HOOK", record_step)
        except Exception:  # pragma: no cover - defensive
            pass
        return record_step
    try:
        from . import dispatch as _dispatch  # type: ignore[attr-defined]

        setter = getattr(_dispatch, "set_recorder_hook", None)
        if callable(setter):
            setter(record_step)
            return record_step
    except Exception:
        pass
    try:
        import gerald_tools  # type: ignore

        setattr(gerald_tools, "RECORDER_HOOK", record_step)
    except Exception:  # pragma: no cover - defensive
        pass
    return record_step


# ---------------------------------------------------------------------------
# Compile / save / load
# ---------------------------------------------------------------------------


class MacroError(Exception):
    def __init__(self, code: str, message: str) -> None:
        super().__init__(message)
        self.code = code
        self.message = message


def validate_name(name: Any) -> str:
    candidate = name.strip() if isinstance(name, str) else ""
    if not NAME_RE.match(candidate):
        raise MacroError("invalid_name", "macro name must match ^[a-z0-9_]{3,40}$")
    return candidate


VAR_KEY_RE = re.compile(r"^(\d+)\.([A-Za-z0-9_]+)$")
MAX_TRIGGERS = 8
MAX_TRIGGER_CHARS = 200
MAX_VAR_NAME_CHARS = 40
MAX_VAR_DESC_CHARS = 200


def _validate_triggers(triggers: Sequence[str] | None) -> list[str]:
    """Bounded, deduped trigger templates; anything malformed is MacroError."""
    out: list[str] = []
    for raw in (triggers or []):
        if not isinstance(raw, str):
            raise MacroError("macro_invalid", "triggers must be strings")
        cleaned = " ".join(raw.split())
        if not cleaned:
            continue
        if len(cleaned) > MAX_TRIGGER_CHARS:
            raise MacroError("macro_invalid", f"trigger too long: {cleaned[:40]}")
        if cleaned not in out:
            out.append(cleaned)
        if len(out) > MAX_TRIGGERS:
            raise MacroError("macro_invalid", f"at most {MAX_TRIGGERS} triggers")
    return out


def _apply_declared_variables(
    steps: list[dict[str, Any]],
    variables: Mapping[str, Mapping[str, Any]] | None,
) -> dict[str, dict[str, str]]:
    """Rewrite caller-declared ``<seq>.<arg>`` literals into ``{{var:...}}``
    placeholders, reusing the secret-redaction contract so replay fails closed
    (``missing_redacted_arg``) when a variable is not supplied.  Returns the
    validated variable metadata keyed by the same ``<seq>.<arg>`` key."""
    validated: dict[str, dict[str, str]] = {}
    for key, meta in (variables or {}).items():
        match = VAR_KEY_RE.match(str(key).strip())
        if not match:
            raise MacroError(
                "macro_invalid", f"variable key must look like '<seq>.<arg>': {key!r}"
            )
        if not isinstance(meta, Mapping):
            raise MacroError("macro_invalid", f"variable {key} metadata must be a mapping")
        var_name = str(meta.get("name") or "").strip()
        var_desc = str(meta.get("description") or "").strip()
        if not var_name or len(var_name) > MAX_VAR_NAME_CHARS:
            raise MacroError("macro_invalid", f"variable {key} needs a bounded name")
        if len(var_desc) > MAX_VAR_DESC_CHARS:
            raise MacroError("macro_invalid", f"variable {key} description too long")
        seq, arg = int(match.group(1)), match.group(2)
        target = None
        for step in steps:
            if int(step.get("seq", -1)) == seq:
                target = step
                break
        if target is None:
            raise MacroError(
                "macro_invalid", f"variable {key} references a step that was not recorded"
            )
        step_args = target.get("args")
        if not isinstance(step_args, dict) or arg not in step_args:
            raise MacroError(
                "macro_invalid", f"variable {key} references an argument the step never had"
            )
        existing = step_args[arg]
        if isinstance(existing, str) and VAR_PLACEHOLDER_RE.match(existing):
            raise MacroError(
                "macro_invalid", f"variable {key} is already redacted as a secret"
            )
        step_args[arg] = "{{var:%d.%s}}" % (seq, arg)
        redacted = target.setdefault("redacted_args", [])
        if key not in redacted:
            redacted.append(key)
        validated[key] = {"name": var_name, "description": var_desc}
    return validated


def compile_macro(
    recorder: Recorder,
    name: str,
    *,
    approval_tools: Iterable[str] | None = None,
    available_tools: Iterable[str] | None = None,
    preconditions: Sequence[Mapping[str, Any]] | None = None,
    checkpoints: Sequence[Mapping[str, Any]] | None = None,
    triggers: Sequence[str] | None = None,
    variables: Mapping[str, Mapping[str, Any]] | None = None,
) -> dict[str, Any]:
    """Turn a finished recording into a validated macro document."""
    macro_name = validate_name(name)
    approved = set(APPROVAL_GATED_TOOLS if approval_tools is None else approval_tools)
    known = None if available_tools is None else set(available_tools)
    if not recorder.steps:
        raise MacroError("macro_empty", "no steps were recorded")
    steps: list[dict[str, Any]] = []
    fragile_steps: list[int] = []
    requires_approval = False
    for step in recorder.steps:
        if known is not None and step["tool"] not in known:
            raise MacroError("macro_stale", f"unknown tool in recording: {step['tool']}")
        if not step.get("verify"):
            raise MacroError(
                "macro_invalid",
                f"step {step['i']} ({step['tool']}) has no verify/post_check",
            )
        if step["tool"] in approved:
            requires_approval = True
        if step.get("fragile"):
            fragile_steps.append(int(step["i"]))
        clean = dict(step)
        clean.pop("ok", None)
        clean.pop("error", None)
        steps.append(clean)
    steps.sort(key=lambda item: int(item["i"]))
    clean_steps = [dict(s) for s in steps]
    validated_vars = _apply_declared_variables(clean_steps, variables)
    macro: dict[str, Any] = {
        "version": MACRO_VERSION,
        "name": macro_name,
        "triggers": _validate_triggers(triggers),
        "variables": validated_vars,
        "created_at": _utc_now_iso(),
        "requires_approval": bool(requires_approval),
        "fragile_steps": fragile_steps,
        "preconditions": [dict(p) for p in (preconditions or [])],
        "checkpoints": [dict(c) for c in (checkpoints or [])],
        "steps": clean_steps,
        "step_count": len(clean_steps),
    }
    return macro


def save_macro(macro: Mapping[str, Any]) -> str:
    name = validate_name(macro.get("name"))
    path = macro_path(name)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = f"{path}.tmp{os.getpid()}"
    with open(tmp, "w", encoding="utf-8", newline="\n") as handle:
        json.dump(dict(macro), handle, ensure_ascii=False, indent=2, sort_keys=True)
        handle.write("\n")
    os.replace(tmp, path)
    return path


def load_macro(name: Any) -> dict[str, Any]:
    macro_name = validate_name(name)
    path = macro_path(macro_name)
    try:
        with open(path, "r", encoding="utf-8") as handle:
            data = json.load(handle)
    except FileNotFoundError:
        raise MacroError("macro_missing", f"no macro named {macro_name}") from None
    except (OSError, ValueError) as exc:
        raise MacroError("macro_invalid", f"cannot read macro {macro_name}: {exc}") from None
    if not isinstance(data, Mapping) or not isinstance(data.get("steps"), list):
        raise MacroError("macro_invalid", f"macro {macro_name} is malformed")
    return dict(data)


def list_macros() -> list[dict[str, Any]]:
    directory = macro_dir()
    out: list[dict[str, Any]] = []
    try:
        names = sorted(os.listdir(directory))
    except OSError:
        return out
    for entry in names:
        if not entry.endswith(MACRO_SUFFIX):
            continue
        try:
            with open(os.path.join(directory, entry), "r", encoding="utf-8") as handle:
                data = json.load(handle)
        except (OSError, ValueError):
            continue
        out.append(
            {
                "name": data.get("name") or entry[: -len(MACRO_SUFFIX)],
                "step_count": len(data.get("steps") or []),
                "requires_approval": bool(data.get("requires_approval")),
                "fragile_steps": list(data.get("fragile_steps") or []),
            }
        )
    return out


# ---------------------------------------------------------------------------
# Replay
# ---------------------------------------------------------------------------

REPLAY_HALT_REASONS = (
    "selector_not_found",
    "selector_ambiguous",
    "step_error",
    "verify_failed",
    "post_check_regressed",
    "wait_timeout",
)


def _default_observe(tool: str) -> str:
    return "browser_observe" if tool.startswith("browser_") else "desktop_observe"


def _resolve_selector(
    selector: Mapping[str, Any],
    step_tool: str,
    observe_fn: Callable[[str, Mapping[str, Any]], Mapping[str, Any]],
) -> tuple[str | None, str | None, dict[str, Any]]:
    """Resolve *selector* to a fresh ref.  Returns ``(ref, reason, detail)``."""
    scope = _default_observe(step_tool)
    params: dict[str, Any] = {}
    if selector.get("source") == "ocr":
        params["ocr"] = "force"
    snapshot = dict(observe_fn(scope, params) or {})
    elements = snapshot.get("elements") or []
    hits = match_selector(selector, elements)
    if not hits:
        return None, "selector_not_found", {"selector": dict(selector), "matches": 0}
    if len(hits) > 1:
        return None, "selector_ambiguous", {"selector": dict(selector), "matches": len(hits)}
    ref = hits[0].get("ref")
    if not ref:
        return None, "selector_not_found", {"selector": dict(selector), "matches": 0}
    return str(ref), None, {"selector": dict(selector), "matches": 1}


def _gd_glob(pattern: str, *, path_mode: bool = True) -> re.Pattern[str]:
    """Translate a Gerald glob pattern (``*`` = within a segment, ``**`` = any).

    Mirrors ``wait_state._glob_to_regex``: the merged plan specifies
    ``url_matches`` / ``window_title_matches`` as ``*``/``**`` globs, never
    regexes.  ``**`` crosses ``/`` (and any character, including a newline),
    a single ``*`` never crosses ``/`` in path mode (URLs) but matches any
    run of characters in non-path mode (window titles have no segments).
    Matching is anchored at both ends and case-insensitive.
    """
    out: list[str] = [r"(?s)\A"]
    index = 0
    length = len(pattern)
    while index < length:
        char = pattern[index]
        if char == "*":
            if pattern.startswith("**", index):
                index += 2
                out.append(".*")
                if index < length and pattern[index] == "/":
                    out.append("/?")
                    index += 1
                continue
            out.append("[^/]*" if path_mode else ".*")
        elif char == "?" and not path_mode:
            out.append(".")
        else:
            out.append(re.escape(char))
        index += 1
    out.append(r"\Z")
    return re.compile("".join(out), re.IGNORECASE | re.DOTALL)


def _glob_match(pattern: str, candidate: str, *, path_mode: bool = True) -> bool:
    """Full-value Gerald glob match (``**`` crosses ``/``, ``*`` does not).

    Case-insensitive, matching ``wait_state.glob_match`` (URLs and window
    titles are compared without case).
    """
    if not pattern:
        return not candidate
    if path_mode and pattern.endswith("/"):
        pattern = pattern[:-1]
    try:
        return bool(_gd_glob(pattern, path_mode=path_mode).match(candidate))
    except re.error:  # pragma: no cover - translation escapes everything
        return pattern.lower() in candidate.lower()


def _wait_state_evaluator() -> Callable[..., Any] | None:
    """``wait_state.evaluate_predicate`` when the parallel lane shipped it."""
    try:
        from . import wait_state as _wait_state  # type: ignore

        evaluator = getattr(_wait_state, "evaluate_predicate", None)
        return evaluator if callable(evaluator) else None
    except Exception:
        return None


def _evaluate_predicate(
    predicate: Mapping[str, Any], snapshot: Mapping[str, Any]
) -> tuple[bool, str | None]:
    """Evaluate a wait predicate against an observe snapshot.

    Delegates to ``wait_state.evaluate_predicate`` when that module exists
    (single source of truth for predicate semantics) and falls back to an
    equivalent local evaluator with the same Gerald glob rules, so a macro
    checkpoints identically with or without ``wait_state`` installed.

    ``element_enabled`` is always evaluated locally: ``wait_state`` currently
    passes its own ``expect`` flag into the selector match, so a selector
    shaped ``{role, name}`` would never match there.
    """
    if not isinstance(predicate, Mapping) or not predicate:
        return False, "invalid_predicate"
    atoms = predicate.get("all_of")
    if isinstance(atoms, (list, tuple)) and atoms:
        for atom in atoms:
            ok, reason = _evaluate_predicate(atom, snapshot)
            if not ok:
                return False, reason
        return True, None
    if "element_enabled" not in predicate:
        evaluator = _wait_state_evaluator()
        if evaluator is not None:
            try:
                result = evaluator(dict(predicate), snapshot)
            except Exception:
                result = None
            if isinstance(result, Mapping):
                return bool(result.get("matched")), result.get("reason")
            if isinstance(result, tuple) and len(result) == 2:
                return bool(result[0]), (None if result[0] else str(result[1]))
    return _eval_atom(predicate, snapshot), None


def _elements_of(snapshot: Mapping[str, Any]) -> list[Mapping[str, Any]]:
    elements = snapshot.get("elements")
    if isinstance(elements, list):
        return [e for e in elements if isinstance(e, Mapping)]
    nested = snapshot.get("result")
    if isinstance(nested, Mapping):
        return _elements_of(nested)
    return []


def _eval_atom(
    predicate: Mapping[str, Any], snapshot: Mapping[str, Any]
) -> bool:
    if "url_matches" in predicate:
        url = str(snapshot.get("url") or "")
        pattern = str(predicate.get("url_matches") or "")
        return _glob_match(pattern, url)
    if "window_title_matches" in predicate:
        title = str(snapshot.get("title") or snapshot.get("window_title") or "")
        pattern = str(predicate.get("window_title_matches") or "")
        return _glob_match(pattern, title, path_mode=False)
    elements = _elements_of(snapshot)
    if "element_present" in predicate:
        return bool(match_selector(predicate.get("element_present") or {}, elements))
    if "element_absent" in predicate:
        return not match_selector(predicate.get("element_absent") or {}, elements)
    if "element_enabled" in predicate:
        value = predicate.get("element_enabled") or {}
        expect = True
        selector: Mapping[str, Any] = value if isinstance(value, Mapping) else {}
        if isinstance(value, str):
            selector, expect = {"ref": value}, True
        elif isinstance(selector, Mapping):
            expect = bool(selector.get("expect", True))
            selector = {k: v for k, v in selector.items() if str(k) != "expect"}
        hits = match_selector(selector, elements)
        if not hits:
            return False
        return all(bool(hit.get("enabled", True)) is expect for hit in hits)
    if "text_present" in predicate:
        value = predicate.get("text_present")
        if isinstance(value, Mapping):
            needle = str(value.get("text") or "")
            scope = str(value.get("scope") or "visible")
        else:
            needle, scope = str(value or ""), "visible"
        parts = [str(e.get("name") or "") for e in elements]
        if scope == "page":
            parts.extend(str(snapshot.get(f) or "") for f in ("text", "title", "url"))
        return needle.lower() in "\n".join(parts).lower()
    return False


def _checkpoint_predicate(entry: Mapping[str, Any]) -> Mapping[str, Any]:
    predicate = entry.get("predicate")
    if isinstance(predicate, Mapping):
        return predicate
    return entry


def _fill_vars(
    steps: Sequence[Mapping[str, Any]], variables: Mapping[str, Any] | None
) -> tuple[list[dict[str, Any]], list[str]]:
    variables = dict(variables or {})
    missing: list[str] = []
    filled: list[dict[str, Any]] = []
    for step in steps:
        args = dict(step.get("args") or {})
        for key, value in list(args.items()):
            if isinstance(value, str):
                match = VAR_PLACEHOLDER_RE.match(value)
                if match:
                    var_key = f"{match.group(1)}.{match.group(2)}"
                    if var_key not in variables:
                        missing.append(var_key)
                    else:
                        args[key] = variables[var_key]
            elif isinstance(value, Mapping):
                args[key] = _fill_nested(value, variables, missing)
            elif isinstance(value, list):
                args[key] = [
                    _fill_nested(item, variables, missing) if isinstance(item, Mapping) else item
                    for item in value
                ]
        filled.append(args)
    # Placeholders that the recorder created but that are not in `args`.
    for step in steps:
        for var_key in step.get("redacted_args") or []:
            if var_key not in variables and var_key not in missing:
                missing.append(str(var_key))
    return filled, missing


def _fill_nested(value: Mapping[str, Any], variables: Mapping[str, Any], missing: list[str]) -> dict[str, Any]:
    out: dict[str, Any] = {}
    for key, item in value.items():
        if isinstance(item, str):
            match = VAR_PLACEHOLDER_RE.match(item)
            if match:
                var_key = f"{match.group(1)}.{match.group(2)}"
                if var_key not in variables:
                    missing.append(var_key)
                else:
                    item = variables[var_key]
        out[str(key)] = item
    return out


def replay_macro(
    name: Any,
    *,
    execute: Callable[[str, Mapping[str, Any]], Mapping[str, Any]],
    observe_fn: Callable[[str, Mapping[str, Any]], Mapping[str, Any]] | None = None,
    vars: Mapping[str, Any] | None = None,
    dry_run: bool = False,
    timeout_ms: int | None = None,
    available_tools: Iterable[str] | None = None,
    approval_granted: bool = True,
) -> dict[str, Any]:
    """Execute a stored macro.  See the module docstring for the guarantees."""
    try:
        macro = load_macro(name)
    except MacroError as exc:
        return _error_envelope(exc.code, exc.message)
    macro_name = str(macro.get("name") or name)
    steps = [dict(s) for s in macro.get("steps") or [] if isinstance(s, Mapping)]
    approval_required = bool(macro.get("requires_approval"))
    base: dict[str, Any] = {
        "name": macro_name,
        "approval_required": approval_required,
        "fragile_steps": list(macro.get("fragile_steps") or []),
        "step_count": len(steps),
    }
    if approval_required and not approval_granted:
        return _error_envelope(
            "approval_required",
            f"macro {macro_name} includes approval-gated tools",
            **base,
        )
    if available_tools is not None:
        known = set(available_tools)
        dead = sorted({str(s.get("tool")) for s in steps if str(s.get("tool")) not in known})
        if dead:
            return _error_envelope(
                "macro_stale",
                f"macro {macro_name} names tools that no longer exist: {', '.join(dead)}",
                dead_tools=dead,
                **base,
            )

    filled_args, missing = _fill_vars(steps, vars)
    if dry_run:
        # Dry run never executes anything, so it is allowed to preview a macro
        # whose secrets have not been supplied yet (the plan keeps the
        # ``{{var:…}}`` placeholders and reports them in ``missing_args``).
        plan = []
        for step, args in zip(steps, filled_args):
            plan.append(
                {
                    "i": int(step.get("i", len(plan))),
                    "tool": step.get("tool"),
                    "args": args,
                    "selector": step.get("selector"),
                    "verify": step.get("verify"),
                    "fragile": bool(step.get("fragile")),
                }
            )
        return {
            "ok": True,
            "dry_run": True,
            "executed": False,
            "plan": plan,
            "missing_args": [*missing],
            "side_effects_possible": False,
            "steps_executed": 0,
            **base,
        }
    if missing:
        return _error_envelope(
            "missing_redacted_arg",
            f"replay is missing redacted args: {', '.join(missing)}",
            missing=[*missing],
            **base,
        )

    def _observe(scope: str, params: Mapping[str, Any]) -> Mapping[str, Any]:
        if observe_fn is not None:
            return observe_fn(scope, params) or {}
        result = execute(scope, dict(params)) or {}
        if not isinstance(result, Mapping):
            return {}
        if isinstance(result.get("elements"), list):
            return dict(result)
        nested = result.get("result")
        if isinstance(nested, Mapping):
            return dict(nested)
        return dict(result)

    def _run_checkpoint(entry: Mapping[str, Any]) -> tuple[bool, str | None]:
        predicate = _checkpoint_predicate(entry)
        deadline = time.monotonic()
        wait_ms = int(entry.get("timeout_ms") or 0) if isinstance(entry, Mapping) else 0
        if timeout_ms is not None:
            wait_ms = min(wait_ms, int(timeout_ms)) if wait_ms else int(timeout_ms)
        deadline += max(0, wait_ms) / 1000.0
        scope = _default_observe(str(entry.get("tool") or "browser_wait_state"))
        while True:
            snapshot = dict(_observe(scope, {}) or {})
            ok, reason = _evaluate_predicate(predicate, snapshot)
            if ok:
                return True, None
            if time.monotonic() >= deadline:
                return False, "wait_timeout"
            time.sleep(0.05)

    # -- preconditions: zero side effects on failure ----------------------
    for entry in macro.get("preconditions") or []:
        if not isinstance(entry, Mapping):
            continue
        ok, reason = _run_checkpoint(entry)
        if not ok:
            return _error_envelope(
                "precondition_failed",
                f"precondition failed before step 0: {reason or 'not matched'}",
                step_index=-1,
                sub_reason=reason or "precondition_failed",
                steps_executed=0,
                side_effects_possible=False,
                **base,
            )

    checkpoints_after: dict[int, list[Mapping[str, Any]]] = {}
    for entry in macro.get("checkpoints") or []:
        if not isinstance(entry, Mapping):
            continue
        after = int(entry.get("after_step", -1))
        checkpoints_after.setdefault(after, []).append(entry)

    executed = 0
    side_effects_possible = False
    for step, args in zip(steps, filled_args):
        index = int(step.get("i", executed))
        tool = str(step.get("tool"))
        selector = step.get("selector")
        step_args = dict(args)
        if isinstance(selector, Mapping) and selector:
            ref, reason, detail = _resolve_selector(selector, tool, _observe)
            if reason:
                return _error_envelope(
                    "replay_failed",
                    f"step {index} ({tool}) failed: {reason}",
                    step_index=index,
                    step_tool=tool,
                    sub_reason=reason,
                    detail=detail,
                    steps_executed=executed,
                    side_effects_possible=side_effects_possible,
                    **base,
                )
            step_args["ref"] = ref
        if tool in APPROVAL_GATED_TOOLS or tool.startswith(("input_", "fs_", "shell_")):
            side_effects_possible = True
        try:
            result = execute(tool, step_args)
        except Exception as exc:  # noqa: BLE001 - a throwing tool is a halt
            return _error_envelope(
                "replay_failed",
                f"step {index} ({tool}) raised {type(exc).__name__}: {exc}",
                step_index=index,
                step_tool=tool,
                sub_reason="step_error",
                steps_executed=executed,
                side_effects_possible=side_effects_possible,
                **base,
            )
        executed += 1
        result = dict(result or {}) if isinstance(result, Mapping) else {"ok": True}
        if not result.get("ok", True):
            error = result.get("error") or {}
            return _error_envelope(
                "replay_failed",
                f"step {index} ({tool}) failed: {error.get('message') or result.get('reason') or 'step_error'}",
                step_index=index,
                step_tool=tool,
                sub_reason="step_error",
                detail={"reason": result.get("reason"), "error": error},
                steps_executed=executed,
                side_effects_possible=side_effects_possible,
                **base,
            )
        verify = step.get("verify") or {}
        kind = str(verify.get("kind") or "ok")
        if kind == "post_check":
            expected = verify.get("post_check")
            actual = result.get("post_check")
            if isinstance(expected, Mapping) and isinstance(actual, Mapping):
                for key, want in expected.items():
                    if key in actual and actual.get(key) != want:
                        return _error_envelope(
                            "replay_failed",
                            f"step {index} ({tool}) post_check regressed on {key}",
                            step_index=index,
                            step_tool=tool,
                            sub_reason="post_check_regressed",
                            detail={"field": key, "expected": want, "actual": actual.get(key)},
                            steps_executed=executed,
                            side_effects_possible=side_effects_possible,
                            **base,
                        )
            elif expected is not None and actual is not None and expected != actual:
                return _error_envelope(
                    "replay_failed",
                    f"step {index} ({tool}) post_check regressed",
                    step_index=index,
                    step_tool=tool,
                    sub_reason="post_check_regressed",
                    detail={"expected": expected, "actual": actual},
                    steps_executed=executed,
                    side_effects_possible=side_effects_possible,
                    **base,
                )
        elif kind == "verify":
            if not result.get("verified", True):
                return _error_envelope(
                    "replay_failed",
                    f"step {index} ({tool}) did not verify",
                    step_index=index,
                    step_tool=tool,
                    sub_reason="verify_failed",
                    steps_executed=executed,
                    side_effects_possible=side_effects_possible,
                    **base,
                )
        for entry in checkpoints_after.get(index, []):
            ok, reason = _run_checkpoint(entry)
            if not ok:
                return _error_envelope(
                    "replay_failed",
                    f"checkpoint after step {index} timed out",
                    step_index=index,
                    step_tool=tool,
                    sub_reason=reason or "wait_timeout",
                    steps_executed=executed,
                    side_effects_possible=side_effects_possible,
                    **base,
                )
    return {
        "ok": True,
        "dry_run": False,
        "executed": True,
        "steps_executed": executed,
        "side_effects_possible": side_effects_possible,
        **base,
    }


__all__ = [
    "APPROVAL_GATED_TOOLS",
    "ENV_MACRO_DIR",
    "MACRO_DIR",
    "MACRO_SUFFIX",
    "MAX_STEPS_DEFAULT",
    "MacroError",
    "Recorder",
    "compile_macro",
    "current_recorder",
    "install_recorder_hook",
    "list_macros",
    "load_macro",
    "macro_dir",
    "macro_path",
    "match_selector",
    "record_step",
    "redact_args",
    "replay_macro",
    "save_macro",
    "selector_from_element",
    "start_recording",
    "stop_recording",
    "validate_name",
]
