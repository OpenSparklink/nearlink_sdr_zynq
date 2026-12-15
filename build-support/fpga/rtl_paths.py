# SPDX-License-Identifier: AGPL-3.0-only
"""Resolve project RTL by basename for flat IP staging and simulation."""

from pathlib import Path

RTL_ROOT = Path(__file__).resolve().parents[2] / "gateware/rtl"
CONTROL = RTL_ROOT / "control"
PHY_RTL = RTL_ROOT / "phy"


def rtl_file(root, name):
    """Require one exact basename, independent of the functional subdirectory."""
    if not name or Path(name).name != name:
        raise ValueError(f"Expected RTL basename, got {name!r}")
    matches = sorted(p for p in root.rglob(name) if p.is_file() and p.name == name)
    if not matches:
        raise FileNotFoundError(f"Missing RTL file {name} under {root}")
    if len(matches) > 1:
        raise ValueError(f"Duplicate RTL file {name}: {', '.join(map(str, matches))}")
    return matches[0]


def control_file(name):
    return rtl_file(CONTROL, name)


def phy_file(name, root=PHY_RTL):
    return rtl_file(root, name)


def rtl_dirs():
    """Icarus -y searches each directory without descending into subdirectories."""
    for root in (CONTROL, PHY_RTL):
        yield root
        yield from sorted(p for p in root.rglob("*") if p.is_dir())
