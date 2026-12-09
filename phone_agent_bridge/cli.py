"""Unified zero-dependency CLI entrypoints for phone-agent-bridge."""

from __future__ import annotations

import argparse
import json
import runpy
import shutil
import sys
from pathlib import Path
from typing import Any

from . import __version__
from .resources import (
    ASSET_MAP,
    USB_KIT_EXPORT_FILES,
    WINDOWS_ASCII_CRLF_KEYS,
    is_wheel_bundled,
    load_python_script,
    resolve_asset,
)

_SCHEMA_VERSION = "1"


def _dispatch_script_main(asset_key: str, prog_name: str, argv: list[str]) -> int:
    """Invoke a bundled script's ``main()`` with isolated ``sys.argv``."""
    script_path = resolve_asset(asset_key)
    mod = load_python_script(f"phone_agent_bridge._loaded_{asset_key}", script_path)
    old_argv = sys.argv
    sys.argv = [prog_name, *argv]
    try:
        ret = mod.main()
        return int(ret) if isinstance(ret, int) else 0
    except SystemExit as exc:
        code = exc.code
        if code is None:
            return 0
        return code if isinstance(code, int) else 1
    finally:
        sys.argv = old_argv


def _dispatch_script_runpy(asset_key: str, prog_name: str, argv: list[str]) -> int:
    """Run a script whose entrypoint lives under ``if __name__ == '__main__'``."""
    script_path = resolve_asset(asset_key)
    old_argv = sys.argv
    sys.argv = [prog_name, *argv]
    try:
        runpy.run_path(str(script_path), run_name="__main__")
        return 0
    except SystemExit as exc:
        code = exc.code
        if code is None:
            return 0
        return code if isinstance(code, int) else 1
    finally:
        sys.argv = old_argv


def main_hub(argv: list[str] | None = None) -> int:
    """Entrypoint for ``portal-hub`` and ``phone-agent-bridge hub``."""
    args = sys.argv[1:] if argv is None else argv
    return _dispatch_script_main("portal_hub", "portal-hub", args)


def main_pc_run(argv: list[str] | None = None) -> int:
    """Entrypoint for ``pc-run`` and ``phone-agent-bridge pc-run``."""
    args = sys.argv[1:] if argv is None else argv
    return _dispatch_script_main("usb_pc_run", "pc-run", args)


