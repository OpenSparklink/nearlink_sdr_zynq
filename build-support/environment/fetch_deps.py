#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""Prepare external build inputs with system Python. Git is needed for patches and WS63.

Examples:
  python3 build-support/environment/fetch_deps.py --list
  python3 build-support/environment/fetch_deps.py --check --profile all
  python3 build-support/environment/fetch_deps.py --profile host --sha256 mbedtls=HEX
  python3 build-support/environment/fetch_deps.py --only adi-hdl --archive-cache /mnt/cache

For archives without a recorded SHA-256, supply a trusted upstream digest or
explicitly accept tree checks alone. Existing targets are checked in place.
zlib is staged as an archive for build_zlib.py. Set SLE_AES8_SOURCE to the
reported aes8 directory for simulations.
"""

import argparse
import hashlib
import http.client
import json
import os
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile
import urllib.request

ROOT = Path(__file__).resolve().parents[2]
MANIFEST = Path(__file__).with_name('deps-manifest.json')
ARCH = os.uname().machine


def sha256(path):
    digest = hashlib.sha256()
    with path.open('rb') as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b''):
            digest.update(block)
    return digest.hexdigest()


def check_hash(path, actual, expected):
    if actual != expected:
        raise ValueError(f'{path}: SHA-256 {actual}, expected {expected}')


def sums(hashes):
    return ''.join(f'{hashes[name]}  {name}\n' for name in sorted(hashes))


def git(directory, *args):
    # In a subdirectory of the project, git apply can silently skip paths
    # relative to the extracted root, even with --no-index.
    env = os.environ.copy()
    env.pop('GIT_DIR', None)
    env.pop('GIT_WORK_TREE', None)
    env['GIT_CEILING_DIRECTORIES'] = str(directory.resolve().parent)
    result = subprocess.run(
        ['git', *args], cwd=directory, env=env, text=True, capture_output=True, errors='replace'
    )
    if result.returncode:
        raise ValueError(result.stderr.strip() or f'git {args[0]} failed')
    return result.stdout.strip()


def apply_patch(tree, patch):
    git(tree, 'apply', '--no-index', '--whitespace=nowarn', patch)


def kernel_series(spec):
    base = ROOT / spec['patches']
    patches = sorted(base.glob('*.patch'))
    if [p.name[:5] for p in patches] != [f'{i:04d}-' for i in range(1, 7)]:
        raise ValueError(f'{base}: expected patches 0001 through 0006')
    hashes = {p.name: sha256(p) for p in patches}
    if sums(hashes) != (base / 'SHA256SUMS').read_text():
        raise ValueError(f'{base}: patch SHA256SUMS mismatch')
    # build_kernel.py recognizes the hash of the six newline-terminated digests.
    series = ''.join(f'{digest}\n' for digest in hashes.values())
    return patches, hashlib.sha256(series.encode()).hexdigest()


def verify_hdl(tree, spec):
    baseline = json.loads((ROOT / spec['baseline']).read_text())
    files = {str(p.relative_to(tree)): sha256(p) for p in tree.rglob('*') if p.is_file()}
    for name, expected in baseline.items():
        check_hash(name, files.get(name), expected)
    # Also cover upstream board files outside the public build baseline.
    check_hash(tree, hashlib.sha256(sums(files).encode()).hexdigest(), spec['tree_sha256'])
    return f'{len(baseline)} baseline hashes, {len(files)} files in full tree'


def verify(name, spec, tree):
    if name == 'zlib':
        check_hash(tree, sha256(tree), spec['archive_sha256'])
        return 'archive SHA-256, build separately with build_zlib.py'
    if name == 'adi-hdl':
        return verify_hdl(tree, spec)
    if name == 'ws63':
        if not (tree / '.git').exists() or not os.access(tree / 'src/build.py', os.X_OK):
            raise ValueError('expected SDK checkout with executable src/build.py')
        head = git(tree, 'rev-parse', '--verify', 'HEAD')
        if head != spec['commit']:
            raise ValueError(f"HEAD {head}, expected {spec['commit']}")
        return f'HEAD {head}'
    if name == 'arm-gnu-toolchain':
        triple = 'arm-none-linux-gnueabihf'
        manifest = (tree / spec['toolchain_manifest']).read_text()
        if f'--target={triple}' not in manifest:
            raise ValueError('wrong target in Arm toolchain manifest')
        for tool in ('gcc', 'ar', 'ranlib', 'ld'):
            path = tree / 'bin' / f'{triple}-{tool}'
            if not path.is_file() or not os.access(path, os.X_OK):
                raise ValueError(f'missing executable {path}')
        if not (tree / triple / 'libc/usr/include/stdio.h').is_file():
            raise ValueError('missing Arm sysroot headers')
        return f'{ARCH} manifest, tools and sysroot'
    for path, expected in spec['files_sha256'].items():
        check_hash(path, sha256(tree / path), expected)
    result = f"{len(spec['files_sha256'])} file hashes"
    if name == 'linux':
        _, series = kernel_series(spec)
        if (tree / '.ant-series').read_text().strip() != series:
            raise ValueError('unexpected .ant-series')
        result += ', six verified base patches'
    return result


def extract(archive, destination):
    """Keep one top-level directory, including legitimate in-tree toolchain links."""
    if not hasattr(tarfile, 'data_filter'):
        raise RuntimeError('safe extraction requires an updated Python with tarfile.data_filter')
    root = None

    def safe_member(member, directory):
        nonlocal root
        path = Path(member.name)
        if path.is_absolute() or '..' in path.parts or not path.parts:
            raise ValueError(f'unsafe archive member {path}')
        if root is None:
            root = destination / path.parts[0]
        if path.parts[0] != root.name or (len(path.parts) == 1 and not member.isdir()):
            raise ValueError(f'expected a single archive root, found {path}')
        item = tarfile.data_filter(member, directory)
        # Moving the extracted directory must not turn a link into an external one.
        if item.issym() or item.islnk():
            base = (destination / path).parent if item.issym() else destination
            if not (base / item.linkname).resolve().is_relative_to(root):
                raise ValueError(f'unsafe link in archive: {path}')
        return item

    destination.mkdir()
    with tarfile.open(archive, 'r:*') as tar:
        tar.extractall(destination, filter=safe_member)
    if root is None:
        raise ValueError(f'empty archive {archive}')
    return root


def get_archive(spec, stage, args):
    archive = stage / spec['archive']
    if args.archive_cache:
        shutil.copyfile(args.archive_cache / archive.name, archive)
    else:
        with urllib.request.urlopen(spec['url'], timeout=90) as response, archive.open('xb') as out:
            shutil.copyfileobj(response, out)
    actual = sha256(archive)
    if spec['archive_sha256'] is None:
        print(f'WARNING  {archive.name} unpinned, observed SHA-256 {actual}')
    else:
        check_hash(archive.name, actual, spec['archive_sha256'])
    return archive


def prepare(name, spec, stage, args):
    if name == 'ws63':
        if args.archive_cache:
            raise ValueError('offline mode requires an existing WS63 checkout')
        git(stage, 'clone', '--depth', '1', '--branch', spec['tag'], spec['url'], 'sdk')
        return stage / 'sdk'
    if spec['archive_sha256'] is None and not args.accept_unpinned:
        raise ValueError(f'provide --sha256 {name}=HEX or explicitly use --accept-unpinned')
    archive = get_archive(spec, stage, args)
    if name == 'zlib':
        return archive
    tree = extract(archive, stage / 'source')
    if name == 'adi-hdl':
        patch = spec['patch']
        patches = extract(get_archive(patch, stage, args), stage / 'patches')
        apply_patch(tree, patches / patch['file'])
    elif name == 'linux':
        patches, series = kernel_series(spec)
        for patch in patches:
            apply_patch(tree, patch)
        (tree / '.ant-series').write_text(series + '\n')
    return tree


def install(name, spec, target, args):
    target.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='.fetch-', dir=target.parent) as tmp:
        tree = prepare(name, spec, Path(tmp), args)
        result = verify(name, spec, tree)
        if name == 'linux':
            # The offline Podman build runs sha256sum -c from the parent directory.
            checks = {f'{target.name}/{p}': h for p, h in spec['files_sha256'].items()}
            checks[f'{target.name}/.ant-series'] = sha256(tree / '.ant-series')
            manifest = target.parent / 'SHA256SUMS'
            if manifest.exists():
                if manifest.read_text() != sums(checks):
                    raise ValueError(f'refusing to replace existing {manifest}')
            else:
                with manifest.open('x') as out:
                    out.write(sums(checks))
        tree.rename(target)
        return result


def describe(spec, args):
    if 'commit' in spec:
        if args.archive_cache:
            print(f"  offline: requires existing SDK at HEAD {spec['commit']}")
        else:
            print(
                f"  git clone --depth 1 --branch {spec['tag']} {spec['url']} (HEAD {spec['commit']})"
            )
        return
    for source in [spec] + ([spec['patch']] if 'patch' in spec else []):
        archive = source['archive']
        location = args.archive_cache / archive if args.archive_cache else source['url']
        print(f'  {archive}  {location}')
        print('  SHA-256', source['archive_sha256'] or 'unpinned (--sha256 or --accept-unpinned)')
    if 'patch' in spec:
        print(f"  apply {spec['patch']['file']}, verify {spec['baseline']} and full tree")
    if 'patches' in spec:
        print(f"  verify and apply {spec['patches']}/0001..0006")


def parse_args(profiles, dependencies):
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter
    )
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument('--list', action='store_true', help='list profiles and input sources')
    mode.add_argument(
        '--dry-run', action='store_true', help='show actions without writes or network'
    )
    mode.add_argument(
        '--check', action='store_true', help='verify local inputs only, fail if incomplete'
    )
    parser.add_argument(
        '--profile', choices=profiles, help='default: host for fetch, all for inspection'
    )
    parser.add_argument(
        '--only', choices=dependencies, help='select one dependency, including its patches'
    )
    parser.add_argument('--deps-root', type=Path, default=ROOT / 'dependencies')
    parser.add_argument(
        '--archive-cache', type=Path, help='read archives from DIR only, no network', metavar='DIR'
    )
    parser.add_argument(
        '--offline', action='store_true', help='use --archive-cache or DEPS_ROOT/archives'
    )
    parser.add_argument(
        '--sha256',
        action='append',
        default=[],
        metavar='NAME=HEX',
        help='supply a missing trusted archive digest (repeatable)',
    )
    parser.add_argument(
        '--accept-unpinned',
        action='store_true',
        help='accept archives missing a SHA-256 after tree checks only',
    )
    args = parser.parse_args()
    args.deps_root = args.deps_root.resolve()
    if args.offline and not args.archive_cache:
        args.archive_cache = args.deps_root / 'archives'
    profile = args.profile or (
        'all' if args.list or args.check or args.dry_run or args.only else 'host'
    )
    args.selected = profiles[profile]
    if args.only:
        if args.only not in args.selected:
            parser.error(f'{args.only} is outside profile {profile}')
        args.selected = [args.only]
    for item in args.sha256:
        name, _, value = item.partition('=')
        if name not in args.selected or dependencies[name].get('archive_sha256', '') is not None:
            parser.error(f'{name}: only missing archive pins for selected inputs can be supplied')
        if len(value) != 64 or any(c not in '0123456789abcdef' for c in value.lower()):
            parser.error(f'{name}: expected 64 hexadecimal digits')
        dependencies[name]['archive_sha256'] = value.lower()
    return args


def main():
    data = json.loads(MANIFEST.read_text())
    dependencies = data['dependencies']
    args = parse_args(data['profiles'], dependencies)
    if args.list:
        for profile, names in data['profiles'].items():
            print(f"{profile:<8} {', '.join(names)}")
    print(f"{'STATUS':<9} {'DEPENDENCY':<19} TARGET / DETAILS")
    failed = False
    for name in args.selected:
        spec = dependencies[name]
        if name == 'arm-gnu-toolchain':
            spec = {k: v.format(arch=ARCH) if isinstance(v, str) else v for k, v in spec.items()}
        target = args.deps_root / spec['target']
        try:
            if name == 'aes8':
                pin = json.loads((ROOT / spec['source']).read_text())
                check_hash(spec['source'], pin['archive_sha256'], spec['archive_sha256'])
                spec.update(pin)
            if name == 'arm-gnu-toolchain' and ARCH not in ('x86_64', 'aarch64'):
                raise ValueError(f'unsupported host architecture {ARCH}')
            if args.list:
                print(f"{'SOURCE':<9} {name:<19} {target}")
                describe(spec, args)
            elif target.exists() or target.is_symlink():
                info = verify(name, spec, target)
                print(f"{'READY':<9} {name:<19} {target} ({info})")
            elif args.check:
                print(f"{'MISSING':<9} {name:<19} {target}")
                failed = True
            elif args.dry_run:
                print(f"{'PLAN':<9} {name:<19} {target}")
                describe(spec, args)
            else:
                print(f"{'PREPARE':<9} {name:<19} {target}", flush=True)
                info = install(name, spec, target, args)
                print(f"{'READY':<9} {name:<19} {info}")
        except (
            OSError,
            ValueError,
            RuntimeError,
            tarfile.TarError,
            http.client.HTTPException,
            EOFError,
            KeyError,
        ) as exc:
            print(f"{'ERROR':<9} {name:<19} {exc}")
            failed = True
    return int(failed)


if __name__ == '__main__':
    raise SystemExit(main())
