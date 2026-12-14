#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""Build candidate module out of tree using the fixed prepared ant kernel."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[3]
DRIVER = REPO / 'platforms/e310/linux/pl_io-driver'
sys.path.insert(0, str(REPO / 'build-support/environment/kernel'))
from build_kernel import KERNEL_RELEASE, kbuild

KERNEL_VERMAGIC = KERNEL_RELEASE + ' SMP preempt mod_unload modversions ARMv7 p2v8'


MODULE_DRIVER_FILES = (
    'Makefile',
    'sle_pl_io_rx.c',
    'pl_io_control.h',
    'pl_io_phy_tx_regs.h',
    'pl_io_phy_tx.h',
    'pl_io_core.h',
    'pl_io_dma.h',
    'pl_io_fastlock.h',
    'pl_io_radio_plan.h',
    'pl_io_transport.h',
    'pl_io_security.h',
)


def module_source_paths():
    return {name: DRIVER / name for name in MODULE_DRIVER_FILES} | {
        'sle_io_uapi.h': DRIVER.parent / 'uapi/sle_io_uapi.h',
    }


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument('--out', type=Path, required=True)
    ap.add_argument(
        '--kernel-build',
        type=Path,
        required=True,
        help=f'writable prepared kernel build tree for {KERNEL_RELEASE}',
    )
    args = ap.parse_args()
    kernel_build = args.kernel_build.resolve(strict=True)
    if kernel_build.is_relative_to((REPO / 'evidence').resolve()):
        ap.error('kernel build tree must not be in immutable evidence')
    utsrelease = (kernel_build / 'include/generated/utsrelease.h').read_text().strip()
    if utsrelease != f'#define UTS_RELEASE "{KERNEL_RELEASE}"':
        ap.error(
            f'prepare the kernel tree with release {KERNEL_RELEASE} before building the module'
        )
    out = args.out.resolve()
    if out.exists():
        ap.error('output must be new')
    out.mkdir(parents=True)
    hashes = {}
    for name, source in module_source_paths().items():
        shutil.copyfile(source, out / name)
        hashes[name] = hashlib.sha256(source.read_bytes()).hexdigest()
    if kernel_build.name != 'obj' or not (kernel_build / 'Module.symvers').is_file():
        ap.error('expected the obj directory from build_kernel.py')
    cmd = kbuild(kernel_build.parent, 'modules', module=out)
    env = os.environ.copy()
    env.pop('LD_PRELOAD', None)
    result = subprocess.run(cmd, text=True, capture_output=True, env=env, timeout=180)
    (out / 'build.stdout').write_text(result.stdout)
    (out / 'build.stderr').write_text(result.stderr)
    print(result.stdout, end='')
    print(result.stderr, end='')
    artifact = out / 'sle_pl_io_rx.ko'
    manifest = {
        'argv': cmd,
        'exit_code': result.returncode,
        'source_sha256': hashes,
        'kernel_release': utsrelease,
        'scope': 'ARM module build/modpost/link only; not kernel runtime or board validation',
    }
    if result.returncode == 0:
        manifest['module_sha256'] = hashlib.sha256(artifact.read_bytes()).hexdigest()
        inspected = subprocess.run(
            ['modinfo', str(artifact)], capture_output=True, text=True, timeout=10
        )
        (out / 'modinfo.txt').write_text(inspected.stdout + inspected.stderr)
        manifest['modinfo_exit_code'] = inspected.returncode
        manifest['vermagic'] = next(
            line for line in inspected.stdout.splitlines() if line.startswith('vermagic:')
        )
        if manifest['vermagic'].split(':', 1)[1].strip() != KERNEL_VERMAGIC:
            artifact.unlink()
            ap.error(f'compiled module vermagic must be {KERNEL_VERMAGIC}')
    (out / 'build-manifest.json').write_text(json.dumps(manifest, indent=2) + '\n')
    return result.returncode


if __name__ == '__main__':
    raise SystemExit(main())
