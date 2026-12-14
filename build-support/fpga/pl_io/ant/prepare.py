#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""Prepare a disposable ant-only source tree; intentionally cannot build a bitstream."""

import argparse
import hashlib
import json
from pathlib import Path
import shutil
import board

ROOT = Path(__file__).resolve().parents[4]
BASE = ROOT / 'dependencies/sources/hdl-fixed-1978df29-v038/hdl-ant-derived'
ANT = ROOT / 'platforms/e310/fpga/ant'
PRODUCTION_GUARD = 'error "PL_IO production preparation requires candidate integration"'


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def replace_once(text, old, new):
    if text.count(old) != 1:
        raise ValueError('expected exactly one source occurrence: ' + old)
    return text.replace(old, new)


def omit_bd_commands(content, matches, allowed, expected):
    """Omit complete Tcl commands from a hash-checked baseline."""
    removed = 0
    kept = []
    command = ''
    for line in content.splitlines(keepends=True):
        command += line
        if line.rstrip().endswith('\\'):
            continue
        if not command.lstrip().startswith('#') and matches(command):
            if not command.startswith(allowed):
                raise ValueError('unreviewed BD removal command: ' + command)
            removed += 1
        else:
            kept.append(command)
        command = ''
    if command or removed != expected:
        raise ValueError('BD removal command inventory changed: ' + str(removed))
    return ''.join(kept)


def production_rx_bd(content, tx=False):
    """Omit DMA allocations before AXI indices are assigned."""
    names = (
        ('axi_ad9361_dac_dma', 'S_AXI_HP2') if tx else ('axi_ad9361_adc_dma', 'cpack', 'S_AXI_HP1')
    )
    return omit_bd_commands(
        content,
        lambda command: any(name in command for name in names),
        (
            'ad_ip_instance ',
            'ad_ip_parameter ',
            'ad_connect ',
            'ad_cpu_interconnect ',
            'ad_cpu_interrupt ',
            'create_bd_addr_seg ',
        ),
        18 if tx else 34,
    )


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--board', choices=(board.BOARD,), default=board.BOARD)
    p.add_argument('--out', type=Path, required=True)
    p.add_argument('--baseline-bd', action='store_true', help='preserve the fixed vendor BD')
    p.add_argument(
        '--baseline',
        type=Path,
        default=BASE,
        help='isolated fixed-source view; all pinned hashes still required',
    )
    a = p.parse_args()
    base = a.baseline.resolve(strict=True)
    out = a.out.resolve()
    build = (ROOT / 'local/build').resolve()
    if (
        out.parent != build
        or not out.name.startswith(('pl_io-ant-', 'pl_io-board-build-'))
        or out.exists()
    ):
        p.error('out must be a new local/build/pl_io-ant-* or local/build/pl_io-board-build-* tree')
    baseline_manifest = json.loads(
        (ROOT / 'build-support/fpga/pl_io/reset/baseline-sha256.json').read_text()
    )
    missing = [name for name in baseline_manifest if not (base / name).is_file()]
    if missing:
        p.error(
            'incomplete fixed baseline; use --baseline with a complete pinned source view; '
            'missing: ' + ', '.join(missing)
        )
    actual_baseline = {name: sha(base / name) for name in baseline_manifest}
    if actual_baseline != baseline_manifest:
        p.error('fixed baseline manifest mismatch')
    # Stage only verified sources. A vendor checkout can contain untracked IP
    # metadata or unrelated board files that must never enter the build.
    roots = ('library/', 'scripts/', 'projects/scripts/', 'projects/common/', 'projects/ant/')
    for name in baseline_manifest:
        if name == 'quiet.mk' or name.startswith(roots):
            target = out / name
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(base / name, target)
            if sha(target) != baseline_manifest[name]:
                raise ValueError('staged baseline mismatch: ' + name)
    shutil.copytree(ANT, out / 'pl_io-ant')
    bd = out / 'projects/ant/system_bd.tcl'
    if a.baseline_bd:
        (out / 'baseline-bd-only.tag').write_text(
            'Fixed ant compatibility probe; no PL_IO integration, synthesis or deployment.\n'
        )
    else:
        content = production_rx_bd(bd.read_text())
        content = production_rx_bd(content, tx=True)
        bd.write_text(content + '\n' + PRODUCTION_GUARD + '\n')
    if baseline_manifest != {name: sha(base / name) for name in baseline_manifest}:
        raise ValueError('baseline changed during preparation')
    manifest = {
        'kind': (
            'Fixed ant compatibility probe' if a.baseline_bd else 'PL_IO ant production preparation'
        ),
        'baseline': str(base),
        'project': 'ant',
        'board': a.board,
        'board_profile': board.identity(out, a.board),
        'target_part': 'xc7z020clg400-2',
        'baseline_manifest_sha256': sha(
            ROOT / 'build-support/fpga/pl_io/reset/baseline-sha256.json'
        ),
        'baseline_verified_files': len(baseline_manifest),
        'baseline_unchanged': True,
        'unchanged_top_sha256': actual_baseline[board.TOP],
        'unchanged_board_xdc_sha256': actual_baseline[board.XDC],
        'baseline_bd_only': a.baseline_bd,
        'deployment_allowed': False,
    }
    manifest['prepared_files'] = {
        str(f.relative_to(out)): sha(f) for f in sorted(out.rglob('*')) if f.is_file()
    }
    (out / 'ant-preparation.json').write_text(json.dumps(manifest, indent=2) + '\n')
    board.require_board(out, a.board)
    print(
        json.dumps(
            {
                'out': str(out),
                'deployment_allowed': False,
                'source_files': len(manifest['prepared_files']),
            }
        )
    )


if __name__ == '__main__':
    main()
