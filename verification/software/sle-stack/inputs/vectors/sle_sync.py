#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""GB/T 46803.1-2025 6.1.3.1 non-broadcast 32-bit sync generation (as read from Fig.2/3)."""

def mseq31():
    r = [1, 1, 1, 1, 1]
    out = []
    for _ in range(31):
        o = r[4]
        out.append(o)
        fb = r[1] ^ r[4]
        r = [fb] + r[:4]
    return out

def polymod(bits, g):
    """bits: list coeff low->high degree; g: int generator (bit i = coeff d^i)."""
    deg = g.bit_length() - 1
    b = list(bits)
    for i in range(len(b) - 1, deg - 1, -1):
        if b[i]:
            for j in range(deg + 1):
                if (g >> j) & 1:
                    b[i - deg + j] ^= 1
    return b[:deg]

G = 0o45
P = mseq31()

def sync_from_lid(lid):
    a = [(lid >> i) & 1 for i in range(24)]
    at = [1, 0] + a                        # A~(d) = 1 + d^2 A(d)
    c = polymod([0] * 5 + at, G)           # d^5 A~ mod G
    s = at + c                             # 31 bits, d^0..d^30
    sb = [x ^ p for x, p in zip(s, P)]
    return sb + [0]                        # LSB-first transmission order b0..b30,0

def check_window(w):
    """w: list of 32 bits in air order. Return lid if valid codeword."""
    if w[31] != 0:
        return None
    s = [x ^ p for x, p in zip(w[:31], P)]
    if s[0] != 1 or s[1] != 0:
        return None
    c = polymod([0] * 5 + s[:26], G)
    if c != s[26:31]:
        return None
    return sum(bit << i for i, bit in enumerate(s[2:26]))

if __name__ == '__main__':
    print('m-seq', ''.join(map(str, P)))
    print('sync(lid=0)', ''.join(map(str, sync_from_lid(0))))
