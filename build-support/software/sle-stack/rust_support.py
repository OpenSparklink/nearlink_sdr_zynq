# SPDX-License-Identifier: AGPL-3.0-only
"""Link the production Rust PHY from standalone C/RTL verification tools."""

from functools import lru_cache
from pathlib import Path
import platform
import subprocess


def phy_inputs(root):
    """Source identity for the codec used by the existing finite oracles."""
    return [
        root / name
        for name in (
            "Cargo.toml",
            "Cargo.lock",
            "rust-toolchain.toml",
            "software/controller/Cargo.toml",
            "software/controller/lib.rs",
            "software/controller/phy/frame.rs",
            "software/controller/phy/wave.rs",
            "software/controller/phy/demod.rs",
            "software/common/build.rs",
            "software/compatibility/Cargo.toml",
            "software/compatibility/lib.rs",
            "software/compatibility/frame.rs",
            "software/compatibility/wave.rs",
            "software/compatibility/demod.rs",
            "build-support/software/sle-stack/Makefile",
            "build-support/software/sle-stack/mk/common.mk",
            "build-support/software/sle-stack/mk/rust.mk",
            "build-support/software/sle-stack/mk/build.mk",
            "build-support/software/sle-stack/rust_support.py",
        )
    ]


@lru_cache
def rust_link(root, arch="host"):
    target = (
        "armv7-unknown-linux-gnueabihf"
        if arch == "arm"
        else platform.machine() + "-unknown-linux-gnu"
    )
    archive = Path("build/rust") / target / "release/libsle_codec_ffi.a"
    subprocess.run(
        ["make", "-f", "build-support/software/sle-stack/Makefile", str(archive)],
        cwd=root,
        check=True,
        stdout=subprocess.DEVNULL,
    )
    flags = []
    if arch == "arm":
        flags += [
            "-Wl,--undefined=__aeabi_uidivmod,--undefined=__aeabi_ldivmod,--undefined=__aeabi_uldivmod",
            "-lgcc",
        ]
    return [*flags, str(root / archive), "-Wl,--gc-sections", "-lm"]


def phy_link(root, arch="host"):
    # Standalone recipes sometimes place this archive before their C adapter.
    # Root only PHY exports so that archive order cannot change symbol selection.
    names = (
        "crc_bits crc_to_bits whitening_bits xor_bits bits_to_u32_lsb u32_to_bits_lsb "
        "bytes_to_bits_lsb bits_to_bytes_lsb sync_from_lid sync_check_window "
        "connect_config_validate encode_broadcast decode_broadcast encode_connect_config "
        "decode_connect_config decode_connect "
        "gfsk_default gfsk_len gfsk_with_preamble gfsk_mod "
        "demod_channel_init demod_channel_init_bypass demod_set_boxcar demod_set_fir_bypass "
        "demod_add_target demod_add_broadcast_target demod_add_connect_target "
        "demod_add_connect_config_target demod_set_dedup demod_channel_process demod_channel_finish"
    )
    flags = ["-Wl," + ",".join("--undefined=sle_" + n for n in names.split())]
    return [*flags, *rust_link(root, arch)]
