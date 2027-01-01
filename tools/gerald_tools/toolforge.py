"""Self-serve dynamic tool creation for Gerald (``toolforge_*``).

When Gerald lacks a tool for a task it can now write one itself: the model
authors a small Python module (a top-level ``def run(**kwargs) -> dict``), the
daemon validates it, stores it under ``tools/gerald_tools/dynamic/`` with a
manifest entry, and registers it **live** on the running MCP server so the new
tool is callable in the very same turn.  ``build_mcp_server`` replays the
manifest at startup, so toolforge tools persist across sessions.

Layout::

    tools/gerald_tools/dynamic/
      manifest.json      {"version": 1, "tools": {name: {...}}}
      <name>.py          module defining ``run(**kwargs) -> dict``
      <name>.py.bak      previous version after ``toolforge_remove``

Design / safety notes (see ``Intermediate/subagent/plans/
merged_gerald_vision_toolforge.md``):

* **Validation happens before anything touches disk.**  The name must match
  ``^[a-z][a-z0-9_]{2,40}$``, must not shadow a canonical tool, must not
  already exist, the JSON schema must be an ``{"type": "object", ...}`` dict
  and the source must parse with :mod:`ast` *and* define a top-level ``run``.
* **Registries stay honest.**  The tool is added to the running server's tool
  manager (so ``tools/list`` and ``tools/call`` see it immediately), the
  manifest is rewritten atomically, and a ``notifications/tools/list_changed``
  notification is dispatched on a best-effort basis (outside a live request —
  e.g. in unit tests — the result simply reports ``list_changed_notified:
  false``).
* **No sandboxing.**  Created tools run in the daemon process with the same
  privileges as the built-in ones.  They are therefore approval-gated by
  Gerald's tool policy (unknown names default to high risk) and the
  ``python_code`` argument is masked out of the audit log
  (``_TOOL_SENSITIVE_ARGUMENTS["toolforge_create"]``).
* **Broken modules never break startup.**  ``load_dynamic_tools`` skips (and
  audit-logs) any manifest entry it cannot import.
* Failures use the package-wide envelope shape
  ``{"ok": false, "reason": <snake_case>, "error": {"code", "message"}}``.
"""

from __future__ import annotations

import ast
import datetime as _dt
import hashlib
import importlib.util
import json
import os
import re
import time
import types
from typing import Any, Callable, Mapping, Sequence

from .policy import PolicyConfig, PolicyError

# ---------------------------------------------------------------------------
# Constants
# ---------------------------------------------------------------------------

ENV_DYNAMIC_DIR = "GERALD_TOOLFORGE_DIR"

#: Where dynamic tool modules + their manifest live (override: env var above).
DYNAMIC_DIR = os.path.join(os.path.dirname(os.path.abspath(__file__)), "dynamic")
MANIFEST_NAME = "manifest.json"
MANIFEST_VERSION = 1

#: Accepted dynamic tool names ("not a canonical tool" checked separately).
NAME_RE = re.compile(r"^[a-z][a-z0-9_]{2,40}$")

#: Hard bounds so a model cannot stuff the manifest or audit log.
MAX_CODE_CHARS = 64_000
MAX_DESCRIPTION_CHARS = 500
MAX_SCHEMA_CHARS = 16_000
#: Longest ``error.message`` kept in a response envelope.
MAX_ERROR_CHARS = 500

#: Module name prefix for imported dynamic modules.
_MODULE_PREFIX = "gerald_dynamic_"


def _error_envelope(reason: str, message: str, **extra: Any) -> dict[str, Any]:
    text = message if len(message) <= MAX_ERROR_CHARS else message[: MAX_ERROR_CHARS - 1] + "…"
    payload: dict[str, Any] = {
        "ok": False,
        "reason": reason,
        "error": {"code": reason, "message": text},
    }
    payload.update(extra)
    return payload


# ---------------------------------------------------------------------------
# Runtime bindings (filled in by ``load_dynamic_tools`` / ``build_mcp_server``)
# ---------------------------------------------------------------------------

_RUNTIME: dict[str, Any] = {
    "mcp": None,
    "config": None,
    "logger": None,
    "wrap": None,
}


def _runtime() -> dict[str, Any]:
    return _RUNTIME


def _mcp() -> Any:
    return _RUNTIME.get("mcp")


