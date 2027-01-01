"""Background job control (``shell_start`` / ``shell_jobs`` / ``shell_output``
/ ``shell_wait`` / ``shell_kill``).

Why this exists: ``shell_run_command`` is synchronous — the agent blocks on
every command, so independent work can never overlap.  This module is the
parallelism harness: commands launch in the background and return a job id
immediately, output streams into a bounded tail buffer, and the main agent
monitors progress with the same start/poll/collect discipline it already
uses for delegate_* sub-agents.  Several jobs genuinely run at once — each
is its own process with its own pipes and reader threads.

Honesty contract:
  * A job id proves the process STARTED, nothing more.  ``shell_wait`` /
    ``shell_output`` are the only truth about completion and results.
  * Output capture keeps the LAST bytes (tail), never the whole stream —
    a chatty process cannot exhaust memory.
  * Jobs live in daemon memory: a daemon restart forgets them
    (``job_not_found`` is the honest answer, never a fabricated state).
  * The concurrency cap is real: overflow returns ``job_limit`` instead of
    silently queueing work the user never approved.
"""
from __future__ import annotations

import os
import subprocess
import threading
import time
import uuid
from typing import Any

from .policy import (
    MAX_SHELL_OUTPUT_BYTES,
    PolicyError,
    validate_argv,
    validate_command_string,
)

MAX_CONCURRENT_JOBS = 8
MAX_RETAINED_JOBS = 20
MAX_LABEL_CHARS = 120
MAX_DISPLAY_CHARS = 200
DEFAULT_TIMEOUT_S = 600
MAX_TIMEOUT_S = 3600
TAIL_KEEP_BYTES = MAX_SHELL_OUTPUT_BYTES


def _decode(data: bytes) -> str:
    try:
        return data.decode("utf-8")
    except UnicodeDecodeError:
        try:
            return data.decode("oem")
        except (UnicodeDecodeError, LookupError):
            return data.decode("latin-1", errors="replace")


class _Job:
    def __init__(self, job_id: str, display: str, label: str, timeout_s: int):
        self.id = job_id
        self.display = display
        self.label = label
        self.timeout_s = timeout_s
        self.started_at = time.time()
        self.ended_at: float | None = None
        self.exit_code: int | None = None
        self.timed_out = False
        self.killed = False
        self.launch_error: str | None = None
        self.proc: subprocess.Popen | None = None
        self._stdout = bytearray()
        self._stderr = bytearray()
        self._lock = threading.Lock()

    def append(self, stream: str, data: bytes) -> None:
        if not data:
            return
        with self._lock:
            buf = self._stdout if stream == "stdout" else self._stderr
            buf.extend(data)
            if len(buf) > TAIL_KEEP_BYTES:
                del buf[: len(buf) - TAIL_KEEP_BYTES]

    def tail(self, stream: str) -> str:
        with self._lock:
            buf = self._stdout if stream == "stdout" else self._stderr
            return _decode(bytes(buf))

    def state(self) -> str:
        if self.launch_error is not None:
            return "launch_failed"
        if self.proc is None:
            return "starting"
        if self.exit_code is not None:
            if self.killed:
                return "killed"
            if self.timed_out:
                return "timeout"
            return "exited"
        return "running"


_lock = threading.Lock()
_jobs: dict[str, _Job] = {}
_order: list[str] = []


def _reader(job: _Job, stream_name: str, pipe) -> None:
    try:
        while True:
            chunk = pipe.read(4096)
            if not chunk:
                break
            job.append(stream_name, chunk)
    except (OSError, ValueError):
        pass
    finally:
        try:
            pipe.close()
        except OSError:
            pass


def _kill_tree(proc: subprocess.Popen) -> None:
    try:
        if os.name == "nt":
            subprocess.run(
                ["taskkill", "/F", "/T", "/PID", str(proc.pid)],
                capture_output=True,
                timeout=10,
            )
        else:
            proc.kill()
    except (OSError, subprocess.TimeoutExpired):
        try:
            proc.kill()
        except OSError:
            pass


def _reaper(job: _Job) -> None:
    """Waits for exit, enforces the timeout, stamps terminal state."""
    proc = job.proc
    if proc is None:
        return
    deadline = job.started_at + job.timeout_s
    while True:
        rc = proc.poll()
        if rc is not None:
            job.exit_code = rc
            job.ended_at = time.time()
            return
        if time.time() > deadline:
            job.timed_out = True
            _kill_tree(proc)
            try:
                job.exit_code = proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                job.exit_code = -1
            job.ended_at = time.time()
            return
        time.sleep(0.2)


def _evict() -> None:
    terminal = [
        jid
        for jid in _order
        if jid in _jobs and _jobs[jid].state() not in ("running", "starting")
    ]
    while len(_order) > MAX_RETAINED_JOBS and terminal:
        victim = terminal.pop(0)
        if victim in _order:
            _order.remove(victim)
        _jobs.pop(victim, None)


def _get_job(job_id: Any) -> _Job:
    jid = str(job_id or "").strip()
    job = _jobs.get(jid)
    if job is None:
        raise PolicyError(
            "job_not_found", f"no such job (daemon memory only): {jid!r}"
        )
    return job


