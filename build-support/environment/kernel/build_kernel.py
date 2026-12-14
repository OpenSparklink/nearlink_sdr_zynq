#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""Cross-compile the E310 kernel using offline Podman or a native ARM toolchain."""

import argparse
import hashlib
import os
from pathlib import Path
import platform
import shutil
import subprocess

ROOT = Path(__file__).resolve().parents[3]
BASE = ROOT / 'dependencies/sources/linux-6.18.67'
PATCHES = Path(__file__).resolve().parent / 'patches/6.18.67'
ANT_SERIES = 'efbe37f9135bde9a46e3ffdc744642afb5fac541d890894617546a21504359c8'
NATIVE_PREFIX = '.native-cross-compile'
IMAGE = '6c744c97f18efd1d4f415d9b38c325fb23dbe7d490b8069f66a8bf8ac3dc5e81'
LOCALVERSION = '-sle-pl_io'
KERNEL_RELEASE = '6.18.67-antsdr' + LOCALVERSION
BUILD_SETTINGS = (
    'KBUILD_BUILD_USER=antsdr',
    'KBUILD_BUILD_HOST=builder',
    'KBUILD_BUILD_VERSION=1',
    'SOURCE_DATE_EPOCH=1796515200',
    'KBUILD_BUILD_TIMESTAMP=Sun, 06 Dec 2026 00:00:00 +0000',
)


def engine():
    command = ['podman']
    if os.getenv('ANT_PODMAN_DIR'):
        root = Path(os.environ['ANT_PODMAN_DIR']).resolve()
        command.extend(
            [
                '--root',
                str(root / 'store'),
                '--runroot',
                str(root / 'run'),
                '--storage-driver',
                'overlay',
                '--tmpdir',
                str(root / 'ptmp'),
            ]
        )
    return command


def ensure_image():
    command = engine()
    code = subprocess.run([*command, 'image', 'exists', IMAGE]).returncode
    if code == 0:
        return
    if code != 1:
        raise RuntimeError('cannot inspect the local Podman store')
    archive = ROOT / 'dependencies/toolchains/antsdr-e310-linux-6.18.67-amd64/builder-amd64.tar.zst'
    with archive.open('rb') as f:
        if (
            hashlib.file_digest(f, 'sha256').hexdigest()
            != 'bd338cc4fa74bc806095ebc7e1be3ac39417a5d49250908ede4ffa0c4fe4ed85'
        ):
            raise ValueError('unexpected offline kernel builder archive')
    with subprocess.Popen(['zstd', '-dc', archive], stdout=subprocess.PIPE) as data:
        subprocess.run([*command, 'load'], stdin=data.stdout, check=True)
        if data.wait():
            raise RuntimeError('cannot decompress kernel builder')
    subprocess.run([*command, 'image', 'exists', IMAGE], check=True)


def cross_compile():
    toolchains = Path(os.getenv('SLE_TOOLCHAINS', ROOT / 'dependencies/toolchains'))
    triplet = 'arm-none-linux-gnueabihf'
    gcc_dir = toolchains / f'arm-gnu-toolchain-14.2.rel1-{platform.machine()}-{triplet}'
    gcc = Path(os.getenv('ARM_GCC_DIR', gcc_dir)) / 'bin' / f'{triplet}-gcc'
    compiler = os.getenv('ARM_CC', str(gcc))
    if not compiler.endswith('gcc'):
        raise ValueError('set ARM_CC to the ARM cross compiler ending in gcc')
    executable = shutil.which(compiler)
    if not executable:
        raise FileNotFoundError(f'ARM compiler {compiler} unavailable, set ARM_CC')
    return str(Path(executable).absolute()).removesuffix('gcc')


def kbuild(work, *targets, module=None):
    source = (work / 'linux').resolve(strict=True)
    obj = work / 'obj'
    obj.mkdir(exist_ok=True)
    # build_module.py can reuse a --native tree in a separate process.
    prefix_file = work / NATIVE_PREFIX
    if prefix_file.is_file() or os.getenv('SLE_KERNEL_NATIVE') == '1':
        prefix = prefix_file.read_text().strip() if prefix_file.is_file() else cross_compile()
        command = [
            'make',
            '-C',
            str(source),
            f'O={obj.resolve()}',
            'ARCH=arm',
            f'CROSS_COMPILE={prefix}',
            'LOCALVERSION=' + LOCALVERSION,
            *BUILD_SETTINGS,
        ]
        if module:
            command.append(f'M={Path(module).resolve()}')
        return [*command, *targets]
    command = engine()
    command.extend(
        [
            'run',
            '--rm',
            '--network=none',
            '--pull=never',
            '--userns=keep-id',
            '--cap-drop=all',
            '--security-opt=no-new-privileges',
            '-v',
            f'{source}:/work/linux:ro',
            '-v',
            f'{obj}:/work/obj:rw',
            '-e',
            'HOME=/tmp',
            '-e',
            'ARCH=arm',
            '-e',
            'CROSS_COMPILE=arm-linux-gnueabihf-',
        ]
    )
    for setting in BUILD_SETTINGS:
        command.extend(['-e', setting])
    if module:
        command.extend(['-v', f'{module}:/module:rw'])
    command.extend(
        [IMAGE, 'make', '-C', '/work/linux', 'O=/work/obj', 'LOCALVERSION=' + LOCALVERSION]
    )
    if module:
        command.append('M=/module')
    return [*command, *targets]


