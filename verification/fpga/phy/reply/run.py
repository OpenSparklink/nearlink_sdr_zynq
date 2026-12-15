#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""Exercise the live reply executor with known and unknown tail lengths."""

from pathlib import Path
import sys

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parents[1]))
from sim_runner import Runner, workspace, phy_file


def main():
    with workspace() as out:
        sim = Runner(out)
        sources = [
            phy_file("sle_phy_ft1_rx_config.v"),
            phy_file("sle_phy_rx_publish_arbiter.v"),
            phy_file("sle_phy_rx_group_aggregate.v"),
            phy_file("sle_phy_frame_rx.v"),
            phy_file("sle_phy_reply_tx_history.v"),
            phy_file("sle_phy_reply_exec.v"),
            HERE / "tb_reply_exec.sv",
        ]
        for tail in (512, -1):
            image = sim.compile("tb_reply_exec", sources, parameters={"TAIL": tail})
            print(sim.simulate(image, marker="PASS reply_exec").strip())


if __name__ == "__main__":
    main()
