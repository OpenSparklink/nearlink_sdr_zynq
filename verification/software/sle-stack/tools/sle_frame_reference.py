# SPDX-License-Identifier: AGPL-3.0-only
"""Independent FT1 broadcast bit, CRC and whitening reference."""

SYNC_WORD = 0x5A2BDA62
SYNC_BITS = "".join(str((SYNC_WORD >> i) & 1) for i in range(32))
WHITENING_MASK = 0x11
CRC12_POLY, CRC12_INIT = 0x80F, 0xA62
CRC24_POLY, CRC24_INIT = 0x65B, 0x555555


def _check_bits(bits: str) -> None:
    if any(c not in "01" for c in bits):
        raise ValueError("bits must be an ASCII 0/1 string")


def lsb_byte_bits(data: bytes) -> str:
    """Serialize each byte least-significant bit first, preserving byte order."""
    return "".join(str((byte >> bit) & 1) for byte in data for bit in range(8))


def bytes_from_lsb_bits(bits: str) -> bytes:
    _check_bits(bits)
    if len(bits) % 8:
        raise ValueError("byte bit count must be divisible by 8")
    return bytes(sum(int(bits[i + bit]) << bit for bit in range(8)) for i in range(0, len(bits), 8))


def lsb_number_bits(value: int, width: int) -> str:
    if not 0 <= value < (1 << width):
        raise ValueError(f"value does not fit {width} bits")
    return "".join(str((value >> bit) & 1) for bit in range(width))


def lsb_number(bits: str) -> int:
    _check_bits(bits)
    return sum(int(bit) << i for i, bit in enumerate(bits))


def crc_bits(bits: str, *, width: int, poly: int, init: int) -> str:
    """MSB-first shift-register parity; emit register bits MSB-first."""
    _check_bits(bits)
    if not 0 <= init < (1 << width) or not 0 <= poly < (1 << width):
        raise ValueError("CRC parameter exceeds register width")
    state = init
    mask = (1 << width) - 1
    for char in bits:
        feedback = ((state >> (width - 1)) & 1) ^ int(char)
        state = ((state << 1) & mask) ^ (poly if feedback else 0)
    return f"{state:0{width}b}"


def whitening_bits(count: int, *, seed: int) -> str:
    if not 0 <= seed <= 127 or count < 0:
        raise ValueError("seed must be 7-bit and count nonnegative")
    state = seed
    out = []
    for _ in range(count):
        bit = (state >> 6) & 1
        out.append(str(bit))
        state = ((state << 1) & 0x7F) ^ (WHITENING_MASK if bit else 0)
    return "".join(out)


def xor_bits(left: str, right: str) -> str:
    _check_bits(left)
    _check_bits(right)
    if len(left) != len(right):
        raise ValueError("XOR streams have different lengths")
    return "".join(str(int(a) ^ int(b)) for a, b in zip(left, right))


def encode_frame(
    payload: bytes,
    *,
    white_seed: int = 77,
    broadcast_type: int = 0,
    packet_type: int = 0,
    reserved: int = 0,
    details: bool = False,
) -> dict:
    """Build sync, header and payload channel bits with CRC12 and CRC24."""
    if len(payload) > 255:
        raise ValueError("A1 8-bit length can represent at most 255 bytes")
    header_info = (
        lsb_number_bits(broadcast_type, 3)
        + lsb_number_bits(packet_type, 3)
        + lsb_number_bits(reserved, 6)
        + lsb_number_bits(len(payload), 8)
    )
    header_crc = crc_bits(header_info, width=12, poly=CRC12_POLY, init=CRC12_INIT)
    payload_bits = lsb_byte_bits(payload)
    payload_crc = crc_bits(payload_bits, width=24, poly=CRC24_POLY, init=CRC24_INIT)
    plain = header_info + header_crc + payload_bits + payload_crc
    white = whitening_bits(len(plain), seed=white_seed)
    channel = SYNC_BITS + xor_bits(plain, white)
    if not details:
        return {"channel_bits_from_sync": channel}
    return {
        "meta": {
            "white_seed": white_seed,
            "payload_length_bytes": len(payload),
            "broadcast_type": broadcast_type,
            "packet_type": packet_type,
            "reserved": reserved,
            "sync_bits": 32,
            "header_bits": 32,
            "payload_bits": len(payload_bits),
            "payload_crc_bits": 24,
            "total_bits_from_sync": len(channel),
        },
        "sync_bits": SYNC_BITS,
        "header_info_bits": header_info,
        "header_crc12_bits": header_crc,
        "payload_bits_lsb_per_byte": payload_bits,
        "payload_crc24_bits": payload_crc,
        "plain_after_sync_bits": plain,
        "whitening_bits_after_sync": white,
        "channel_bits_from_sync": channel,
    }


