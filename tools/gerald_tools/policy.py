"""Central safety policy for the Gerald computer-tool daemon.

Everything in this module is fail-closed: when in doubt about a path, a
command, or a limit we reject the operation with a structured PolicyError.

No tool function in this package may touch the filesystem outside the
bounds enforced here.
"""

from __future__ import annotations

import os
import re
import sys
from dataclasses import dataclass, field
from pathlib import Path
from typing import Iterable, Mapping, Sequence

# ---------------------------------------------------------------------------
# Limits (all bounded so a single tool call can never flood a model context)
# ---------------------------------------------------------------------------

MAX_READ_BYTES = 256 * 1024  # 256 KiB default read cap
MAX_WRITE_BYTES = 2 * 1024 * 1024  # 2 MiB max write payload
MAX_LIST_ENTRIES = 500
MAX_SEARCH_FILE_BYTES = 4 * 1024 * 1024  # skip huge files in content search
MAX_SEARCH_FILES_SCANNED = 20_000
MAX_SEARCH_RESULTS = 200
MAX_SEARCH_MATCHES_PER_FILE = 20
MAX_LINE_CHARS = 2_000
MAX_SHELL_OUTPUT_BYTES = 64 * 1024
MAX_SHELL_TIMEOUT_S = 120
DEFAULT_SHELL_TIMEOUT_S = 30
MAX_PROCESS_LIST = 500
MAX_EDIT_REPLACEMENTS = 1_000
MAX_GLOB_DEPTH = 12

# ---------------------------------------------------------------------------
# Allowed roots
# ---------------------------------------------------------------------------

DEFAULT_USER = r"C:\Users\Zrald"
DEFAULT_ALLOWED_ROOTS: tuple[str, ...] = (
    os.path.join(DEFAULT_USER, "GeraldWork"),
    os.path.join(DEFAULT_USER, "Desktop"),
    os.path.join(DEFAULT_USER, "Documents"),
    os.path.join(DEFAULT_USER, "Downloads"),
    os.path.join(DEFAULT_USER, "Gerald-ai"),
)

ENV_ALLOWED_ROOTS = "GERALD_ALLOWED_ROOTS"
ENV_AUDIT_LOG = "GERALD_AUDIT_LOG"
ENV_AUDIT_DISABLE = "GERALD_AUDIT_DISABLE"
ENV_SCREENSHOT_DIR = "GERALD_SCREENSHOT_DIR"
ENV_SHELL_TIMEOUT = "GERALD_SHELL_TIMEOUT_S"

# --- browser bridge ---------------------------------------------------------
# The bridge is a loopback-only WebSocket service the MV3 browser extension
# connects to.  Nothing here may ever appear in tool output or the audit log.
ENV_BROWSER_PORT = "GERALD_BROWSER_PORT"
ENV_BROWSER_TOKEN_FILE = "GERALD_BROWSER_TOKEN_FILE"
ENV_BROWSER_DISABLE = "GERALD_BROWSER_DISABLE"
ENV_BROWSER_ALLOW_EVAL = "GERALD_BROWSER_ALLOW_EVAL"
ENV_BROWSER_SEARCH_URL = "GERALD_BROWSER_SEARCH_URL"
ENV_BROWSER_MAX_TEXT = "GERALD_BROWSER_MAX_TEXT"
#: Which browser Gerald drives: ``current`` (the user's own browser with the
#: Gerald extension installed) or ``managed`` (Gerald's dedicated CDP profile).
ENV_BROWSER_TARGET = "GERALD_BROWSER_TARGET"
#: Silent browser operation (no focus/screen theft).  ON by default; only an
#: explicit false-y token (``0``/``false``/``no``/``off``) turns it off.
ENV_BROWSER_SILENT = "GERALD_BROWSER_SILENT"
# --- browser auto-pair (managed profile + CDP extension loading) -------------
ENV_BROWSER_AUTO_PAIR = "GERALD_BROWSER_AUTO_PAIR"
ENV_BROWSER_PROFILE_DIR = "GERALD_BROWSER_PROFILE_DIR"
ENV_BROWSER_CDP_PORT = "GERALD_BROWSER_CDP_PORT"
ENV_BROWSER_EXTENSION_DIR = "GERALD_BROWSER_EXTENSION_DIR"
ENV_BROWSER_EXECUTABLE = "GERALD_BROWSER_EXECUTABLE"
ENV_BROWSER_AUTO_PAIR_TIMEOUT_S = "GERALD_BROWSER_AUTO_PAIR_TIMEOUT_S"
ENV_BROWSER_PAIR_LOG = "GERALD_BROWSER_PAIR_LOG"
#: One-time setup assistant: when current-browser mode ends with
#: ``current_browser_not_paired``, Gerald opens a local step-by-step guide, the
#: browser's extensions page and the bridge token file.  ``0/false/no/off``
#: disables only the automatic opening; an explicit ``browser_setup`` call
#: still works.
ENV_BROWSER_SETUP_ASSIST = "GERALD_BROWSER_SETUP_ASSIST"

# --- daily memory / context folder -----------------------------------------
ENV_CONTEXT_DIR = "GERALD_CONTEXT_DIR"

#: The bridge is loopback-only by construction; there is no host override.
BROWSER_HOST = "127.0.0.1"
DEFAULT_BROWSER_PORT = 43839
#: Sentinel meaning "let the extension use the browser's own default search
#: provider" (``chrome.search.query``): no ``url`` param is sent to the
#: extension, so the user's configured Google/provider handles the query.
DEFAULT_BROWSER_SEARCH_URL = "browser-default"
#: Accepted aliases for :data:`DEFAULT_BROWSER_SEARCH_URL` (lower-cased).
BROWSER_SEARCH_DEFAULT_ALIASES: frozenset[str] = frozenset(
    {"browser-default", "default", "chrome-default", "browser_default"}
)
DEFAULT_BROWSER_MAX_TEXT = 20_000
MAX_BROWSER_MAX_TEXT = 60_000
MIN_BROWSER_MAX_TEXT = 500