def prepare_sources(work, source):
    series = source / '.ant-series'
    if series.exists() and series.read_text().strip() != ANT_SERIES:
        raise ValueError('unexpected E310 kernel patch series')
    base = PATCHES / 'base'
    subprocess.run(['sha256sum', '--quiet', '-c', 'SHA256SUMS'], cwd=base, check=True)
    linux = work / 'linux'
    subprocess.run(['cp', '-a', '--reflink=auto', source, linux], check=True)
    if not series.exists():
        # Apply in manifest order. The final patch updates the preceding defconfig.
        for line in (base / 'SHA256SUMS').read_text().splitlines():
            patch = base / line.split()[1]
            subprocess.run(['git', 'apply', '--no-index', patch], cwd=linux, check=True)
    # Native .config embeds host tool versions. Pin the board input for every builder.
    config = linux / 'arch/arm/configs/zynq_ant_defconfig'
    expected = '218dc09733d5b992ad33761356e10a0e1090e87a35dda8247233ad468137bfef'
    if hashlib.sha256(config.read_bytes()).hexdigest() != expected:
        raise ValueError('unexpected E310 defconfig')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        '--work',
        type=Path,
        required=True,
        help='new build directory, e.g. local/build/e310 (pass its obj/ to build_module.py)',
    )
    parser.add_argument('--jobs', type=int, default=10)
    parser.add_argument(
        '--native',
        action='store_true',
        default=os.getenv('SLE_KERNEL_NATIVE') == '1',
        help='use the local ARM GNU toolchain or ARM_CC (also SLE_KERNEL_NATIVE=1)',
    )
    parser.add_argument(
        '--source',
        type=Path,
        help='unpacked Linux 6.18.67 or prepared linux-ant tree '
        '(default: dependencies/sources/linux-6.18.67[/linux-ant])',
    )
    parser.add_argument(
        '--fastlock-pio', action='store_true', help='build the E310 prepared SPI candidate'
    )
    args = parser.parse_args()
    work = args.work.resolve()
    prepared = BASE / 'linux-ant'
    source = (args.source or (prepared if prepared.is_dir() else BASE)).resolve()
    if args.jobs < 1 or work.exists() or work.is_relative_to(source):
        parser.error('use positive jobs and a new work directory outside the source tree')
    if not (source / 'Makefile').is_file():
        parser.error('use --source to specify the Linux 6.18.67 source directory')
    if args.native:
        prefix = cross_compile()
    else:
        if not work.is_relative_to(ROOT / 'local/build'):
            parser.error('use a work directory in local/build for Podman')
        ensure_image()
        if source == prepared.resolve() and (source / '.ant-series').is_file():
            subprocess.run(['sha256sum', '--quiet', '-c', 'SHA256SUMS'], cwd=BASE, check=True)
    work.mkdir(parents=True)
    if args.native:
        (work / NATIVE_PREFIX).write_text(prefix + '\n')
    prepare_sources(work, source)
    subprocess.run(
        [
            'git',
            'apply',
            '--no-index',
            '--unidiff-zero',
            PATCHES / 'board-identity.patch',
            PATCHES / 'fastlock-spi.patch',
        ],
        cwd=work / 'linux',
        check=True,
    )
    # Keep the board-tested image reproducible without the experimental SPI path.
    expected_sources = {
        'iio/adc/ad9361.c': '7fa20146504f4be429b3fa4695dda3ef34edccf38036fe9764e0858a15922d9e',
        'iio/adc/ad9361.h': '2f57ed6c3f143045d18c827a1cb3867056f9427c97518fb13d5faacded5f41e9',
        'mtd/spi-nor/core.c': '9f0bad9317b6ff0ef084171a20e8d3cdb1a213c9111b802f74b11ec2acc98f87',
        'iio/industrialio-core.c': '771978e7f7ba2a1e73b15eb8974c3672cea7881788549e4ec58542295c38594e',
    }
    if args.fastlock_pio:
        subprocess.run(
            ['git', 'apply', '--no-index', '--unidiff-zero', PATCHES / 'fastlock-pio.patch'],
            cwd=work / 'linux',
            check=True,
        )
        expected_sources.update(
            {
                'iio/adc/ad9361.c': '807a70d8589d9b2c723bb48ef2529e569ed3d923bf96edb3c41ed60f269d1a9d',
                'spi/spi-cadence.c': '13b86199263a6c28065a2d122e44148df52930f008e425365e335b62b9fcd054',
            }
        )
    for name, expected in expected_sources.items():
        if hashlib.sha256((work / 'linux/drivers' / name).read_bytes()).hexdigest() != expected:
            raise ValueError('board patch mismatch: ' + name)
    subprocess.run(kbuild(work, 'zynq_ant_defconfig'), check=True)
    subprocess.run(
        kbuild(work, f'-j{args.jobs}', 'zImage', 'xilinx/zynq-ant.dtb', 'modules'), check=True
    )
    obj = work / 'obj'
    for src, expected in {
        '.config': '923f5dd522627f6b69c6de1d2b8cbb024bf7cc349063af9305482c4c8320924b',
        'arch/arm/boot/dts/xilinx/zynq-ant.dtb': 'df9043e312f8d4ba40b14bf9934db757b67ffa06469af4b17bcd70b329a45ab1',
    }.items():
        if args.native and src == '.config':
            # Kconfig records the compiler version from the local toolchain.
            continue
        if hashlib.sha256((obj / src).read_bytes()).hexdigest() != expected:
            raise ValueError('E310 reference mismatch: ' + src)
    if (obj / 'include/config/kernel.release').read_text().strip() != KERNEL_RELEASE:
        raise ValueError('project kernel release mismatch')
    print(KERNEL_RELEASE, obj)


if __name__ == '__main__':
    main()