def _summary(job: _Job) -> dict[str, Any]:
    now = time.time()
    ended = job.ended_at
    elapsed = (ended if ended else now) - job.started_at
    return {
        "job_id": job.id,
        "label": job.label or None,
        "state": job.state(),
        "exit_code": job.exit_code,
        "timed_out": job.timed_out or None,
        "elapsed_ms": int(elapsed * 1000),
        "command": job.display[:MAX_DISPLAY_CHARS],
        "launch_error": job.launch_error,
    }


def _launch_argv(argv: Any, command: Any) -> tuple[list[str], str]:
    if argv:
        launch = validate_argv(list(argv))
        return launch, " ".join(str(part) for part in launch)
    cleaned = validate_command_string(str(command or ""))
    if os.name == "nt":
        comspec = os.environ.get("COMSPEC", "cmd.exe")
        return [comspec, "/d", "/s", "/c", cleaned], cleaned
    return ["/bin/sh", "-c", cleaned], cleaned


def shell_start(
    config,
    argv: Any = None,
    command: Any = None,
    workdir: str | None = None,
    label: str | None = None,
    timeout_s: int | None = None,
) -> dict[str, Any]:
    """Launch a command in the BACKGROUND and return its job id immediately."""
    launch, display = _launch_argv(argv, command)
    timeout = int(timeout_s or DEFAULT_TIMEOUT_S)
    timeout = max(1, min(timeout, MAX_TIMEOUT_S))
    label_text = str(label or "").strip()[:MAX_LABEL_CHARS]
    with _lock:
        running = sum(
            1 for j in _jobs.values() if j.state() in ("running", "starting")
        )
        if running >= MAX_CONCURRENT_JOBS:
            raise PolicyError(
                "job_limit",
                f"{MAX_CONCURRENT_JOBS} jobs already running; wait or kill one first",
            )
        job_id = uuid.uuid4().hex[:12]
        job = _Job(job_id, display, label_text, timeout)
        _jobs[job_id] = job
        _order.append(job_id)
        _evict()
    cwd = str(workdir) if workdir and os.path.isdir(str(workdir)) else None
    try:
        proc = subprocess.Popen(
            launch,
            cwd=cwd,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            shell=False,
            creationflags=subprocess.CREATE_NEW_PROCESS_GROUP if os.name == "nt" else 0,
            start_new_session=os.name != "nt",
        )
    except OSError as exc:
        job.launch_error = str(exc)
        job.ended_at = time.time()
        return {
            "ok": False,
            "job_id": job_id,
            "state": "launch_failed",
            "error": str(exc),
        }
    job.proc = proc
    threading.Thread(
        target=_reader, args=(job, "stdout", proc.stdout), daemon=True
    ).start()
    threading.Thread(
        target=_reader, args=(job, "stderr", proc.stderr), daemon=True
    ).start()
    threading.Thread(target=_reaper, args=(job,), daemon=True).start()
    return {
        "ok": True,
        "job_id": job_id,
        "state": "running",
        "pid": proc.pid,
        "monitor": "poll with shell_jobs/shell_output, block briefly with shell_wait",
    }


def shell_jobs(config) -> dict[str, Any]:
    """List all known jobs newest-first with state and elapsed time."""
    with _lock:
        jobs = [_summary(_jobs[jid]) for jid in reversed(_order) if jid in _jobs]
    running = sum(1 for j in jobs if j["state"] in ("running", "starting"))
    return {"ok": True, "running": running, "jobs": jobs}


def shell_output(
    config,
    job_id: Any,
    include_stdout: bool = True,
    include_stderr: bool = True,
) -> dict[str, Any]:
    """Read the bounded output tail of one job plus its current state."""
    job = _get_job(job_id)
    out = _summary(job)
    if include_stdout:
        out["stdout_tail"] = job.tail("stdout")
    if include_stderr:
        out["stderr_tail"] = job.tail("stderr")
    out["truncated_note"] = "tails are bounded; only the last bytes are kept"
    return out


def shell_wait(config, job_id: Any, timeout_ms: int = 3000) -> dict[str, Any]:
    """Block briefly until the job reaches a terminal state (bounded)."""
    job = _get_job(job_id)
    timeout_ms = max(100, min(int(timeout_ms), 15000))
    deadline = time.monotonic() + timeout_ms / 1000.0
    while time.monotonic() < deadline:
        if job.state() not in ("running", "starting"):
            break
        time.sleep(0.1)
    out = _summary(job)
    out["stdout_tail"] = job.tail("stdout")
    out["stderr_tail"] = job.tail("stderr")
    return out


def shell_kill(config, job_id: Any) -> dict[str, Any]:
    """Kill a running job's process tree."""
    job = _get_job(job_id)
    if job.state() in ("running", "starting") and job.proc is not None:
        job.killed = True
        _kill_tree(job.proc)
    return _summary(job)


__all__ = ["shell_start", "shell_jobs", "shell_output", "shell_wait", "shell_kill"]
