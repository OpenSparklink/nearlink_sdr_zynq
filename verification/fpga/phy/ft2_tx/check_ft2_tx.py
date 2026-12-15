#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""Decode actual RTL samples, including both sealed NESN variants."""

import argparse
import struct
import sys
from pathlib import Path

import numpy as np
from cryptography.hazmat.primitives.ciphers.aead import AESCCM
from scipy import signal

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parents[1]))
from sim_runner import ROOT as root, Runner, phy_file

sys.path[:0] = [
    str(root / "verification/software/sle-stack/phy"),
    str(HERE.parent / "ft2_rx"),
]
from test_multirate_iq import (
    CRC24_INIT,
    LID,
    SEED,
    crc_division,
    lsb_bits,
    oracle_psk_iq,
    polar_decode,
    psk_llr,
    psk_symbols,
    rrc,
    sync2,
    whiten,
)
from polar_oracle import encode, information_mask, recover, segments

ccm = AESCCM(bytes(range(16)), tag_length=4)
nonce = bytes.fromhex("01000000807071727374757677")
sync = sync2(LID)


def check(path, clear, wire, flip, pilot_interval=16, rate=2):
    preamble = 10 * rate
    sps = 16 // rate
    info = 8 | (int(not wire) << 2) | (flip << 4) | (len(wire) << 9)
    control = lsb_bits(6 | (info << 8), 28)
    header = control + crc_division(control, 12, 0x80F, sync & 0xFFF)
    data = []
    layout = []
    if wire:
        payload = np.unpackbits(np.frombuffer(wire, dtype=np.uint8), bitorder="little").tolist()
        body = payload + crc_division(payload, 24, 0x65B, CRC24_INIT)
        for n, block in segments(body):
            data.extend(encode(n, block))
            layout.append((n, len(block)))
    white = whiten(encode(64, header) + data, SEED)
    head, data = white[:64], white[64:]
    labels = []
    field_pos = [[], []]
    for f, bits in enumerate((head, data)):
        for offset in range(0, len(bits), 2):
            field_pos[f].append(preamble + 32 + len(labels))
            labels.append(bits[offset : offset + 2])
            period = 16 if f == 0 else pilot_interval
            if (offset + 2) % (2 * period) == 0 and (offset + 2 < len(bits) or f == 0 and wire):
                labels.append([0, 0])
    sym = np.r_[
        np.tile([np.exp(1j * np.pi / 4), 1.0], preamble // 2),
        psk_symbols(lsb_bits(sync, 64), 2, start=preamble),
        psk_symbols(np.ravel(labels), 2, start=preamble + 32),
    ]
    pair = np.loadtxt(path)
    iq = pair[:, 0] + 1j * pair[:, 1]
    # The integer LUT rounds each phase contribution independently. The
    # inverse-DFT pulse and analytic TX coefficients agree within 1e-6.
    ref = oracle_psk_iq(sym, sps) * 32768
    np.testing.assert_allclose(iq.real, ref.real, atol=10.6, rtol=0)
    np.testing.assert_allclose(iq.imag, ref.imag, atol=10.6, rtol=0)
    rx = signal.fftconvolve(iq, rrc(sps))[20 * sps :: sps][: len(sym)]
    np.testing.assert_array_equal(
        np.rint(np.angle(rx) * 4 / np.pi).astype(int) % 8,
        np.rint(np.angle(sym) * 4 / np.pi).astype(int) % 8,
    )
    hpos = np.array(field_pos[0])
    bits = (psk_llr(rx[hpos], 2, hpos) < 0).astype(int)
    info = polar_decode((1 - 2 * np.array(whiten(bits.tolist(), SEED))) * 64)
    np.testing.assert_array_equal(info, header)
    np.testing.assert_array_equal(
        info[-12:], crc_division(info[:-12].tolist(), 12, 0x80F, sync & 0xFFF)
    )
    if wire:
        dpos = np.array(field_pos[1])
        received = (psk_llr(rx[dpos], 2, dpos) < 0).astype(int).tolist()
        # Whitening continues across the field boundary, excluding pilots.
        soft = [64 if not b else -64 for b in whiten(bits.tolist() + received, SEED)[64:]]
        recovered = []
        pos = 0
        for n, k in layout:
            mask = information_mask(n, k)
            u, _ = recover(soft[pos : pos + n], mask)
            recovered += [b for b, selected in zip(u, mask) if selected]
            pos += n
        assert recovered[-24:] == crc_division(recovered[:-24], 24, 0x65B, CRC24_INIT)
        actual = np.packbits(recovered[:-24], bitorder="little").tobytes()
        assert actual == wire and ccm.decrypt(nonce, actual, b'\0') == clear
    print(
        f"PASS {path.name} {len(sym)} symbols, {len(iq)} samples; max IQ error {max(abs(iq-ref)):.2f} LSB"
    )


def vivado(sim, tool, *args):
    launcher = root / "verification/fpga/vivado_sim.sh"
    sim.run(f"{tool}-{len(sim.commands)}", ["bash", launcher, tool, *args], timeout=300)


def simulate(sim, image, *options):
    if image.suffix == ".vvp":
        sim.simulate(image, *("+" + opt for opt in options))
        return
    arguments = [item for option in options for item in ("-testplusarg", option)]
    vivado(sim, "xsim", image.name, "-runall", *arguments)


def compile_and_check_lengths(args, extended):
    tb = Path(__file__).with_name("tb_ft2_tx.sv")
    design = [
        "sle_phy_ft2_layout.v",
        "sle_phy_ft2_sync.v",
        "sle_phy_ft2_shape.v",
        "sle_phy_ft2_tx.v",
    ]
    image = args.work / ("tx_wide" if extended else "tx")
    sources = [
        *(phy_file(name, args.rtl) for name in design),
        phy_file("sle_phy_polar_rank.v"),
    ]
    if args.simulator == "iverilog":
        image = args.runner.compile(
            "tb_ft2_tx", [*sources, tb], parameters={"LONG_4M": int(extended)}
        )
    else:
        vivado(args.runner, "xvlog", *sources)
        vivado(args.runner, "xvlog", "-sv", tb)
        vivado(
            args.runner,
            "xelab",
            "tb_ft2_tx",
            "--timescale",
            "1ns/1ps",
            "--generic_top",
            f"LONG_4M={int(extended)}",
            "-s",
            image.name,
        )
    table = image.with_suffix(".layout")
    rate = 4 if extended else 2
    sps = 16 // rate
    simulate(args.runner, image, f"LAYOUT={table}", f"RATE={rate.bit_length()-1}")
    rows = np.loadtxt(table, dtype=int)
    assert rows.shape == (2048 if extended else 256, 6)
    for length, row in enumerate(rows):
        modes = [n for n, _ in segments(range(8 * length + 24))] if length else []
        bits = sum(modes)
        np.testing.assert_array_equal(
            row,
            [
                *(modes.count(n) for n in (1024, 512, 256, 128, 64)),
                sps * (65 + 10 * rate + bits // 2 + bits // 32 + 19) + 1,
            ],
        )
    print(f"PASS all {len(rows)} wire lengths: Polar block counts and real DAC lengths")
    return image


def check_aggregate(args):
    image = compile_and_check_lengths(args, True)
    # Three unfragmented SDU records, each with DTAP and one SSAP notification.
    header = struct.pack("<HHHBBHH", 490 << 3, 10, 486, 15, 3, 2, 480)
    clear = b"".join(header + bytes((i + j) & 255 for j in range(480)) for i in range(3))
    wire = ccm.encrypt(nonce, clear, b"\0")
    assert len(wire) == 1480
    src = args.work / "aggregate.hex"
    src.write_text("".join(f"{v:02x}\n" for v in wire))
    path = args.work / "aggregate.iq"
    for flip in (0, 1):
        simulate(
            args.runner,
            image,
            "RATE=2",
            f"LENGTH={len(wire)}",
            f"OUT={path}",
            f"BYTES={src}",
            *(["FLIP"] if flip else []),
        )
        check(path.with_suffix(".iq.flip") if flip else path, clear, wire, flip, rate=4)


def main():
    p = argparse.ArgumentParser()
    p.add_argument(
        "--work", type=Path, required=True, help="directory shared with the Vivado container"
    )
    p.add_argument("--simulator", choices=("iverilog", "xsim"), default="iverilog")
    p.add_argument("--rtl", type=Path, default=root / "gateware/rtl/phy")
    args = p.parse_args()
    args.work = args.work.resolve()
    args.rtl = args.rtl.resolve()
    args.work.mkdir(parents=True, exist_ok=True)
    if any(args.work.iterdir()):
        p.error("--work must be empty")
    args.runner = Runner(args.work)
    image = compile_and_check_lengths(args, False)
    for name, clear in (("empty", b""), ("short", b"hello SLE"), ("long", bytes(range(251)))):
        wire = ccm.encrypt(nonce, clear, b'\0') if clear else b""
        if name == "short":
            assert wire.hex() == "4525c246e09e429d5e978ee275"
        path = args.work / f"{name}.iq"
        src = args.work / f"{name}.hex"
        src.write_text("".join(f"{v:02x}\n" for v in wire))
        simulate(args.runner, image, f"LENGTH={len(wire)}", f"OUT={path}", f"BYTES={src}")
        check(path, clear, wire, 0)
        check(path.with_suffix(".iq.flip"), clear, wire, 1)

    wire = ccm.encrypt(nonce, bytes(range(251)), b"\0")
    for profile, mhz in ((0, 1), (2, 4)):
        path = args.work / f"long-{mhz}m.iq"
        simulate(
            args.runner,
            image,
            f"RATE={profile}",
            "LENGTH=255",
            f"BYTES={args.work/'long.hex'}",
            f"OUT={path}",
        )
        for flip in (0, 1):
            check(
                path.with_suffix(".iq.flip") if flip else path,
                bytes(range(251)),
                wire,
                flip,
                rate=mhz,
            )
    path = args.work / "pilot4.iq"
    simulate(
        args.runner, image, "PILOT4", "LENGTH=255", f"OUT={path}", f"BYTES={args.work/'long.hex'}"
    )
    for flip in (0, 1):
        check(path.with_suffix(".iq.flip") if flip else path, bytes(range(251)), wire, flip, 4)

    check_aggregate(args)


if __name__ == "__main__":
    main()
