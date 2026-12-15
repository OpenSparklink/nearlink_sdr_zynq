# SPDX-License-Identifier: AGPL-3.0-only
"""Annex E polar transform, scalar SC and FT2 3/4 segmentation."""

from functools import lru_cache
import hashlib
from pathlib import Path
import re

import numpy as np


def reliability():
    # Recover the standard N=1024 sequence only. An independently checked
    # digest pins it even when the RTL changes. Smaller masks are derived here.
    table = Path(__file__).resolve().parents[4] / "gateware/rtl/phy/ft2/sle_phy_polar_rank.v"
    words = {
        int(i): int(value, 16)
        for i, value in re.findall(r"8'd(\d+): rank_word = 80'h(\w+);", table.read_text())
    }
    ranks = [(words[128 + i // 8] >> (10 * (i % 8))) & 1023 for i in range(1024)]
    if len(set(ranks)) != 1024:
        raise ValueError("invalid Annex E rank permutation")
    sequence = sorted(range(1024), key=ranks.__getitem__)
    digest = hashlib.sha256(",".join(map(str, sequence)).encode()).hexdigest()
    if digest != "fbd7522273e81607ccc6eeaf2feb768ba13d4a14c46cf19bf1275e0714cee3f1":
        raise ValueError("Annex E reliability sequence mismatch")
    return sequence


SEQUENCE = reliability()


@lru_cache
def information_mask(n, k):
    selected = set([v for v in SEQUENCE if v < n][-k:])
    return tuple(i in selected for i in range(n))


def encode(n, bits):
    word = np.zeros(n, dtype=np.uint8)
    word[list(information_mask(n, len(bits)))] = bits
    stride = 1
    while stride < n:
        pairs = word.reshape(-1, 2 * stride)
        pairs[:, :stride] ^= pairs[:, stride:]
        stride *= 2
    return word.tolist()


def segments(bits):
    """FT2 Tables 20 and 24. Decompose the tail with 1 or 2 of each smaller size."""
    length = len(bits)
    sizes = []
    while length > 1440:
        length -= 768
        sizes.append((1024, 768))
    index = (length - 1) // 96
    for n, k in ((128, 90), (256, 189), (512, 382)):
        if not index:
            break
        count = 2 - (index % 2)
        sizes.extend([(n, k)] * count)
        index = (index - count) // 2
    pos = 0
    for n, k in sorted(sizes, reverse=True):
        yield n, bits[pos : pos + k]
        pos += k
    while pos < len(bits):
        yield 64, bits[pos : pos + 45]
        pos += 45


def recover(llrs, information):
    """Scalar min-sum oracle, matching the RTL's symmetric 12-bit saturation."""
    if len(llrs) == 1:
        bit = int(information[0] and llrs[0] < 0)
        return [bit], [bit]
    mid = len(llrs) // 2
    pairs = list(zip(llrs[:mid], llrs[mid:]))
    left = [(-1 if (a < 0) != (b < 0) else 1) * min(abs(a), abs(b)) for a, b in pairs]
    u_left, beta = recover(left, information[:mid])
    right = [max(-2047, min(2047, b + (-a if v else a))) for (a, b), v in zip(pairs, beta)]
    u_right, right_beta = recover(right, information[mid:])
    return u_left + u_right, [s ^ t for s, t in zip(beta, right_beta)] + right_beta
