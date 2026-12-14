#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""Deterministic SEC test inputs and independent OpenSSL-backed results."""

import random

from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes
from cryptography.hazmat.primitives.ciphers.aead import AESCCM
from cryptography.hazmat.primitives.cmac import CMAC


def cmac(key, message):
    mac = CMAC(algorithms.AES(key))
    mac.update(message)
    return mac.finalize()


def pairing_mac(key, message):
    return cmac(key[:16][::-1], message[::-1])[::-1]


def ecb(key, block):
    encryptor = Cipher(algorithms.AES(key), modes.ECB()).encryptor()
    return encryptor.update(block) + encryptor.finalize()


def pairing_vector(slot, mode, shared=None, public_keys=None):
    data = random.Random(slot)
    dhkey = data.randbytes(32) if shared is None else shared
    ra, rb = data.randbytes(16), data.randbytes(16)
    addresses = data.randbytes(12)
    context = ra + rb + addresses
    mackey = pairing_mac(dhkey, b"kd" + context)
    ltk = pairing_mac(dhkey, b"kl" + context)

    if public_keys is None:
        public_keys = data.randbytes(128)
    confirm = pairing_mac(rb, public_keys)
    suffix = bytes(16) + bytes([3, mode + 1, 1, 2, 2, 2, 2, 0, 0]) + addresses
    gateway = ra + suffix
    terminal = rb + suffix
    g_iv, t_iv, sync = (data.randbytes(4) for _ in range(3))
    g_skd, t_skd = (data.randbytes(8) for _ in range(2))
    sk_inputs = g_iv + g_skd + t_iv + t_skd + sync
    skd = g_skd + t_skd
    sk = (cmac(ltk[::-1], skd[::-1]), cmac(ltk, skd), ecb(ltk[::-1], skd[::-1]))[mode]
    iv = bytes(a ^ b for a, b in zip(g_iv, sync, strict=True)) + t_iv
    return (
        dhkey,
        context,
        mackey,
        ltk,
        public_keys,
        rb,
        confirm,
        gateway,
        pairing_mac(mackey, gateway),
        terminal,
        pairing_mac(mackey, terminal),
        sk_inputs,
        sk,
        iv,
    )


def private_keys(count):
    oracle = CtrDrbgOracle()
    oracle.update(bytes(range(32)))
    for _ in range(count):
        scalar, _ = oracle.private()
        yield ec.derive_private_key(int.from_bytes(scalar, "big"), CURVE)


def public_bytes(private):
    public = private.public_key().public_numbers()
    return public.x.to_bytes(32, "little") + public.y.to_bytes(32, "little")


def p256_vectors(directory):
    peers = list(private_keys(2))
    shared = peers[0].exchange(ec.ECDH(), peers[1].public_key())[::-1]
    public_keys = bytearray()
    with (directory / "p256.txt").open("w") as output:
        for private in peers:
            values = private.private_numbers()
            public = public_bytes(private)
            public_keys.extend(public)
            output.write(
                f"{values.private_value.to_bytes(32, 'little').hex()} " f"{public.hex()}\n"
            )
        output.write(
            " ".join(field.hex() for field in pairing_vector(0, 0, shared, public_keys)) + "\n"
        )


def write_vectors(directory):
    p256_vectors(directory)
    peer = ec.derive_private_key(1, ec.SECP256R1())
    # Revocation reseeds the DRBG. Select the independent pairing oracle by the
    # actual public KEYGEN result rather than assuming an internal scrub cycle.
    for slot in range(8):
        mode = {3: 1, 7: 2}.get(slot, 0)
        with (directory / f"pairing-{slot}.txt").open("w") as output:
            for private in private_keys(8):
                shared = private.exchange(ec.ECDH(), peer.public_key())[::-1]
                keys = public_bytes(private) + public_bytes(peer)
                fields = pairing_vector(slot, mode, shared, keys)
                output.write(" ".join(field.hex() for field in fields) + "\n")
    data = random.Random(23)
    with (directory / "ccm.txt").open("w") as vectors:
        for _ in range(2):
            key, block = data.randbytes(16), data.randbytes(16)
            vectors.write(f"{key.hex()} {block.hex()} {ecb(key, block).hex()}\n")


PRIME = 0xFFFFFFFF00000001000000000000000000000000FFFFFFFFFFFFFFFFFFFFFFFF
ORDER = 0xFFFFFFFF00000000FFFFFFFFFFFFFFFFBCE6FAADA7179E84F3B9CAC2FC632551
CURVE = ec.SECP256R1()


