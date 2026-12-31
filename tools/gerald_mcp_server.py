#!/usr/bin/env python3
"""Gerald computer-tool MCP daemon (stdio entry point).

Launched by Gerald's Flutter app (or any MCP client) as::

    python gerald_mcp_server.py

Speaks newline-delimited JSON-RPC on stdin/stdout via the official Python
MCP SDK's FastMCP server.  All tool functions live in ``gerald_tools/``.

Environment:

* ``GERALD_ALLOWED_ROOTS`` - ``os.pathsep``-separated allowed roots override.
* ``GERALD_AUDIT_LOG``      - JSONL audit log path override.
* ``GERALD_AUDIT_DISABLE``  - set to 1/true to disable audit logging.
* ``GERALD_SCREENSHOT_DIR`` - default screenshot directory override.
* ``GERALD_SHELL_TIMEOUT_S``- default shell timeout (seconds).
* ``GERALD_MCP_LOG_LEVEL``  - FastMCP log level (default WARNING so nothing
  is written to stdout besides JSON-RPC).
"""

from __future__ import annotations

import os
import sys

# Make sure ``gerald_tools`` is importable regardless of the working dir.
_HERE = os.path.dirname(os.path.abspath(__file__))
if _HERE not in sys.path:
    sys.path.insert(0, _HERE)


def main() -> int:
    from gerald_tools import build_mcp_server
    from gerald_tools.policy import PolicyConfig

    config = PolicyConfig.from_env()
    server = build_mcp_server(config)
    server.run(transport="stdio")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
