#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""Run every link scenario through the C trace driver and the independent
Python model (tools/sle_link_model.py) and require identical output.

Usage: cross_check_link.py [--scenarios DIR] --trace build/software/sle-stack/host/sle_link_trace [--json OUT]
Exit 0 only when every scenario matches line for line.
"""

import argparse
import json
import subprocess
import sys
from pathlib import Path

MODEL = Path(__file__).with_name("sle_link_model.py")
SCENARIOS = MODEL.resolve().parents[1] / "inputs/link-scenarios"


def run(cmd):
    p = subprocess.run(cmd, capture_output=True, text=True)
    return p.returncode, p.stdout, p.stderr


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--scenarios", default=SCENARIOS, type=Path)
    ap.add_argument("--trace", required=True, type=Path)
    ap.add_argument("--json", type=Path)
    a = ap.parse_args()
    files = sorted(a.scenarios.glob("*.txt"))
    if not files:
        print(f"no scenarios in {a.scenarios}", file=sys.stderr)
        return 2
    results, bad, lines = [], 0, 0
    for f in files:
        rc_c, out_c, err_c = run([str(a.trace.resolve()), str(f)])
        rc_p, out_p, err_p = run([sys.executable, "-B", str(MODEL), str(f)])
        ok = rc_c == 0 and rc_p == 0 and out_c == out_p
        first = None
        if not ok:
            bad += 1
            lc, lp = out_c.splitlines(), out_p.splitlines()
            for i in range(max(len(lc), len(lp))):
                x = lc[i] if i < len(lc) else "<EOF>"
                y = lp[i] if i < len(lp) else "<EOF>"
                if x != y:
                    first = {"line": i + 1, "c": x, "py": y}
                    break
            print(
                f"MISMATCH {f.name}: rc c={rc_c} py={rc_p} {first} {err_c.strip()} {err_p.strip()[-300:]}"
            )
        lines += out_c.count("\n")
        results.append(
            {"scenario": f.name, "match": ok, "lines": out_c.count("\n"), "first_diff": first}
        )
    print(
        f"cross-check: {len(files) - bad}/{len(files)} scenarios identical, {lines} C output lines"
    )
    if a.json:
        a.json.write_text(
            json.dumps(
                {
                    "scenarios": len(files),
                    "mismatches": bad,
                    "output_lines": lines,
                    "results": results,
                },
                indent=1,
            )
            + "\n"
        )
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