def _tool_manager() -> Any:
    mcp = _mcp()
    if mcp is None:
        return None
    return getattr(mcp, "_tool_manager", None)


def _wrap_fn() -> Callable[..., Any] | None:
    return _RUNTIME.get("wrap")


def _logger() -> Any:
    return _RUNTIME.get("logger")


# ---------------------------------------------------------------------------
# Paths / manifest helpers
# ---------------------------------------------------------------------------


def dynamic_dir() -> str:
    """Resolved folder holding dynamic tool modules (env override honoured)."""
    override = (os.environ.get(ENV_DYNAMIC_DIR) or "").strip().strip('"')
    return os.path.abspath(override) if override else DYNAMIC_DIR


def manifest_path() -> str:
    return os.path.join(dynamic_dir(), MANIFEST_NAME)


def _module_path(name: str) -> str:
    return os.path.join(dynamic_dir(), f"{name}.py")


def _atomic_write_text(path: str, text: str) -> None:
    """Write *text* to *path* atomically (tmp file + ``os.replace``)."""
    directory = os.path.dirname(path) or "."
    os.makedirs(directory, exist_ok=True)
    tmp = f"{path}.tmp{os.getpid()}"
    with open(tmp, "w", encoding="utf-8", newline="\n") as handle:
        handle.write(text)
    os.replace(tmp, path)


def _read_manifest() -> dict[str, Any]:
    """Return the manifest dict; a missing/corrupt file yields an empty one."""
    path = manifest_path()
    try:
        with open(path, "r", encoding="utf-8") as handle:
            raw = json.load(handle)
    except FileNotFoundError:
        return {"version": MANIFEST_VERSION, "tools": {}}
    except (OSError, ValueError):
        return {"version": MANIFEST_VERSION, "tools": {}}
    tools: dict[str, Any] = {}
    if isinstance(raw, Mapping):
        entries = raw.get("tools")
        if isinstance(entries, Mapping):
            tools = {str(k): v for k, v in entries.items() if isinstance(v, Mapping)}
        elif isinstance(entries, list):
            tools = {
                str(e.get("name")): e
                for e in entries
                if isinstance(e, Mapping) and e.get("name")
            }
    elif isinstance(raw, list):
        tools = {
            str(e.get("name")): e
            for e in raw
            if isinstance(e, Mapping) and e.get("name")
        }
    return {"version": MANIFEST_VERSION, "tools": tools}


def _write_manifest(manifest: Mapping[str, Any]) -> None:
    payload = {
        "version": MANIFEST_VERSION,
        "tools": dict(manifest.get("tools") or {}),
    }
    _atomic_write_text(
        manifest_path(),
        json.dumps(payload, ensure_ascii=False, indent=2, sort_keys=True) + "\n",
    )


def _utc_now_iso() -> str:
    return _dt.datetime.now(_dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


# ---------------------------------------------------------------------------
# Validation
# ---------------------------------------------------------------------------


def _canonical_tool_names() -> tuple[str, ...]:
    from . import CANONICAL_TOOLS

    return CANONICAL_TOOLS


def _validate_name(name: Any) -> str:
    if not isinstance(name, str):
        raise PolicyError("invalid_name", "name must be a string")
    candidate = name.strip()
    if not NAME_RE.match(candidate):
        raise PolicyError(
            "invalid_name",
            "name must match ^[a-z][a-z0-9_]{2,40}$ (lowercase letters, digits, underscores)",
        )
    return candidate


def _validate_schema(parameters_schema: Any) -> dict[str, Any]:
    schema: Any = parameters_schema
    if isinstance(schema, str):
        text = schema.strip()
        if not text:
            raise PolicyError("invalid_schema", "parameters_schema must not be empty")
        if len(text) > MAX_SCHEMA_CHARS:
            raise PolicyError("invalid_schema", "parameters_schema is too large")
        try:
            schema = json.loads(text)
        except ValueError as exc:
            raise PolicyError("invalid_schema", f"parameters_schema is not valid JSON: {exc}") from None
    if not isinstance(schema, Mapping):
        raise PolicyError("invalid_schema", "parameters_schema must be a JSON schema object")
    schema = dict(schema)
    if schema.get("type") != "object":
        raise PolicyError("invalid_schema", "parameters_schema must have \"type\": \"object\"")
    properties = schema.get("properties")
    if properties is not None and not isinstance(properties, Mapping):
        raise PolicyError("invalid_schema", "parameters_schema.properties must be an object")
    if isinstance(parameters_schema, str) and len(json.dumps(schema)) > MAX_SCHEMA_CHARS:
        raise PolicyError("invalid_schema", "parameters_schema is too large")
    return schema


def _validate_code(python_code: Any) -> tuple[str, ast.Module]:
    if not isinstance(python_code, str) or not python_code.strip():
        raise PolicyError("code_syntax_error", "python_code must be a non-empty string")
    if len(python_code) > MAX_CODE_CHARS:
        raise PolicyError(
            "code_too_large", f"python_code exceeds {MAX_CODE_CHARS} characters"
        )
    try:
        tree = ast.parse(python_code, filename="<toolforge>")
    except SyntaxError as exc:
        raise PolicyError("code_syntax_error", f"python_code does not parse: {exc}") from None
    definitions = [
        node
        for node in tree.body
        if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)) and node.name == "run"
    ]
    if not definitions:
        raise PolicyError(
            "missing_run",
            "python_code must define a top-level function named run(**kwargs) returning a dict",
        )
    if any(isinstance(node, ast.AsyncFunctionDef) for node in definitions):
        raise PolicyError(
            "async_run_unsupported",
            "run() must be synchronous: the wrapper audit path is synchronous",
        )
    return python_code, tree