#: Default daily context folder name under the user's Documents folder.
DEFAULT_CONTEXT_DIRNAME = "Gerald Context"

# --- browser auto-pair ------------------------------------------------------
#: Loopback CDP port used for the Gerald-managed browser profile.
DEFAULT_BROWSER_CDP_PORT = 9222
#: How many consecutive loopback ports may be probed when 9222 is taken by a
#: browser that is NOT Gerald's managed profile.
BROWSER_CDP_PORT_SPAN = 16
#: Bounds for the whole auto-pair attempt.  The default equals the maximum:
#: a cold first launch of the managed profile on Windows regularly needs 20+
#: seconds before Chrome's DevTools endpoint answers.
DEFAULT_BROWSER_AUTO_PAIR_TIMEOUT_S = 30
MIN_BROWSER_AUTO_PAIR_TIMEOUT_S = 5
MAX_BROWSER_AUTO_PAIR_TIMEOUT_S = 30
# --- browser target ---------------------------------------------------------
#: Drive the user's current/default browser through the installed Gerald
#: extension (no separate Gerald-managed profile is ever created).
BROWSER_TARGET_CURRENT = "current"
#: Explicit fallback: launch Gerald's dedicated managed profile over loopback
#: CDP and load/seed the extension there.
BROWSER_TARGET_MANAGED = "managed"
DEFAULT_BROWSER_TARGET = BROWSER_TARGET_CURRENT
BROWSER_TARGETS: tuple[str, ...] = (BROWSER_TARGET_CURRENT, BROWSER_TARGET_MANAGED)


def normalize_browser_target(value: object) -> str:
    """Case-insensitive browser target; unknown/missing values -> ``current``."""
    candidate = str(value or "").strip().lower()
    if candidate in BROWSER_TARGETS:
        return candidate
    return DEFAULT_BROWSER_TARGET


def is_default_browser_search_url(value: object) -> bool:
    """True when *value* selects the browser's own default search provider."""
    candidate = str(value or "").strip().lower()
    return candidate in BROWSER_SEARCH_DEFAULT_ALIASES


#: Folder name (under ``%LOCALAPPDATA%\\Gerald``) of the managed browser profile.
DEFAULT_BROWSER_PROFILE_DIRNAME = "browser-profile"
#: Folder name of the packaged copy of the extension.
DEFAULT_BROWSER_EXTENSION_DIRNAME = "browser_extension"
#: File name of the token-safe auto-pair diagnostic log (under the audit dir).
DEFAULT_BROWSER_PAIR_LOG_NAME = "browser_autopair.jsonl"
#: File name of the one-time setup guide written under the browser bridge state
#: directory (``%LOCALAPPDATA%/Gerald/browser_bridge/setup.html``).  It is a
#: deterministic, token-free local page that lives outside the allowed roots.
DEFAULT_BROWSER_SETUP_GUIDE_NAME = "setup.html"


def default_browser_profile_dir(env: Mapping[str, str] | None = None) -> str:
    """Dedicated Gerald-managed browser profile directory.

    Never the user's normal browser profile: auto-pair only ever launches a
    browser with ``--user-data-dir=<this path>``.
    """
    env = os.environ if env is None else env
    base = (env.get("LOCALAPPDATA") or "").strip()
    if not base:
        base = os.path.join(os.path.expanduser("~"), ".gerald")
    return os.path.join(base, "Gerald", DEFAULT_BROWSER_PROFILE_DIRNAME)


def _is_extension_dir(path: str) -> bool:
    return bool(path) and os.path.isfile(os.path.join(path, "manifest.json"))


def default_browser_extension_dir(
    env: Mapping[str, str] | None = None,
    *,
    cwd: str | None = None,
) -> str | None:
    """Locate the unpacked ``browser_extension`` folder (``manifest.json``).

    Search order: explicit env override, source checkout and daemon cwd (both
    relative to the package), then the packaged ``data/browser_extension`` copy
    shipped next to the Gerald executable.  Returns ``None`` when nothing is
    found (the caller reports ``extension_not_found``).
    """
    env = os.environ if env is None else env
    override = (env.get(ENV_BROWSER_EXTENSION_DIR) or "").strip().strip('"')
    if override:
        # An explicit override is authoritative: never silently fall back.
        return os.path.abspath(override) if _is_extension_dir(override) else None

    cwd = os.path.abspath(cwd or os.getcwd())
    package_dir = os.path.dirname(os.path.abspath(__file__))  # tools/gerald_tools
    tools_dir = os.path.dirname(package_dir)  # tools
    search: list[str] = []

    # 1. Source checkout layout: <repo>/tools/gerald_tools/policy.py -> <repo>.
    search.append(os.path.join(os.path.dirname(tools_dir), DEFAULT_BROWSER_EXTENSION_DIRNAME))
    # 2. Cwd and its parents (daemon launched from the repo root or tools/).
    search.append(os.path.join(cwd, DEFAULT_BROWSER_EXTENSION_DIRNAME))
    search.append(
        os.path.join(cwd, "..", DEFAULT_BROWSER_EXTENSION_DIRNAME)
    )
    # 3. Packaged layout: <app>/data/browser_extension next to the executable.
    search.append(os.path.join(tools_dir, "..", "data", DEFAULT_BROWSER_EXTENSION_DIRNAME))
    try:
        exe_dir = os.path.dirname(os.path.abspath(sys.executable))
        search.append(os.path.join(exe_dir, "data", DEFAULT_BROWSER_EXTENSION_DIRNAME))
        search.append(os.path.join(exe_dir, "..", "data", DEFAULT_BROWSER_EXTENSION_DIRNAME))
    except Exception:  # pragma: no cover - defensive
        pass
    for candidate in search:
        candidate = os.path.abspath(candidate)
        if _is_extension_dir(candidate):
            return candidate
    return None


