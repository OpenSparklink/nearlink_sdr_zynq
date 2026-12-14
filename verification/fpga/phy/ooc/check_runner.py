#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""Local fault-injection checks for OOC admission/run completion; no Vivado."""

import argparse
import contextlib
import importlib.util
import io
import json
import pathlib
import sys
from unittest.mock import patch

HERE = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parents[1]))
from sim_runner import ROOT, workspace

spec = importlib.util.spec_from_file_location(
    "phy_ooc_runner", ROOT / "build-support/fpga/phy/ooc/run.py"
)
runner = importlib.util.module_from_spec(spec)
spec.loader.exec_module(runner)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--proof", required=True, type=pathlib.Path)
    parser.add_argument("--out", type=pathlib.Path)
    args = parser.parse_args()
    with workspace(args.out) as out:
        check(args, out)


def check(args, out):
    checks = []
    scenarios = [
        ("unproved-capacity", ["MAX_BITS=8"], 0, None, "reject"),
        ("unknown-parameter", ["BOGUS=16472"], 0, None, "reject"),
        ("duplicate-parameter", ["MAX_BITS=16472", "MAX_BITS=4096"], 0, None, "reject"),
        ("host-wait-timeout", ["MAX_BITS=16472"], None, None, "unknown"),
        ("container-timeout", ["MAX_BITS=16472"], 124, None, "failed"),
        ("source-mutated", ["MAX_BITS=16472"], 0, "mutate", "failed"),
        ("abnormal-exit", ["MAX_BITS=16472"], 0, "abnormal", "failed"),
        ("finished-default", [], 0, None, "failed"),
        ("finished-failed", ["MAX_BITS=16472"], 1, None, "failed"),
    ]
    for name, parameters, exit_code, fault, expected in scenarios:
        target = out / ("phy-ooc-" + name)
        calls = []

        def fake_call(folder, commands, label, argv, timeout, cwd=None):
            calls.append(label)
            if fault == "mutate":
                (cwd.parent / "src/sle_phy_gfsk_tx.v").write_text("// changed\n")
            if fault == "abnormal":
                (cwd / "vivado.log").write_text("Abnormal program termination (11)\n")
            return exit_code

        argv = [
            "run.py",
            "--proof",
            str(args.proof.resolve()),
            "--source",
            str(ROOT / "gateware/rtl/phy/sle_phy_gfsk_tx.v"),
            "--top",
            "sle_phy_gfsk_tx",
            "--out",
            str(target),
        ]
        for parameter in parameters:
            argv += ["--parameter", parameter]
        stdout, stderr = io.StringIO(), io.StringIO()
        with patch.object(runner, "BUILD", out), patch.object(
            runner.vivado_local, "call", fake_call
        ), patch.object(sys, "argv", argv), contextlib.redirect_stdout(
            stdout
        ), contextlib.redirect_stderr(
            stderr
        ):
            try:
                rc = runner.main()
            except SystemExit as exc:
                rc = exc.code
        (out / (name + ".stdout")).write_text(stdout.getvalue())
        (out / (name + ".stderr")).write_text(stderr.getvalue())
        summary_path = target / "summary.json"
        summary = json.loads(summary_path.read_text()) if summary_path.exists() else {}
        if expected == "reject":
            passed = rc == 2 and not calls and not target.exists()
        elif expected == "unknown":
            passed = (
                rc == 1
                and calls == ["vivado"]
                and summary.get("run_state") == "UNKNOWN"
                and not (target / "results").exists()
            )
        else:
            receipt = json.loads((target / "results/completed.json").read_text())
            want = {"source-mutated": 98, "abnormal-exit": 97}.get(name, exit_code)
            passed = (
                rc == 1
                and calls == ["vivado"]
                and summary.get("run_state") == "FINISHED"
                and receipt["exit_code"] == want
                and not summary.get("passed")
            )
        checks.append({"case": name, "exit": rc, "calls": calls, "pass": passed})
        if not passed:
            (out / "result.json").write_text(json.dumps(checks, indent=2) + "\n")
            raise RuntimeError("failed runner barrier: " + name)
    (out / "result.json").write_text(json.dumps(checks, indent=2) + "\n")
    print(f"PASS {len(checks)} runner admission/completion cases; Vivado call intercepted")


if __name__ == "__main__":
    main()
