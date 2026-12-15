#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""Verify the E310 top and pin constraints independently of the original source tree."""

import hashlib
import json
from pathlib import Path

ROOT = Path(__file__).resolve().parents[4]
BOARD = 'e310'
TOP = 'projects/ant/system_top.v'
XDC = 'projects/ant/system_constr.xdc'
BASELINE = ROOT / 'platforms/e310/fpga/ant/e310-baseline-sha256.json'

IRQ_ROUTES = {
    'io_v1': {'ps_index': 13, 'gic_spi': 57, 'trigger': 'level_high'},
    'control': {'ps_index': 12, 'gic_spi': 56, 'trigger': 'level_high'},
}
DMA_CONTRACT = {
    'port': 'S_AXI_HP1',
    'protocol': 'AXI3',
    'data_width': 64,
    'clock': 'clk_fpga_0',
    'interconnect': 'direct',
    'abi': '0x00010000',
    'ring_bytes': 73728,
}

# GPIO 8 is CTRL_IN0. AD9361 Fastlock uses CTRL_IN1 through CTRL_IN3.
FASTLOCK_TOP_EDITS = (
    (
        b'  // instantiations',
        b'''  wire fastlock_select_owned;
  wire [2:0] fastlock_select_slot;
  wire [13:0] fastlock_gpio_t = fastlock_select_owned ?
      (gpio_t[13:0] & 14'h31ff) : gpio_t[13:0];
  wire [13:0] fastlock_gpio_o = fastlock_select_owned ?
      {gpio_o[13:12], fastlock_select_slot, gpio_o[8:0]} : gpio_o[13:0];

  // instantiations''',
    ),
    (b'.dio_t (gpio_t[13:0]),', b'.dio_t (fastlock_gpio_t),'),
    (b'.dio_i (gpio_o[13:0]),', b'.dio_i (fastlock_gpio_o),'),
    (
        b'    .gpio_i (gpio_i),',
        b'''    .fastlock_select_owned (fastlock_select_owned),
    .fastlock_select_slot (fastlock_select_slot),
    .gpio_i (gpio_i),''',
    ),
)


def fastlock_top(data, reverse=False):
    edits = reversed(FASTLOCK_TOP_EDITS) if reverse else FASTLOCK_TOP_EDITS
    for old, new in edits:
        if reverse:
            old, new = new, old
        if data.count(old) != 1:
            raise ValueError('expected one occurrence of the reviewed E310 Fastlock top edit')
        data = data.replace(old, new)
    return data


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def identity(tree, board):
    if board != BOARD:
        raise ValueError('unsupported board')
    return {
        'board': board,
        'target_part': 'xc7z020clg400-2',
        'constraints_sha256': sha(tree / XDC),
        'top_sha256': sha(tree / TOP),
        'deployment_allowed': False,
    }


def require_board(tree, board):
    """Allow only the reviewed Fastlock and FCLK0 edits to the pinned sources."""
    m = json.loads((tree / 'ant-preparation.json').read_text())
    if board != BOARD or m.get('board') != board:
        raise ValueError('expected an E310 preparation')
    baseline = json.loads(BASELINE.read_text())
    if set(baseline) != {TOP, XDC}:
        raise ValueError('incomplete E310 baseline')
    candidate = tree / 'candidate-integration.json'
    c = json.loads(candidate.read_text()) if candidate.is_file() else {}
    cpu_period = c.get('cpu_clock', {}).get('period_ns', 10)
    if cpu_period not in (10, 12):
        raise ValueError('unsupported candidate CPU period')
    for name, expected in baseline.items():
        data = (tree / name).read_bytes()
        if name == TOP and c.get('timed_fastlock'):
            data = fastlock_top(data, reverse=True)
        if name == XDC and cpu_period == 12:
            # Only the explicitly selected FCLK0 period differs. Reverse that
            # single edit before checking all original pin/board constraints.
            new = b'create_clock -name clk_fpga_0 -period 12 [get_pins'
            old = b'create_clock -name clk_fpga_0 -period 10 [get_pins'
            if data.count(new) != 1:
                raise ValueError('12ns candidate lacks its exact FCLK0 constraint')
            data = data.replace(new, old)
            bd = (tree / 'projects/ant/system_bd.tcl').read_text()
            if bd.count('PCW_FPGA0_PERIPHERAL_FREQMHZ 83.333333') != 1:
                raise ValueError('12ns XDC requires matching PS clock configuration')
            if (tree / 'pl_io-ant/cpu-period-ns.txt').read_text().strip() != '12.000':
                raise ValueError('12ns candidate clock expectation differs')
        if hashlib.sha256(data).hexdigest() != expected:
            raise ValueError('board source outside allowed delta: ' + name)
    profile = identity(tree, board)
    if m.get('board_profile') != dict(
        profile, top_sha256=baseline[TOP], constraints_sha256=baseline[XDC]
    ):
        raise ValueError('preparation board profile mismatch')
    if candidate.is_file() and (c.get('board') != board or c.get('board_profile') != profile):
        raise ValueError('integration board profile mismatch')
    return m