def _cmd_usb_kit(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(
        prog="phone-agent-bridge usb-kit",
        description="Manage bundled zero-Python Windows Classroom USB Bridge kit scripts.",
    )
    sub = ap.add_subparsers(dest="action")
    exp = sub.add_parser(
        "export",
        help="Export pure-ASCII CRLF Windows USB bridge scripts to a target folder.",
    )
    exp.add_argument("target", help="Destination directory (e.g. /sdcard/Classroom_USB_Kit or ./usb-kit).")
    exp.add_argument("--force", action="store_true", help="Overwrite existing files in target directory.")
    exp.add_argument("--json", dest="as_json", action="store_true", help="Emit structured JSON output.")

    ns = ap.parse_args(argv)
    if ns.action != "export":
        ap.print_help()
        return 1

    target_dir = Path(ns.target).expanduser()
    target_dir.mkdir(parents=True, exist_ok=True)

    exported: list[str] = []
    skipped: list[str] = []
    for asset_key, out_name in USB_KIT_EXPORT_FILES:
        src = resolve_asset(asset_key)
        dst = target_dir / out_name
        if dst.exists() and not ns.force:
            skipped.append(str(dst))
            continue
        shutil.copy2(src, dst)
        exported.append(str(dst))

    adb_present = all((target_dir / name).is_file() for name in ("adb.exe", "AdbWinApi.dll", "AdbWinUsbApi.dll"))
    payload = {
        "ok": True,
        "schema_version": _SCHEMA_VERSION,
        "data": {
            "target": str(target_dir.resolve()),
            "exported": exported,
            "skipped": skipped,
            "adb_binaries_present": adb_present,
            "missing_adb_binaries": (
                [] if adb_present else ["adb.exe", "AdbWinApi.dll", "AdbWinUsbApi.dll"]
            ),
        },
    }
    if ns.as_json:
        print(json.dumps(payload, ensure_ascii=False, indent=2))
        return 0

    print(f"[usb-kit] Target: {target_dir.resolve()}")
    for p in exported:
        print(f"  + exported: {p}")
    for p in skipped:
        print(f"  = skipped (exists, pass --force to overwrite): {p}")
    if not adb_present:
        print(
            "\n[note] Windows ADB binaries (adb.exe, AdbWinApi.dll, AdbWinUsbApi.dll) are not bundled in PyPI.\n"
            "  Drop them into this folder from Google's official Android Platform-Tools, or download the\n"
            "  pre-assembled Classroom_USB_Kit zip from GitHub Releases:\n"
            "  https://github.com/zou-handy/phone-agent-bridge/releases"
        )
    return 0


def _cmd_skill(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(
        prog="phone-agent-bridge skill",
        description="Print or write bundled AI Agent SKILL.md files.",
    )
    ap.add_argument(
        "kind",
        choices=("portal", "usb"),
        default="portal",
        nargs="?",
        help="Skill document to output: 'portal' (:443 6-digit PIN MCP) or 'usb' (10ms USB cable).",
    )
    ap.add_argument("--out", "-o", default="", help="Optional output file path instead of stdout.")
    ns = ap.parse_args(argv)

    asset_key = "portal_skill" if ns.kind == "portal" else "usb_skill"
    content = resolve_asset(asset_key).read_text(encoding="utf-8")
    if ns.out:
        out_path = Path(ns.out).expanduser()
        out_path.parent.mkdir(parents=True, exist_ok=True)
        out_path.write_text(content, encoding="utf-8")
        print(f"[skill] Wrote {ns.kind} SKILL.md -> {out_path}")
        return 0
    sys.stdout.write(content)
    return 0


def _run_doctor() -> dict[str, Any]:
    checks: list[dict[str, Any]] = []

    py_ok = sys.version_info >= (3, 10)
    checks.append(
        {
            "category": "python",
            "status": "pass" if py_ok else "error",
            "message": f"Python {sys.version_info.major}.{sys.version_info.minor}.{sys.version_info.micro}",
        }
    )

    missing_assets: list[str] = []
    for key in ASSET_MAP:
        try:
            resolve_asset(key)
        except FileNotFoundError:
            missing_assets.append(key)
    checks.append(
        {
            "category": "assets",
            "status": "pass" if not missing_assets else "error",
            "message": (
                f"{len(ASSET_MAP)}/{len(ASSET_MAP)} bundled assets available "
                f"(mode={'wheel' if is_wheel_bundled() else 'source'})"
                if not missing_assets
                else f"Missing assets: {', '.join(missing_assets)}"
            ),
        }
    )

    bad_scripts: list[str] = []
    for key in WINDOWS_ASCII_CRLF_KEYS:
        try:
            raw = resolve_asset(key).read_bytes()
        except FileNotFoundError:
            bad_scripts.append(f"{key}:missing")
            continue
        if any(b >= 128 for b in raw):
            bad_scripts.append(f"{key}:non-ascii")
        if b"\r\n" not in raw:
            bad_scripts.append(f"{key}:no-crlf")
    checks.append(
        {
            "category": "windows_scripts",
            "status": "pass" if not bad_scripts else "error",
            "message": (
                f"All {len(WINDOWS_ASCII_CRLF_KEYS)} Windows .ps1/.bat scripts verified pure-ASCII + CRLF"
                if not bad_scripts
                else f"Script encoding issues: {', '.join(bad_scripts)}"
            ),
        }
    )

    tools = {name: bool(shutil.which(name)) for name in ("ssh", "cloudflared", "adb")}
    checks.append(
        {
            "category": "optional_tools",
            "status": "pass" if any(tools.values()) else "warning",
            "message": ", ".join(f"{k}={'found' if v else 'missing'}" for k, v in tools.items()),
            "details": tools,
        }
    )

    has_error = any(c["status"] == "error" for c in checks)
    return {
        "ok": not has_error,
        "schema_version": _SCHEMA_VERSION,
        "data": {
            "version": __version__,
            "mode": "wheel" if is_wheel_bundled() else "source",
            "checks": checks,
        },
    }


def _cmd_doctor(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(
        prog="phone-agent-bridge doctor",
        description="Run local diagnostics on bundled assets, script encodings, and optional tunnel/ADB tools.",
    )
    ap.add_argument("--json", dest="as_json", action="store_true", help="Emit structured JSON output.")
    ns = ap.parse_args(argv)
    report = _run_doctor()
    if ns.as_json or not sys.stdout.isatty():
        print(json.dumps(report, ensure_ascii=False, indent=2))
        return 0 if report["ok"] else 1
    print(f"phone-agent-bridge v{__version__} doctor ({report['data']['mode']} mode)")
    for chk in report["data"]["checks"]:
        mark = "OK" if chk["status"] == "pass" else ("WARN" if chk["status"] == "warning" else "FAIL")
        print(f"  [{mark:4s}] {chk['category']}: {chk['message']}")
    return 0 if report["ok"] else 1


def _print_help() -> None:
    print(
        f"phone-agent-bridge v{__version__} — Zero-login :443 6-digit PIN MCP bridge & 10ms USB PC takeover kit\n\n"
        "Usage:\n"
        "  phone-agent-bridge <command> [args...]\n\n"
        "Commands:\n"
        "  hub [args...]             Start/stop the :443-ready 5-tool MCP Hub (alias: portal-hub)\n"
        "  limb [args...]            Run the macOS/Linux POSIX limb connecting to a Hub\n"
        "  pc-run [args...]          Run the 10ms USB bridge client (--ping/--push/--pull/<cmd>) (alias: pc-run)\n"
        "  usb-kit export <dir>      Export zero-Python pure-ASCII CRLF Windows USB bridge scripts\n"
        "  skill [portal|usb]        Print or save bundled AI Agent SKILL.md\n"
        "  es-cache [args...]        Run Everything (es.exe) to SQLite FTS5 directory cache helper\n"
        "  doctor [--json]           Verify Python runtime, bundled assets, and optional tunnel/ADB binaries\n"
        "  --version                 Show package version\n"
    )


def main(argv: list[str] | None = None) -> int:
    """Unified ``phone-agent-bridge`` CLI router."""
    args = sys.argv[1:] if argv is None else argv
    if not args or args[0] in ("-h", "--help"):
        _print_help()
        return 0
    if args[0] in ("-V", "--version"):
        print(f"phone-agent-bridge {__version__}")
        return 0

    cmd, rest = args[0], args[1:]
    if cmd == "hub":
        return main_hub(rest)
    if cmd == "limb":
        return _dispatch_script_main("portal_limb_posix", "phone-agent-bridge limb", rest)
    if cmd == "pc-run":
        return main_pc_run(rest)
    if cmd == "usb-kit":
        return _cmd_usb_kit(rest)
    if cmd == "skill":
        return _cmd_skill(rest)
    if cmd == "es-cache":
        return _dispatch_script_runpy("es_sqlite_cache", "phone-agent-bridge es-cache", rest)
    if cmd == "doctor":
        return _cmd_doctor(rest)

    sys.stderr.write(f"Unknown command: {cmd!r}. Run 'phone-agent-bridge --help' for usage.\n")
    return 2
