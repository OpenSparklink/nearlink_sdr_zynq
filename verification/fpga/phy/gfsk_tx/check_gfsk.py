#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""Finite waveform/ownership check; use --out to retain results."""

import argparse
import json
from pathlib import Path
import re

import sys
import gen_rom

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parents[1]))
from sim_runner import Runner, workspace, hashes, oracle_inputs, ROMS, PHY, phy_file


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path)
    args = parser.parse_args()
    with workspace(args.out) as out:
        check(out)


def check(out):
    sim = Runner(out)
    sources = [
        Path(__file__),
        HERE / "gen_rom.py",
        HERE.parent / "tx_chain/oracle.c",
        HERE / "tb_gfsk_tx.sv",
        phy_file("sle_phy_gfsk_tx.v"),
        PHY / "sle_gfsk.h",
        *oracle_inputs(),
        PHY / "sle_phy.h",
    ]
    sources += ROMS

    before = hashes(sources)
    (out / "inputs.json").write_text(json.dumps(before, indent=2) + "\n")
    result = dict(status="FAIL", input_hashes_unchanged=False, cases=[])
    try:
        for name, expected in gen_rom.tables().items():
            if phy_file(name).read_text() != expected:
                raise RuntimeError(f"generated ROM differs: {name}")
        binary = sim.oracle(HERE.parent / "tx_chain/oracle.c")
        sim.run("oracle", [binary, out, "broadcast"])
        image = sim.compile(
            "tb_gfsk_tx", [HERE / "tb_gfsk_tx.sv", phy_file("sle_phy_gfsk_tx.v")], roms=True
        )
        stdout = sim.simulate(image)
        match = re.search(
            r"RESULT cycles=(\d+) transactions=(\d+) checked_samples=(\d+) "
            r"max_abs_error=(\d+) max_unstalled_interval=(\d+)",
            stdout,
        )
        if not match or "PASS gfsk_tx" not in stdout:
            raise RuntimeError("missing explicit simulation result")
        cycles, transactions, samples, error, interval = map(int, match.groups())
        if before != hashes(sources):
            raise RuntimeError("input hashes changed during check")
        result = {
            "status": "PASS",
            "input_hashes_unchanged": True,
            "cases": [
                {
                    "name": "gfsk_tx",
                    "parameters": {"MAX_BITS": 4096},
                    "cycles": cycles,
                    "transactions": transactions,
                }
            ],
            "checked_samples": samples,
            "max_abs_error": error,
            "max_unstalled_interval": interval,
            "scope": "three finite C-reference A1 waveforms and partial cancel; no synthesis or RF proof",
        }
        print(stdout.strip())
    finally:
        result["input_hashes_unchanged"] = before == hashes(sources)
        (out / "result.json").write_text(json.dumps(result, indent=2) + "\n")


if __name__ == "__main__":
    main()
