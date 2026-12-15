#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""Compare real DAC FIFO takes against independent FT1 bits and Gaussian convolution."""

import os
import sys
from pathlib import Path

import numpy as np

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parents[1]))
from sim_runner import ROOT, Runner, workspace, phy_file

from check_frame_tx import expected_frame

LIBRARY = Path(
    os.environ.get(
        "SLE_FPGA_HDL_LIBRARY",
        ROOT / "dependencies/sources/hdl-fixed-1978df29-v038/hdl-ant-derived/library",
    )
)
UPSTREAM = [
    'util_axis_fifo/util_axis_fifo.v',
    'util_axis_fifo/util_axis_fifo_address_generator.v',
    'util_cdc/sync_gray.v',
    'util_cdc/sync_bits.v',
    'common/ad_mem.v',
]
NAMES = [
    'sle_phy_frame_tx_bits.v',
    'sle_phy_gfsk_tx.v',
    'sle_phy_tx_frame_chain.v',
    'sle_phy_dac_stream.v',
]


def check_iq(path, profile, length):
    rate = 1 << profile
    sps = 8 if rate == 2 else 4
    frame = expected_frame(
        True, length, (length << 9) | (0x6A if length else 0x6E), 71, 0x654321, True, 0xA91234EF
    )
    preamble = (np.arange(10 * rate) % 2) ^ frame[0]
    bits = np.r_[preamble, frame]
    # Full-burst NRZ convolution with zero extension, independent of the RTL
    # five-symbol window, ROM address map and fixed-point phase accumulator.
    x = np.arange(-2 * sps, 2 * sps + 1)
    sigma = np.sqrt(np.log(2)) * sps / np.pi
    pulse = np.exp(-0.5 * (x / sigma) ** 2)
    freq = np.convolve(np.repeat(2 * bits - 1, sps), pulse / pulse.sum(), "same")
    phase = np.cumsum(freq) * np.pi / (2 * sps)
    body = 8000 * np.exp(1j * phase)
    ramp = (1 - np.cos(np.linspace(0, np.pi, 2 * sps))) / 2
    model = np.r_[8000 * ramp, body, body[-1] * ramp[::-1]]
    i, q = np.loadtxt(path, dtype=int).T
    assert len(i) == len(model) and (i[0], q[0], i[-1], q[-1]) == (0, 0, 0, 0)
    error = np.max(np.abs(np.c_[i - model.real, q - model.imag]))
    assert error <= 4, (rate, length, error)
    # Decode the actual DAC phase increments and compare every bit, including
    # the preamble/sync transition, whitened header/body and both CRCs.
    burst = (i + 1j * q)[len(ramp) : -len(ramp)]
    diff = np.angle(burst * np.r_[8000 + 0j, burst[:-1]].conj())
    decisions = (diff.reshape(-1, sps).mean(axis=1) > 0).astype(int)
    np.testing.assert_array_equal(decisions, bits)
    print(
        f"PASS rate={rate}M payload={length} fifo_takes={len(i)} bits={len(bits)} max_iq_error={error:.3f}"
    )


def check_dac(sim, multirate):
    sources = [LIBRARY / name for name in UPSTREAM]
    sources.extend(phy_file(name) for name in NAMES)
    bench = HERE / "tb_dac_stream.sv"
    if multirate:
        image = sim.compile("tb_dac_stream_multirate", [*sources, bench], roms=True)
        print(sim.simulate(image, marker="PASS multirate_dac").strip())
        for profile in (1, 2, 0):
            for size in (0, 255):
                check_iq(sim.out / f"dac-{profile}-{size}.iq", profile, size)
    else:
        image = sim.compile("tb_dac_stream", [*sources, bench], roms=True)
        print(sim.simulate(image, marker="PASS dac_stream").strip())
        sources.extend(
            phy_file(f"sle_phy_{name}.v")
            for name in ("polar_rank", "ft2_layout", "ft2_sync", "ft2_shape", "ft2_tx", "lmac_tx")
        )
        for ft2 in (0, 1):
            image = sim.compile(
                "tb_lmac_tx", [*sources, HERE / "tb_lmac_tx.sv"], parameters={"FT2": ft2}, roms=True
            )
            print(sim.simulate(image, marker="PASS lmac_tx").strip())


if __name__ == "__main__":
    with workspace() as out:
        check_dac(Runner(out), True)
