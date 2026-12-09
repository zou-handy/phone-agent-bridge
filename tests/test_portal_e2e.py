"""Pytest wrapper running the full classroom-portal-mcp end-to-end test suite."""

from __future__ import annotations

import subprocess
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent


def test_classroom_portal_mcp_e2e() -> None:
    script = REPO_ROOT / "classroom-portal-mcp" / "test_e2e.py"
    assert script.is_file(), f"Missing E2E test script: {script}"
    proc = subprocess.run(
        [sys.executable, str(script)],
        cwd=str(REPO_ROOT),
        capture_output=True,
        text=True,
        timeout=90,
    )
    assert proc.returncode == 0, f"test_e2e.py failed:\nSTDOUT:\n{proc.stdout}\nSTDERR:\n{proc.stderr}"
    assert "ALL_E2E_TESTS_PASSED" in proc.stdout
