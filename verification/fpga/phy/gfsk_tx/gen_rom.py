#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""Generate local GFSK constants from the public mathematical definitions.

No downloaded inputs. Output is deterministic text; --check is read-only.
"""

import argparse
import math
from itertools import product
from pathlib import Path

ROOT = Path(__file__).resolve().parents[4]


def round_away(x):
    return math.floor(x + 0.5) if x >= 0 else -math.floor(-x + 0.5)


def phase_table(sps):
    sigma = math.sqrt(math.log(2)) * sps / (2 * math.pi * 0.5)
    taps = [math.exp(-0.5 * (k / sigma) ** 2) for k in range(-2 * sps, 2 * sps + 1)]
    total = sum(taps)
    taps = [x / total for x in taps]
    words = []
    for left_pad, right_pad in [(0, 0), (1, 0), (0, 1), (2, 0), (0, 2)]:
        for bits in product((-1, 1), repeat=5 - left_pad - right_pad):
            window = (0,) * left_pad + bits + (0,) * right_pad
            for sub in range(sps):
                y = sum(tap * window[(sub + 4 * sps - k) // sps] for k, tap in enumerate(taps))
                words.append(round_away((1 << 32) * y / (4 * sps)) & 0xFFFFFFFF)
    return words


def tables():
    dphase = phase_table(8) + phase_table(4)
    dphase += [0] * (1024 - len(dphase))
    sine = [round_away(8000 * math.sin(2 * math.pi * j / 16384)) & 0xFFFF for j in range(4096)]
    envelope = []
    for size in (8, 16):
        for j in range(size):
            envelope.append(round_away(8000 * (0.5 - 0.5 * math.cos(math.pi * j / (size - 1)))))
        for j in range(size):
            envelope.append(round_away(32768 * (0.5 + 0.5 * math.cos(math.pi * j / (size - 1)))))
    return {
        "gfsk_dphase.mem": "".join(f"{x:08x}\n" for x in dphase),
        "gfsk_sine.mem": "".join(f"{x:04x}\n" for x in sine),
        "gfsk_envelope.mem": "".join(f"{x:04x}\n" for x in envelope),
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, default=ROOT / "gateware/rtl/phy/ft1")
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args()
    for name, content in tables().items():
        path = args.out / name
        if args.check:
            if path.read_text() != content:
                raise SystemExit(f"ROM mismatch: {path}")
        else:
            # Refuse replacement with changed constants; review it explicitly.
            if path.exists() and path.read_text() != content:
                raise SystemExit(f"refusing to overwrite changed ROM: {path}")
            path.write_text(content)
    print("PASS: GFSK ROM constants match" if args.check else "Generated GFSK ROM constants")


if __name__ == "__main__":
    main()