# ---------------------------------------------------------------------------
# Module import / registration
# ---------------------------------------------------------------------------


def _import_module(name: str, file_path: str) -> types.ModuleType:
    """Import a dynamic module from *file_path* under a unique module name."""
    module_name = f"{_MODULE_PREFIX}{name}"
    spec = importlib.util.spec_from_file_location(module_name, file_path)
    if spec is None or spec.loader is None:
        raise ImportError(f"cannot load module spec from {file_path}")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


_PASSTHROUGH_ARGS: Any = None


def _passthrough_args_model() -> Any:
    """Build (once) the ``ArgModelBase`` subclass used by dynamic tools.

    ``mcp`` validates tool arguments through the wrapped function's signature,
    which would leak ``def run(**kwargs)`` into the published schema.  Dynamic
    tools publish their own ``parameters_schema`` instead and use this
    permissive model, which forwards whatever the caller sent verbatim.
    """
    global _PASSTHROUGH_ARGS
    if _PASSTHROUGH_ARGS is None:
        from pydantic import ConfigDict
        from mcp.server.fastmcp.utilities.func_metadata import ArgModelBase

        class _PassthroughArgs(ArgModelBase):  # type: ignore[misc,valid-type]
            model_config = ConfigDict(extra="allow", arbitrary_types_allowed=True)

            def model_dump_one_level(self) -> dict[str, Any]:
                dumped = {
                    key: getattr(self, key) for key in self.__class__.model_fields
                }
                dumped.update(getattr(self, "__pydantic_extra__", None) or {})
                return dumped

        _PASSTHROUGH_ARGS = _PassthroughArgs
    return _PASSTHROUGH_ARGS


def _build_tool(name: str, description: str, schema: Mapping[str, Any], fn: Callable[..., Any]) -> Any:
    """Register *fn* on the live server with the caller's exact input schema."""
    from mcp.server.fastmcp.tools import Tool
    from mcp.server.fastmcp.utilities.func_metadata import FuncMetadata

    mcp = _mcp()
    manager = _tool_manager()
    if mcp is None or manager is None:
        raise PolicyError("no_runtime", "no MCP server is bound to the toolforge runtime")
    tool = manager.add_tool(
        fn,
        name=name,
        description=description,
        structured_output=False,
    )
    tool.parameters = dict(schema)
    tool.fn_metadata = FuncMetadata(
        arg_model=_passthrough_args_model(),
        output_schema=None,
        output_model=None,
        wrap_output=False,
    )
    # ``output_schema`` is a cached property derived from fn_metadata.
    tool.__dict__.pop("output_schema", None)
    if not isinstance(tool, Tool):  # pragma: no cover - defensive
        raise PolicyError("registration_failed", "tool manager returned an unexpected object")
    return tool


