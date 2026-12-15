#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""Check retained TX. Add --dac for ADI FIFO and multirate LMAC integration."""

import argparse
from pathlib import Path
import sys

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parents[1]))
from sim_runner import Runner, workspace, phy_file


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--dac", action="store_true")
    args = parser.parse_args()
    with workspace() as out:
        sim = Runner(out)
        sources = [
            phy_file(f"sle_phy_{name}.v") for name in ("frame_tx_bits", "gfsk_tx", "tx_frame_chain")
        ]
        for dual in (0, 1):
            image = sim.compile(
                "tb_retained_budget",
                [*sources, HERE / "tb_retained_budget.sv"],
                parameters={"DUAL_BANK": dual},
                roms=True,
            )
            print(sim.simulate(image, marker="PASS").strip())
        if args.dac:
            from check_multirate import NAMES, check_dac

            NAMES.extend(
                ("sle_phy_dac_boundary.v", "sle_phy_dac_hold.v", "sle_phy_tx_wave_select.v")
            )
            for multirate in (False, True):
                check_dac(sim, multirate)


if __name__ == "__main__":
    main()
