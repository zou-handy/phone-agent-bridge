"""Packaging, CLI, asset integrity, pc-run mock HTTP, and sanitization tests."""

from __future__ import annotations

import base64
import http.server
import json
import os
import re
import socketserver
import subprocess
import sys
import threading
from pathlib import Path

from phone_agent_bridge import __version__
from phone_agent_bridge.cli import main
from phone_agent_bridge.resources import (
    ASSET_MAP,
    USB_KIT_EXPORT_FILES,
    WINDOWS_ASCII_CRLF_KEYS,
    resolve_asset,
)


def test_version_and_help(capsys) -> None:
    assert main(["--version"]) == 0
    out = capsys.readouterr().out
    assert __version__ in out

    assert main(["--help"]) == 0
    out = capsys.readouterr().out
    assert "usb-kit export" in out
    assert "portal-hub" in out


def test_doctor_json_passes(capsys) -> None:
    assert main(["doctor", "--json"]) == 0
    payload = json.loads(capsys.readouterr().out)
    assert payload["ok"] is True
    assert payload["schema_version"] == "1"
    cats = {c["category"]: c for c in payload["data"]["checks"]}
    assert cats["python"]["status"] == "pass"
    assert cats["assets"]["status"] == "pass"
    assert cats["windows_scripts"]["status"] == "pass"


def test_all_windows_scripts_are_pure_ascii_crlf() -> None:
    for key in WINDOWS_ASCII_CRLF_KEYS:
        raw = resolve_asset(key).read_bytes()
        assert not any(b >= 128 for b in raw), f"{key} contains non-ASCII byte (CP936 risk)"
        assert b"\r\n" in raw, f"{key} must use CRLF line endings"


def test_usb_kit_export_preserves_bytes_and_overwrite_guard(tmp_path: Path, capsys) -> None:
    dest = tmp_path / "Classroom_USB_Kit"
    assert main(["usb-kit", "export", str(dest), "--json"]) == 0
    first = json.loads(capsys.readouterr().out)
    assert first["ok"] is True
    assert len(first["data"]["exported"]) == len(USB_KIT_EXPORT_FILES)
    assert first["data"]["adb_binaries_present"] is False

    for asset_key, out_name in USB_KIT_EXPORT_FILES:
        exported_path = dest / out_name
        assert exported_path.is_file()
        assert exported_path.read_bytes() == resolve_asset(asset_key).read_bytes()

    # Second export without --force skips existing files
    assert main(["usb-kit", "export", str(dest), "--json"]) == 0
    second = json.loads(capsys.readouterr().out)
    assert second["data"]["exported"] == []
    assert len(second["data"]["skipped"]) == len(USB_KIT_EXPORT_FILES)

    # With --force overwrites cleanly
    assert main(["usb-kit", "export", str(dest), "--force", "--json"]) == 0
    third = json.loads(capsys.readouterr().out)
    assert len(third["data"]["exported"]) == len(USB_KIT_EXPORT_FILES)


def test_skill_stdout_and_file(tmp_path: Path, capsys) -> None:
    assert main(["skill", "portal"]) == 0
    portal_md = capsys.readouterr().out
    assert "classroom-portal-mcp" in portal_md or "6-digit" in portal_md

    out_file = tmp_path / "skills" / "usb_skill.md"
    assert main(["skill", "usb", "--out", str(out_file)]) == 0
    capsys.readouterr()
    assert out_file.is_file()
    assert "pc-run" in out_file.read_text(encoding="utf-8")


def test_subcommand_help_passthrough() -> None:
    assert main(["hub", "--help"]) == 0
    assert main(["limb", "--help"]) == 0
    assert main(["pc-run", "--help"]) == 0
    assert main(["es-cache", "--help"]) == 0


def test_unknown_command_and_missing_usb_action(capsys) -> None:
    assert main(["nonexistent-cmd"]) == 2
    assert "Unknown command" in capsys.readouterr().err
    assert main(["usb-kit"]) == 1
    assert "export" in capsys.readouterr().out


