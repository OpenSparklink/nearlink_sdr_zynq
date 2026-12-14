#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""Static layering check for sle-stack.

Reads every `#include "..."` in the layered directories and fails when an
include crosses a forbidden layer boundary. staging/, tests/ and tools/ are
report-only. Angle-bracket includes are treated as system headers.

Exit status: 0 = no violation, 1 = violation(s), 2 = usage/internal error.
"""

import argparse
import json
import re
import sys
from collections import Counter, defaultdict
from pathlib import Path

ROOT = Path(__file__).resolve().parents[4]  # project root (override: --root)
SKIP_DIRS = {"build", "build-armv7", "build-ref", "gen"}
INPUTS = Path("verification/software/sle-stack/inputs")
INCLUDE = re.compile(r'^\s*#\s*include\s*"([^"]+)"', re.M)

# Layer of a file, by path prefix (longest first).
LAYERS = [
    ("software/controller/phy/", "phy"),
    ("software/controller/ll/", "ll"),
    ("platforms/e310/runtime/", "platform"),
    ("software/controller/", "ctrl"),
    ("software/common/", "common"),
    ("software/host/", "host"),
    ("software/application/", "app"),
    ("software/compatibility/", "staging"),
    ("verification/software/sle-stack/tools/", "tools"),
    ("verification/software/sle-stack/", "tests"),
]
REPORT_ONLY = {"staging", "tests", "tools"}

# Allowed target layers and individually allowed files per source layer.
ALLOW_LAYERS = {
    "common": {"common"},
    "phy": {"phy", "common"},  # rule 1
    "platform": {"platform", "phy", "common"},  # rule 2
    "ll": {"ll", "phy", "common"},  # rule 3
    "ctrl": {"ctrl", "ll", "platform", "phy", "common"},  # rule 4
    "host": {"host", "common"},  # rule 6
    "app": {"app", "host", "common"},  # rule 7
}
ALLOW_FILES = {
    "ll": {"platforms/e310/runtime/sle_radio_port.h"},  # rule 3: port only
    "platform": {
        "platforms/e310/linux/uapi/pl_io_uapi.h",
        "platforms/e310/linux/uapi/sle_io_uapi.h",
    },  # rule 2: kernel ABI headers only
}
# Quoted includes that resolve outside the tree (upstream Mbed TLS).
EXTERNAL_OK = {"common": ("mbedtls/",)}


def layer_of(rel: str) -> str:
    for prefix, name in LAYERS:
        if rel.startswith(prefix):
            return name
    return "root"


def sources():
    trees = (
        "software",
        "platforms/e310/runtime",
        "verification/software/sle-stack",
    )
    for p in sorted(p for tree in trees for p in (ROOT / tree).rglob("*")):
        if not p.is_file() or p.suffix not in (".c", ".h"):
            continue
        rel = p.relative_to(ROOT)
        if SKIP_DIRS.intersection(rel.parts[:-1]) or rel.is_relative_to(INPUTS):
            continue
        yield p


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--json", type=Path, help="write the full report here")
    ap.add_argument("--root", type=Path, help="check another copy of the tree (self-test)")
    a = ap.parse_args()
    global ROOT
    if a.root:
        ROOT = a.root.resolve()

    files = list(sources())
    by_name = defaultdict(list)
    for p in files:
        by_name[p.name].append(p.relative_to(ROOT).as_posix())
    errors = []
    for name, paths in sorted(by_name.items()):
        if len(paths) > 1:
            errors.append(
                f"duplicate basename {name}: {', '.join(paths)} "
                "(flat -I search would be ambiguous)"
            )

    edges, report_only = [], Counter()
    for p in files:
        rel = p.relative_to(ROOT).as_posix()
        src_layer = layer_of(rel)
        for m in INCLUDE.finditer(p.read_text(errors="replace")):
            inc = m.group(1)
            local = (p.parent / inc).resolve()
            if local.is_file() and ROOT in local.parents:
                target = local.relative_to(ROOT).as_posix()
            elif "/" not in inc and len(by_name.get(inc, [])) == 1:
                target = by_name[inc][0]
            else:
                target = None
            edges.append({"from": rel, "include": inc, "to": target})
            if src_layer in REPORT_ONLY or src_layer == "root":
                report_only[(src_layer, layer_of(target) if target else "external")] += 1
                continue
            if target is None:
                ok_prefixes = EXTERNAL_OK.get(src_layer, ())
                if not (ok_prefixes and inc.startswith(ok_prefixes)):
                    errors.append(
                        f"{rel}: \"{inc}\" does not resolve inside sle-stack "
                        f"and is not an allowed external header for layer {src_layer}"
                    )
                continue
            dst_layer = layer_of(target)
            if dst_layer in ALLOW_LAYERS[src_layer] or target in ALLOW_FILES.get(src_layer, set()):
                continue
            errors.append(f"{rel} ({src_layer}) -> {target} ({dst_layer}) violates the layer rules")

    print(
        f"check-layers: {len(files)} C files, {len(edges)} quoted includes, "
        f"{len(errors)} violation(s)"
    )
    for (s, d), n in sorted(report_only.items()):
        print(f"  report-only {s} -> {d}: {n}")
    for e in errors:
        print(f"  VIOLATION {e}")
    if a.json:
        a.json.parent.mkdir(parents=True, exist_ok=True)
        a.json.write_text(json.dumps({"errors": errors, "edges": edges}, indent=1) + "\n")
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
