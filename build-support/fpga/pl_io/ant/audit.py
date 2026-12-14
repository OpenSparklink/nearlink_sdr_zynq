#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""Audit prepared vendor sources and the candidate guard. This is not a Vivado BD/CDC check."""

import argparse
import hashlib
import json
from pathlib import Path
import board
from prepare import PRODUCTION_GUARD, production_rx_bd


def sha(p):
    return hashlib.sha256(p.read_bytes()).hexdigest()


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--board', choices=(board.BOARD,), default=board.BOARD)
    p.add_argument('tree', type=Path)
    a = p.parse_args()
    tree = a.tree.resolve()
    m = json.loads((tree / 'ant-preparation.json').read_text())
    base = Path(m['baseline'])
    problems = []
    for name, expected in m['prepared_files'].items():
        f = tree / name
        if not f.is_file() or sha(f) != expected:
            problems.append('manifest mismatch: ' + name)
    pinned = json.loads(
        (board.ROOT / 'build-support/fpga/pl_io/reset/baseline-sha256.json').read_text()
    )
    for name, expected in pinned.items():
        if not (base / name).is_file() or sha(base / name) != expected:
            problems.append('pinned baseline mismatch: ' + name)
    try:
        board.require_board(tree, a.board)
    except (ValueError, OSError) as exc:
        problems.append(str(exc))
    for name in ['system_project.tcl', 'Makefile']:
        if sha(tree / 'projects/ant' / name) != sha(base / 'projects/ant' / name):
            problems.append('baseline board/project file changed: ' + name)
    if (tree / 'projects/e310v2').exists():
        problems.append('prohibited e310v2 project copied')
    bd = (tree / 'projects/ant/system_bd.tcl').read_text()
    baseline_bd = (base / 'projects/ant/system_bd.tcl').read_text()
    baseline_tag = (tree / 'baseline-bd-only.tag').is_file()
    if baseline_tag != m['baseline_bd_only']:
        problems.append('vendor BD probe tag mismatch')
    if baseline_tag:
        if bd != baseline_bd:
            problems.append('vendor BD changed')
    else:
        expected = production_rx_bd(production_rx_bd(baseline_bd), tx=True)
        if bd != expected + '\n' + PRODUCTION_GUARD + '\n':
            problems.append('unexpected production BD changes or missing integration guard')
        fragment = (tree / 'pl_io-ant/production_rx_bd.tcl').read_text()
        for line in (
            'ad_connect axi_ad9361/l_clk sle_pl_io_rx_control/l_clk',
            'ad_connect axi_ad9361/rst sle_pl_io_rx_control/raw_adc_reset',
            'ad_connect rx_fir_decimator/data_out_0 sle_pl_io_rx_control/data_i',
            'ad_connect rx_fir_decimator/data_out_1 sle_pl_io_rx_control/data_q',
            'ad_connect rx_fir_decimator/valid_out_0 sle_pl_io_rx_control/valid_i',
            'ad_connect rx_fir_decimator/valid_out_1 sle_pl_io_rx_control/valid_q',
            'ad_connect pl_io_actual_mask/dout sle_pl_io_rx_control/actual_enable_mask',
            'ad_connect GND sle_pl_io_rx_control/fir_active',
            'ad_connect GND axi_ad9361/adc_dovf',
        ):
            if line not in fragment.splitlines():
                problems.append('production RX lost live input: ' + line)
        fragment = (tree / 'pl_io-ant/io_transport_bd.tcl').read_text()
        for line in (
            'ad_connect axi_ad9361/dac_valid_i0 sle_phy_dac_boundary/valid_i',
            'ad_connect axi_ad9361/dac_valid_q0 sle_phy_dac_boundary/valid_q',
            'ad_connect axi_ad9361/l_clk sle_phy_dac_boundary/dac_clk',
            'ad_connect sys_cpu_resetn sle_phy_dac_boundary/resetn',
            'ad_connect axi_ad9361/rst sle_phy_dac_boundary/raw_reset',
            'ad_connect sle_phy_dac_boundary/dac_i axi_ad9361/dac_data_i0',
            'ad_connect sle_phy_dac_boundary/dac_q axi_ad9361/dac_data_q0',
            'ad_connect sle_phy_dac_boundary/underflow axi_ad9361/dac_dunf',
        ):
            if line not in fragment:
                problems.append('production TX lost live DAC seam: ' + line)
    if m['deployment_allowed'] is not False:
        problems.append('preparation deployment gate missing')
    result = {
        'static_preparation_ok': not problems,
        'problems': problems,
        'deployment_allowed': False,
        'limits': 'No Vivado execution, no BD/IP propagation, no CDC/STA or hardware proof',
    }
    print(json.dumps(result, indent=2))
    raise SystemExit(bool(problems))


if __name__ == '__main__':
    main()
