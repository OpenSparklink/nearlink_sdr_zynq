#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""Synthetic A2 encode oracle using independent GF(2) polynomial division.

By default compile only the production controller and frame C ABI with rustc.
The four real empty headers remain covered by test_sle_phy.c.
"""

import argparse
import ctypes as C
import subprocess
import sys
import tempfile
from pathlib import Path

REPO = Path(__file__).resolve().parents[4]
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "inputs/vectors"))
import sle_sync  # independent Python standard sync implementation


class Config(C.Structure):
    _fields_ = [
        ("lid", C.c_uint32),
        ("white_seed", C.c_uint8),
        ("crc_type", C.c_int),
        ("crc_init", C.c_uint32),
        ("max_payload_bytes", C.c_uint16),
    ]


class Frame(C.Structure):
    _fields_ = [
        ("kind", C.c_int),
        ("seed", C.c_uint8),
        ("crc12_init", C.c_uint16),
        ("broadcast_type", C.c_uint8),
        ("packet_type", C.c_uint8),
        ("reserved", C.c_uint8),
        ("conn_pkt_type", C.c_uint8),
        ("conn_empty", C.c_uint8),
        ("conn_sn", C.c_uint8),
        ("conn_nesn", C.c_uint8),
        ("conn_flow", C.c_uint8),
        ("conn_mgmt_rx", C.c_uint8),
        ("conn_reserved", C.c_uint8),
        ("length", C.c_uint16),
        ("crc12_ok", C.c_int),
        ("crc24_ok", C.c_int),
        ("has_crc24", C.c_int),
        ("total_bits_from_sync", C.c_uint16),
        ("payload", C.c_uint8 * 2047),
        ("payload_len", C.c_uint16),
    ]


def lsb_bits(value, width):
    return [(value >> i) & 1 for i in range(width)]


def crc_division(bits, width, poly, init):
    """Divide (initial remainder)*x^n XOR message*x^width over GF(2)."""
    message = 0
    for bit in bits:
        message = (message << 1) | bit
    dividend = ((init & ((1 << width) - 1)) << len(bits)) ^ (message << width)
    generator = (1 << width) | poly
    while dividend.bit_length() >= generator.bit_length():
        dividend ^= generator << (dividend.bit_length() - generator.bit_length())
    return [(dividend >> i) & 1 for i in range(width - 1, -1, -1)]


def whiten(bits, seed):
    state = seed
    result = []
    for bit in bits:
        top = state >> 6
        result.append(bit ^ top)
        state = ((state * 2) & 127) ^ (0x11 if top else 0)
    return result


def oracle(lid, seed, init, payload, pkt_type, empty, sn, nesn, flow, mgmt, reserved):
    sync = sle_sync.sync_from_lid(lid)
    info = (
        lsb_bits(pkt_type, 2)
        + [empty, sn, nesn, flow, mgmt]
        + lsb_bits(reserved, 2)
        + lsb_bits(len(payload), 11)
    )
    assert len(info) == 20
    sync_int = sum(bit << i for i, bit in enumerate(sync))
    plain = info + crc_division(info, 12, 0x80F, sync_int & 0xFFF)
    if payload:
        body = [((byte >> i) & 1) for byte in payload for i in range(8)]
        plain += body + crc_division(body, 24, 0x65B, init)
    return sync + whiten(plain, seed)


def build_frame_abi(lib_path):
    """Build the real codec without the unrelated platform and crypto dependencies."""
    controller = lib_path.with_name("libsle_controller.rlib")
    rustc = ["rustc", "--edition=2024", "-O", "-Cpanic=abort"]
    subprocess.run(
        [
            *rustc,
            "--crate-name=sle_controller",
            "--crate-type=rlib",
            REPO / "software/controller/lib.rs",
            "-o",
            controller,
        ],
        check=True,
    )
    subprocess.run(
        [
            *rustc,
            "--crate-type=cdylib",
            "--extern",
            f"sle_controller={controller}",
            REPO / "software/compatibility/frame.rs",
            "-o",
            lib_path,
        ],
        check=True,
    )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--archive", type=Path, help="use a prebuilt native libsle_codec_ffi.a")
    archive = parser.parse_args().archive
    with tempfile.TemporaryDirectory(prefix="sle-phy-oracle-") as tmp:
        lib_path = Path(tmp) / "libslephy.so"
        if archive is None:
            build_frame_abi(lib_path)
        else:
            exports = Path(tmp) / "exports.map"
            exports.write_text(
                "{ global: sle_encode_connect_config; sle_decode_connect_config; local: *; };\n"
            )
            subprocess.run(
                [
                    "cc",
                    "-std=c11",
                    "-Wall",
                    "-Wextra",
                    "-Werror",
                    "-O2",
                    "-shared",
                    "-fPIC",
                    "-Wl,--undefined=sle_encode_connect_config,--undefined=sle_decode_connect_config",
                    str(archive),
                    "-Wl,--gc-sections,--version-script=" + str(exports),
                    "-o",
                    str(lib_path),
                ],
                check=True,
            )
        lib = C.CDLL(str(lib_path))
        lib.sle_encode_connect_config.argtypes = [
            C.POINTER(C.c_uint8),
            C.c_size_t,
            C.POINTER(C.c_uint8),
            C.c_size_t,
            C.POINTER(Config),
        ] + [C.c_uint8] * 7
        lib.sle_encode_connect_config.restype = C.c_size_t
        lib.sle_decode_connect_config.argtypes = [
            C.POINTER(C.c_uint8),
            C.c_size_t,
            C.POINTER(Config),
            C.POINTER(Frame),
        ]
        lib.sle_decode_connect_config.restype = C.c_int
        checks = 0
        # Synthetic G/T roles use distinct LIDs, slot seeds, CRC initials,
        # and SN/NESN values. No such nonempty frame was captured over air.
        for lid, seed, init, sn, nesn in (
            (0xE56436, 92, 0xAB123456, 0, 1),
            (0x345678, 120, 0x79ABCDEF, 1, 0),
        ):
            for length in (0, 1, 255, 256, 2047):
                payload = bytes((i * 37 + 3) & 255 for i in range(length))
                empty = int(length == 0)
                fields = (2, empty, sn, nesn, 1, 0, 0)
                expected = oracle(lid, seed, init, payload, *fields)
                output = (C.c_uint8 * len(expected))()
                data = (C.c_uint8 * length).from_buffer_copy(payload) if length else None
                cfg = Config(lid, seed, 24, init, 0)
                result = lib.sle_encode_connect_config(
                    output, len(output), data, length, C.byref(cfg), *fields
                )
                assert result == len(expected), (lid, length, result, len(expected))
                assert list(output) == expected, (lid, length, "bit mismatch")
                oracle_bits = (C.c_uint8 * len(expected))(*expected)
                decoded = Frame()
                status = lib.sle_decode_connect_config(
                    oracle_bits, len(expected), C.byref(cfg), C.byref(decoded)
                )
                assert status == 0, (lid, length, "oracle decode status", status)
                assert (decoded.length, decoded.payload_len, decoded.seed) == (length, length, seed)
                assert (
                    decoded.conn_pkt_type,
                    decoded.conn_empty,
                    decoded.conn_sn,
                    decoded.conn_nesn,
                    decoded.conn_flow,
                    decoded.conn_mgmt_rx,
                    decoded.conn_reserved,
                ) == fields
                assert bytes(decoded.payload[:length]) == payload
                low_cfg = Config(lid, seed, 24, init & 0xFFFFFF, 0)
                low_bits = (C.c_uint8 * len(expected))()
                low_n = lib.sle_encode_connect_config(
                    low_bits, len(low_bits), data, length, C.byref(low_cfg), *fields
                )
                assert low_n == len(expected) and list(low_bits) == expected
                assert (
                    lib.sle_decode_connect_config(
                        oracle_bits, len(expected), C.byref(low_cfg), C.byref(decoded)
                    )
                    == 0
                )
                checks += 1
        print(
            f"synthetic independent GF(2) oracle: {checks} bit-exact encode/decode frames; high CRC init byte ignored (0/1/255/256/2047 B)"
        )


if __name__ == "__main__":
    main()
