#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""One actual ADI TX-channel seam comparison; no RF or transport proof."""

import argparse
import hashlib
import os
import sys
import shutil
import json
from pathlib import Path
import re

ROOT = Path(__file__).resolve().parents[5]
HERE = Path(__file__).resolve().parent
sys.dont_write_bytecode = True
sys.path.insert(0, str(ROOT / 'build-support/fpga'))
import vivado_local


def sha(p):
    return hashlib.sha256(p.read_bytes()).hexdigest()


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--out", type=Path, required=True)
    ap.add_argument(
        '--hdl-library',
        type=Path,
        default=os.getenv('SLE_FPGA_HDL_LIBRARY'),
        help='ADI HDL library directory containing axi_ad9361/ and common/',
    )
    a = ap.parse_args()
    if not a.hdl_library or not a.hdl_library.is_dir():
        ap.error('provide --hdl-library or SLE_FPGA_HDL_LIBRARY')
    library = a.hdl_library.resolve()
    out = a.out.resolve()
    sources = [
        ROOT / "gateware/rtl/phy/tx_dac/sle_phy_dac_hold.v",
        HERE / "tb_dac_hold.sv",
        Path(__file__),
    ]
    before = {str(p.relative_to(ROOT)): sha(p) for p in sources}
    deps = ["axi_ad9361/axi_ad9361_tx_channel.v"] + [
        "common/" + n + ".v"
        for n in (
            "ad_iqcor",
            "ad_dds",
            "up_dac_channel",
            "up_xfer_cntrl",
            "ad_dds_2",
            "ad_dds_1",
            "ad_dds_sine_cordic",
            "ad_dds_cordic_pipe",
        )
    ]
    deps += ["xilinx/common/ad_mul.v"]
    for n in deps:
        if not (library / n).is_file():
            ap.error(f'missing ADI HDL source {n}')
    out.mkdir(parents=True, exist_ok=False)
    vivado_local.dump(out / "inputs.json", before)
    bundle = out / "bundle"
    (bundle / "src").mkdir(parents=True)
    (bundle / "work").mkdir()
    compile_sources = sources[:2] + [library / n for n in deps]
    source_hashes = {}
    for p in compile_sources:
        if p.name in source_hashes:
            raise RuntimeError("duplicate source basename")
        shutil.copyfile(p, bundle / "src" / p.name)
        source_hashes[p.name] = sha(p)
    vivado_local.dump(out / "upstream-inputs.json", {n: sha(library / n) for n in deps})
    (bundle / "work/synth.tcl").write_text(vivado_local.THREADS_TCL + """
puts "TOOL_VERSION [version -short]"
create_project seam . -part xc7z020clg400-2
add_files -norecurse [glob ../src/*.v]
add_files -fileset sim_1 ../src/tb_dac_hold.sv
set_property top tb_dac_hold [get_filesets sim_1]
set_property -dict [list xsim.elaborate.xelab.more_options {-L unimacro_ver}] [get_filesets sim_1]
launch_simulation
run all
close_sim
close_project
puts "PASS_DAC_SEAM_SIMULATION_FINISHED"
exit 0
""")
    shutil.copyfile(__file__, out / "runner-used.py")
    shutil.copyfile(vivado_local.__file__, out / "vivado_local.py")
    commands = []
    result = {
        "status": "FAIL",
        **vivado_local.settings(),
        "scope": "Actual ADI TX channels and installed Vivado primitive simulation; not RF",
    }
    try:
        rc = vivado_local.run_bundle(
            out, commands, bundle, "synth.tcl", 600, {"run_id": out.name, "top": "tb_dac_hold"}
        )
        if rc is None:
            result["run_state"] = "UNKNOWN"
            raise RuntimeError("host wait timed out; check the container before a retry")
        receipt = json.loads((out / "results/completed.json").read_text())
        if receipt != {
            "state": "finished",
            "exit_code": rc,
            "run_id": out.name,
            "top": "tb_dac_hold",
        }:
            result["run_state"] = "UNKNOWN"
            raise RuntimeError("unconfirmed completion")
        result.update(run_state="FINISHED", completion=receipt)
        r = out / "results"
        if (r / "source-before.tsv").read_bytes() != (r / "source-after.tsv").read_bytes():
            raise RuntimeError("bundle source changed during Vivado")
        actual = dict(
            line.split("\t") for line in (r / "source-before.tsv").read_text().splitlines()
        )
        if actual != source_hashes or any(sha(p) != source_hashes[p.name] for p in compile_sources):
            raise RuntimeError("source binding mismatch")
        if rc:
            raise RuntimeError("Vivado failed; see retained results/vivado.log")
        log = (r / "seam.sim/sim_1/behav/xsim/simulate.log").read_text(errors="replace")
        matches = re.findall(
            r"^PASS_DAC_HOLD samples=(\d+) direct_samples=(\d+) cycles=(\d+)$", log, re.M
        )
        if rc or len(matches) != 1 or matches[0][:2] != ("32", "0"):
            raise RuntimeError("missing exact passing seam evidence")
        result.update(
            status="PASS",
            input_hashes_unchanged=before == {str(p.relative_to(ROOT)): sha(p) for p in sources},
            cases=[{"name": "dac_hold", "transactions": 32, "cycles": int(matches[0][2])}],
            direct_pulse_samples=0,
            held_samples=32,
            upstream_files=len(deps),
            limits=[
                "Synthetic seam words, not another modulation proof",
                "One clock phase relation",
                "No CMOS IO, RF time or board validation",
            ],
        )
    except Exception as e:
        result["error"] = str(e)
    finally:
        vivado_local.dump(out / "commands.json", commands)
        vivado_local.dump(out / "result.json", result)
    print(json.dumps(result))
    if result["status"] != "PASS" or not result.get("input_hashes_unchanged"):
        raise SystemExit(1)


if __name__ == "__main__":
    main()
