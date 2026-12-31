"""Guarded shell command execution.

Executions are always launched with ``shell=False``; a command *string* is
executed via ``cmd.exe /d /s /c <string>`` (or ``/bin/sh -c`` on POSIX) so
that the policy check runs on the exact text that will be interpreted.
"""

from __future__ import annotations

import os
import signal
import subprocess
import sys
import time
from typing import Any, Sequence

from .policy import (
    MAX_SHELL_OUTPUT_BYTES,
    MAX_SHELL_TIMEOUT_S,
    PolicyConfig,
    PolicyError,
    validate_argv,
    validate_command_string,
)


def _decode(data: bytes | None) -> tuple[str, bool]:
    if not data:
        return "", False
    truncated = len(data) > MAX_SHELL_OUTPUT_BYTES
    if truncated:
        data = data[:MAX_SHELL_OUTPUT_BYTES]
    try:
        text = data.decode("utf-8")
    except UnicodeDecodeError:
        try:
            text = data.decode("oem")
        except (UnicodeDecodeError, LookupError):
            text = data.decode("latin-1", errors="replace")
    return text, truncated


def _kill_tree(proc: subprocess.Popen) -> None:
    try:
        if os.name == "nt":
            subprocess.run(
                ["taskkill", "/PID", str(proc.pid), "/T", "/F"],
                capture_output=True,
                timeout=10,
                check=False,
            )
        else:
            os.killpg(os.getpgid(proc.pid), signal.SIGKILL)
    except Exception:
        try:
            proc.kill()
        except Exception:
            pass


def shell_run_command(
    config: PolicyConfig,
    command: str | None = None,
    argv: Sequence[str] | None = None,
    cwd: str | None = None,
    timeout_s: int | None = None,
) -> dict[str, Any]:
    """Run a guarded command.

    Provide either ``command`` (a command line interpreted by the system
    shell) or ``argv`` (a program and its arguments, run directly).
    """
    if not command and not argv:
        raise PolicyError("invalid_argument", "provide either 'command' or 'argv'")

    timeout = config.shell_timeout_s if timeout_s is None else int(timeout_s)
    timeout = max(1, min(timeout, MAX_SHELL_TIMEOUT_S))

    workdir: str
    if cwd:
        workdir = config.resolve_path(cwd, must_exist=True, expect="dir")
    else:
        roots = config.resolved_roots()
        if not roots:
            raise PolicyError("no_allowed_root", "no existing allowed root is configured")
        workdir = roots[0]

    if argv:
        launch_argv = validate_argv(list(argv))
        display = " ".join(launch_argv)
    else:
        cleaned = validate_command_string(command or "")
        display = cleaned
        if os.name == "nt":
            comspec = os.environ.get("COMSPEC", r"C:\Windows\System32\cmd.exe")
            launch_argv = [comspec, "/d", "/s", "/c", cleaned]
        else:
            launch_argv = ["/bin/sh", "-c", cleaned]

    env = config.safe_env()
    start = time.monotonic()
    try:
        proc = subprocess.Popen(
            launch_argv,
            cwd=workdir,
            env=env,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            shell=False,
            creationflags=subprocess.CREATE_NEW_PROCESS_GROUP if os.name == "nt" else 0,
            start_new_session=os.name != "nt",
        )
    except OSError as exc:
        raise PolicyError("os_error", f"failed to start process: {exc}") from exc

    timed_out = False
    try:
        stdout_bytes, stderr_bytes = proc.communicate(timeout=timeout)
    except subprocess.TimeoutExpired:
        timed_out = True
        _kill_tree(proc)
        try:
            stdout_bytes, stderr_bytes = proc.communicate(timeout=5)
        except subprocess.TimeoutExpired:
            stdout_bytes, stderr_bytes = b"", b""
    duration_ms = round((time.monotonic() - start) * 1000, 2)

    stdout, out_trunc = _decode(stdout_bytes)
    stderr, err_trunc = _decode(stderr_bytes)
    return {
        "command": display,
        "cwd": workdir,
        "returncode": proc.returncode,
        "timed_out": timed_out,
        "duration_ms": duration_ms,
        "stdout": stdout,
        "stderr": stderr,
        "stdout_truncated": out_trunc,
        "stderr_truncated": err_trunc,
        "shell": "cmd" if os.name == "nt" and not argv else ("argv" if argv else "sh"),
    }


__all__ = ["shell_run_command"]