def _notify_tool_list_changed() -> bool:
    """Best-effort ``notifications/tools/list_changed`` on the live session."""
    mcp = _mcp()
    if mcp is None:
        return False
    try:
        session = mcp.get_context().session
    except Exception:
        return False
    if session is None:
        return False
    try:
        coro = session.send_tool_list_changed()
    except Exception:
        return False
    try:
        import asyncio

        asyncio.get_running_loop().create_task(coro)
        return True
    except RuntimeError:
        close = getattr(coro, "close", None)
        if close is not None:
            close()
        return False
    except Exception:  # pragma: no cover - defensive
        return False


def _audit_failure(event: str, arguments: Mapping[str, Any], code: str, message: str) -> None:
    """Record a toolforge housekeeping failure (never raises)."""
    logger = _logger()
    if logger is None:
        return
    try:
        logger.log(
            event,
            dict(arguments),
            success=False,
            error_code=code,
            error_message=message,
        )
    except Exception:  # pragma: no cover - audit must never break a tool
        pass


def _register_dynamic(
    name: str,
    description: str,
    schema: Mapping[str, Any],
    run: Callable[..., Any],
    config: PolicyConfig | None,
) -> Any:
    """Wrap + register one dynamic ``run`` function on the live MCP server."""
    wrap = _wrap_fn()
    if wrap is None:
        raise PolicyError("no_runtime", "no wrapper is bound to the toolforge runtime")

    def _adapter(config: PolicyConfig, **arguments: Any) -> Any:
        # Dynamic modules expose ``run(**kwargs)`` only: the policy config the
        # shared wrapper injects positionally is dropped here.  The parameter
        # must be named ``config`` (``_wrap`` strips it from the exposed
        # signature, and pydantic rejects ``_``-prefixed parameter names).
        return run(**arguments)

    _adapter.__name__ = name
    _adapter.__doc__ = description
    wrapped = wrap(name, _adapter, config, _logger())
    return _build_tool(name, description, schema, wrapped)


# ---------------------------------------------------------------------------
# Tools
# ---------------------------------------------------------------------------


def toolforge_create(
    config: PolicyConfig,
    name: str,
    description: str,
    parameters_schema: dict[str, Any],
    python_code: str,
) -> dict[str, Any]:
    """Author, validate and register a new persistent tool on the live server.

    The module must define a top-level ``run(**kwargs) -> dict``.  It is
    written to ``dynamic/<name>.py``, recorded in the manifest and added to
    the running tool manager so it can be called immediately (and reloaded on
    the next startup).  Validation failures return ``ok: false`` with one of
    ``invalid_name`` / ``name_taken`` / ``invalid_schema`` /
    ``code_syntax_error`` / ``missing_run``.
    """
    try:
        tool_name = _validate_name(name)
    except PolicyError as exc:
        return _error_envelope(exc.code, exc.message)
    if tool_name in _canonical_tool_names():
        return _error_envelope("name_taken", f"{tool_name} is a built-in tool name")

    manifest = _read_manifest()
    if tool_name in manifest["tools"]:
        return _error_envelope("name_taken", f"{tool_name} already exists as a dynamic tool")

    try:
        schema = _validate_schema(parameters_schema)
        code, _tree = _validate_code(python_code)
    except PolicyError as exc:
        return _error_envelope(exc.code, exc.message)

    desc = description if isinstance(description, str) else str(description or "")
    desc = desc.strip()
    if len(desc) > MAX_DESCRIPTION_CHARS:
        desc = desc[: MAX_DESCRIPTION_CHARS - 1] + "…"

    target = _module_path(tool_name)
    sha256 = hashlib.sha256(code.encode("utf-8")).hexdigest()
    created_at = _utc_now_iso()
    try:
        _atomic_write_text(target, code)
    except OSError as exc:
        return _error_envelope("write_failed", f"could not write {target}: {exc}")

    try:
        module = _import_module(tool_name, target)
        run = getattr(module, "run", None)
        if not callable(run):
            raise AttributeError("module does not expose a callable run()")
    except Exception as exc:
        # Roll back: a module that cannot import would also break startup.
        try:
            os.remove(target)
        except OSError:
            pass
        return _error_envelope(
            "import_failed", f"{type(exc).__name__}: {exc}", name=tool_name
        )

    registered = False
    if _tool_manager() is not None and _wrap_fn() is not None:
        try:
            _register_dynamic(tool_name, desc, schema, run, config)
            registered = True
        except Exception as exc:
            try:
                os.remove(target)
            except OSError:
                pass
            return _error_envelope(
                "registration_failed", f"{type(exc).__name__}: {exc}", name=tool_name
            )

    manifest["tools"][tool_name] = {
        "name": tool_name,
        "description": desc,
        "parameters_schema": schema,
        "file": os.path.basename(target),
        "sha256": sha256,
        "created_at": created_at,
        "source": "toolforge",
    }
    try:
        _write_manifest(manifest)
    except OSError as exc:
        return _error_envelope(
            "manifest_write_failed", f"could not update the manifest: {exc}", name=tool_name
        )

    notified = _notify_tool_list_changed() if registered else False
    return {
        "ok": True,
        "name": tool_name,
        "description": desc,
        "file": target,
        "sha256": sha256,
        "created_at": created_at,
        "registered": registered,
        "list_changed_notified": notified,
    }


