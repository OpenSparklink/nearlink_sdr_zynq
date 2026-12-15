#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""Synthesize functionally checked PHY sources in the local Vivado container; no board or bitstream.

Require a functional PHY proof and a fresh build directory. Standalone
synthesis gives an estimate without routed, IO or RF timing acceptance.
"""

import argparse
import json
import pathlib
import re
import shutil
import sys

ROOT = pathlib.Path(__file__).resolve().parents[4]
BUILD = ROOT / "local/build"
PART = "xc7z020clg400-2"
sys.path.insert(0, str(ROOT / "build-support/fpga"))
import vivado_local
from vivado_local import dump, sha

HELPER = pathlib.Path(vivado_local.__file__)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--proof", required=True, type=pathlib.Path)
    parser.add_argument("--source", required=True, action="append", type=pathlib.Path)
    parser.add_argument("--top", required=True)
    parser.add_argument("--parameter", action="append", default=[])
    parser.add_argument("--out", required=True, type=pathlib.Path)
    args = parser.parse_args()
    out, proof_path = args.out.resolve(), args.proof.resolve()
    if out.parent != BUILD or out.exists() or not re.fullmatch(r"phy-ooc-[A-Za-z0-9_-]+", out.name):
        parser.error("--out must be a new local/build/phy-ooc-* directory")
    if not re.fullmatch(r"[A-Za-z_][A-Za-z_0-9]*", args.top):
        parser.error("invalid top identifier")
    if any(not re.fullmatch(r"[A-Za-z_][A-Za-z_0-9]*=[0-9]+", p) for p in args.parameter):
        parser.error("parameters must be NAME=unsigned_decimal_integer")
    proof = json.loads(proof_path.read_text())
    input_path = proof_path.parent / "inputs.json"
    input_hashes = json.loads(input_path.read_text())
    if (
        proof.get("status") != "PASS"
        or not proof.get("input_hashes_unchanged")
        or not isinstance(input_hashes, dict)
        or not input_hashes
    ):
        parser.error("functional result must be PASS with unchanged input hashes")
    parameters = {}
    for parameter in args.parameter:
        name, value = parameter.split("=")
        if name in parameters:
            parser.error("duplicate parameter: " + name)
        parameters[name] = int(value)
    if args.top == "sle_phy_gfsk_tx" and not parameters:
        case_name = "gfsk_tx"
    elif args.top == "sle_phy_gfsk_tx" and parameters == {"MAX_BITS": 16472}:
        case_name = "gfsk_tx_long"
    elif args.top == "sle_phy_frame_tx_bits" and not parameters:
        case_name = "frame_tx"
    elif args.top == "sle_phy_rx_frame_chain" and not parameters:
        case_name = "frame_rx"
    else:
        parser.error("top or parameters not covered by the PHY proof")
    cases = [c for c in proof.get("cases", []) if c.get("name") == case_name]
    if len(cases) != 1 or cases[0].get("cycles", 0) <= 0 or cases[0].get("transactions", 0) <= 0:
        parser.error("missing unique completed functional case: " + case_name)
    # The default GFSK instance is simulated with an explicit 4096-bit capacity.
    expected = {"MAX_BITS": 4096} if case_name == "gfsk_tx" else parameters
    if cases[0].get("parameters", {}) != expected:
        parser.error("functional case parameters differ from synthesis: " + case_name)
    args.parameter = [f"{name}={value}" for name, value in sorted(parameters.items())]
    for name, digest in input_hashes.items():
        source = ROOT / name
        if not source.is_file() or sha(source) != digest:
            parser.error("proof input changed: " + name)
    sources = [p.resolve() for p in args.source]
    before = {}
    for source in sources:
        if not source.is_relative_to(ROOT / "gateware/rtl/phy") or source.suffix not in (
            ".v",
            ".mem",
        ):
            parser.error("source must be a .v or .mem file under gateware/rtl/phy/")
        if source.name in before or not re.fullmatch(r"[A-Za-z_0-9]+\.(v|mem)", source.name):
            parser.error("source basenames must be unique safe identifiers")
        digest = sha(source)
        if input_hashes.get(str(source.relative_to(ROOT))) != digest:
            parser.error("source not covered by functional proof: " + str(source))
        before[source.name] = digest
    out.mkdir()
    bundle = out / "bundle"
    (bundle / "src").mkdir(parents=True)
    (bundle / "work").mkdir()
    for source in sources:
        shutil.copyfile(source, bundle / "src" / source.name)
    generic = " -generic {" + " ".join(args.parameter) + "}" if args.parameter else ""
    source_list = " ".join("../src/" + p.name for p in sources if p.suffix == ".v")
    if not source_list:
        raise ValueError("at least one Verilog source required")
    tcl = vivado_local.THREADS_TCL + f'''
puts "TOOL_VERSION [version -short]"
create_project -in_memory -part {PART}
foreach coefficient [glob -nocomplain ../src/*.mem] {{file copy -force $coefficient .}}
read_verilog {{{source_list}}}
synth_design -top {args.top} -mode out_of_context -part {PART}{generic}
set bb [get_cells -hier -filter {{IS_BLACKBOX == 1}}]
if {{[llength $bb] != 0}} {{error "unresolved blackboxes"}}
if {{[llength [get_ports clk]] != 1}} {{error "expected one clk input"}}
create_clock -name core_clk -period 10.000 [get_ports clk]
report_utilization -file utilization.rpt
report_utilization -hierarchical -file hierarchy.rpt
report_timing_summary -delay_type min_max -file synthesis-timing.rpt
write_checkpoint -force synth.dcp
write_verilog -force -mode funcsim netlist.v
set f [open ports.tsv w]
puts $f "port\\tdirection\\tnet"
foreach p [get_ports] {{puts $f "$p\\t[get_property DIRECTION $p]\\t[get_nets -of_objects $p]"}}
close $f
puts "PASS_PHY_OOC top={args.top} part={PART} blackboxes=0"
close_project
exit 0
'''
    (bundle / "work/synth.tcl").write_text(tcl)
    shutil.copyfile(proof_path, out / "functional-manifest.json")
    shutil.copyfile(input_path, out / "functional-inputs.json")
    shutil.copyfile(__file__, out / "runner-used.py")
    shutil.copyfile(HELPER, out / "transport-used.py")
    dump(
        out / "inputs.json",
        {
            "proof_path": str(proof_path),
            "proof_sha256": sha(proof_path),
            "source_before": before,
            "top": args.top,
            "parameters": args.parameter,
            "part": PART,
            "transport_sha256": sha(HELPER),
            "bundle": {
                str(p.relative_to(bundle)): sha(p) for p in bundle.rglob("*") if p.is_file()
            },
        },
    )
    commands = []
    summary = {
        "passed": False,
        **vivado_local.settings(),
        "part": PART,
        "top": args.top,
        "parameters": args.parameter,
        "limits": [
            "standalone synthesis only; not routed or full-system",
            "IO delays unassigned; no physical timing acceptance",
            "not a bitstream or board test",
        ],
    }

    try:
        rc = vivado_local.run_bundle(
            out, commands, bundle, "synth.tcl", 1200, {"run_id": out.name, "top": args.top}
        )
        if rc is None:
            summary["run_state"] = "UNKNOWN"
            raise RuntimeError(
                "host wait timed out; check the container for a running Vivado before another run"
            )
        summary["vivado_rc"] = rc
        try:
            receipt = json.loads((out / "results/completed.json").read_text())
            completed = (
                receipt.get("state") == "finished"
                and receipt.get("exit_code") == rc
                and receipt.get("run_id") == out.name
                and receipt.get("top") == args.top
            )
        except (OSError, ValueError, AttributeError):
            completed = False
        if not completed:
            summary["run_state"] = "UNKNOWN"
            raise RuntimeError("run completion unconfirmed")
        summary["run_state"] = "FINISHED"
        summary["completion"] = receipt
        results = out / "results"
        required = (
            "utilization.rpt",
            "hierarchy.rpt",
            "synthesis-timing.rpt",
            "synth.dcp",
            "netlist.v",
            "ports.tsv",
            "vivado.log",
            "source-before.tsv",
            "source-after.tsv",
            "tool-hashes.json",
            "completed.json",
        )
        if not all((results / p).is_file() and (results / p).stat().st_size for p in required):
            raise RuntimeError("missing or empty result artifact")
        if (results / "source-before.tsv").read_bytes() != (
            results / "source-after.tsv"
        ).read_bytes():
            raise RuntimeError("bundle source changed during Vivado")
        bundle_sources = dict(
            line.split("\t") for line in (results / "source-before.tsv").read_text().splitlines()
        )
        if bundle_sources != before:
            raise RuntimeError("bundle source differs from local snapshot")
        if any(sha(p) != before[p.name] for p in sources):
            raise RuntimeError("local source changed")
        log = (results / "vivado.log").read_text(errors="replace")
        marker = f"PASS_PHY_OOC top={args.top} part={PART} blackboxes=0"
        if rc != 0 or marker not in log or re.search(r"^ERROR:", log, re.M):
            raise RuntimeError("Vivado failed or success marker missing")
        report = (results / "utilization.rpt").read_text(errors="replace")
        resources = {}
        for key, label in (
            ("LUT", r"Slice LUTs\*?"),
            ("FF", "Slice Registers"),
            ("RAMB36", r"RAMB36/FIFO\*"),
            ("RAMB18", "RAMB18"),
            ("DSP", "DSPs"),
        ):
            match = re.search(r"^\|\s*" + label + r"\s*\|\s*(\d+)\s*\|", report, re.M)
            if not match:
                raise RuntimeError("missing utilization metric: " + key)
            resources[key] = int(match[1])
        if resources["FF"] == 0 or resources["LUT"] == 0:
            raise RuntimeError("unexpectedly empty implementation")
        summary.update(passed=True, resources=resources, sources_unchanged=True)
    except Exception as error:
        summary["failure"] = str(error)
    finally:
        dump(out / "summary.json", summary)
    print(json.dumps(summary, indent=2), flush=True)
    return 0 if summary["passed"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
