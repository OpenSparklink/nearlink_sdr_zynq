# SPDX-License-Identifier: AGPL-3.0-only
"""Synthetic RX bits using GF(2) division independent of the RTL CRC recurrence."""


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


def frame_bits(payload, conn, *, wide=False):
    length = len(payload)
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
    header = low(info, 20)
    body = [b for byte in payload for b in low(byte, 8)]
    width = 32 if wide else 24
    plain = (
        header
        + crc(header, 12, 0x80F, sync & 0xFFF)
        + body
        + crc(body, width, 0x04C11DB7 if wide else 0x65B, 0xA1551234 if conn else 0x555555)
    )
    bits, r = low(sync, 32), 77
    for bit in plain:
        bits.append(bit ^ ((r >> 6) & 1))
        r = ((r << 1) & 127) ^ (0x11 if r & 64 else 0)
    return bits