def default_browser_token_file(env: Mapping[str, str] | None = None) -> str:
    """User-local path of the browser bridge pairing token file."""
    env = os.environ if env is None else env
    base = (env.get("LOCALAPPDATA") or "").strip()
    if not base:
        base = os.path.join(os.path.expanduser("~"), ".gerald")
    return os.path.join(base, "Gerald", "browser_bridge", "token.txt")


def default_browser_setup_guide_path(
    env: Mapping[str, str] | None = None,
    *,
    token_file: str | None = None,
) -> str:
    """Deterministic path of the one-time browser setup guide (``setup.html``).

    Lives next to the bridge token file (``browser_bridge`` state directory)
    and therefore OUTSIDE the MCP allowed roots: the guide is written and
    opened by Gerald itself, never through the filesystem tools.
    """
    if token_file:
        base = os.path.dirname(os.path.abspath(token_file))
    else:
        base = os.path.dirname(default_browser_token_file(env))
    return os.path.join(base, DEFAULT_BROWSER_SETUP_GUIDE_NAME)


def default_browser_pair_log_path(env: Mapping[str, str] | None = None) -> str:
    """Default path of the auto-pair diagnostic log.

    Lives next to the tool audit log under ``<LOCALAPPDATA>/Gerald/audit`` so
    the two files can be inspected together.  It never contains the pairing
    token or any ``geraldSettings`` payload.
    """
    env = os.environ if env is None else env
    base = (env.get("LOCALAPPDATA") or "").strip()
    if not base:
        base = os.path.join(os.path.expanduser("~"), ".gerald")
    return os.path.join(base, "Gerald", "audit", DEFAULT_BROWSER_PAIR_LOG_NAME)


def default_context_dir(env: Mapping[str, str] | None = None) -> str:
    """Resolved default Gerald context folder (``Documents/Gerald Context``)."""
    env = os.environ if env is None else env
    home = (env.get("USERPROFILE") or "").strip() or os.path.expanduser("~")
    return os.path.join(home, "Documents", DEFAULT_CONTEXT_DIRNAME)


def _env_flag(env: Mapping[str, str], name: str) -> bool:
    return str(env.get(name, "")).strip().lower() in {"1", "true", "yes", "on"}


class PolicyError(Exception):
    """Raised when an operation violates the Gerald safety policy."""

    def __init__(self, code: str, message: str) -> None:
        super().__init__(message)
        self.code = code
        self.message = message


def _norm_key(value: str) -> str:
    """Case/separator-normalised key for Windows path comparisons."""
    return os.path.normcase(os.path.normpath(os.path.abspath(value)))


# ---------------------------------------------------------------------------
# Protected paths (never readable/writable through the tools)
# ---------------------------------------------------------------------------

_PROTECTED_SEGMENTS = {
    ".git",
    ".ssh",
    ".gnupg",
    ".aws",
    ".azure",
    ".kube",
    ".docker",
    "windows",
    "system32",
    "syswow64",
    "program files",
    "program files (x86)",
    "programdata",
    "$recycle.bin",
    "system volume information",
    "boot",
    "recovery",
}

# Explicit full prefixes that are blocked even if they appear inside an
# allowed root (credential stores, browser profiles, etc.).
_PROTECTED_PATH_SUFFIXES: tuple[str, ...] = (
    os.path.join("appdata", "roaming", "microsoft", "credentials"),
    os.path.join("appdata", "local", "microsoft", "credentials"),
    os.path.join("appdata", "local", "google", "chrome", "user data"),
    os.path.join("appdata", "roaming", "mozilla", "firefox"),
    os.path.join("appdata", "local", "microsoft", "windows", "inetcache"),
)

_PROTECTED_FILENAMES = {
    "id_rsa",
    "id_rsa.pub",
    "id_ed25519",
    "id_ed25519.pub",
    "id_dsa",
    "id_ecdsa",
    ".netrc",
    ".npmrc",
    ".pypirc",
    "credentials",
    "credentials.json",
    "secrets.json",
    "shadow",
    "sam",
    "system",
}

_PROTECTED_RE = re.compile(
    r"^(?:ntuser\.dat|usrclass\.dat|desktop\.ini|bootmgr|pagefile\.sys|swapfile\.sys|hiberfil\.sys|ntuser\.ini)$",
    re.IGNORECASE,
)

# ---------------------------------------------------------------------------
# Secret redaction
# ---------------------------------------------------------------------------

SECRET_PATTERNS: tuple[tuple[re.Pattern[str], str], ...] = (
    (re.compile(r"(?i)\b(password|passwd|pwd|secret|token|apikey|api_key|access_key)\s*[:=]\s*\S+"), r"\1=***"),
    (re.compile(r"(?i)\b(?:sk|pk|rk)-[A-Za-z0-9_-]{8,}\b"), "***"),
    (re.compile(r"(?i)\bgh[pousr]_[A-Za-z0-9]{10,}\b"), "***"),
    (re.compile(r"(?i)\b[A-Za-z0-9_-]{24,}\.[A-Za-z0-9_-]{6,}\.[A-Za-z0-9_-]{20,}\b"), "***"),
    (re.compile(r"(?i)\b[A-Fa-f0-9]{32,}\b"), "***"),
    (re.compile(r"(?i)\bBearer\s+[A-Za-z0-9._-]{10,}\b"), "Bearer ***"),
)

_SECRET_ARG_NAMES = frozenset(
    {
        "password",
        "passwd",
        "pwd",
        "secret",
        "token",
        "apikey",
        "api_key",
        "access_key",
        "client_secret",
        "private_key",
        "authorization",
        "cookie",
        "credential",
        "credentials",
    }
)


def redact_text(text: str) -> str:
    """Best-effort redaction of secrets in free-form text."""
    if not isinstance(text, str):
        text = str(text)
    for pattern, repl in SECRET_PATTERNS:
        text = pattern.sub(repl, text)
    return text