def test_pc_run_mock_http_roundtrip(tmp_path: Path) -> None:
    received: dict[str, object] = {}

    class _MockBridgeHandler(http.server.BaseHTTPRequestHandler):
        def log_message(self, format: str, *args: object) -> None:  # noqa: A002
            return

        def do_GET(self) -> None:  # noqa: N802
            if self.path == "/ping":
                body = json.dumps({"stdout": "pong from MOCK-PC", "cwd": "D:\\"}).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
                return
            self.send_response(404)
            self.end_headers()

        def do_POST(self) -> None:  # noqa: N802
            n = int(self.headers.get("Content-Length", "0"))
            raw = self.rfile.read(n)
            if self.path == "/push":
                target = base64.b64decode(self.headers["X-Target-Path-B64"]).decode("utf-8")
                received["push_target"] = target
                received["push_bytes"] = raw
                body = json.dumps({"ok": True, "path": target}).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
                return
            if self.path == "/pull":
                # Return a minimal valid JPEG header+trailer
                data = b"\xff\xd8\xff\xe0MOCKJPEG\xff\xd9"
                self.send_response(200)
                self.send_header("Content-Type", "application/octet-stream")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)
                return
            self.send_response(404)
            self.end_headers()

    with socketserver.TCPServer(("127.0.0.1", 0), _MockBridgeHandler) as srv:
        port = srv.server_address[1]
        t = threading.Thread(target=srv.serve_forever, daemon=True)
        t.start()
        try:
            env = os.environ.copy()
            env["PC_BRIDGE_HOST"] = "127.0.0.1"
            env["PC_BRIDGE_PORT"] = str(port)

            r_ping = subprocess.run(
                [sys.executable, "-m", "phone_agent_bridge", "pc-run", "--ping"],
                capture_output=True,
                text=True,
                env=env,
                timeout=15,
            )
            assert r_ping.returncode == 0
            assert "pong from MOCK-PC" in r_ping.stdout

            # Push .py file with UTF-8 BOM — must strip BOM automatically
            bom_py = tmp_path / "hello.py"
            bom_py.write_bytes(b"\xef\xbb\xbfprint('ok')\n")
            r_push = subprocess.run(
                [sys.executable, "-m", "phone_agent_bridge", "pc-run", "--push", str(bom_py), r"D:\hello.py"],
                capture_output=True,
                text=True,
                env=env,
                timeout=15,
            )
            assert r_push.returncode == 0
            assert received["push_target"] == r"D:\hello.py"
            assert received["push_bytes"] == b"print('ok')\n"

            # Pull JPEG — passes FFD8..FFD9 magic check
            out_jpg = tmp_path / "shot.jpg"
            r_pull = subprocess.run(
                [sys.executable, "-m", "phone_agent_bridge", "pc-run", "--pull", r"D:\shot.jpg", str(out_jpg)],
                capture_output=True,
                text=True,
                env=env,
                timeout=15,
            )
            assert r_pull.returncode == 0
            assert out_jpg.read_bytes().startswith(b"\xff\xd8")
            assert out_jpg.read_bytes().endswith(b"\xff\xd9")
        finally:
            srv.shutdown()


def test_decoupled_usb_kit_defaults() -> None:
    bridge_txt = resolve_asset("usb_bridge_ps1").read_text(encoding="ascii")
    assert "[switch]$WithWebUI" in bridge_txt
    assert "$webuiPort = if ($WithWebUI)" in bridge_txt
    assert '"reverse", "--remove"' in bridge_txt

    tunnel_txt = resolve_asset("usb_tunnel_ps1").read_text(encoding="ascii")
    assert 'ValidateSet("webui", "clear")' in tunnel_txt
    assert "--no-proxy-server" in tunnel_txt
    assert '"forward", "--remove"' in tunnel_txt


def test_cloudflare_worker_templates_match_limbs_and_routes() -> None:
    worker_txt = resolve_asset("portal_worker_js").read_text(encoding="utf-8")
    for route in ('path === "/go"', 'path === "/go.py"', 'path === "/pair"', 'path.startsWith("/files/")'):
        assert route in worker_txt, f"Missing route {route} in cloudflare/worker.js"

    m_ps1 = re.search(r'^const LIMB_PS1_TEMPLATE = (".*");$', worker_txt, re.M)
    m_py = re.search(r'^const LIMB_PY_TEMPLATE = (".*");$', worker_txt, re.M)
    assert m_ps1 and m_py, "Embedded limb templates missing in cloudflare/worker.js"

    ps1_embedded = json.loads(m_ps1.group(1))
    py_embedded = json.loads(m_py.group(1))
    assert ps1_embedded == resolve_asset("portal_limb_ps1").read_text(encoding="ascii")
    assert py_embedded == resolve_asset("portal_limb_posix").read_text(encoding="utf-8")


def test_no_private_paths_or_proxy_ports_in_packaged_assets() -> None:
    forbidden = re.compile(r"(/root/|PHONE_PROXY_PORT|tcp:7890|flclash|gho_[A-Za-z0-9]{10,})")
    for key in ASSET_MAP:
        txt = resolve_asset(key).read_text(encoding="utf-8", errors="ignore")
        assert not forbidden.search(txt), f"Sanitization guard failed in {key}"
