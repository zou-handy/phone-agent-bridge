"""phone-agent-bridge: Zero-login :443 6-digit PIN MCP bridge & 10ms USB PC takeover kit."""

from __future__ import annotations

from importlib.metadata import PackageNotFoundError, version

try:
    __version__ = version("phone-agent-bridge")
except PackageNotFoundError:  # pragma: no cover - source checkout without metadata
    __version__ = "1.2.1"

__all__ = ["__version__"]
