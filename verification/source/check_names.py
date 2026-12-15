#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""Reject task identifiers and redundant names in project paths and source."""

import os
from pathlib import Path
import re
import subprocess

ROOT = Path(__file__).resolve().parents[2]
TREES = ('software', 'platforms', 'gateware', 'verification', 'build-support')
REPEATED_WORD = re.compile(r'(?:^|[_.-])([a-z][a-z0-9]*)[_-]+\1(?=[_.-]|$)', re.IGNORECASE)
VERSION_WORD = re.compile(r'(?:^|[_.-])(v[0-9]+)(?=[_.-]|$)', re.IGNORECASE)
IDENTIFIER = re.compile(r'\b[A-Za-z_][A-Za-z0-9_]*\b')
# The VCXO prepared source name is fixed by the external derivation manifest.
VCXO_PREPARED_SOURCE = Path('gateware/clocking/vcxo/prepared/src/axi_vcxo_ctrl_v1_0.v')
SUFFIXES = {
    '.c',
    '.cpp',
    '.h',
    '.inc',
    '.rs',
    '.v',
    '.sv',
    '.tcl',
    '.xdc',
    '.m',
    '.py',
    '.sh',
    '.mk',
    '.cmake',
    '.dtsi',
}
TASK = re.compile(
    r'(?:(?<![A-Za-z0-9])|(?<=[a-z])(?=[A-Z]))'
    r'(?:(?i:h[02]|o5|m[0-6](?:auth|seal|b|k)?|f[0-6]|p[4-7](?:cal)?|'
    r's[0-8][a-e]?|a[034][nl]?|r[0-3]|a2b|b[1-5]d?|nls-[a-z0-9.-]+)|'
    r'X[1-4]|C(?:0[1-9]|1[0-5]))'
    r'(?:(?![A-Za-z0-9])|(?=[A-Z][a-z]))'
)
LITERAL = re.compile(
    r"(?:\d+)?'[sS]?[hHbBdDoO][0-9a-fA-F_xXzZ?]+|"
    r'\b0[xX][0-9a-fA-F]+[uUlL]*\b|\b[0-9a-fA-F]{32,128}\b'
)

# Exact protocol tokens and synthesized ADI selectors required by these files.
FRAME_A3 = ('PL_IO_PHY_FRAME_A3',)
# Existing candidate, netlist, and proof artifacts carry these literal names.
LEGACY_MMIO_CELL = ('sle_io_v1_mmio',)
VCXO_AXI = 'axi_vcxo_ctrl_v1_0_S00_AXI'
VCXO_INSTANCE = 'axi_vcxo_ctrl_v1_0_S00_AXI_inst'
TECHNICAL_NAMES = {
    'platforms/e310/linux/uapi/pl_io_uapi.h': FRAME_A3,
    'platforms/e310/linux/pl_io-driver/sle_pl_io_rx.c': FRAME_A3,
    'build-support/fpga/pl_io/ant/board.py': ("'io_v1'",),
    'build-support/fpga/pl_io/board-build/audit_release.py': ("'io_v1'",),
    'build-support/fpga/pl_io/board-build/integrate.py': ("'io_v1'",),
    'build-support/fpga/pl_io/board-build/run.py': ("'io_v1'", VCXO_PREPARED_SOURCE.stem),
    'build-support/fpga/pl_io/board-build/summarize_reports.py': ("'io_v1'",),
    'verification/platform/e310/pl_io/board-build/test_postroute_inputs.py': ("'io_v1'",),
    'build-support/fpga/pl_io/board-candidate/package.py': (
        '"io_v1"',
        *LEGACY_MMIO_CELL,
        '"secure_secure_reply"',
    ),
    'build-support/fpga/pl_io/board-driver/prepare_dt.py': ("'io_v1'",),
    'gateware/rtl/control/constraints.tcl': (
        'key_reg_reg',  # Vivado appends the flip-flop suffix to the RTL key_reg signal.
    ),
    'verification/fpga/phy/reply/test_timed_reply_contract.py': ('"A3"',),
    'verification/software/sle-stack/conformance/test_reply_admission.c': ('A3 refusal codecs',),
    'gateware/clocking/vcxo/pl_io_vcxo_cdc_constr.xdc': (
        'd_xfer_toggle_m1_reg',
        'up_xfer_state_m1_reg',
    ),
    'platforms/e310/fpga/ant/board_vcxo_checks.tcl': (
        'd_xfer_toggle_m1_reg',
        'd_xfer_toggle_m2_reg',
        'd_xfer_toggle_m3_reg',
        VCXO_PREPARED_SOURCE.stem,
        VCXO_AXI,
        VCXO_INSTANCE,
    ),
    VCXO_PREPARED_SOURCE.as_posix(): (VCXO_AXI, VCXO_INSTANCE),
    'verification/fpga/pl_io/vcxo/run.py': (VCXO_AXI,),
    # ARM argument registers and vendor AES key storage.
    'software/compatibility/demod.rs': ('[r0]', '[r1]', '[r2]', '[r3]'),
    'verification/fpga/phy/sec_subsystem/tb_sec_ccm.sv': (
        'dut.serial_core.core.upstream.key.r0',
        'dut.serial_core.core.upstream.key.r1',
        'dut.serial_core.core.upstream.key.r2',
        'dut.serial_core.core.upstream.key.r3',
    ),
    'verification/fpga/phy/sec_subsystem/tb_sec_rx_queue.sv': (
        'dut.local_aes8.core.upstream.key.r0',
        'dut.local_aes8.core.upstream.key.r1',
        'dut.local_aes8.core.upstream.key.r2',
        'dut.local_aes8.core.upstream.key.r3',
    ),
}


