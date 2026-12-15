#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""Exercise both FT2 A2 snapshot banks with the connection TX regression IQ."""

import argparse
from pathlib import Path
import sys

import numpy as np

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parents[1]))
from sim_runner import ROOT, Runner, workspace, phy_file

sys.path.insert(0, str(ROOT / "verification/software/sle-stack/phy"))
from test_multirate_iq import CRC24_INIT, LID, SEED, sync2


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--tx-replay", type=Path, required=True, help="check_ft2_tx.py --work directory"
    )
    tx = parser.parse_args().tx_replay.resolve()
    with workspace() as out:
        sim = Runner(out)
        sources = (
            "ft2_rx",
            "ft2_rx_shared",
            "ft2_rate_norm",
            "ft2_llr_fifo",
            "ft2_eye_phase",
            "ft2_front",
            "ft2_symbol_rx",
            "ft2_timing_loop",
            "ft2_llr_pack",
            "ft2_raw_rx",
            "ft2_capture",
            "ft2_capture_score",
            "ft2_candidate_rank",
            "ft2_confirm_core",
            "ft2_product",
            "ft2_channel_filter",
            "ft2_cosine",
            "ft2_carrier",
            "ft2_iq_history",
            "ft2_layout",
            "polar_sc",
            "polar_rank",
        )
        image = sim.compile(
            "tb_ft2_rx",
            [*(phy_file(f"sle_phy_{name}.v") for name in sources), HERE / "tb_ft2_rx.sv"],
        )
        for name, length in (("short", 13), ("long", 255)):
            samples = np.loadtxt(tx / f"{name}.iq", dtype="<i2")
            assert samples.shape[1] == 2
            samples.tofile(out / f"{name}.iq16")
            wire = bytes.fromhex((tx / f"{name}.hex").read_text())
            assert len(wire) == length
            (out / f"{name}.mem").write_text("".join(f"{byte:02x}\n" for byte in wire))
        print(
            sim.simulate(
                image,
                f"+SYNC={sync2(LID):x}",
                f"+SLOT={SEED & 63:x}",
                f"+INIT={CRC24_INIT:x}",
                marker="PASS inactive",
            ).strip()
        )


if __name__ == "__main__":
    main()
