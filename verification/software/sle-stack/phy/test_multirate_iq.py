#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""Offline SLE multirate vectors, isolated from device and production code."""

import json

import numpy as np
from scipy import signal, special

from test_connect_vectors import crc_division, lsb_bits, oracle, whiten

# T/XS 10002-2025 §6.9.1.4 and Annex C, reduced to the N=64, K=40 mask.
CONTROL_FROZEN = 0x00000117011F1FFF
CONTROL_POS = np.array([i for i in range(64) if not (CONTROL_FROZEN >> i) & 1])
FROZEN = ~np.isin(np.arange(64), CONTROL_POS)
RATES = (1_000_000, 2_000_000, 4_000_000)
SAMPLE_RATE = 16_000_000
LID = 0x27415D
SEED = 0x57
CRC24_INIT = 0x1256BA
PAYLOAD = bytes.fromhex("d16b2fa893")
BETA = 0.4


def air_hex(bits):
    """Pack bit 0 of an air-order octet into the low bit for fixtures."""
    return np.packbits(bits, bitorder="little").tobytes().hex()


def remainder(value, polynomial):
    while value.bit_length() >= polynomial.bit_length():
        value ^= polynomial << (value.bit_length() - polynomial.bit_length())
    return value


def sync2(lid):
    parity = remainder(lid << 39, 0o17323260404441)
    state = 63
    mask = 0
    for index in range(63):
        bit = state >> 5
        mask |= bit << index
        state = ((state << 1) & 63) | ((state & 1) ^ bit)
    return (lid | (parity << 24)) ^ mask


def polar_encode(info):
    bits = np.zeros(64, dtype=np.uint8)
    bits[CONTROL_POS] = info
    for stride in (1, 2, 4, 8, 16, 32):
        blocks = bits.reshape(-1, 2 * stride)
        blocks[:, :stride] ^= blocks[:, stride:]
    return bits


def polar_decode(llr):
    """Min-sum successive cancellation, enforcing frozen zeros on decisions."""

    def visit(values, frozen):
        if len(values) == 1:
            bit = np.array([int(not frozen[0] and values[0] < 0)], dtype=np.uint8)
            return bit, bit
        left, right = np.split(values, 2)
        half = len(left)
        left_bits, left_code = visit(
            np.sign(left) * np.sign(right) * np.minimum(abs(left), abs(right)),
            frozen[:half],
        )
        right_bits, right_code = visit(
            right + (1 - 2 * left_code.astype(float)) * left, frozen[half:]
        )
        return np.r_[left_bits, right_bits], np.r_[left_code ^ right_code, right_code]

    return visit(llr, FROZEN)[0][CONTROL_POS]


def psk_constellation(width):
    # Index is the bit group in air order, interpreted as a binary string.
    phases = {1: (4, -4), 2: (2, 6, -2, -6), 3: (1, 3, 7, 5, -1, -3, -7, -5)}
    return np.exp(1j * np.pi / 8 * np.array(phases[width]))


def psk_symbols(bits, width, start=0):
    groups = np.asarray(bits).reshape(-1, width)
    labels = groups @ (1 << np.arange(width - 1, -1, -1))
    odd_index = (start + np.arange(len(labels))) % 2
    return psk_constellation(width)[labels] * np.exp(-1j * np.pi / (2**width) * odd_index)


def psk_llr(symbols, width, positions):
    base = symbols * np.exp(1j * np.pi / (2**width) * (positions % 2))
    distance = abs(base[:, None] - psk_constellation(width)) ** 2
    labels = np.arange(2**width)
    return np.column_stack(
        [
            distance[:, (labels >> bit) & 1 == 1].min(axis=1)
            - distance[:, (labels >> bit) & 1 == 0].min(axis=1)
            for bit in range(width - 1, -1, -1)
        ]
    ).ravel()