def ecdh_vectors():
    generator = ec.derive_private_key(1, CURVE).public_key().public_numbers()
    test_keys = [
        ec.derive_private_key(int.from_bytes(bytes([v]) * 32, "big"), CURVE) for v in (17, 34)
    ]
    keygens = [
        ("priv_one", ec.derive_private_key(1, CURVE)),
        ("priv_two", ec.derive_private_key(2, CURVE)),
        ("priv_order_minus_one", ec.derive_private_key(ORDER - 1, CURVE)),
        ("random_a", test_keys[0]),
        ("random_b", test_keys[1]),
    ]
    # keygen, scalar, peer X/Y, expected public X/Y, shared X, error mask
    for name, key in keygens:
        pub = key.public_key().public_numbers()
        yield name, 1, key.private_numbers().private_value, 0, 0, pub.x, pub.y, 0, 0

    a, b = test_keys
    secret = a.exchange(ec.ECDH(), b.public_key())
    assert secret == b.exchange(ec.ECDH(), a.public_key())
    for name, key, peer in [("a_times_b", a, b), ("b_times_a", b, a)]:
        pub = peer.public_key().public_numbers()
        yield (
            name,
            0,
            key.private_numbers().private_value,
            pub.x,
            pub.y,
            0,
            0,
            int.from_bytes(secret, "big"),
            0,
        )

    for name, scalar in [("priv_zero", 0), ("priv_order", ORDER)]:
        yield name, 1, scalar, 0, 0, 0, 0, 0, 1
    for name, x, y in [
        ("point_zero", 0, 0),
        ("x_equal_prime", PRIME, generator.y),
        ("y_above_prime", generator.x, PRIME + 1),
        ("point_off_curve", generator.x, generator.y + 1),
    ]:
        yield name, 0, 1, x, y, 0, 0, 0, 2


def aes_ecb(key):
    return Cipher(algorithms.AES(key), modes.ECB())


def increment(counter, offset=1):
    return ((int.from_bytes(counter, "big") + offset) % (1 << 128)).to_bytes(16, "big")


class CtrDrbgOracle:
    """SP 800-90A AES-128 CTR_DRBG without a derivation function."""

    def __init__(self):
        self.key = self.counter = bytes(16)

    def blocks(self, count):
        inputs = b"".join(increment(self.counter, i + 1) for i in range(count))
        self.counter = inputs[-16:]
        return ecb(self.key, inputs)

    def update(self, entropy=bytes(32)):
        state = bytes(a ^ b for a, b in zip(self.blocks(2), entropy))
        self.key, self.counter = state[:16], state[16:]

    def generate(self, count):
        result = self.blocks(count)
        self.update()
        return result

    def private(self):
        attempts = 0
        while True:
            attempts += 1
            candidate = int.from_bytes(self.generate(2), "big")
            if candidate < ORDER - 1:
                return (candidate + 1).to_bytes(32, "big"), attempts

    def vector(self, name, op, entropy=bytes(32), result=bytes(32), attempts=0):
        return f"{name} {op:d} {entropy.hex()} {result.hex()} {self.key.hex()} {self.counter.hex()} {attempts:d}\n"


def drbg_vectors():
    oracle = CtrDrbgOracle()
    for name, entropy in [
        ("instantiate", bytes(range(32))),
        ("reseed", bytes(reversed(range(32)))),
    ]:
        oracle.update(entropy)
        yield oracle.vector(name, 0, entropy)
        yield oracle.vector(f"{name}_128", 1, result=oracle.generate(1), attempts=1)
        yield oracle.vector(f"{name}_256", 2, result=oracle.generate(2), attempts=1)
        result, attempts = oracle.private()
        yield oracle.vector(f"{name}_private", 3, result=result, attempts=attempts)

    # Choose a reseed that makes the next first output block all ones. The
    # resulting 256-bit candidate exceeds n-1 whatever its low block contains.
    key = bytes(range(16))
    decrypt = aes_ecb(key).decryptor()
    counter = increment(decrypt.update(bytes([255]) * 16) + decrypt.finalize(), -1)
    entropy = bytes(a ^ b for a, b in zip(oracle.blocks(2), key + counter))
    oracle.key, oracle.counter = key, counter
    yield oracle.vector("reseed_for_rejection", 0, entropy)
    result, attempts = oracle.private()
    assert attempts >= 2
    yield oracle.vector("private_retry", 3, result=result, attempts=attempts)


CMAC_RAW, CMAC_REV, AES_ECB, SK_CMAC_REV, SK_CMAC_RAW, SK_ECB = range(6)


