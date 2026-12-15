#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""Exercise the shared fixed-point RTL against the project's pinned Polar sequence."""

import argparse
import random
import sys
from pathlib import Path
from polar_oracle import encode, information_mask, recover

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parents[1]))
from sim_runner import RTL, Runner, workspace, phy_file

SIZES = ((64, 40), (64, 48), (64, 19), (64, 45), (128, 90), (256, 189), (512, 382), (1024, 768))


def run_vector(sim, image, llrs, expected):
    directory = sim.out
    n, k = len(llrs), len(expected)
    (directory / 'llr.mem').write_text(''.join(f'{int(v) & 255:02x}\n' for v in llrs))
    (directory / 'bits.mem').write_text(''.join(f'{v}\n' for v in expected))
    print(
        sim.simulate(
            image,
            f"+LOG_N={n.bit_length()-1}",
            f"+K={k}",
            "+LLR=llr.mem",
            "+EXPECTED=bits.mem",
            marker="PASS N=",
        ).strip()
    )


def regression(sim, image):
    rng = random.Random(42)
    for n, k in SIZES:
        bits = [rng.randrange(2) for _ in range(k)]
        word = encode(n, bits)
        # One actual hard sign error with a weak magnitude. The original
        # information serves as the oracle, independently of the RTL SC path.
        llrs = [96 if v == 0 else -96 for v in word]
        flip = rng.randrange(n)
        llrs[flip] = -1 if llrs[flip] > 0 else 1
        run_vector(sim, image, llrs, bits)

    for n, k in (*SIZES, (64, 1), (1024, 1024)):
        mask = information_mask(n, k)
        if (n, k) == (64, 40):
            assert sum((not info) << i for i, info in enumerate(mask)) == 0x00000117011F1FFF
        llrs = [rng.choice([0, 127, -128, rng.randint(-127, 127)]) for _ in range(n)]
        u, _ = recover(llrs, mask)
        run_vector(sim, image, llrs, [v for v, info in zip(u, mask) if info])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--rtl-dir", type=Path, default=RTL)
    args = parser.parse_args()
    with workspace() as out:
        sim = Runner(out)
        image = sim.compile(
            "tb_polar_sc",
            [
                phy_file("sle_phy_polar_sc.v", args.rtl_dir),
                phy_file("sle_phy_polar_rank.v", args.rtl_dir),
                HERE / "tb_polar_sc.sv",
            ],
        )
        regression(sim, image)


if __name__ == "__main__":
    main()
