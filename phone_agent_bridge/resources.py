"""Locate bundled scripts and assets in both wheel installs and source checkouts."""

from __future__ import annotations

import importlib.machinery
import importlib.util
from pathlib import Path
from types import ModuleType

PACKAGE_DIR = Path(__file__).resolve().parent
BUNDLED_DIR = PACKAGE_DIR / "_bundled"
REPO_ROOT = PACKAGE_DIR.parent

# (bundled relative path inside wheel, repository relative path in source checkout)
ASSET_MAP: dict[str, tuple[str, str]] = {
    "portal_hub": ("portal/hub_server.py", "classroom-portal-mcp/hub_server.py"),
    "portal_limb_ps1": ("portal/limb/classroom_limb.ps1", "classroom-portal-mcp/limb/classroom_limb.ps1"),
    "portal_limb_posix": ("portal/limb/limb_posix.py", "classroom-portal-mcp/limb/limb_posix.py"),
    "portal_limb_bat": (
        "portal/limb/start_classroom_portal.bat",
        "classroom-portal-mcp/limb/start_classroom_portal.bat",
    ),
    "portal_skill": ("portal/SKILL.md", "classroom-portal-mcp/SKILL.md"),
    "portal_usage": ("portal/USAGE.md", "classroom-portal-mcp/USAGE.md"),
    "portal_pitfalls": ("portal/WINDOWS_VDI_PITFALLS.md", "classroom-portal-mcp/WINDOWS_VDI_PITFALLS.md"),
    "portal_worker_js": ("portal/cloudflare/worker.js", "classroom-portal-mcp/cloudflare/worker.js"),
    "portal_wrangler_toml": ("portal/cloudflare/wrangler.toml", "classroom-portal-mcp/cloudflare/wrangler.toml"),
    "usb_bridge_ps1": ("usb/bridge_server.ps1", "classroom-usb-kit/bridge_server.ps1"),
    "usb_tunnel_ps1": ("usb/usb_tunnel.ps1", "classroom-usb-kit/usb_tunnel.ps1"),
    "usb_start_bat": ("usb/start_bridge.bat", "classroom-usb-kit/start_bridge.bat"),
    "usb_start_cn_bat": (
        "usb/1_开启电脑被控桥(插线双击即可).bat",
        "classroom-usb-kit/1_开启电脑被控桥(插线双击即可).bat",
    ),
    "usb_webui_bat": (
        "usb/2_映射手机WebUI到浏览器(8765).bat",
        "classroom-usb-kit/2_映射手机WebUI到浏览器(8765).bat",
    ),
    "usb_clear_bat": (
        "usb/3_一键清理所有ADB端口映射.bat",
        "classroom-usb-kit/3_一键清理所有ADB端口映射.bat",
    ),
    "usb_skill": ("usb/SKILL.md", "classroom-usb-kit/SKILL.md"),
    "usb_pc_run": ("usb/pc_run.py", "classroom-usb-kit/phone-side/pc-run"),
    "es_sqlite_cache": ("scripts/es_sqlite_cache.py", "scripts/es_sqlite_cache.py"),
}

WINDOWS_ASCII_CRLF_KEYS: tuple[str, ...] = (
    "portal_limb_ps1",
    "portal_limb_bat",
    "usb_bridge_ps1",
    "usb_tunnel_ps1",
    "usb_start_bat",
    "usb_start_cn_bat",
    "usb_webui_bat",
    "usb_clear_bat",
)

USB_KIT_EXPORT_FILES: tuple[tuple[str, str], ...] = (
    ("usb_bridge_ps1", "bridge_server.ps1"),
    ("usb_tunnel_ps1", "usb_tunnel.ps1"),
    ("usb_start_bat", "start_bridge.bat"),
    ("usb_start_cn_bat", "1_开启电脑被控桥(插线双击即可).bat"),
    ("usb_webui_bat", "2_映射手机WebUI到浏览器(8765).bat"),
    ("usb_clear_bat", "3_一键清理所有ADB端口映射.bat"),
    ("usb_skill", "SKILL.md"),
)


def is_wheel_bundled() -> bool:
    """Return True when running from a wheel with force-included ``_bundled`` assets."""
    return BUNDLED_DIR.is_dir()


def resolve_asset(key: str) -> Path:
    """Resolve a named asset path from the installed wheel or source checkout."""
    if key not in ASSET_MAP:
        raise KeyError(f"Unknown asset key: {key}")
    bundled_rel, repo_rel = ASSET_MAP[key]
    bundled_path = BUNDLED_DIR / bundled_rel
    if bundled_path.is_file():
        return bundled_path
    repo_path = REPO_ROOT / repo_rel
    if repo_path.is_file():
        return repo_path
    raise FileNotFoundError(
        f"Asset {key!r} not found in wheel ({bundled_path}) or repository ({repo_path})"
    )


def load_python_script(module_name: str, path: Path) -> ModuleType:
    """Load a Python script (with or without ``.py`` suffix) as a module."""
    loader = importlib.machinery.SourceFileLoader(module_name, str(path))
    spec = importlib.util.spec_from_loader(module_name, loader)
    if spec is None:
        raise ImportError(f"Could not create module spec for {path}")
    module = importlib.util.module_from_spec(spec)
    loader.exec_module(module)
    return module