def redact_arguments(arguments: Mapping[str, object]) -> dict[str, object]:
    """Return a JSON-safe copy of tool arguments with secret values masked."""
    redacted: dict[str, object] = {}
    for key, value in arguments.items():
        lk = str(key).lower()
        if lk in _SECRET_ARG_NAMES:
            redacted[key] = "***"
        elif isinstance(value, str):
            redacted[key] = redact_text(value)
        elif isinstance(value, (int, float, bool)) or value is None:
            redacted[key] = value
        elif isinstance(value, (list, tuple)):
            redacted[key] = [
                "***"
                if isinstance(item, str) and any(p.search(item) for p, _ in SECRET_PATTERNS)
                else item
                for item in value
            ]
        elif isinstance(value, Mapping):
            redacted[key] = redact_arguments(value)
        else:
            redacted[key] = str(value)
    return redacted


# ---------------------------------------------------------------------------
# Shell safety
# ---------------------------------------------------------------------------

# Commands that are never allowed, regardless of arguments.  Matched against
# the lower-cased, whitespace-collapsed command line.
DENY_COMMAND_PATTERNS: tuple[re.Pattern[str], ...] = tuple(
    re.compile(pattern, re.IGNORECASE)
    for pattern in (
        r"\brm\s+-rf\b",
        r"\brm\s+-fr\b",
        r"\bdel\s+/[sfq]\b",
        r"\brd\s+/s\b",
        r"\brmdir\s+/s\b",
        r"\bformat\b",
        r"\bdiskpart\b",
        r"\bmkfs\b",
        r"\bbcdedit\b",
        r"\bshutdown\b",
        r"\brestart-computer\b",
        r"\bstop-computer\b",
        r"\breg\s+delete\b",
        r"\breg\s+add\b",
        r"\bnet\s+user\b",
        r"\bnet\s+localgroup\b",
        r"\bnet\s+share\b",
        r"\btakeown\b",
        r"\bicacls\b",
        r"\bcacls\b",
        r"\bvssadmin\b",
        r"\bwbadmin\b",
        r"\bsfc\b",
        r"\bdism\b",
        r"\bchkdsk\b",
        r"\battrib\s+.*-s\b",
        r"\bsetx\b",
        r"\bschtasks\b",
        r"\bsc\s+(?:delete|stop|config)\b",
        r"\bwmic\b.*\b(?:delete|call)\b",
        r"\buninstall\b",
        r"\bpowershell\b.*-(?:enc|encodedcommand)\b",
        r"\bpwsh\b.*-(?:enc|encodedcommand)\b",
        r"\bcmd\s*/\s*c\s+.*\b(?:format|diskpart|bcdedit|shutdown)\b",
        r"\bmshta\b",
        r"\bcertutil\b.*-(?:urlcache|decode)\b",
        r"\bbitsadmin\b",
        r"\bcurl\b.*\|\s*(?:sh|bash|cmd|powershell)\b",
        r"\bwget\b.*\|\s*(?:sh|bash)\b",
        r"\bpython\b.*\b(?:os\.remove|shutil\.rmtree)\b",
    )
)

# Prefixes (exe / verb) that we refuse outright because they are destructive
# or system-modifying no matter what arguments they carry.
DENY_EXECUTABLES = frozenset(
    {
        "format",
        "diskpart",
        "fdisk",
        "mkfs",
        "bcdedit",
        "shutdown",
        "restart-computer",
        "stop-computer",
        "reg",
        "takeown",
        "icacls",
        "cacls",
        "vssadmin",
        "wbadmin",
        "sfc",
        "dism",
        "chkdsk",
        "setx",
        "schtasks",
        "mshta",
        "bitsadmin",
        "attrib",
    }
)

# Environment variables scrubbed from child processes.
ENV_ALLOWLIST_PREFIXES: tuple[str, ...] = (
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
    "PROCESSOR_IDENTIFIER",
    "NUMBER_OF_PROCESSORS",
    "OS",
    "LANG",
    "LC_ALL",
    "PYTHONIOENCODING",
    "PYTHONUTF8",
)

ENV_DENY_SUBSTRINGS: tuple[str, ...] = ("token", "secret", "password", "passwd", "apikey", "api_key", "key", "auth", "cookie", "credential")

DEFAULT_SHELL_TIMEOUT = DEFAULT_SHELL_TIMEOUT_S


def _scrub_env(env: Mapping[str, str]) -> dict[str, str]:
    """Filter an environment down to safe, allowlisted variables only."""
    clean: dict[str, str] = {}
    for key, value in env.items():
        upper = key.upper()
        if upper in ENV_DENY_SUBSTRINGS:
            continue
        if any(upper.startswith(prefix) for prefix in ENV_ALLOWLIST_PREFIXES):
            if any(bad in upper for bad in ENV_DENY_SUBSTRINGS):
                continue
            clean[key] = value
    return clean


def validate_command_string(command: str) -> str:
    """Validate and normalise a shell command string.

    Raises PolicyError for denied patterns.  Returns the stripped command.
    """
    if not isinstance(command, str) or not command.strip():
        raise PolicyError("invalid_argument", "command must be a non-empty string")
    if "\x00" in command:
        raise PolicyError("invalid_argument", "command contains a NUL byte")
    if len(command) > 8_000:
        raise PolicyError("command_too_long", "command exceeds 8000 characters")
    normalised = re.sub(r"\s+", " ", command.strip())
    for pattern in DENY_COMMAND_PATTERNS:
        if pattern.search(normalised):
            raise PolicyError(
                "command_denied",
                f"command matches a denied destructive/system pattern: {pattern.pattern}",
            )
    return command.strip()


def validate_argv(argv: Sequence[str]) -> list[str]:
    """Validate an argv list (shell=False execution)."""
    if not argv:
        raise PolicyError("invalid_argument", "argv must contain at least the executable")
    cleaned: list[str] = []
    for index, item in enumerate(argv):
        if not isinstance(item, str):
            raise PolicyError("invalid_argument", f"argv[{index}] must be a string")
        if "\x00" in item:
            raise PolicyError("invalid_argument", f"argv[{index}] contains a NUL byte")
        if len(item) > 4_000:
            raise PolicyError("argument_too_long", f"argv[{index}] exceeds 4000 characters")
        cleaned.append(item)
    exe = os.path.basename(cleaned[0]).lower()
    if exe.endswith(".exe"):
        exe = exe[:-4]
    if exe in DENY_EXECUTABLES:
        raise PolicyError("command_denied", f"executable is denied by policy: {exe}")
    # Also screen the joined form for embedded destructive strings.
    validate_command_string(" ".join(cleaned))
    return cleaned


