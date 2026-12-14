#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""Bounded queue and real control/RX checks; use --out to retain artifacts."""

import argparse
import hashlib
import json
import math
from pathlib import Path
import re
import shutil
import sys

ROOT = Path(__file__).resolve().parents[4]
HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parents[1]))
from sim_runner import Runner, workspace, hashes

PHY = (
    "sle_phy_lag1.v",
    "sle_phy_fm_discriminator.v",
    "sle_phy_frame_rx.v",
    "sle_phy_rx_frame_chain.v",
    "sle_phy_rx_frame_queue.v",
)


def vectors(out):
    """Independent GF(2) polynomial division, then synthetic quadrature IQ.

    Exercises the real discriminator, smooth filter and four lane parser.
    These are not RF/GFSK or performance acceptance waveforms.
    """

    def rem(n, polynomial):
        while n.bit_length() >= polynomial.bit_length():
            n ^= polynomial << (n.bit_length() - polynomial.bit_length())
        return n

    def low(n, width):
        return [(n >> j) & 1 for j in range(width)]

    def crc(bits, width, polynomial, initial):
        message = 0
        for b in bits:
            message = (message << 1) | b
        residue = rem(
            ((initial & ((1 << width) - 1)) << len(bits)) ^ (message << width),
            (1 << width) | polynomial,
        )
        return low(residue, width)[::-1]

    rows = []
    cases = (
        (1, 256, True),
        (2, 2047, True),
        (3, 256, True),
        (4, 0, False),
        (5, 19, True),
        (6, 19, True),
    )
    for ident, length, conn in cases:
        if conn:
            a = (0x66A275 << 2) | 1
            code = a | (rem(a << 5, 0x25) << 26)
            r, sync = 31, 0
            for j in range(31):
                sync |= (((code >> j) & 1) ^ ((r >> 4) & 1)) << j
                r = ((r << 1) & 31) | (((r >> 1) ^ (r >> 4)) & 1)
        else:
            sync = 0x5A2BDA62
        info = (length << 9) | 0x6A if conn else (length << 12) | 3
        payload = bytes(
            ((73 * j) ^ (j >> 3) ^ (j >> 8) ^ (ident * 29) ^ 0x5A) & 255 for j in range(length)
        )
        header = low(info, 20)
        body = [b for byte in payload for b in low(byte, 8)]
        plain = (
            header
            + crc(header, 12, 0x80F, sync & 0xFFF)
            + body
            + crc(body, 24, 0x65B, 0xA1551234 if conn else 0x555555)
        )
        seed = 77
        bits, r = low(sync, 32), seed
        for bit in plain:
            bits.append(bit ^ ((r >> 6) & 1))
            r = ((r << 1) & 127) ^ (0x11 if r & 64 else 0)
        # 16-point constant-envelope CPFSK: +/-pi/8 per sample (four samples
        # per symbol, eight for 2M at 16 MS/s). Prime the actual three-tap front end before sync.
        iq, quadrant = [(10000, 0)] * 16, 0
        points = tuple(
            (
                round(10000 * math.cos(j * math.pi / 8)),
                round(10000 * math.sin(j * math.pi / 8)),
            )
            for j in range(16)
        )
        for bit in bits:
            for _ in range(8 if ident == 5 else 4):
                quadrant = (quadrant + (1 if bit else 15)) % 16
                iq.append(points[quadrant])
        iq += [points[quadrant]] * 16
        (out / f"iq-{ident}.txt").write_text("".join(f"{i} {q}\n" for i, q in iq))
        rows.append(
            dict(
                id=ident,
                length=length,
                connect=conn,
                samples=len(iq),
                payload_sha256=hashlib.sha256(payload).hexdigest(),
            )
        )
    (out / "vectors.json").write_text(json.dumps(rows, indent=2) + "\n")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument(
        "--lmac-only",
        action="store_true",
        help="actual LMAC RX queue/owner composition",
    )
    mode.add_argument(
        "--service-only",
        action="store_true",
        help="measure only the real RETAINED queue copy interval; not full Q qualification",
    )
    args = parser.parse_args()
    with workspace(args.out) as out:
        check(args, out)