def toolforge_remove(config: PolicyConfig, name: str) -> dict[str, Any]:
    """Unregister a dynamic tool, drop its manifest entry and back up its file."""
    tool_name = name.strip() if isinstance(name, str) else ""
    if not NAME_RE.match(tool_name):
        return _error_envelope("invalid_name", "name must match ^[a-z][a-z0-9_]{2,40}$")
    if tool_name in _canonical_tool_names():
        return _error_envelope("not_dynamic", f"{tool_name} is a built-in tool")

    manifest = _read_manifest()
    entry = manifest["tools"].get(tool_name)
    source_file = _module_path(tool_name)
    if entry is None and not os.path.isfile(source_file):
        return _error_envelope("not_dynamic", f"{tool_name} is not a dynamic tool")

    manager = _tool_manager()
    was_registered = False
    if manager is not None and tool_name in getattr(manager, "_tools", {}):
        try:
            manager.remove_tool(tool_name)
            was_registered = True
        except Exception as exc:
            return _error_envelope(
                "unregister_failed", f"{type(exc).__name__}: {exc}", name=tool_name
            )

    backup: str | None = None
    if os.path.isfile(source_file):
        backup = f"{source_file}.bak"
        if os.path.exists(backup):
            backup = f"{source_file}.bak.{int(time.time())}"
        try:
            os.replace(source_file, backup)
        except OSError as exc:
            return _error_envelope(
                "backup_failed", f"could not back up {source_file}: {exc}", name=tool_name
            )

    if entry is not None:
        manifest["tools"].pop(tool_name, None)
        try:
            _write_manifest(manifest)
        except OSError as exc:
            return _error_envelope(
                "manifest_write_failed", f"could not update the manifest: {exc}", name=tool_name
            )

    notified = _notify_tool_list_changed() if was_registered else False
    return {
        "ok": True,
        "removed": tool_name,
        "was_registered": was_registered,
        "backup": backup,
        "list_changed_notified": notified,
    }


def toolforge_list(config: PolicyConfig) -> dict[str, Any]:
    """List dynamic tools with their manifest metadata and registration state."""
    manifest = _read_manifest()
    manager = _tool_manager()
    registered_names = set(getattr(manager, "_tools", {}) or {}) if manager else set()
    tools: list[dict[str, Any]] = []
    for entry_name in sorted(manifest["tools"]):
        entry = manifest["tools"][entry_name]
        tools.append(
            {
                "name": str(entry.get("name") or entry_name),
                "description": str(entry.get("description") or ""),
                "parameters_schema": entry.get("parameters_schema") or {},
                "created_at": entry.get("created_at"),
                "registered": str(entry.get("name") or entry_name) in registered_names,
            }
        )
    return {
        "ok": True,
        "count": len(tools),
        "dir": dynamic_dir(),
        "tools": tools,
    }


# ---------------------------------------------------------------------------
# Startup reload
# ---------------------------------------------------------------------------