def decode_frame(channel_bits: str, *, white_seed: int = 77, details: bool = False) -> dict:
    """Return the decoded payload and both CRC results."""
    _check_bits(channel_bits)
    if len(channel_bits) < 32 + 32 + 24:
        raise ValueError("shorter than minimum sync/header/data CRC")
    sync = channel_bits[:32]
    if sync != SYNC_BITS:
        raise ValueError("fixed sync mismatch")
    raw_header = channel_bits[32:64]
    header_white = whitening_bits(32, seed=white_seed)
    header = xor_bits(raw_header, header_white)
    header_info, received_crc12 = header[:20], header[20:]
    data_length = lsb_number(header_info[12:20])
    needed = 32 + 32 + data_length * 8 + 24
    if len(channel_bits) < needed:
        raise ValueError(f"frame needs {needed} bits, only {len(channel_bits)} available")
    body_raw = channel_bits[64:needed]
    body_white = whitening_bits(len(header) + len(body_raw), seed=white_seed)[32:]
    body = xor_bits(body_raw, body_white)
    payload_bits = body[: data_length * 8]
    received_crc24 = body[data_length * 8 :]
    expected_crc12 = crc_bits(header_info, width=12, poly=CRC12_POLY, init=CRC12_INIT)
    expected_crc24 = crc_bits(payload_bits, width=24, poly=CRC24_POLY, init=CRC24_INIT)
    result = {
        "payload_hex": bytes_from_lsb_bits(payload_bits).hex(),
        "header_crc12_ok": received_crc12 == expected_crc12,
        "payload_crc24_ok": received_crc24 == expected_crc24,
    }
    if not details:
        return result
    return {
        **result,
        "meta": {
            "white_seed": white_seed,
            "payload_length_bytes": data_length,
            "broadcast_type": lsb_number(header_info[:3]),
            "packet_type": lsb_number(header_info[3:6]),
            "reserved": lsb_number(header_info[6:12]),
            "expected_total_bits_from_sync": needed,
            "supplied_extra_bits_after_frame": len(channel_bits) - needed,
        },
        "sync_bits": sync,
        "header_channel_bits": raw_header,
        "header_whitening_bits": header_white,
        "header_info_bits": header_info,
        "header_crc12_received_bits": received_crc12,
        "header_crc12_computed_bits": expected_crc12,
        "payload_channel_bits": body_raw[: data_length * 8],
        "payload_crc24_channel_bits": body_raw[data_length * 8 :],
        "payload_whitening_bits": body_white[: data_length * 8],
        "payload_crc24_whitening_bits": body_white[data_length * 8 :],
        "payload_bits_lsb_per_byte": payload_bits,
        "payload_crc24_received_bits": received_crc24,
        "payload_crc24_computed_bits": expected_crc24,
        "frame_bits_from_sync": channel_bits[:needed],
    }


def self_checks() -> dict:
    # These check variable-length software behavior only, not RF interoperability.
    for length in (0, 1, 12, 17, 255):
        payload = bytes((i * 37 + 3) & 255 for i in range(length))
        encoded = encode_frame(payload, white_seed=77)
        decoded = decode_frame(encoded["channel_bits_from_sync"], white_seed=77)
        assert decoded["payload_hex"] == payload.hex()
        assert decoded["header_crc12_ok"] and decoded["payload_crc24_ok"]
    try:
        encode_frame(bytes(256))
    except ValueError:
        pass
    else:
        raise AssertionError("256-byte payload should exceed A1 length")
    representative = encode_frame(bytes.fromhex("0906c2534c45000145280000"))[
        "channel_bits_from_sync"
    ]
    flip_checks = {}
    for label, bit_index in (
        ("sync", 3),
        ("header_info", 32 + 12),
        ("payload", 64 + 57),
        ("payload_crc", 64 + 96 + 7),
    ):
        altered = (
            representative[:bit_index]
            + str(1 - int(representative[bit_index]))
            + representative[bit_index + 1 :]
        )
        if label == "sync":
            try:
                decode_frame(altered)
            except ValueError:
                rejected = True
            else:
                rejected = False
        else:
            try:
                decoded = decode_frame(altered)
            except ValueError:
                rejected = True
            else:
                rejected = not (decoded["header_crc12_ok"] and decoded["payload_crc24_ok"])
        assert rejected, label
        flip_checks[label] = {"bit_index_from_sync": bit_index, "rejected": rejected}
    return {
        "variable_payload_lengths_self_roundtrip_only": [0, 1, 12, 17, 255],
        "oversize_256_rejected": True,
        "synthetic_bit_flips": flip_checks,
    }