def check(args, out):
    sim = Runner(out, timeout=240)
    queue = ROOT / "gateware/rtl/phy/sle_phy_rx_frame_queue.v"
    unit = HERE / "tb_rx_queue.sv"
    integration = HERE / "tb_rx_queue_control.sv"
    sources = [
        ROOT / "gateware/rtl/control/sle_pl_io_rx_control.v",
        ROOT / "gateware/rtl/control/sle_pl_io_epoch_observer.v",
    ]
    sources += [ROOT / "gateware/rtl/phy" / n for n in PHY]
    inputs = list(dict.fromkeys([*sources, unit, integration, Path(__file__)]))
    lmac = [
        ROOT / "gateware/rtl/phy" / name
        for name in (
            "sle_lmac_plain_owner.v",
            "sle_lmac_rx_commit.v",
            "sle_lmac_tx_commit.v",
        )
    ]
    lmac += [ROOT / "gateware/rtl/control/sle_io_rx_owner.v"]
    inputs += [*lmac, HERE / "tb_context_owner_bram.sv"]
    if args.service_only:
        inputs = [queue, unit, Path(__file__), *lmac]
    if args.lmac_only:
        inputs = [queue, unit, HERE / "tb_context_owner_bram.sv", Path(__file__), *lmac]

    before = hashes(inputs)
    (out / "inputs.json").write_text(json.dumps(before, indent=2) + "\n")
    for p in inputs:
        dest = out / "source" / p.relative_to(ROOT)
        dest.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(p, dest)
    result = dict(
        status="FAIL",
        scope="finite RTL only; no kernel, board, RF, synthesis or service bound",
    )

    try:
        if not args.service_only:
            result["modes"] = {}
            for binding in (1, 2):
                image = sim.compile(
                    unit.stem, [queue, unit, *lmac], parameters={"LMAC_TEST": binding}
                )
                output = sim.simulate(image)
                marker = re.search(r"PASS_RX_LMAC checks=(\d+) cycles=(\d+)", output)
                if not marker or before != hashes(inputs):
                    raise RuntimeError("missing LMAC queue result or changed inputs")
                result["modes"][str(binding)] = dict(checks=int(marker[1]), cycles=int(marker[2]))
            bram_top = "tb_context_owner_bram"
            image = sim.compile(bram_top, [HERE / f"{bram_top}.sv", *lmac[:3]], strict=True)
            bram_output = sim.simulate(image)
            if "PASS BRAM context owner:" not in bram_output or before != hashes(inputs):
                raise RuntimeError("missing BRAM owner result or changed inputs")
            result["bram_owner"] = bram_output.splitlines()[0]
            if args.lmac_only:
                result.update(
                    status="PASS",
                    input_hashes_unchanged=True,
                    scope="actual RX queue/plain owner plus asynchronous connection binding; direct byte fixtures; no PHY/driver/RF proof",
                )
                print(json.dumps(result), flush=True)
                return
        if args.service_only:
            image = sim.compile(unit.stem, [queue, unit, *lmac], parameters={"SERVICE_TEST": 1})
            measured = sim.simulate(image)
            rows = re.findall(
                r"^QUEUE_SERVICE length=(\d+) offer_to_consume=(\d+)$", measured, re.M
            )
            if [int(n) for n, _ in rows] != [
                0,
                1,
                251,
                255,
                2047,
            ] or "PASS_RX_QUEUE_SERVICE " not in measured:
                raise RuntimeError("incomplete queue service measurement")
            if before != hashes(inputs):
                raise RuntimeError("service inputs changed")
            result.update(
                status="PASS",
                input_hashes_unchanged=True,
                scope="RETAINED source queue only, pre-reserved empty bank, continuous synchronous source; excludes PHY arbitration, CPU, CDC and RF",
                cases=[dict(length=int(n), offer_to_consume_clocks=int(t)) for n, t in rows],
            )
            print(json.dumps(result), flush=True)
            return
        vectors(out)
        for bench, label, success, rtl in (
            (integration, "unbound", "PASS_GFSK_POLL", sources),
            (unit, "reservations", "PASS_RX_RESERVATIONS", [queue]),
            (integration, "retain-control", "PASS_RX_RETAIN_CONTROL", sources),
        ):
            params = {"UNBOUND_RX": 1} if label == "unbound" else {}
            image = sim.compile(bench.stem, [bench, *rtl, *lmac], parameters=params)
            retained = sim.simulate(image, "+DIR=" + str(out), label=label)
            markers = re.findall(rf"^{success} checks=(\d+) cycles=(\d+)$", retained, re.M)
            if len(markers) != 1 or int(markers[0][0]) <= 0:
                raise RuntimeError("missing retained slot checks: " + label)
            result[label] = dict(checks=int(markers[0][0]), cycles=int(markers[0][1]))
        cases = re.findall(
            r"^CASE_RX_RETAIN_CONTROL id=(\d+) length=(\d+) slot=(\d+) gen=(\d+)$", retained, re.M
        )
        if [tuple(map(int, row)) for row in cases] != [
            (2, 2047, 1, 0),
            (2, 2047, 1, 0),
            (1, 256, 0, 0),
            (2, 2047, 1, 0),
            (3, 256, 0, 1),
            (4, 0, 0, 2),
        ]:
            raise RuntimeError("missing retained indexed snapshot cases")
        if before != hashes(inputs):
            raise RuntimeError("input changed during check")
        result.update(
            status="PASS",
            input_hashes_unchanged=True,
            checks=sum(row["checks"] for row in result["modes"].values())
            + result["unbound"]["checks"]
            + result["reservations"]["checks"]
            + result["retain-control"]["checks"],
        )
        print(json.dumps(result), flush=True)
    except Exception as error:
        result["error"] = str(error)
        raise
    finally:
        filename = "service-result.json" if args.service_only else "result.json"
        (out / filename).write_text(json.dumps(result, indent=2) + "\n")


if __name__ == "__main__":
    main()
