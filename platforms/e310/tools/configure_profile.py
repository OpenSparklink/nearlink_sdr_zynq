#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""Configure the retained direct-only ADC before binding the PL_IO owner module.

This uses the ADC driver's locked debugfs register API, never /dev/mem. The
candidate PL FPGA FIR is hardwired bypassed independently of AD9361 PHY FIR.
No RF, sample-rate calibration, DMA or board validation is implied.
"""

import argparse
import fcntl
import json
import os
from pathlib import Path


def read_register(path, register):
    path.write_text(hex(0x80000000 | register) + '\n')
    return int(path.read_text().strip(), 0)


def write_register(path, register, value):
    path.write_text(f'{0x80000000 | register:#x} {value:#x}\n')


def configure(sysfs, debugfs, module_root, driver_root, lock_path):
    if os.geteuid() != 0:
        raise RuntimeError('root required')
    if (module_root / 'sle_pl_io_rx').exists():
        raise RuntimeError('configure profile before loading sle_pl_io_rx')
    driver = driver_root / 'sle-pl_io-rx-record'
    if driver.exists() and any(
        p.is_symlink() and p.name not in ('module',) for p in driver.iterdir()
    ):
        raise RuntimeError('PL_IO owner already bound; do not change its input profile')
    devices = list(sysfs.glob('iio:device*'))
    adc = [p for p in devices if (p / 'name').read_text().strip() == 'cf-ad9361-lpc']
    phy = [p for p in devices if (p / 'name').read_text().strip() == 'ad9361-phy']
    if len(adc) != 1 or len(phy) != 1:
        raise RuntimeError('exactly one retained ADC and one AD9361 PHY required')
    adc, phy = adc[0], phy[0]
    if (adc / 'buffer').exists():
        raise RuntimeError('old RX IIO buffer exists: wrong DT ownership')
    if (adc / 'in_voltage_sampling_frequency_available').exists():
        raise RuntimeError('FPGA decimation toggle still exposed: wrong candidate DT')
    dra = debugfs / adc.name / 'direct_reg_access'
    if not dra.is_file():
        raise RuntimeError('retained ADC direct register interface missing')
    lock_path.parent.mkdir(parents=True, exist_ok=True)
    with lock_path.open('a+') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        # AD9361 PHY FIR is a separate optional filter. Configure before owner
        # binding because its sysfs write may trigger clock-chain/digital tuning.
        fir = phy / 'in_voltage_filter_fir_en'
        before_fir = fir.read_text().strip()
        fir.write_text('0\n')
        if fir.read_text().strip() != '0':
            raise RuntimeError('AD9361 PHY FIR readback is not bypassed')
        registers = [0x400 + 0x40 * i for i in range(4)]
        before = [read_register(dra, r) for r in registers]
        wanted = [(value | 1) if i < 2 else (value & ~1) for i, value in enumerate(before)]
        for register, value in zip(registers, wanted):
            write_register(dra, register, value)
        actual = [read_register(dra, r) for r in registers]
        if actual != wanted or sum((v & 1) << i for i, v in enumerate(actual)) != 3:
            raise RuntimeError('ADC register readback failed mask0011')
        attrs = {}
        for name in (
            'in_voltage_sampling_frequency',
            'in_voltage_rf_bandwidth',
            'in_voltage0_gain_control_mode',
            'in_voltage0_hardwaregain',
            'out_altvoltage0_RX_LO_frequency',
        ):
            if (phy / name).exists():
                attrs[name] = (phy / name).read_text().strip()
        return {
            'adc': str(adc),
            'phy': str(phy),
            'buffer_absent': True,
            'adc_channel_registers_before': before,
            'adc_channel_registers_after': actual,
            'actual_enable_mask_readback': 3,
            'ad9361_phy_fir_before': before_fir,
            'ad9361_phy_fir_readback': 0,
            'phy_attributes': attrs,
            'fpga_fir': 'candidate PL hardwired bypass; runtime source monitor verified by driver START/SNAPSHOT',
            'scope': 'Driver register/sysfs readbacks, not physical continuity or RF calibration',
        }


def set_rx_gain(sysfs, module_root, driver_root, lock_path, rx_gain_db):
    """Set the manual RX1 gain required by the PL_IO scanner before binding."""
    if os.geteuid() != 0:
        raise RuntimeError('root required')
    if not 0 <= rx_gain_db <= 73:
        raise RuntimeError('RX gain must be 0..73 dB')
    if (module_root / 'sle_pl_io_rx').exists():
        raise RuntimeError('set gain before loading sle_pl_io_rx')
    driver = driver_root / 'sle-pl_io-rx-record'
    if driver.exists() and any(
        p.is_symlink() and p.name not in ('module',) for p in driver.iterdir()
    ):
        raise RuntimeError('PL_IO owner already bound; do not change its input gain')
    phy = [p for p in sysfs.glob('iio:device*') if (p / 'name').read_text().strip() == 'ad9361-phy']
    if len(phy) != 1:
        raise RuntimeError('exactly one AD9361 PHY required')
    phy = phy[0]
    lock_path.parent.mkdir(parents=True, exist_ok=True)
    with lock_path.open('a+') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        (phy / 'in_voltage0_gain_control_mode').write_text('manual\n')
        (phy / 'in_voltage0_hardwaregain').write_text(f'{rx_gain_db}\n')
        mode = (phy / 'in_voltage0_gain_control_mode').read_text().strip()
        gain = (phy / 'in_voltage0_hardwaregain').read_text().strip()
        if mode != 'manual' or float(gain.split()[0]) != rx_gain_db:
            raise RuntimeError('manual RX1 gain readback failed')
        return {
            'rx1_gain_control_mode': mode,
            'rx1_hardwaregain': gain,
            'scope': 'PHY sysfs readback only; no FIR/ADC/rate writes',
        }


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument('--sysfs', type=Path, default=Path('/sys/bus/iio/devices'))
    ap.add_argument('--debugfs', type=Path, default=Path('/sys/kernel/debug/iio'))
    ap.add_argument('--module-root', type=Path, default=Path('/sys/module'))
    ap.add_argument('--driver-root', type=Path, default=Path('/sys/bus/platform/drivers'))
    ap.add_argument('--lock', type=Path, default=Path('/run/sle-pl_io-profile.lock'))
    ap.add_argument(
        '--rx-gain-db', type=int, help='only set manual RX1 gain (separate pre-bind step)'
    )
    args = ap.parse_args()
    if args.rx_gain_db is not None:
        result = set_rx_gain(
            args.sysfs, args.module_root, args.driver_root, args.lock, args.rx_gain_db
        )
    else:
        result = configure(args.sysfs, args.debugfs, args.module_root, args.driver_root, args.lock)
    print(json.dumps(result, indent=2))


if __name__ == '__main__':
    main()