def load_dynamic_tools(
    mcp: Any,
    config: PolicyConfig,
    logger: Any,
    wrap: Callable[..., Any],
) -> list[str]:
    """Bind the runtime and register every persisted dynamic tool.

    Called from ``build_mcp_server`` after the canonical tools.  Never raises:
    an entry that cannot be read, imported or registered is audit-logged and
    skipped so a bad module can never stop the daemon from starting.  Returns
    the names that were registered.
    """
    _RUNTIME.update({"mcp": mcp, "config": config, "logger": logger, "wrap": wrap})
    loaded: list[str] = []
    try:
        manifest = _read_manifest()
    except Exception as exc:  # pragma: no cover - defensive
        _audit_failure("toolforge_load", {}, "manifest_unreadable", str(exc))
        return loaded
    for entry_name in sorted(manifest["tools"]):
        entry = manifest["tools"][entry_name]
        name = str(entry.get("name") or entry_name)
        file_name = str(entry.get("file") or f"{name}.py")
        path = os.path.join(dynamic_dir(), os.path.basename(file_name))
        try:
            if not NAME_RE.match(name):
                raise PolicyError("invalid_name", f"manifest name is invalid: {name!r}")
            if name in _canonical_tool_names():
                raise PolicyError("name_taken", f"{name} collides with a built-in tool")
            schema = _validate_schema(entry.get("parameters_schema") or {})
            if not os.path.isfile(path):
                raise PolicyError("file_missing", f"module file is missing: {path}")
            module = _import_module(name, path)
            run = getattr(module, "run", None)
            if not callable(run):
                raise PolicyError("missing_run", "module does not expose a callable run()")
            _register_dynamic(name, str(entry.get("description") or ""), schema, run, config)
            loaded.append(name)
        except Exception as exc:
            code = getattr(exc, "code", None) or type(exc).__name__
            message = getattr(exc, "message", None) or str(exc)
            _audit_failure(
                "toolforge_load",
                {"name": name, "file": path},
                str(code),
                str(message),
            )
    return loaded


# ---------------------------------------------------------------------------
# Record / replay macros
# ---------------------------------------------------------------------------


def _macro_config() -> PolicyConfig:
    """Policy config used by the replay executor (the daemon's own)."""
    config = _RUNTIME.get("config")
    if config is not None:
        return config
    from .policy import PolicyConfig as _Config

    return _Config()


def _tool_callable(name: str) -> Callable[..., Any] | None:
    """Resolve a canonical tool name to its daemon-side callable."""
    from . import CANONICAL_TOOLS as _names  # noqa: F401

    import importlib

    package = __name__.rsplit(".", 1)[0]
    candidates = (
        "browser",
        "desktop",
        "desktop_observe",
        "files",
        "processes",
        "terminal",
        "memory",
        "devin",
        "search",
        "vision",
        "toolforge",
    )
    manager = _tool_manager()
    if manager is not None:
        tool = getattr(manager, "_tools", {}).get(name)
        fn = getattr(tool, "fn", None) if tool is not None else None
        if callable(fn):
            return lambda _config, **kwargs: fn(**kwargs)
    for module_name in candidates:
        try:
            module = importlib.import_module(f"{package}.{module_name}")
        except Exception:
            continue
        fn = getattr(module, name, None)
        if callable(fn):
            return fn
    return None


def _macro_execute(tool: str, args: Mapping[str, Any]) -> Mapping[str, Any]:
    """Run one recorded step through the daemon's own tool function."""
    fn = _tool_callable(tool)
    if fn is None:
        return {"ok": False, "reason": "tool_unavailable", "error": {"code": "tool_unavailable", "message": f"{tool} is not available"}}
    result = fn(_macro_config(), **dict(args))
    return result if isinstance(result, Mapping) else {"ok": True}


def _macro_observe(scope: str, params: Mapping[str, Any]) -> Mapping[str, Any]:
    result = _macro_execute(scope, dict(params))
    if not isinstance(result, Mapping):
        return {}
    nested = result.get("result")
    if isinstance(nested, Mapping):
        merged = dict(nested)
        for key in ("ok", "elements", "generation", "observe_generation", "url", "title"):
            if key in result and key not in merged:
                merged[key] = result[key]
        return merged
    return dict(result)


