#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""Generate independent synthetic pairing vectors and check C fixtures.

The reference uses Python cryptography/OpenSSL.
These validate the documented byte-order candidate, NOT WS63 interoperation.
Fixed private keys/randomness below are exclusively for unit tests.
Use --check to compare the full set of named vector declarations.
"""

import argparse
import re
import subprocess
import tempfile
from pathlib import Path

from cryptography.hazmat.primitives import cmac
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes


def cmac_rev(key, message):
    c = cmac.CMAC(algorithms.AES(key[::-1]))
    c.update(message[::-1])
    return c.finalize()[::-1]


def vectors():
    g = ec.derive_private_key(int.from_bytes(b"\x11" * 32, "big"), ec.SECP256R1())
    t = ec.derive_private_key(int.from_bytes(b"\x22" * 32, "big"), ec.SECP256R1())
    dh = g.exchange(ec.ECDH(), t.public_key())[::-1]
    ra, rb = bytes(range(0x20, 0x30)), bytes(range(0x40, 0x50))
    ga, ta = bytes.fromhex("eeef339b8d5c"), bytes.fromhex("010203040506")
    giv_skd, tiv_skd = bytes(range(0x60, 0x6C)), bytes(range(0x70, 0x7C))
    lk = cmac_rev(dh[:16], b"kl" + ra + rb + ga + ta)
    skd = giv_skd[4:] + tiv_skd[4:]
    sk = cmac_rev(lk, skd)[::-1]
    aes = Cipher(algorithms.AES(lk[::-1]), modes.ECB()).encryptor()
    sk_ecb = aes.update(skd[::-1]) + aes.finalize()
    sync = (0x1C4EAC4A).to_bytes(4, "little")
    iv = bytes(a ^ b for a, b in zip(giv_skd[:4], sync)) + tiv_skd[:4]

    return dict(dh=dh, lk=lk, sk=sk, sk_ecb=sk_ecb, iv=iv)


def check_rust(build, expected):
    """Link the standalone test against the same Rust libraries as the host tools."""
    host = subprocess.check_output(["rustc", "-vV"], text=True).split("host: ")[1].splitlines()[0]
    deps = build / "rust" / host / "release/deps"
    crypto = build / "software/sle-stack/host/libsle_mbedcrypto.a"
    with tempfile.TemporaryDirectory(prefix="sle-pair-") as td:
        exe = Path(td) / "pair_vectors"
        cmd = [
            "rustc",
            "--edition=2024",
            "-Cpanic=abort",
            "-Clto",
            str(Path(__file__).with_name("pair_vectors.rs")),
            "-o",
            str(exe),
            "-L",
            f"dependency={deps}",
            "-C",
            f"link-arg={crypto}",
        ]
        for name in ("sle_host", "sle_crypto"):
            libs = list(deps.glob(f"lib{name}-*.rlib"))
            if len(libs) != 1:
                raise SystemExit(f"need exactly one built {name} library in {deps}")
            cmd.extend(["--extern", f"{name}={libs[0]}"])
        subprocess.run(cmd, check=True)
        data = b"".join(expected[k] for k in ("dh", "lk", "sk", "sk_ecb", "iv"))
        subprocess.run([exe], input=data, check=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true", help="compare against test_sle_pair.c")
    parser.add_argument(
        "--check-rust",
        type=Path,
        metavar="BUILD_DIR",
        help="run production derivation against a clean host build (also checks C fixtures)",
    )
    args = parser.parse_args()
    expected = vectors()
    declarations = [
        f'static const char v_{name}[] = "{value.hex()}";' for name, value in expected.items()
    ]
    if args.check or args.check_rust:
        source = Path(__file__).with_name("test_sle_pair.c").read_text()
        actual = re.findall(r'^static const char v_.*?;$', source, re.MULTILINE)
        if sorted(actual) != sorted(declarations):
            raise SystemExit("pairing vector inventory or bytes differ from the reference")
        print(f"independent Python/OpenSSL oracle: {len(declarations)} vectors PASS")
        if args.check_rust:
            check_rust(args.check_rust, expected)
    else:
        print("\n".join(declarations))
