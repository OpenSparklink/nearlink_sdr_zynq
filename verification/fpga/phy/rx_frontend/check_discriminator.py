#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""One bounded integer-math/handshake run; outputs only in a fresh build dir."""

import argparse
import itertools
import json
from pathlib import Path
import random
import sys

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parents[1]))
from sim_runner import ROOT, Runner, workspace, hashes

RTL = ROOT / "gateware/rtl/phy/sle_phy_fm_discriminator.v"
LEAF = RTL.with_name("sle_phy_lag1.v")
TB = HERE / "tb_discriminator.sv"
MAX = (1 << 64) - 1


def vectors(smooth=True):
    """Convolve complete raw segments, then lag1; no RTL pipeline emulation.

    Python's unbounded sums and // implement mathematical floor independently
    of Verilog widths, sign extension, shifts, and history registers.
    """
    rows = []
    segment = []
    gaps = 0

    def add(op, i=0, q=0, tag=0):
        nonlocal gaps
        produce = bit = boundary = im = re = output_tag = 0
        if op in (2, 3, 4, 5):
            segment.clear()
            gaps = 0
        elif op == 0:
            assert -32768 <= i <= 32767 and -32768 <= q <= 32767
            assert 0 <= tag <= MAX
            # No modulo arithmetic: MAX -> 0 is a new raw segment.
            if segment and tag != segment[-1][2] + 1:
                gaps = min(gaps + 1, (1 << 32) - 1)
                segment.clear()
            segment.append((i, q, tag))
            needed = 4 if smooth else 2
            if len(segment) >= needed:
                if smooth:
                    window = segment[-4:]
                    points = [
                        tuple(
                            sum(
                                weight * sample[axis]
                                for weight, sample in zip((1, 2, 1), window[start : start + 3])
                            )
                            // 4
                            for axis in (0, 1)
                        )
                        for start in (0, 1)
                    ]
                else:
                    points = segment[-2:]
                (pi, pq), (ci, cq) = [point[:2] for point in points]
                im, re = cq * pi - ci * pq, ci * pi + cq * pq
                produce, bit = 1, int(im > 0 or (im == 0 and re < 0))
                boundary = int(len(segment) == needed)
                output_tag = tag - int(smooth)
        rows.append(
            f"{op} {i} {q} {tag:016x} {produce} {output_tag:016x} "
            f"{bit} {boundary} {im} {re} {gaps}\n"
        )

    def burst(start, points):
        for offset, (i, q) in enumerate(points):
            add(0, i, q, start + offset)

    add(3)
    # Initial always-ready burst: check exact latency and one IQ per clock.
    for tag in range(100):
        add(0, 32767 if tag & 1 else -32768, (tag * 997) % 65536 - 32768, tag)
    for _ in range(5):
        add(1)
    # All 5^4 signed corners including zero and exact cancellation.
    tag = 1000
    for pi, pq, i, q in itertools.product((-32768, -1, 0, 1, 32767), repeat=4):
        burst(tag, [(pi, pq), (pi, pq), (i, q), (i, q)])
        tag += 6
    # All 5^4 temporal corners of the four-sample convolution/lag window.
    # Reverse Q ordering supplies signed cross-products, including zero ties.
    for values in itertools.product((-32768, -1, 0, 1, 32767), repeat=4):
        burst(tag, list(zip(values, reversed(values))))
        tag += 6
    # Positive/negative sums in every residue class modulo four: distinguish
    # floor from truncation-to-zero, rounding-to-nearest, and early narrowing.
    for value in range(-7, 8):
        burst(tag, [(0, 7), (0, -3), (value, 2), (5, -value), (-2, 1)])
        tag += 8
    # The last old smoothed output is 102; backward raw 101 re-primes, then
    # raw 104 emits tag 103. Output tags alone would hide this raw break.
    burst(100, [(11, -7), (-5, 3), (9, 13), (-17, -19)])
    burst(101, [(3, -23), (29, 7), (-31, 11), (5, -37), (41, 2)])
    # Baseline equivalent: duplicate the last raw tag before its successor.
    burst(105, [(47, -3), (53, 17), (-59, 5), (61, -7)])
    burst(108, [(-67, 13), (71, -19), (73, 23), (-79, 29)])
    # Deterministic interior values, bubbles, duplicate/backward/forward gaps.
    rng = random.Random(126)
    for n in range(512):
        if n % 19 == 0:
            add(1, 12345, -23456, MAX)  # invalid noise must not update prev
        if n % 43 == 0:
            tag -= 1
        elif n % 61 == 0:
            tag -= 9
        elif n % 71 == 0:
            tag += 17
        else:
            tag += 1
        add(0, rng.randrange(-32768, 32768), rng.randrange(-32768, 32768), tag)
    # Each near-limit run is long enough to produce in either mode; MAX->0,
    # MAX->MAX and cold start at MAX must all re-prime without wrapping tags.
    for tag in (*range(MAX - 4, MAX + 1), MAX, *range(6), 5, 4, *range(5, 10)):
        add(0, -32768, -32768, tag)
    add(3)
    for tag in (MAX, *range(6)):
        add(0, 32767, -32768, tag)
    # Flush every pipeline occupancy/phase with valid input on control edges.
    # Repetition spans the fixed backpressure schedule, including held output.
    for op in (2, 3):
        for n in range(1, 13):
            add(op, 32767, -32768, 999)
            for tag in range(n):
                add(0, 32767 - tag, -32768 + tag, tag)
    # Force a held valid output before each flush (op4 cancel, op5 reset).
    for op in (4, 5):
        for tag in range(6):
            add(0, 30000, -30000 + tag, tag)
        add(op)
    add(2)
    for tag in range(10):
        add(0, 1, -1 if tag & 1 else 1, tag)
    for _ in range(16):
        add(1)
    return rows


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path)
    parser.add_argument("--smooth", action=argparse.BooleanOptionalAction, default=True)
    args = parser.parse_args()
    with workspace(args.out) as out:
        sim = Runner(out)
        rows = vectors(args.smooth)
        (out / "vectors.txt").write_text("".join(rows))
        sources = (RTL, LEAF, TB)
        (out / "inputs.json").write_text(
            json.dumps(hashes((*sources, Path(__file__))), indent=2) + "\n"
        )
        image = sim.compile(TB.stem, sources, parameters={"IQ_SMOOTH": int(args.smooth)})
        text = sim.simulate(image, "+VECTORS=vectors.txt")
        if text.count("PASS discriminator ") != 1:
            raise RuntimeError("missing or duplicate success summary")
        result = dict(
            iq_smooth=int(args.smooth), operations=len(rows), passed=True, summary=text.strip()
        )
        (out / "result.json").write_text(json.dumps(result, indent=2) + "\n")
        print(text.strip())


if __name__ == "__main__":
    main()