# ---------------------------------------------------------------------------
# Configuration object
# ---------------------------------------------------------------------------


@dataclass
class PolicyConfig:
    """Resolved runtime configuration for the Gerald tools."""

    allowed_roots: tuple[str, ...] = field(default_factory=tuple)
    audit_log_path: str | None = None
    audit_enabled: bool = True
    screenshot_dir: str | None = None
    shell_timeout_s: int = DEFAULT_SHELL_TIMEOUT_S

    # ---- browser bridge --------------------------------------------------
    browser_enabled: bool = True
    browser_port: int = DEFAULT_BROWSER_PORT
    browser_token_file: str | None = None
    browser_allow_eval: bool = False
    browser_search_url: str = DEFAULT_BROWSER_SEARCH_URL
    browser_max_text: int = DEFAULT_BROWSER_MAX_TEXT

    # ---- browser target (current browser vs managed profile) --------------
    #: ``current`` (default) drives the user's own browser via the installed
    #: Gerald extension; ``managed`` is the explicit CDP managed-profile
    #: fallback.
    browser_target: str = DEFAULT_BROWSER_TARGET

    # ---- silent browser operation -----------------------------------------
    #: ``True`` (default) keeps browser work off the user's screen/focus:
    #: managed mode launches with ``--headless=new``; current mode routes
    #: agent tabs into one dedicated minimized window with ``active:false``.
    browser_silent: bool = True

    # ---- browser auto-pair (managed profile) ------------------------------
    browser_auto_pair: bool = True
    browser_profile_dir: str | None = None
    browser_cdp_port: int = DEFAULT_BROWSER_CDP_PORT
    browser_extension_dir: str | None = None
    browser_executable: str | None = None
    browser_auto_pair_timeout_s: float = float(DEFAULT_BROWSER_AUTO_PAIR_TIMEOUT_S)
    #: Token-safe JSONL diagnostic log for auto-pair attempts (``None`` = off).
    browser_pair_log_path: str | None = None
    #: One-time setup assistant: open the local guide + extensions page + token
    #: file when current-browser mode finds no paired extension.  Only disables
    #: the *automatic* opening; an explicit ``browser_setup`` call still works.
    browser_setup_assist: bool = True

    # ---- daily memory / context folder ------------------------------------
    context_dir: str | None = None

    # ------------------------------------------------------------------ roots
    @classmethod
    def from_env(cls, env: Mapping[str, str] | None = None) -> "PolicyConfig":
        env = os.environ if env is None else env

        raw_roots = (env.get(ENV_ALLOWED_ROOTS) or "").strip()
        roots: list[str] = []
        if raw_roots:
            for part in raw_roots.split(os.pathsep):
                part = part.strip().strip('"')
                if part:
                    roots.append(part)
        else:
            roots = [str(Path(p)) for p in DEFAULT_ALLOWED_ROOTS]

        audit_disabled = str(env.get(ENV_AUDIT_DISABLE, "")).strip().lower() in {"1", "true", "yes"}
        audit_path = (env.get(ENV_AUDIT_LOG) or "").strip() or None
        if audit_path is None and not audit_disabled:
            base = os.path.join(os.environ.get("LOCALAPPDATA", os.path.expanduser("~")), "Gerald")
            audit_path = os.path.join(base, "audit", "tools_audit.jsonl")

        screenshot_dir = (env.get(ENV_SCREENSHOT_DIR) or "").strip() or None
        if screenshot_dir is None:
            screenshot_dir = os.path.join(os.path.expanduser("~"), "Pictures", "Gerald")

        try:
            timeout = int(env.get(ENV_SHELL_TIMEOUT, str(DEFAULT_SHELL_TIMEOUT_S)))
        except ValueError:
            timeout = DEFAULT_SHELL_TIMEOUT_S
        timeout = max(1, min(timeout, MAX_SHELL_TIMEOUT_S))

        # ---- browser bridge ------------------------------------------------
        browser_enabled = not _env_flag(env, ENV_BROWSER_DISABLE)
        try:
            browser_port = int(env.get(ENV_BROWSER_PORT) or DEFAULT_BROWSER_PORT)
        except ValueError:
            browser_port = DEFAULT_BROWSER_PORT
        if not (1024 <= browser_port <= 65535):
            browser_port = DEFAULT_BROWSER_PORT
        token_file = (env.get(ENV_BROWSER_TOKEN_FILE) or "").strip() or None
        browser_allow_eval = _env_flag(env, ENV_BROWSER_ALLOW_EVAL)
        search_url = (env.get(ENV_BROWSER_SEARCH_URL) or "").strip() or DEFAULT_BROWSER_SEARCH_URL
        try:
            browser_max_text = int(env.get(ENV_BROWSER_MAX_TEXT) or DEFAULT_BROWSER_MAX_TEXT)
        except ValueError:
            browser_max_text = DEFAULT_BROWSER_MAX_TEXT
        browser_max_text = max(MIN_BROWSER_MAX_TEXT, min(browser_max_text, MAX_BROWSER_MAX_TEXT))
        # Browser target: the user's current/default browser unless the user
        # explicitly opts into the Gerald-managed profile fallback.
        browser_target = normalize_browser_target(env.get(ENV_BROWSER_TARGET))
        # Silent browser operation: ON by default (the user asked for browser
        # work that never steals focus); only an explicit false-y token disables.
        silent_raw = str(env.get(ENV_BROWSER_SILENT, "")).strip().lower()
        browser_silent = silent_raw not in {"0", "false", "no", "off"}

        # ---- browser auto-pair (managed profile) ---------------------------
        # Enabled by default; only an explicit false-y token disables it.
        auto_pair_raw = str(env.get(ENV_BROWSER_AUTO_PAIR, "")).strip().lower()
        browser_auto_pair = auto_pair_raw not in {"0", "false", "no", "off"}
        # Setup assistant: same false-y token rule; default on.
        setup_raw = str(env.get(ENV_BROWSER_SETUP_ASSIST, "")).strip().lower()
        browser_setup_assist = setup_raw not in {"0", "false", "no", "off"}
        profile_dir = (env.get(ENV_BROWSER_PROFILE_DIR) or "").strip().strip('"') or None
        if profile_dir is None:
            profile_dir = default_browser_profile_dir(env)
        try:
            cdp_port = int(env.get(ENV_BROWSER_CDP_PORT) or DEFAULT_BROWSER_CDP_PORT)
        except ValueError:
            cdp_port = DEFAULT_BROWSER_CDP_PORT
        if not (1024 <= cdp_port <= 65535):
            cdp_port = DEFAULT_BROWSER_CDP_PORT
        extension_dir = (env.get(ENV_BROWSER_EXTENSION_DIR) or "").strip().strip('"') or None
        executable = (env.get(ENV_BROWSER_EXECUTABLE) or "").strip().strip('"') or None
        try:
            auto_pair_timeout = float(
                env.get(ENV_BROWSER_AUTO_PAIR_TIMEOUT_S) or DEFAULT_BROWSER_AUTO_PAIR_TIMEOUT_S
            )
        except ValueError:
            auto_pair_timeout = float(DEFAULT_BROWSER_AUTO_PAIR_TIMEOUT_S)
        auto_pair_timeout = max(
            float(MIN_BROWSER_AUTO_PAIR_TIMEOUT_S),
            min(auto_pair_timeout, float(MAX_BROWSER_AUTO_PAIR_TIMEOUT_S)),
        )
        # Auto-pair diagnostics: explicit path wins; otherwise the default file
        # under the audit folder unless audit logging is disabled.
        pair_log_path = (env.get(ENV_BROWSER_PAIR_LOG) or "").strip().strip('"') or None
        if pair_log_path is None and not audit_disabled:
            pair_log_path = default_browser_pair_log_path(env)

        # ---- daily memory / context folder ---------------------------------
        context_dir = (env.get(ENV_CONTEXT_DIR) or "").strip() or None
        if context_dir is None:
            context_dir = default_context_dir(env)

        return cls(
            allowed_roots=tuple(roots),
            audit_log_path=audit_path,
            audit_enabled=not audit_disabled,
            screenshot_dir=screenshot_dir,
            shell_timeout_s=timeout,
            browser_enabled=browser_enabled,
            browser_port=browser_port,
            browser_token_file=token_file,
            browser_allow_eval=browser_allow_eval,
            browser_search_url=search_url,
            browser_max_text=browser_max_text,
            browser_target=browser_target,
            browser_silent=browser_silent,
            browser_auto_pair=browser_auto_pair,
            browser_profile_dir=profile_dir,
            browser_cdp_port=cdp_port,
            browser_extension_dir=extension_dir,
            browser_executable=executable,
            browser_auto_pair_timeout_s=auto_pair_timeout,
            browser_pair_log_path=pair_log_path,
            browser_setup_assist=browser_setup_assist,
            context_dir=context_dir,
        )

    def resolved_roots(self) -> tuple[str, ...]:
        """Realpath-resolved, existing allowed roots (missing roots are ignored)."""
        resolved: list[str] = []
        seen: set[str] = set()
        for root in self.allowed_roots:
            if not root:
                continue
            try:
                real = os.path.realpath(root)
            except OSError:
                continue
            if not os.path.isdir(real):
                continue
            key = _norm_key(real)
            if key in seen:
                continue
            seen.add(key)
            resolved.append(real)
        return tuple(resolved)

    # ------------------------------------------------------------- redaction
    @staticmethod
    def redact(value: object) -> object:
        if isinstance(value, str):
            return redact_text(value)
        if isinstance(value, Mapping):
            return redact_arguments(value)
        return value

    # ---------------------------------------------------------------- paths
    def is_under_allowed_root(self, canonical: str) -> bool:
        key = _norm_key(canonical)
        for root in self.resolved_roots():
            root_key = _norm_key(root)
            if key == root_key or key.startswith(root_key + os.sep):
                return True
        return False

    def _check_protected(self, canonical: str) -> None:
        """Reject system/credential/.git paths anywhere in the canonical path."""
        parts = [p for p in re.split(r"[\\/]+", canonical) if p]
        lowered = [p.lower() for p in parts]
        for seg in lowered:
            if seg in _PROTECTED_SEGMENTS:
                # Your own Gerald work roots never legitimately contain these.
                raise PolicyError(
                    "path_protected",
                    f"access to protected path segment '{seg}' is not allowed",
                )
        name = lowered[-1] if lowered else ""
        if name in _PROTECTED_FILENAMES or _PROTECTED_RE.match(parts[-1] if parts else ""):
            raise PolicyError("path_protected", f"access to protected file '{name}' is not allowed")
        norm = _norm_key(canonical)
        for suffix in _PROTECTED_PATH_SUFFIXES:
            if (_norm_key(os.path.join(DEFAULT_USER, suffix))) in norm:
                raise PolicyError("path_protected", "access to credential/browser profile path is not allowed")

    def resolve_path(
        self,
        path: str,
        *,
        must_exist: bool = False,
        allow_missing_leaf: bool = False,
        expect: str | None = None,  # "file" | "dir" | None
    ) -> str:
        """Resolve *path* and enforce confinement.

        - Rejects relative paths (ambiguous cwd) and NUL bytes.
        - Canonicalises with ``os.path.realpath`` so symlinks/junctions that
          escape an allowed root are rejected.
        - Rejects protected system/credential/.git paths.
        - Fail-closed if the path is not inside an allowed root.
        """
        if not isinstance(path, str) or not path.strip():
            raise PolicyError("invalid_argument", "path must be a non-empty string")
        if "\x00" in path:
            raise PolicyError("invalid_argument", "path contains a NUL byte")
        path = path.strip()
        if not os.path.isabs(path):
            raise PolicyError("path_not_absolute", "path must be an absolute path")
        # Prefer the Windows extended-length form for very long paths is not
        # needed here; plain absolute paths are enough.

        candidate_real = os.path.realpath(path)

        # Even if the leaf does not exist yet, check the nearest existing
        # ancestor to catch symlink/junction escapes before creating anything.
        if not os.path.exists(candidate_real):
            if must_exist:
                raise PolicyError("path_not_found", f"path does not exist: {candidate_real}")
            if not allow_missing_leaf:
                raise PolicyError("path_not_found", f"path does not exist: {candidate_real}")

        # Must live under an allowed root.
        if not self.is_under_allowed_root(candidate_real):
            raise PolicyError(
                "path_not_allowed",
                f"path is outside the allowed roots: {candidate_real}",
            )

        # Must not touch protected segments/files.
        self._check_protected(candidate_real)

        # Optional existence/type checks.
        if os.path.exists(candidate_real):
            if expect == "file" and not os.path.isfile(candidate_real):
                raise PolicyError("not_a_file", f"path is not a regular file: {candidate_real}")
            if expect == "dir" and not os.path.isdir(candidate_real):
                raise PolicyError("not_a_directory", f"path is not a directory: {candidate_real}")

        return candidate_real

    def require_allowed_dir(self, path: str) -> str:
        """Resolve an existing directory that MUST be inside an allowed root."""
        return self.resolve_path(path, must_exist=True, expect="dir")

    # ------------------------------------------------------------- browser
    def browser_token_path(self) -> str:
        """Absolute path of the browser bridge pairing token file.

        The token file lives OUTSIDE the allowed roots on purpose: the MCP
        tool surface must never be able to read or write it.
        """
        return self.browser_token_file or default_browser_token_file()

    # ------------------------------------------------------- browser target
    def effective_browser_target(self) -> str:
        """Normalised browser target (``current`` or ``managed``)."""
        return normalize_browser_target(self.browser_target)

    def uses_current_browser(self) -> bool:
        """True when Gerald drives the user's own browser (the default)."""
        return self.effective_browser_target() == BROWSER_TARGET_CURRENT

    # ------------------------------------------------------- browser auto-pair
    def browser_profile_path(self) -> str:
        """Absolute path of the dedicated Gerald-managed browser profile."""
        return os.path.abspath(
            self.browser_profile_dir or default_browser_profile_dir()
        )

    def browser_extension_path(self) -> str | None:
        """Absolute path of the unpacked extension folder (``None`` if missing)."""
        if self.browser_extension_dir:
            resolved = os.path.abspath(self.browser_extension_dir)
            return resolved if _is_extension_dir(resolved) else None
        found = default_browser_extension_dir()
        return os.path.abspath(found) if found else None

    def browser_pair_log(self) -> str | None:
        """Absolute path of the auto-pair diagnostic log (``None`` = disabled)."""
        configured = self.browser_pair_log_path
        if configured is None:
            return None
        configured = str(configured).strip()
        return os.path.abspath(configured) if configured else None

    def browser_setup_guide(self) -> str:
        """Deterministic path of the token-free one-time setup guide."""
        token_file = None
        try:
            token_file = self.browser_token_path()
        except Exception:
            token_file = None
        return default_browser_setup_guide_path(token_file=token_file)

    def browser_auto_pair_timeout(self) -> float:
        """Bounded auto-pair timeout (clamped 5..30s)."""
        try:
            value = float(self.browser_auto_pair_timeout_s)
        except (TypeError, ValueError):
            value = float(DEFAULT_BROWSER_AUTO_PAIR_TIMEOUT_S)
        return max(
            float(MIN_BROWSER_AUTO_PAIR_TIMEOUT_S),
            min(value, float(MAX_BROWSER_AUTO_PAIR_TIMEOUT_S)),
        )

    def browser_cdp_ports(self, span: int | None = None) -> tuple[int, ...]:
        """Candidate loopback CDP ports starting at the configured one."""
        try:
            start = int(self.browser_cdp_port)
        except (TypeError, ValueError):
            start = DEFAULT_BROWSER_CDP_PORT
        if not (1024 <= start <= 65535):
            start = DEFAULT_BROWSER_CDP_PORT
        count = max(1, min(int(span if span is not None else BROWSER_CDP_PORT_SPAN), 64))
        return tuple(
            port for port in range(start, min(start + count, 65536))
        )

    # -------------------------------------------------------------- memory
    def resolved_context_dir(self) -> str:
        """Configured Gerald context folder (not yet policy-checked)."""
        return self.context_dir or default_context_dir()

    # -------------------------------------------------------------- process
    @staticmethod
    def scrub_env(env: Mapping[str, str]) -> dict[str, str]:
        """Public wrapper around the allowlist environment filter."""
        return _scrub_env(env)

    @staticmethod
    def safe_env(extra: Mapping[str, str] | None = None) -> dict[str, str]:
        clean = _scrub_env(os.environ)
        if extra:
            for key, value in extra.items():
                if key.upper() in ENV_DENY_SUBSTRINGS:
                    continue
                clean[key] = str(value)
        clean.setdefault("PYTHONIOENCODING", "utf-8")
        clean.setdefault("PYTHONUTF8", "1")
        return clean


