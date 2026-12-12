"""Path constants."""

from __future__ import annotations

from pathlib import Path

PACKAGE_ROOT = Path(__file__).resolve().parent
SCRIPTS_ROOT = PACKAGE_ROOT.parent
REPO_ROOT = SCRIPTS_ROOT.parent


def safe_name(name: str) -> str:
    if name in ("", ".", "..") or any(c in name for c in "/\\:\0\r\n"):
        raise ValueError(f"unsafe filename: {name!r}")
    return name
