#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""Build already-authorized, hash-pinned upstream zlib out of tree; no network."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import shutil
import subprocess
import tarfile

ROOT = Path(__file__).resolve().parents[2]
VERSION = '1.3.2'
ARCHIVE_SHA256 = 'bb329a0a2cd0274d05519d61c667c062e06990d72e125ee2dfa8de64f0119d16'
ARCHIVE_BYTES = 1502830


def sha(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def files(root):
    return {str(p.relative_to(root)): sha(p) for p in sorted(root.rglob('*')) if p.is_file()}


def verify_install(prefix):
    manifest = json.loads((prefix / 'build-manifest.json').read_text())
    if manifest['version'] != VERSION or manifest['archive_sha256'] != ARCHIVE_SHA256:
        raise ValueError('zlib install version/archive mismatch')
    if not manifest['source_unchanged'] or manifest['exit_code'] != 0:
        raise ValueError('zlib install has no successful unchanged-source build')
    required = {'lib/libz.a', 'include/zlib.h', 'include/zconf.h', 'share/licenses/zlib/LICENSE'}
    if not required.issubset(manifest['installed_sha256']):
        raise ValueError('zlib install manifest lacks required artifacts')
    for name, expected in manifest['installed_sha256'].items():
        if sha(prefix / name) != expected:
            raise ValueError('zlib install changed: ' + str(prefix / name))
    return manifest


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument('--out', type=Path)
    ap.add_argument('--verify-only', action='store_true')
    ap.add_argument(
        '--toolchains',
        type=Path,
        default=Path(os.environ.get('SLE_TOOLCHAINS', ROOT / 'dependencies/toolchains')),
    )
    args = ap.parse_args()
    out = args.out.resolve() if args.out else None
    if not args.verify_only and (
        out is None
        or out.parent != ROOT / 'local/build'
        or not out.name.startswith('pl_io-zlib-')
        or out.exists()
    ):
        ap.error('use a new local/build/pl_io-zlib-* directory')
    home = args.toolchains.resolve() / ('zlib-' + VERSION)
    archive = home / 'archives' / ('zlib-' + VERSION + '.tar.gz')
    if archive.stat().st_size != ARCHIVE_BYTES or sha(archive) != ARCHIVE_SHA256:
        ap.error('authorized archive size/hash mismatch')
    source = home / 'original' / ('zlib-' + VERSION)
    # Read the authorized archive once. Refuse links or path escape; preserve
    # upstream file bytes without patching, configuring or building in source.
    with tarfile.open(archive, 'r:gz') as tar:
        expected = {}
        for item in tar.getmembers():
            part = Path(item.name)
            if (
                part.is_absolute()
                or '..' in part.parts
                or not part.parts
                or part.parts[0] != 'zlib-' + VERSION
            ):
                raise ValueError('unexpected archive path')
            if not item.isdir() and not item.isfile():
                raise ValueError('archive links/special files are not accepted')
            if item.isfile():
                expected[str(Path(*part.parts[1:]))] = hashlib.sha256(
                    tar.extractfile(item).read()
                ).hexdigest()
        if not source.exists():
            if args.verify_only:
                raise ValueError('zlib original source missing')
            source.parent.mkdir(parents=True, exist_ok=True)
            tar.extractall(source.parent, filter='data')
    if files(source) != expected:
        raise ValueError('original source differs from authorized archive')
    if args.verify_only:
        for arch in ('host', 'armv7'):
            manifest = verify_install(home / arch)
            if manifest['architecture'] != arch or manifest['source_sha256'] != expected:
                raise ValueError('installed source/architecture differs')
        print(json.dumps(dict(exit_code=0, version=VERSION, source_unchanged=True)))
        return
    out.mkdir()
    env = os.environ.copy()
    env.pop('LD_PRELOAD', None)
    # Avoid compiler/flag injection from an unrelated shell environment.
    for name in (
        'CC',
        'CFLAGS',
        'CPPFLAGS',
        'LDFLAGS',
        'AR',
        'RANLIB',
        'CHOST',
        'CROSS_PREFIX',
        'LDSHARED',
    ):
        env.pop(name, None)
    commands = []

    def run(name, argv, cwd, extra=None):
        actual_env = env | (extra or {})
        r = subprocess.run(
            list(map(str, argv)),
            cwd=cwd,
            env=actual_env,
            capture_output=True,
            text=True,
            timeout=120,
        )
        (out / (name + '.stdout')).write_text(r.stdout)
        (out / (name + '.stderr')).write_text(r.stderr)
        commands.append(
            dict(
                name=name,
                argv=list(map(str, argv)),
                cwd=str(cwd),
                build_environment=extra or {},
                exit_code=r.returncode,
            )
        )
        if r.returncode:
            raise RuntimeError(name + ': ' + r.stderr)
        return r.stdout

    prefix = args.toolchains.resolve() / (
        'arm-gnu-toolchain-14.2.rel1-'
        + platform.machine()
        + '-arm-none-linux-gnueabihf/bin/arm-none-linux-gnueabihf-'
    )
    installed = {}
    for arch in ('host', 'armv7'):
        install = home / arch
        if install.exists():
            manifest = verify_install(install)
            if manifest['source_sha256'] != expected or manifest['architecture'] != arch:
                raise ValueError('existing install source/architecture differs')
            installed[arch] = manifest
            continue
        build = out / arch
        build.mkdir()
        cc = shutil.which('cc') if arch == 'host' else str(prefix) + 'gcc'
        extra = dict(
            CC=cc,
            CFLAGS='-O2' if arch == 'host' else '-O2 -mcpu=cortex-a9 -mfpu=neon -mfloat-abi=hard',
        )
        if arch == 'armv7':
            extra |= dict(
                AR=str(prefix) + 'ar',
                RANLIB=str(prefix) + 'ranlib',
                CHOST='arm-none-linux-gnueabihf',
                LDFLAGS='-static',
            )
        before = len(commands)
        run(arch + '-compiler', [cc, '--version'], build)
        run(
            arch + '-configure',
            [source / 'configure', '--static', '--prefix=' + str(install)],
            build,
            extra,
        )
        run(arch + '-build', ['make', '-j2'], build, extra)
        if arch == 'host':
            run(arch + '-upstream-test', ['make', 'test'], build, extra)
        else:
            run(
                arch + '-upstream-example-qemu',
                ['/usr/bin/qemu-arm-static', build / 'example'],
                build,
            )
        run(arch + '-install', ['make', 'install'], build, extra)
        # make install has no license target. Preserve the upstream notice.
        license_path = install / 'share/licenses/zlib/LICENSE'
        license_path.parent.mkdir(parents=True)
        shutil.copyfile(source / 'LICENSE', license_path)
        unchanged = files(source) == expected
        manifest = dict(
            version=VERSION,
            architecture=arch,
            archive_sha256=ARCHIVE_SHA256,
            archive_bytes=ARCHIVE_BYTES,
            source_sha256=expected,
            build_script_sha256=sha(__file__),
            compiler_sha256=sha(cc),
            source_unchanged=unchanged,
            installed_sha256=files(install),
            commands=commands[before:],
            exit_code=0 if unchanged else 1,
        )
        (install / 'build-manifest.json').write_text(json.dumps(manifest, indent=2) + '\n')
        if not unchanged:
            raise ValueError('upstream source changed during out-of-tree build')
        installed[arch] = manifest
    result = dict(
        exit_code=0,
        version=VERSION,
        archive_sha256=ARCHIVE_SHA256,
        build_script_sha256=sha(__file__),
        source_unchanged=files(source) == expected,
        installed=installed,
        scope='Original static zlib build and upstream tests; no device/board access',
    )
    (out / 'result.json').write_text(json.dumps(result, indent=2) + '\n')
    if not result['source_unchanged']:
        raise ValueError('source changed')
    print(json.dumps(dict(exit_code=0, result=str(out / 'result.json'), installs=list(installed))))


if __name__ == '__main__':
    main()