def rrc(sps):
    """Time-domain RRC, normalized to unit discrete energy."""
    t = np.arange(-10 * sps, 10 * sps + 1) / sps
    h = np.empty_like(t)
    zero = t == 0
    edge = np.isclose(abs(t), 1 / (4 * BETA), atol=1e-14, rtol=0)
    safe = ~(zero | edge)
    x = t[safe]
    h[safe] = (np.sin(np.pi * x * (1 - BETA)) + 4 * BETA * x * np.cos(np.pi * x * (1 + BETA))) / (
        np.pi * x * (1 - (4 * BETA * x) ** 2)
    )
    h[zero] = 1 + BETA * (4 / np.pi - 1)
    h[edge] = (
        BETA
        / np.sqrt(2)
        * (
            (1 + 2 / np.pi) * np.sin(np.pi / (4 * BETA))
            + (1 - 2 / np.pi) * np.cos(np.pi / (4 * BETA))
        )
    )
    return h / np.linalg.norm(h)


def oracle_psk_iq(symbols, sps):
    """Independent TX pulse: inverse DFT of the specified frequency response."""
    n = 16384
    f = abs(np.fft.fftfreq(n, 1 / sps))
    x = np.clip((f - (1 - BETA) / 2) / BETA, 0, 1)
    impulse = np.fft.fftshift(np.fft.ifft(np.cos(np.pi / 2 * x)).real)
    h = impulse[n // 2 - 10 * sps : n // 2 + 10 * sps + 1]
    return signal.upfirdn(h / np.linalg.norm(h), symbols, up=sps)


def check_ft1(rate, rng):
    sps = SAMPLE_RATE // rate
    frame = np.array(oracle(LID, SEED, CRC24_INIT, PAYLOAD, 0, 0, 1, 0, 0, 0, 0))
    assert air_hex(frame) == "ea20496d15f438722b419b4f4709e9b4"
    preamble = (np.arange(rate // 100_000) % 2) ^ frame[0]
    bits = np.r_[preamble, frame]
    # Gaussian impulse integrated over each discrete NRZ sample cell.
    sigma = np.sqrt(np.log(2)) * sps / (2 * np.pi * 0.5)
    x = np.arange(-4 * sps, 4 * sps + 1)
    taps = special.ndtr((x + 0.5) / sigma) - special.ndtr((x - 0.5) / sigma)
    nrz = np.repeat(2 * np.r_[bits[0], bits, bits[-1]] - 1, sps)
    phase = np.cumsum(signal.convolve(nrz, taps, mode="same")) * np.pi / (2 * sps)
    iq = np.exp(1j * phase)
    iq *= np.exp(1j * (0.9 + np.arange(len(iq)) * 2 * np.pi * 50_000 / SAMPLE_RATE))
    iq += 0.035 * (rng.normal(size=len(iq)) + 1j * rng.normal(size=len(iq)))
    freq = np.angle(iq[1:] * iq[:-1].conj())
    # Average the central half-symbol instead of using one noisy derivative.
    cells = freq[sps - 1 : (len(bits) + 1) * sps - 1].reshape(-1, sps)
    soft = cells[:, sps // 4 : sps - sps // 4].mean(axis=1)
    threshold = np.mean(soft[: len(preamble)])
    recovered = (soft > threshold).astype(int)
    np.testing.assert_array_equal(recovered, bits)
    # One changed payload-channel bit must not match the expected CRC24.
    damaged = frame.copy()
    damaged[64] ^= 1
    plain = whiten(damaged[32:].tolist(), SEED)
    assert plain[-24:] != crc_division(plain[32:-24], 24, 0x65B, CRC24_INIT)
    return {"rate": rate, "preamble": len(preamble), "symbols": len(bits)}


def check_ft2(rate, rng):
    sps = SAMPLE_RATE // rate
    sync = sync2(LID)
    assert sync == 0x5E56BC9416FADBE2
    # Empty A2: link quality/MCS field, packet type, empty/SN/NESN/flow/mgmt,
    # reserved and length. The pilot at the end of the empty frame is omitted.
    info = lsb_bits(4, 8) + lsb_bits(0, 2) + [1, 0, 1, 0, 0] + [0] * 13
    control = info + crc_division(info, 12, 0x80F, sync & 0xFFF)
    assert air_hex(control) == "0414003036"
    code = polar_encode(control)
    # Generator matrix oracle, independent of the encoder butterfly.
    matrix = np.ones((1, 1), dtype=np.uint8)
    for _ in range(6):
        matrix = np.kron(matrix, ((1, 0), (1, 1)))
    expected = (np.array(control) @ matrix[CONTROL_POS]) % 2
    np.testing.assert_array_equal(code, expected)
    assert air_hex(code) == "3517cae806240624"
    # Flip one coded bit in the demapper input to check a nontrivial SC decode.
    llr = 1 - 2 * code.astype(float)
    llr[13] *= -1
    np.testing.assert_array_equal(polar_decode(llr), control)

    preamble = np.tile([np.exp(1j * np.pi / 4), 1], rate // 200_000)
    sync_symbols = psk_symbols(lsb_bits(sync, 64), 2)
    header = whiten(code.tolist(), SEED)
    assert air_hex(header) == "28e972b9fc0eb2c3"
    block = np.r_[header[:32], [0, 0], header[32:]]
    header_symbols = psk_symbols(block, 2)
    symbols = np.r_[preamble, sync_symbols, header_symbols]
    iq = oracle_psk_iq(symbols, sps)
    iq = np.r_[np.zeros(19), iq, np.zeros(23)]
    # Fixed phase and AWGN; estimate frame offset and phase from known sync.
    iq = iq * np.exp(0.73j) + 0.012 * (rng.normal(size=len(iq)) + 1j * rng.normal(size=len(iq)))
    filtered = signal.fftconvolve(iq, rrc(sps), mode="full")
    reference = np.r_[preamble, sync_symbols]
    sparse = np.zeros((len(reference) - 1) * sps + 1, complex)
    sparse[::sps] = reference
    correlation = signal.fftconvolve(filtered, sparse[::-1].conj(), mode="valid")
    start = int(np.argmax(abs(correlation)))
    assert start == 19 + 20 * sps
    phase = np.angle(correlation[start])
    offset = len(reference) * sps + start
    samples = filtered[offset : offset + 33 * sps : sps] * np.exp(-1j * phase)
    pilot = 16
    assert abs(np.angle(samples[pilot] * header_symbols[pilot].conj())) < 0.12
    positions = np.delete(np.arange(33), pilot)
    soft = psk_llr(np.delete(samples, pilot), 2, positions)
    sign = 1 - 2 * np.array(whiten([0] * 64, SEED))
    recovered = polar_decode(soft * sign)
    np.testing.assert_array_equal(recovered, control)
    assert recovered[-12:].tolist() == crc_division(
        recovered[:28].tolist(), 12, 0x80F, sync & 0xFFF
    )
    return {"rate": rate, "preamble": len(preamble), "symbols": len(symbols)}


def check_psk_constellations(rng):
    """Exercise every label in both parity positions; no payload coding claim."""
    # Analytic landmarks catch a wrong table or parity even when TX/RX agree.
    np.testing.assert_allclose(psk_symbols([0, 0], 1), [1j, 1], atol=1e-14)
    np.testing.assert_allclose(psk_symbols([0, 1, 0, 1], 2), [(-1 + 1j) / np.sqrt(2), 1j])
    np.testing.assert_allclose(
        psk_symbols([0, 1, 0, 0, 1, 0], 3), [np.exp(7j * np.pi / 8), (-1 + 1j) / np.sqrt(2)]
    )
    cases = 0
    for width in (1, 2, 3):
        labels = np.repeat(np.arange(2**width), 2)
        bits = ((labels[:, None] >> np.arange(width - 1, -1, -1)) & 1).ravel()
        for rate in RATES[1:]:
            sps = SAMPLE_RATE // rate
            pulse = rrc(sps)
            symbols = psk_symbols(bits, width)
            iq = oracle_psk_iq(symbols, sps)
            iq += 0.01 * (rng.normal(size=len(iq)) + 1j * rng.normal(size=len(iq)))
            filtered = signal.fftconvolve(iq, pulse)
            start = len(pulse) - 1
            y = filtered[start : start + len(labels) * sps : sps]
            np.testing.assert_array_equal(psk_llr(y, width, np.arange(len(y))) < 0, bits)
            cases += len(labels)
    return cases


def main():
    rng = np.random.default_rng(46803)
    result = {
        "ft1_gfsk": [check_ft1(rate, rng) for rate in RATES],
        "ft2_empty_a2_qpsk_polar": [check_ft2(rate, rng) for rate in RATES],
        "psk_symbol_cases": check_psk_constellations(rng),
    }
    print(json.dumps(result, indent=2))


if __name__ == "__main__":
    main()
