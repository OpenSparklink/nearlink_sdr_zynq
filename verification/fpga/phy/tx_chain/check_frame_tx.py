#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""Finite A1/A2 frame check (including header-only empty A2) and two
capacity-specific waveform checks."""

import argparse
import json
from pathlib import Path
import re

import sys

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parents[1]))
from sim_runner import Runner, workspace, hashes, oracle_inputs, ROMS, PHY, phy_file


def remainder(n, polynomial):
    while n.bit_length() >= polynomial.bit_length():
        n ^= polynomial << (n.bit_length() - polynomial.bit_length())
    return n


def crc(bits, width, polynomial, seed):
    # Independent polynomial long division, not the RTL or C CRC recurrence.
    message = int("".join(map(str, bits)), 2) if bits else 0
    r = remainder((seed << len(bits)) ^ (message << width), (1 << width) | polynomial)
    return [(r >> j) & 1 for j in range(width - 1, -1, -1)]


def expected_frame(connect, length, info, seed, lid, crc32, init):
    if connect:
        at = (lid << 2) | 1
        code = at | (remainder(at << 5, 0x25) << 26)
        r = 31
        sync = []
        for j in range(31):
            sync.append(((code >> j) & 1) ^ ((r >> 4) & 1))
            r = ((r << 1) & 31) | (((r >> 1) ^ (r >> 4)) & 1)
        sync.append(0)
        runs = [len(x) for x in re.findall("0+|1+", "".join(map(str, sync)))]
        if max(runs) >= 7 or sum(a != b for a, b in zip(sync, sync[1:])) >= 26:
            raise RuntimeError(f"fixture LID {lid:06x} violates sync rules")
    else:
        sync = [(0x5A2BDA62 >> j) & 1 for j in range(32)]
    h = [(info >> j) & 1 for j in range(20)]
    p = [((j * 29 + length) >> b) & 1 for j in range(length) for b in range(8)]
    width = 32 if connect and crc32 else 24
    body_init = (init if width == 32 else init & 0xFFFFFF) if connect else 0x555555
    plain = h + crc(h, 12, 0x80F, sum(x << j for j, x in enumerate(sync[:12]))) + p
    # Empty A2 has no data part and no body CRC (D-A2-CRC, inferred).
    if not (connect and info & 4 and length == 0):
        plain += crc(p, width, 0x04C11DB7 if width == 32 else 0x65B, body_init)
    out = sync[:]
    r = seed
    for b in plain:
        out.append(b ^ ((r >> 6) & 1))
        r = ((r << 1) & 127) ^ (0x11 if r & 64 else 0)
    return out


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
        HERE / "oracle.c",
        HERE / "tb_frame_tx.sv",
        HERE.parent / "gfsk_tx/tb_wave_capacity.sv",
        phy_file("sle_phy_frame_tx_bits.v"),
        phy_file("sle_phy_gfsk_tx.v"),
        *oracle_inputs(),
        PHY / "sle_phy.h",
        PHY / "sle_gfsk.h",
    ]
    sources += ROMS
    before = hashes(sources)
    (out / "inputs.json").write_text(json.dumps(before, indent=2) + "\n")
    result = dict(status="FAIL", input_hashes_unchanged=False, cases=[])
    try:
        binary = sim.oracle(HERE / "oracle.c")
        manifest = sim.run("oracle", [binary, out])
        for row in manifest.splitlines():
            name, conn, length, info, seed, lid, c32, init, nb = row.split()
            expected = expected_frame(
                int(conn),
                int(length),
                int(info, 16),
                int(seed, 16),
                int(lid, 16),
                int(c32),
                int(init, 16),
            )
            actual = [int(x, 16) for x in (out / f"{name}.bits").read_text().split()]
            if actual != expected or len(actual) != int(nb):
                raise RuntimeError(f"C/GF(2) frame mismatch: {name}")
        (out / "cases.txt").write_text(manifest)
        image = sim.compile(
            "tb_frame_tx", [HERE / "tb_frame_tx.sv", phy_file("sle_phy_frame_tx_bits.v")]
        )
        log = sim.simulate(image)
        m = re.search(r"RESULT frame_tx cycles=(\d+) transactions=(\d+) bits=(\d+)", log)
        if not m or "PASS frame_tx" not in log:
            raise RuntimeError("missing frame PASS")
        result["cases"].append({"name": "frame_tx", "cycles": int(m[1]), "transactions": int(m[2])})
        result["frame_bits_checked"] = int(m[3])
        print(log.strip())
        for name, capacity, nbits in [("gfsk_tx", 4096, 184), ("gfsk_tx_long", 16472, 16472)]:
            image = sim.compile(
                "tb_wave_capacity",
                [HERE.parent / "gfsk_tx/tb_wave_capacity.sv", phy_file("sle_phy_gfsk_tx.v")],
                parameters={"MAX_BITS": capacity, "N_BITS": nbits},
                roms=True,
            )
            log = sim.simulate(image)
            m = re.search(
                r"RESULT wave cycles=(\d+) samples=(\d+) max_error=(\d+) max_gap=(\d+)", log
            )
            if not m or "PASS wave" not in log:
                raise RuntimeError(f"missing {name} PASS")
            if int(m[2]) != 4 * nbits + 56:
                raise RuntimeError("wrong wave length")
            result["cases"].append(
                {
                    "name": name,
                    "cycles": int(m[1]),
                    "transactions": 1,
                    "parameters": {"MAX_BITS": capacity},
                    "samples": int(m[2]),
                    "max_error": int(m[3]),
                    "max_gap": int(m[4]),
                }
            )
            print(name, log.strip())
        if hashes(sources) != before:
            raise RuntimeError("inputs changed during check")
        result["status"] = "PASS"
    finally:
        result["input_hashes_unchanged"] = hashes(sources) == before
        (out / "result.json").write_text(json.dumps(result, indent=2) + "\n")


if __name__ == "__main__":
    main()
