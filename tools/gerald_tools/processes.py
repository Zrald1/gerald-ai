"""Process listing/kill and system information via psutil and platform."""

from __future__ import annotations

import os
import platform
import socket
import sys
import time
from typing import Any

from .policy import MAX_PROCESS_LIST, PolicyError

_PROTECTED_NAMES = {
    "system",
    "system idle process",
    "registry",
    "memory compression",
    "smss.exe",
    "csrss.exe",
    "wininit.exe",
    "winlogon.exe",
    "services.exe",
    "lsass.exe",
    "svchost.exe",
    "dwm.exe",
    "explorer.exe",
}


def _import_psutil():
    try:
        import psutil  # type: ignore
    except Exception as exc:  # pragma: no cover - dependency guard
        raise PolicyError("dependency_missing", "psutil is required for process tools") from exc
    return psutil


def proc_list(config, filter_text: str | None = None, max_results: int = MAX_PROCESS_LIST) -> dict[str, Any]:
    psutil = _import_psutil()
    max_results = max(1, min(int(max_results), MAX_PROCESS_LIST))
    needle = (filter_text or "").strip().lower()
    processes: list[dict[str, Any]] = []
    for proc in psutil.process_iter(["pid", "name", "username", "exe", "create_time"]):
        try:
            info = proc.info
            name = info.get("name") or ""
            if needle and needle not in name.lower() and needle != str(info.get("pid")):
                continue
            create_time = info.get("create_time")
            processes.append(
                {
                    "pid": info.get("pid"),
                    "name": name,
                    "username": info.get("username"),
                    "exe": info.get("exe"),
                    "started": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(create_time)) if create_time else None,
                }
            )
        except (psutil.NoSuchProcess, psutil.AccessDenied, psutil.ZombieProcess):
            continue
        if len(processes) >= max_results:
            break
    processes.sort(key=lambda p: (p["name"] or "").lower())
    return {"processes": processes, "count": len(processes), "filter": filter_text or ""}


def proc_kill(config, pid: int, force: bool = True) -> dict[str, Any]:
    psutil = _import_psutil()
    try:
        pid = int(pid)
    except (TypeError, ValueError) as exc:
        raise PolicyError("invalid_argument", "pid must be an integer") from exc
    if pid <= 0 or pid == os.getpid():
        raise PolicyError("path_protected", f"refusing to kill pid {pid}")
    try:
        proc = psutil.Process(pid)
    except psutil.NoSuchProcess as exc:
        raise PolicyError("process_not_found", f"no such process: {pid}") from exc
    name = (proc.name() or "").lower()
    if name in _PROTECTED_NAMES and pid <= 4:
        raise PolicyError("path_protected", f"refusing to kill protected system process {name} ({pid})")
    try:
        if force:
            proc.kill()
        else:
            proc.terminate()
        proc.wait(timeout=5)
    except psutil.NoSuchProcess:
        pass
    except psutil.AccessDenied as exc:
        raise PolicyError("access_denied", str(exc)) from exc
    except psutil.TimeoutExpired as exc:
        raise PolicyError("timeout", f"process {pid} did not exit in time") from exc
    return {"pid": pid, "name": name, "killed": True, "forced": bool(force)}


def sys_info(config) -> dict[str, Any]:
    info: dict[str, Any] = {
        "platform": platform.system(),
        "release": platform.release(),
        "version": platform.version(),
        "machine": platform.machine(),
        "processor": platform.processor(),
        "python_version": platform.python_version(),
        "hostname": socket.gethostname(),
        "username": os.environ.get("USERNAME") or os.environ.get("USER") or "",
        "cwd": os.getcwd(),
        "home": os.path.expanduser("~"),
        "cpu_count": os.cpu_count(),
        "allowed_roots": list(config.resolved_roots()),
    }
    try:
        import psutil  # type: ignore

        vm = psutil.virtual_memory()
        info["memory"] = {
            "total": vm.total,
            "available": vm.available,
            "percent": vm.percent,
        }
        info["cpu_percent"] = psutil.cpu_percent(interval=0)
        info["process_count"] = len(psutil.pids())
        try:
            disk = psutil.disk_usage(os.path.abspath(os.sep))
            info["disk"] = {"total": disk.total, "free": disk.free, "percent": disk.percent}
        except Exception:
            pass
    except Exception:
        # psutil is optional for sys_info; degrade gracefully.
        info["memory"] = None
    return info


__all__ = ["proc_list", "proc_kill", "sys_info"]