# ---------------------------------------------------------------------------
# Tool policy groups (mirror of lib/agent/tool_policy.dart)
# ---------------------------------------------------------------------------
#
#: Reads only — polls, observes, mutates nothing.  Auto-allowed.
POLICY_GROUP_READ_ONLY = "read_only"
#: Writes a PNG into an allowed root, mutating nothing else.
POLICY_GROUP_SCREENSHOT = "screenshot"
#: Requires an explicit user approval card (model-authored code / macros).
POLICY_GROUP_APPROVAL_GATED = "approval_gated"
#: Allow-by-default; any per-call ``approval_required`` comes from the macro.
POLICY_GROUP_DEFAULT = "default"

#: ONE constant for every toolforge tool that must never run unapproved:
#: ``toolforge_record`` references this instead of copying a literal so the
#: two can never drift apart.
TOOLFORGE_APPROVAL_GROUP = POLICY_GROUP_APPROVAL_GATED

#: Group -> member tool names.  Every canonical tool appears in exactly one
#: group (drift-guarded by ``tools/tests/test_catalog_count.py``).
TOOL_POLICY_GROUPS: dict[str, tuple[str, ...]] = {
    POLICY_GROUP_READ_ONLY: (
        "browser_observe",
        "browser_wait_for",
        "browser_wait_state",
        "desktop_observe",
        "desktop_wait_state",
    ),
    POLICY_GROUP_SCREENSHOT: (
        "screen_screenshot",
        "screen_marks",
    ),
    POLICY_GROUP_APPROVAL_GATED: (
        "toolforge_create",
        "toolforge_record",
    ),
    POLICY_GROUP_DEFAULT: (
        "toolforge_replay",
        # Window mutators resolve here via the default (allow-by-default at the
        # daemon level; the Flutter app gates them as high risk).  Listed so
        # the window-control family stays greppable next to win_move_resize /
        # win_snap / desktop_arrange.
        "win_focus",
        "win_close",
        "win_move_resize",
        "win_show_state",
        "win_snap",
        "win_move_to_monitor",
        "desktop_arrange",
    ),
}