def kdf_vectors():
    key = bytes.fromhex("2b7e151628aed2a6abf7158809cf4f3c")
    message = bytes.fromhex(
        "6bc1bee22e409f96e93d7e117393172a ae2d8a571e03ac9c9eb76fac45af8e51 "
        "30c81c46a35ce411e5fbc1191a0a52ef f69f2445df4f9b17ad2b417be66c3710"
    )
    for length, tag in (
        (0, "bb1d6929e95937287fa37d129b756746"),
        (16, "070a16b46b4d4144f79bdd9dd04a287c"),
        (40, "dfa66747de9ae63030ca32611497c827"),
        (64, "51f0bebf7e3b9d92fc49741779363cfe"),
    ):
        yield f"rfc4493_{length}", CMAC_RAW, key, message[:length], bytes.fromhex(tag)

    (
        dhkey,
        context,
        check_key,
        ltk,
        public,
        rb,
        confirm,
        gateway,
        gcheck,
        terminal,
        tcheck,
        inputs,
        sk,
        _,
    ) = pairing_vector(42, 0)
    yield "confirm", CMAC_REV, rb, public, confirm
    yield "link_key", CMAC_REV, dhkey[:16], b"kl" + context, ltk
    yield "check_key", CMAC_REV, dhkey[:16], b"kd" + context, check_key
    yield "gateway_check", CMAC_REV, check_key, gateway, gcheck
    yield "terminal_check", CMAC_REV, check_key, terminal, tcheck
    skd = inputs[4:12] + inputs[16:24]
    yield "session_cmac_rev", SK_CMAC_REV, ltk, skd, sk[::-1]
    yield "session_cmac_raw", SK_CMAC_RAW, ltk, skd, cmac(ltk, skd)
    yield "session_ecb", SK_ECB, ltk, skd, ecb(ltk[::-1], skd[::-1])[::-1]
    yield "aes_ecb", AES_ECB, key, message[:16], ecb(key, message[:16])

    for length in range(129):
        key = bytes((length + 13 * i) % 256 for i in range(16))
        message = bytes((3 * length + 7 * i + 1) % 256 for i in range(length))
        yield f"raw_{length}", CMAC_RAW, key, message, cmac(key, message)
        yield f"rev_{length}", CMAC_REV, key, message, pairing_mac(key, message)


def write_ccm(directory, length, direction, counter, *, activation=False):
    key = bytes(range(16))
    nonce = (counter | (direction << 39)).to_bytes(5, "little") + bytes(range(112, 120))
    plain = b"\x07\0\0" if activation else random.Random(length).randbytes(length)
    if len(plain) != length:
        raise ValueError("activation needs three plaintext bytes")
    sealed = AESCCM(key, tag_length=4).encrypt(nonce, plain, b"\0")
    path = directory / f"ccm-{length}-{direction}-{counter}.mem"
    path.write_text("".join(f"{x:02x}\n" for x in key + nonce + sealed[-4:] + plain + sealed[:-4]))
    return path


def write_kdf(directory):
    (directory / "vectors.txt").write_text(
        "".join(
            f"{name} {op:x} {len(msg):02x} {key.hex()} {msg.ljust(128, bytes(1)).hex()} {out.hex()}\n"
            for name, op, key, msg, out in kdf_vectors()
        )
    )


def write_ecdh(directory):
    (directory / "ecdh_vectors.txt").write_text(
        "".join(
            f"{name} " + " ".join(f"{v:x}" for v in values) + "\n"
            for name, *values in ecdh_vectors()
        )
    )
    (directory / "drbg_vectors.txt").write_text("".join(drbg_vectors()))


def write_transition(directory, top):
    """One row per clock. The expected action belongs to the pre-edge state."""
    if top == "tb_rx_auth_model":
        inputs = "request granted load_ready start_ready last_wire finish_ready result_valid auth_ready auth_ok last_plain owner_done quiet abort".split()
        busy = 1 << 11
        prefix = list(enumerate(inputs[:7]))
        drain = [(9, "owner_done"), (10, "granted quiet"), (11, "")]
        # Good MIC, rejected MIC (skip private copy), then an aborted request.
        rows = prefix + [(7, "auth_ready auth_ok"), (8, "last_plain")] + drain
        rows += prefix + [(7, "auth_ready")] + drain
        rows += [(0, "request"), (1, "abort"), (10, ""), (11, "")]
    else:
        inputs = "request reserved granted load_ready start_ready last_byte finish_ready sealed quiet cache_idle acknowledge fault".split()
        busy = 1 << 10
        prefix = list(enumerate(inputs[:8]))
        drain = [(8, "cache_idle"), (9, ""), (10, "acknowledge")]
        # Hold the drain and the result, then fault before and after lease.
        rows = prefix + [
            (8, "granted cache_idle"),
            (8, "granted quiet cache_idle"),
            (9, ""),
            (10, ""),
            (10, "acknowledge"),
        ]
        rows += prefix[:1] + [(1, "fault")] + drain
        rows += prefix[:5] + [(5, "fault")] + drain
    path = directory / f"{top}.txt"
    with path.open("w") as stream:
        for state, active in rows:
            action = busy | (1 << (state - 1)) if state else 0
            print(*(int(name in active.split()) for name in inputs), action, file=stream)
    return path