def project_paths():
    """Check public sources, including new files before their first commit."""
    files = subprocess.check_output(
        [
            'git',
            'ls-files',
            '--cached',
            '--others',
            '--exclude-standard',
            '-z',
            '--',
            'Makefile',
            *TREES,
        ],
        cwd=ROOT,
    )
    for entry in files.split(b'\0'):
        if not entry:
            continue
        relative = Path(os.fsdecode(entry))
        if any(
            part.startswith('.') or part in {'__pycache__', 'dependencies'}
            for part in relative.parts[:-1]
        ):
            continue
        path = ROOT / relative
        if not path.is_symlink() and path.is_file():
            yield path


def path_name_errors(paths):
    checked = set()
    for path in paths:
        relative = path.relative_to(ROOT)
        for component in (relative, *relative.parents):
            if component in checked:
                continue
            checked.add(component)
            if match := REPEATED_WORD.search(component.name):
                yield f'{component}: repeated word {match[1]} in name'
            if component != VCXO_PREPARED_SOURCE and (match := VERSION_WORD.search(component.name)):
                yield f'{component}: version suffix {match[1]} in name'


def mask_match(match):
    return ' ' * len(match[0])


def technical_pattern(relative):
    names = TECHNICAL_NAMES.get(relative)
    if not names:
        return None
    return re.compile(r'(?<!\w)(?:' + '|'.join(map(re.escape, names)) + r')(?!\w)')


def main():
    paths = list(project_paths())
    errors = list(path_name_errors(paths))
    checked = 0
    for path in paths:
        relative = path.relative_to(ROOT).as_posix()
        match = TASK.search(relative)
        if match:
            errors.append(f'{relative}: task identifier {match[0]} in path')
        if not (
            path.suffix in SUFFIXES
            or path.name in {'Makefile', 'Kconfig'}
            or path.name.endswith('.sh.in')
        ):
            continue
        checked += 1
        # The matcher and technical exceptions contain the spellings they check.
        if path == Path(__file__).resolve():
            continue
        technical = technical_pattern(relative)
        for number, line in enumerate(path.read_text(encoding='utf-8').splitlines(), 1):
            if technical:
                line = technical.sub(mask_match, line)
            line = LITERAL.sub(mask_match, line)
            for match in TASK.finditer(line):
                errors.append(f'{relative}:{number}: {match[0]}')
            for match in IDENTIFIER.finditer(line):
                name = match[0]
                if '_' not in name:
                    continue
                if REPEATED_WORD.search(name):
                    errors.append(f'{relative}:{number}: repeated word in identifier {name}')
                if VERSION_WORD.search(name):
                    errors.append(f'{relative}:{number}: version suffix in identifier {name}')
    if errors:
        print('\n'.join(errors))
    print(f'source names: {checked} files, {len(errors)} violations')
    return bool(errors)


if __name__ == '__main__':
    raise SystemExit(main())