def tool_policy_group(tool: str) -> str:
    """Policy group for *tool* (``default`` when unlisted)."""
    name = str(tool or "")
    for group, members in TOOL_POLICY_GROUPS.items():
        if name in members:
            return group
    return POLICY_GROUP_DEFAULT


__all__ = [
    "POLICY_GROUP_READ_ONLY",
    "POLICY_GROUP_SCREENSHOT",
    "POLICY_GROUP_APPROVAL_GATED",
    "POLICY_GROUP_DEFAULT",
    "TOOLFORGE_APPROVAL_GROUP",
    "TOOL_POLICY_GROUPS",
    "tool_policy_group",
    "MAX_READ_BYTES",
    "MAX_WRITE_BYTES",
    "MAX_LIST_ENTRIES",
    "MAX_SEARCH_FILE_BYTES",
    "MAX_SEARCH_FILES_SCANNED",
    "MAX_SEARCH_RESULTS",
    "MAX_SEARCH_MATCHES_PER_FILE",
    "MAX_LINE_CHARS",
    "MAX_SHELL_OUTPUT_BYTES",
    "MAX_SHELL_TIMEOUT_S",
    "DEFAULT_SHELL_TIMEOUT_S",
    "MAX_PROCESS_LIST",
    "MAX_EDIT_REPLACEMENTS",
    "MAX_GLOB_DEPTH",
    "DEFAULT_ALLOWED_ROOTS",
    "ENV_ALLOWED_ROOTS",
    "ENV_AUDIT_LOG",
    "ENV_AUDIT_DISABLE",
    "ENV_SCREENSHOT_DIR",
    "ENV_SHELL_TIMEOUT",
    "ENV_BROWSER_PORT",
    "ENV_BROWSER_TOKEN_FILE",
    "ENV_BROWSER_DISABLE",
    "ENV_BROWSER_ALLOW_EVAL",
    "ENV_BROWSER_SEARCH_URL",
    "ENV_BROWSER_MAX_TEXT",
    "ENV_BROWSER_TARGET",
    "ENV_BROWSER_AUTO_PAIR",
    "ENV_BROWSER_PROFILE_DIR",
    "ENV_BROWSER_CDP_PORT",
    "ENV_BROWSER_EXTENSION_DIR",
    "ENV_BROWSER_EXECUTABLE",
    "ENV_BROWSER_AUTO_PAIR_TIMEOUT_S",
    "ENV_BROWSER_PAIR_LOG",
    "ENV_BROWSER_SETUP_ASSIST",
    "ENV_CONTEXT_DIR",
    "BROWSER_HOST",
    "DEFAULT_BROWSER_PORT",
    "DEFAULT_BROWSER_SEARCH_URL",
    "BROWSER_SEARCH_DEFAULT_ALIASES",
    "DEFAULT_BROWSER_MAX_TEXT",
    "MAX_BROWSER_MAX_TEXT",
    "MIN_BROWSER_MAX_TEXT",
    "BROWSER_TARGET_CURRENT",
    "BROWSER_TARGET_MANAGED",
    "DEFAULT_BROWSER_TARGET",
    "BROWSER_TARGETS",
    "normalize_browser_target",
    "is_default_browser_search_url",
    "DEFAULT_CONTEXT_DIRNAME",
    "DEFAULT_BROWSER_CDP_PORT",
    "BROWSER_CDP_PORT_SPAN",
    "DEFAULT_BROWSER_AUTO_PAIR_TIMEOUT_S",
    "MIN_BROWSER_AUTO_PAIR_TIMEOUT_S",
    "MAX_BROWSER_AUTO_PAIR_TIMEOUT_S",
    "DEFAULT_BROWSER_PROFILE_DIRNAME",
    "DEFAULT_BROWSER_EXTENSION_DIRNAME",
    "DEFAULT_BROWSER_PAIR_LOG_NAME",
    "DEFAULT_BROWSER_SETUP_GUIDE_NAME",
    "default_browser_token_file",
    "default_browser_profile_dir",
    "default_browser_extension_dir",
    "default_browser_pair_log_path",
    "default_browser_setup_guide_path",
    "default_context_dir",
    "PolicyError",
    "PolicyConfig",
    "redact_text",
    "redact_arguments",
    "validate_command_string",
    "validate_argv",
    "DENY_COMMAND_PATTERNS",
    "DENY_EXECUTABLES",
    "SECRET_PATTERNS",
    "_norm_key",
    "_scrub_env",
]
