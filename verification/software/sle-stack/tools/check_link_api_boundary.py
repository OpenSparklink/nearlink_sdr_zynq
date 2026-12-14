#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""Compile production callers with sle_link_t fields hidden (syntax only).

The real layout and ABI stay unchanged. A temporary forced-include header
replaces only the link state with a complete dummy type, allowing sizeof and
allocation while making direct member accesses fail in the C compiler.
Tests and controller/ll retain white-box access. This checks the default
preprocessor configuration; it does not prove opacity of arbitrary casts.
"""

import argparse
from pathlib import Path
import re
import shlex
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[4] / "software"
AREAS = ("common", "controller", "host", "application", "compatibility")
INCLUDES = (
    "common",
    "controller",
    "controller/phy",
    "controller/ll",
    "host/sm",
    "host/tm",
    "host/ssap",
    "application",
    "compatibility",
    "../platforms/e310/runtime",
)


def hidden_header(text):
    pattern = r"typedef\s+struct\s*\{\s*sle_link_role_t\s+role\s*;.*?\}\s*sle_link_t\s*;"
    hidden, count = re.subn(
        pattern,
        "typedef struct { unsigned char api_boundary_storage; } sle_link_t;",
        text,
        flags=re.S,
    )
    if count != 1:
        raise ValueError("expected exactly one sle_link_t definition; update boundary checker")
    return hidden


def sources(root):
    return sorted(
        p
        for area in (*AREAS, "../platforms/e310/runtime")
        for p in (root / area).rglob("*.c")
        if not p.is_relative_to(root / "controller/ll")
    )


def compile_command(cc, root, mbedtls, header, source, zlib_include=None):
    # Forced headers run before the source's feature-test defines. Reproduce
    # its GNU feature selection before the hidden header includes libc.
    features = (
        ["-D_GNU_SOURCE="]
        if re.search(r"^\s*#\s*define\s+_GNU_SOURCE\s*$", source.read_text(), re.M)
        else []
    )
    return (
        shlex.split(cc)
        + features
        + [
            "-std=c11",
            "-Wall",
            "-Wextra",
            "-Werror",
            "-fsyntax-only",
            "-pthread",
            "-D_POSIX_C_SOURCE=200809L",
            '-DMBEDTLS_CONFIG_FILE="sle_mbedtls_config.h"',
        ]
        + (["-I" + str(zlib_include)] if zlib_include else [])
        + ["-I" + str(root / p) for p in INCLUDES]
        + [
            "-I" + str(mbedtls / "include"),
            "-I" + str(mbedtls / "library"),
            "-include",
            str(header),
            str(source),
        ]
    )


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--root", type=Path, default=ROOT)
    ap.add_argument("--cc", default="cc")
    ap.add_argument("--mbedtls", type=Path)
    ap.add_argument(
        "--zlib-include",
        type=Path,
        required=True,
        help="Explicit fixed zlib include directory for this compiler",
    )
    args = ap.parse_args()
    root = args.root.resolve()
    mbedtls = (args.mbedtls or root.parent / "dependencies/third-party/mbedtls-3.6.7").resolve()
    zlib_include = args.zlib_include.resolve()
    if not (zlib_include / 'zlib.h').is_file() or not (zlib_include / 'zconf.h').is_file():
        ap.error("fixed zlib headers are missing")
    text = hidden_header((root / "controller/ll/sle_link.h").read_text())
    files = sources(root)
    if not files:
        ap.error("no production C callers found")
    failed = []
    with tempfile.TemporaryDirectory(prefix="sle-link-api-") as td:
        header = Path(td) / "sle_link_hidden.h"
        header.write_text(text)
        for source in files:
            result = subprocess.run(
                compile_command(args.cc, root, mbedtls, header, source, zlib_include),
                capture_output=True,
                text=True,
            )
            if result.returncode:
                failed.append(str(source.relative_to(root)))
                print(result.stdout + result.stderr, end="")
    print(f"link-api-boundary: {len(files)} production sources, {len(failed)} failures")
    return int(bool(failed))


if __name__ == "__main__":
    raise SystemExit(main())