def toolforge_record(
    config: PolicyConfig,
    action: str = "status",
    name: str | None = None,
    save: bool = False,
    max_steps: int | None = None,
    triggers: list[str] | None = None,
    variables: dict[str, dict[str, str]] | None = None,
) -> dict[str, Any]:
    """Record live tool calls into a replayable macro (approval-gated).

    ``action`` is ``start`` / ``status`` / ``stop``.  Recording arms a
    ContextVar-scoped recorder at the dispatch chokepoint; while it is armed
    every tool call is captured with its refs rewritten to symbolic selectors
    and secret-looking arguments replaced by ``{{var:<i>.<arg>}}``
    placeholders.  ``stop`` compiles the recording and (with ``save: true`` and
    a ``name``) writes ``dynamic/macros/<name>.macro.json``.
    """
    from . import macros as _macros

    mode = str(action or "status").strip().lower()
    if mode not in {"start", "status", "stop"}:
        return _error_envelope(
            "invalid_argument", "action must be one of: start, status, stop"
        )

    if mode == "start":
        if _macros.current_recorder() is not None:
            return _error_envelope(
                "already_recording", "a recording session is already armed"
            )
        if name is not None:
            try:
                _macros.validate_name(name)
            except _macros.MacroError as exc:
                return _error_envelope(exc.code, exc.message)
            if os.path.exists(_macros.macro_path(name.strip())):
                return _error_envelope(
                    "name_taken", f"macro {name.strip()} already exists"
                )
        limit = _macros.MAX_STEPS_DEFAULT if max_steps is None else int(max_steps)
        recorder = _macros.start_recording(name=name.strip() if name else None, max_steps=limit)
        return {
            "ok": True,
            "action": "start",
            "recording": True,
            "name": recorder.name,
            "max_steps": recorder.max_steps,
        }

    recorder = _macros.current_recorder()
    if mode == "status":
        return {
            "ok": True,
            "action": "status",
            "recording": recorder is not None,
            "name": None if recorder is None else recorder.name,
            "steps": 0 if recorder is None else len(recorder.steps),
            "limit_hit": bool(recorder and recorder.limit_hit),
        }

    if recorder is None:
        return _error_envelope("not_recording", "no recording session is armed")
    if recorder.limit_hit:
        _macros.stop_recording()
        return _error_envelope(
            "record_limit",
            f"recording hit the {recorder.max_steps}-step limit; the macro was discarded",
            max_steps=recorder.max_steps,
        )
    _macros.stop_recording()
    target_name = (name or recorder.name or "").strip()
    if not save:
        return {
            "ok": True,
            "action": "stop",
            "saved": False,
            "steps": len(recorder.steps),
            "message": "recording discarded (pass save=true with a name to persist)",
        }
    try:
        target = _macros.validate_name(target_name)
        macro = _macros.compile_macro(
            recorder, target, triggers=triggers, variables=variables
        )
        path = _macros.save_macro(macro)
    except _macros.MacroError as exc:
        return _error_envelope(exc.code, exc.message)
    except OSError as exc:
        return _error_envelope("write_failed", f"could not write the macro: {exc}")
    return {
        "ok": True,
        "action": "stop",
        "saved": True,
        "name": macro["name"],
        "file": path,
        "step_count": macro["step_count"],
        "requires_approval": macro["requires_approval"],
        "fragile_steps": macro["fragile_steps"],
    }


def toolforge_replay(
    config: PolicyConfig,
    name: str,
    vars: dict[str, Any] | None = None,
    dry_run: bool = False,
    timeout_ms: int | None = None,
) -> dict[str, Any]:
    """Replay a stored macro against the live machine.

    Refs are resolved fresh from a symbolic selector each step (fail-closed on
    0 or >1 matches), ``vars`` fills the redacted ``{{var:<i>.<arg>}}``
    placeholders without them ever being persisted, and ``dry_run`` returns
    the plan without executing anything.
    """
    from . import macros as _macros

    try:
        return _macros.replay_macro(
            name,
            execute=_macro_execute,
            observe_fn=_macro_observe,
            vars=vars,
            dry_run=bool(dry_run),
            timeout_ms=timeout_ms,
            approval_granted=True,
        )
    except _macros.MacroError as exc:
        return _error_envelope(exc.code, exc.message)
    except Exception as exc:  # pragma: no cover - defensive
        return _error_envelope("replay_error", f"{type(exc).__name__}: {exc}")


__all__ = [
    "DYNAMIC_DIR",
    "ENV_DYNAMIC_DIR",
    "dynamic_dir",
    "load_dynamic_tools",
    "toolforge_create",
    "toolforge_list",
    "toolforge_record",
    "toolforge_remove",
    "toolforge_replay",
]
