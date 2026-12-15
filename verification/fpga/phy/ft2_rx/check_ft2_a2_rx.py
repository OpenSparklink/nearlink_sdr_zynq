#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""Replay synthetic ordinary FT2 MCS6/MCS8 IQ through the shared RTL receiver."""

import argparse
import sys
from pathlib import Path

import numpy as np

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parents[1]))
from sim_runner import Runner, workspace, phy_file
from polar_oracle import encode, segments

SHORT_WIRE = bytes.fromhex("4525c246e09e429d5e978ee275")
# Independent Annex-E generator matrix + polynomial division, bit whitening,
# absolute symbol phase and pilot insertion. Encrypted plaintext "hello SLE",
# synthetic installed test session; the PHY treats its final four bytes as data.
SHORT_OCTANTS = (
    "101010101010101010103034527432543670167214523676347614365610345654701074705214721"
    "054503056103634363032123256141674145270101612541676303210501472705656543050525470"
    "3430125416565672127014321"
)


def replay(root, out, tx_replay):
    if tx_replay:
        tx_replay = tx_replay.resolve(strict=True)
    sys.path[:0] = [
        str(root / "verification/software/sle-stack/phy"),
    ]
    from test_multirate_iq import (
        crc_division,
        lsb_bits,
        sync2,
        whiten,
        psk_symbols,
        oracle_psk_iq,
    )

    rtl = root / "gateware/rtl/phy"
    sim = Runner(out)
    sources = [
        phy_file(f"sle_phy_{name}.v", rtl)
        for name in (
            "ft2_sync",
            "ft2_layout",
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
            "polar_sc",
            "polar_rank",
        )
    ]
    image = sim.compile("tb_ft2_a2_rx", [*sources, HERE / "tb_ft2_a2_rx.sv"])

    def case(
        wire,
        status=1,
        *,
        lid=0x27415D,
        seed=0x57,
        init=0x1256BA,
        flags=8,
        gap=3,
        tx_samples=None,
        pilot=16,
        rate=2,
        mcs=6,
    ):
        preamble = rate * 10
        sps = 16 // rate
        length = len(wire)
        sync = sync2(lid)
        info = (length << 9) | flags | (4 if length == 0 else 0)
        raw = lsb_bits(mcs | (info << 8), 28)
        head = raw + crc_division(raw, 12, 0x80F, sync & 0xFFF)
        if status == 2:
            head[-1] ^= 1
        code = encode(64, head)
        if length:
            raw = np.unpackbits(np.frombuffer(wire, dtype=np.uint8), bitorder="little").tolist()
            body = raw + crc_division(raw, 24, 0x65B, init)
            if status == 0:
                body[-1] ^= 1
            if mcs == 8:
                code.extend(body)
            else:
                for n, block in segments(body):
                    code.extend(encode(n, block))
        white = whiten(code, seed)
        labels = []
        for i in range(0, len(white), 2):
            labels.extend(white[i : i + 2])
            period = 16 if i < 64 else pilot
            if period and (i + 2) % (2 * period) == 0 and i + 2 < len(white) and (i != 62 or pilot):
                labels.extend([0, 0])
        symbols = np.r_[
            np.tile([np.exp(1j * np.pi / 4), 1], preamble // 2),
            psk_symbols(lsb_bits(sync, 64), 2, start=preamble),
            psk_symbols(labels, 2, start=preamble + 32),
        ]
        if (
            mcs == 6
            and rate == 2
            and pilot == 16
            and wire == SHORT_WIRE
            and flags == 8
            and status in (1, 3)
        ):
            octants = "".join(
                str(x) for x in np.rint(np.angle(symbols) / (np.pi / 4)).astype(int) % 8
            )
            assert octants == SHORT_OCTANTS
        iq = oracle_psk_iq(symbols, sps)
        # Stop half a body codeword early; the consumer then cancels the gap.
        if status == 3:
            iq = iq[: 80 + 8 * (len(symbols) - 17)]
        samples = np.rint(np.column_stack((iq.real, iq.imag)) * 30000).astype("<i2")
        if tx_samples:
            samples = np.loadtxt(tx_samples, dtype="<i2")
            assert samples.shape == (len(iq), 2)
        samples.tofile(out / "frame.iq16")
        (out / "wire.mem").write_text("".join(f"{b:02x}\n" for b in wire))
        (out / "coded.mem").write_text("".join(f"{b}\n" for b in white))
        print(
            sim.simulate(
                image,
                f"+CODED={len(white)}",
                f"+IQ={out/'frame.iq16'}",
                f"+WIRE={out/'wire.mem'}",
                f"+GAP={gap}",
                f"+RATE={rate.bit_length()-1}",
                f"+ANCHOR={(preamble+10)*sps}",
                *(["+PILOT4"] if pilot == 4 else []),
                *(["+NOPILOT"] if pilot == 0 else []),
                f"+MCS={mcs}",
                f"+LENGTH={length}",
                f"+SYMBOLS={len(symbols)}",
                f"+LID={lid:x}",
                f"+SLOT={seed&63:x}",
                f"+INIT={init:x}",
                f"+INFO={info:x}",
                f"+SYNC={sync:x}",
                f"+STATUS={status}",
                marker="PASS length=",
            ).strip(),
            flush=True,
        )

    case(SHORT_WIRE, mcs=8, pilot=0)
    case(bytes(range(255)), mcs=8, rate=4, gap=1, pilot=0)
    case(b"", mcs=8)
    case(SHORT_WIRE, mcs=8)
    case(SHORT_WIRE, mcs=8, status=0)
    case(bytes(range(255)), mcs=8, pilot=4, rate=4, gap=1)
    for rate in (1, 4):
        case(SHORT_WIRE, rate=rate)
        case(bytes(range(255)), flags=0x58, pilot=4, rate=rate, gap=1)
    case(b"", lid=0xAD82B3, seed=108, flags=0x18)
    case(b"\xa5", lid=0x653204, seed=0x41, init=0x321EAD, flags=0x72, gap=0)
    case(bytes(range(91)), gap=0)  # three N64 tails; the last has one information bit
    case(SHORT_WIRE)
    case(bytes(range(255)), flags=0x58, pilot=4)
    case(SHORT_WIRE, status=0)
    case(SHORT_WIRE, status=2)
    case(SHORT_WIRE, status=3)
    case(SHORT_WIRE[:-1] + bytes([SHORT_WIRE[-1] ^ 1]))  # changed MIC with valid PHY CRC
    case(bytes(range(255)), flags=0x58, gap=0)
    case(bytes(range(255)), flags=0x58)
    if tx_replay:
        for name in ("empty", "short", "long"):
            wire = bytes.fromhex((tx_replay / f"{name}.hex").read_text())
            for flip in (0, 1):
                filename = name + (".iq.flip" if flip else ".iq")
                print(f"RTL TX -> RTL RX: {filename}", flush=True)
                case(wire, flags=8 | (flip << 4), tx_samples=tx_replay / filename)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--project-root", type=Path, default=HERE.parents[3])
    parser.add_argument(
        "--tx-replay", type=Path, help="ft2_tx replay directory with both NESN variants"
    )
    args = parser.parse_args()
    with workspace() as directory:
        replay(args.project_root.resolve(), Path(directory), args.tx_replay)


if __name__ == "__main__":
    main()
