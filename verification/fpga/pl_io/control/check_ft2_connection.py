#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""Generate independent CCM inputs and inspect the physical DAC words of the transport board TB."""

import argparse
import sys
from pathlib import Path

import numpy as np
from cryptography.hazmat.primitives.ciphers.aead import AESCCM
from scipy.signal import fftconvolve

root = Path(__file__).resolve().parents[4]
sys.path[:0] = [
    str(root / "verification/software/sle-stack/phy"),
    str(root / "verification/fpga/phy/ft2_rx"),
]
from polar_oracle import information_mask, recover, segments
from test_multirate_iq import crc_division, lsb_bits, polar_decode, psk_llr, rrc, sync2, whiten

LID = 0x66A275
SYNC = sync2(LID)
BASE_IV = bytes.fromhex("ba49c91274757677")
IV = (int.from_bytes(BASE_IV[:4], "little") ^ (SYNC & 0xFFFFFFFF)).to_bytes(4, "little") + BASE_IV[
    4:
]
CCM = AESCCM(bytes(range(16)), tag_length=4)


def nonce(direction, counter):
    return ((direction << 39) | counter).to_bytes(5, "little") + IV


def frames(length, terminal, tx_length=None):
    peer = bytes((0x51 + i) & 255 for i in range(length))
    length = tx_length or length
    local = b"".join((0x54535251 + i).to_bytes(4, "little") for i in range((length + 3) // 4))[
        :length
    ]
    return [
        (peer, int(terminal), 0, 0, 1),
        (local, int(not terminal), 0, 0, 0),
        (local, int(not terminal), 1, 1, 1),
    ]


def inspect(path, plain, direction, counter, sn, nesn, bad_mic=False, rate=2, pilot=16, seed=77):
    samples = np.loadtxt(path, dtype=int)
    sps = 16 // rate
    pre = 10 * rate
    # Recover the symbol count from the actual DAC takes and RRC tail.
    symbols, rem = divmod(len(samples) - (19 * sps + 1), sps)
    assert rem == 0 and symbols > pre + 66
    matched = fftconvolve(samples[:, 0] + 1j * samples[:, 1], rrc(sps))[20 * sps :: sps][:symbols]
    pairs = (psk_llr(matched, 2, np.arange(symbols)) < 0).astype(int).reshape(-1, 2)
    np.testing.assert_array_equal(pairs[:pre], 0)
    np.testing.assert_array_equal(pairs[pre : pre + 32].ravel(), lsb_bits(SYNC, 64))

    # Two control pilots, then a pilot between consecutive groups of data
    # symbols. Whitening continues across all codewords, excluding pilots.
    header = pairs[pre + 32 : pre + 66]
    body = pairs[pre + 66 :]
    np.testing.assert_array_equal(header[16::17], 0)
    np.testing.assert_array_equal(body[pilot :: pilot + 1], 0)
    control = np.delete(header, [16, 33], axis=0).ravel().tolist()
    data = np.delete(body, np.s_[pilot :: pilot + 1], axis=0).ravel().tolist()
    soft = [64 if not bit else -64 for bit in whiten(control + data, seed)]

    # A2 carries eight LQI/MCS bits followed by the 20-bit connection info.
    info = polar_decode(np.array(soft[:64])).tolist()
    assert info[28:] == crc_division(info[:28], 12, 0x80F, SYNC & 0xFFF), (path, "CRC12")
    length = len(plain) + 4
    flags = (sn << 3) | (nesn << 4)
    assert info[:28] == lsb_bits(6 | (flags << 8) | (length << 17), 28), (path, info)

    # MCS6 uses Annex E rate-3/4 blocks, including a variable-size final K.
    bits = []
    pos = 64
    layout = list(segments(range(length * 8 + 24)))
    dibits = sum(n for n, _ in layout) // 2
    assert len(body) == dibits + (dibits - 1) // pilot, (path, symbols)
    for n, block in layout:
        mask = information_mask(n, len(block))
        word, _ = recover(soft[pos : pos + n], mask)
        bits.extend(bit for bit, selected in zip(word, mask) if selected)
        pos += n
    assert pos == len(soft) and len(bits) == length * 8 + 24
    assert bits[-24:] == crc_division(bits[:-24], 24, 0x65B, 0x551234), (path, "CRC24")
    wire = np.packbits(bits[:-24], bitorder="little").tobytes()
    expected = CCM.encrypt(nonce(direction, counter), plain, b"\0")
    if bad_mic:
        expected = expected[:-1] + bytes([expected[-1] ^ 1])
    assert wire == expected, path
    if not bad_mic:
        assert CCM.decrypt(nonce(direction, counter), wire, b"\0") == plain
    print(
        f"{path.name}: {symbols} symbols, {len(samples)} physical pairs, CRC12/CRC24, SN={sn}, NESN={nesn}"
    )


def main():
    args = argparse.ArgumentParser(description=__doc__)
    args.add_argument("action", choices=["generate", "check"])
    args.add_argument("folder", type=Path)
    args.add_argument("length", type=int, choices=[4, 9, 251])
    args.add_argument("--tx-length", type=int, choices=range(1, 1521), metavar="BYTES")
    args.add_argument("--retry", action="store_true")
    args.add_argument("--instant", action="store_true")
    args.add_argument("--terminal", action="store_true")
    args.add_argument("--bad-mic", action="store_true")
    args.add_argument("--rate", type=int, choices=(1, 2, 4), default=2)
    args.add_argument("--pilot", type=int, choices=(4, 16), default=16)
    options = args.parse_args()
    assert IV == bytes(range(0x70, 0x78))
    if options.action == "generate":
        for role, name in ((False, "gateway.mem"), (True, "terminal.mem")):
            vector = b"".join(
                CCM.encrypt(nonce(d, c), p, b"\0")
                for p, d, c, _, _ in frames(options.length, role, options.tx_length)
            )
            (options.folder / name).write_text(vector.hex(" ") + "\n")
    elif options.instant:
        _, first, _ = frames(options.length, options.terminal)
        plain, direction, counter, sn, _ = first
        inspect(
            options.folder / "dac1.iq",
            plain,
            direction,
            counter,
            sn,
            1,
            rate=options.rate,
            pilot=options.pilot,
        )
    else:
        profile = dict(rate=options.rate, pilot=options.pilot)
        peer, first, reply = frames(options.length, options.terminal, options.tx_length)
        inspect(options.folder / "peer.iq", *peer, bad_mic=options.bad_mic, **profile)
        inspect(options.folder / "dac1.iq", *first, **profile)
        if options.retry:
            inspect(
                options.folder / "dac2.iq", *first, seed=95 if options.tx_length else 77, **profile
            )
        if not options.bad_mic:
            inspect(options.folder / ("dac3.iq" if options.retry else "dac2.iq"), *reply, **profile)


if __name__ == "__main__":
    main()
