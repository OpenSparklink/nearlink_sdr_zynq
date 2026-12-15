#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""Negative packaging gates; never fabricates a deployment acceptance record."""

import argparse
import hashlib
import importlib.util
import json
from pathlib import Path
import struct
import sys
from unittest.mock import patch

sys.dont_write_bytecode = True

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[4]


def bit_fixture():
    """Minimal container for parser tests, never a programmable payload."""

    def field(data):
        return struct.pack('>H', len(data)) + data

    header = field(bytes.fromhex('0ff00ff00ff00ff000')) + b'\x00\x01'
    for key, data in zip(b'abcd', [b'system_top', b'7z020clg400', b'2000/01/01', b'00:00:00']):
        header += bytes([key]) + field(data + b'\0')
    return header + b'e' + struct.pack('>II', 4, 0xAA995566)


def check_package(module, directory):
    """Verify the flat e310 bundle emitted by the production packager."""
    names = set()
    for row in (directory / 'SHA256SUMS').read_text().splitlines():
        digest, name = row.split('  ', 1)
        path = directory / name
        if Path(name).name != name or name in names or path.is_symlink():
            raise ValueError('unexpected package entry ' + name)
        if hashlib.sha256(path.read_bytes()).hexdigest() != digest:
            raise ValueError('package digest mismatch ' + name)
        names.add(name)
    if not {'sle-io.itb', 'sle_pl_io_rx.ko'} <= names:
        raise ValueError('missing FIT or module in SHA256SUMS')
    module.check_elf((directory / 'sle_pl_io_rx.ko').read_bytes(), False)
    return directory / 'sle-io.itb'


def check_fit(module, path, expected):
    """Verify one e310 FIT and its embedded payloads without booting a guest."""
    import gzip
    import io
    import libfdt
    import zlib

    blob = path.read_bytes()
    digest = hashlib.sha256(blob).hexdigest()
    if expected and expected != digest:
        raise ValueError('FIT SHA-256 mismatch')
    props = module.properties(libfdt.Fdt(blob))
    payloads = {}
    for name in ('linux_kernel', 'fdt', 'ramdisk', 'fpga'):
        image = f'/images/{name}@1'
        data = props.get(image + '/data')
        if not data:
            raise ValueError('missing FIT payload ' + image)
        payloads[name] = data
        hashes = [k[:-5] for k in props if k.startswith(image + '/hash') and k.endswith('/algo')]
        if not hashes and name in ('linux_kernel', 'fpga'):
            raise ValueError('missing FIT hash ' + image)
        for node in hashes:
            algo = props[node + '/algo'].rstrip(b'\0').decode('ascii')
            value = (
                struct.pack('>I', zlib.crc32(data))
                if algo == 'crc32'
                else hashlib.new(algo, data).digest()
            )
            if props.get(node + '/value') != value:
                raise ValueError('bad FIT hash ' + node)
    module.bit_header(payloads['fpga'])
    libfdt.Fdt(payloads['fdt']).path_offset('/')
    if payloads['linux_kernel'][36:40] != bytes.fromhex('18286f01'):
        raise ValueError('expected ARM zImage')
    with gzip.GzipFile(fileobj=io.BytesIO(payloads['ramdisk'])) as ramdisk:
        if not ramdisk.read(1):
            raise ValueError('empty gzip ramdisk')
        while ramdisk.read(65536):
            pass
    return digest


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--out', type=Path, help='save the report in a new directory')
    source = parser.add_mutually_exclusive_group()
    source.add_argument('--fit', type=Path, help='optional e310 sle-io.itb (requires libfdt)')
    source.add_argument('--package', type=Path, help='verify package checksums, module and FIT')
    parser.add_argument('--fit-sha256', help='expected SHA-256 for --fit')
    args = parser.parse_args()
    if args.fit_sha256 and not (args.fit or args.package):
        parser.error('--fit-sha256 requires --fit or --package')
    if args.out is not None:
        out = args.out.resolve()
        out.mkdir(parents=True, exist_ok=False)
    spec = importlib.util.spec_from_file_location(
        'candidate_package', ROOT / 'build-support/fpga/pl_io/board-candidate/package.py'
    )
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    checks = []

    def expect(label, action, reject=False):
        try:
            action()
            passed = not reject
        except (ValueError, struct.error):
            passed = reject
        checks.append({'name': label, 'passed': passed})

    sources = {
        name: hashlib.sha256(path.read_bytes()).hexdigest()
        for name, path in module.module_source_paths().items()
    }

    def verify(hashes):
        module.verify_module_sources({'source_sha256': hashes})

    incomplete = sources.copy()
    del incomplete['sle_io_uapi.h']
    # Pin a local snapshot for the git-show lookup so source archives work too.
    head = {
        'HEAD:' + str(p.relative_to(ROOT)): p.read_bytes()
        for p in module.module_source_paths().values()
    }

    def snapshot(argv, cwd):
        assert argv[:2] == ['git', 'show'] and cwd == ROOT
        return head[argv[2]]

    with patch.object(module.subprocess, 'check_output', side_effect=snapshot):
        expect('current_module_sources', lambda: verify(sources))
        expect('reject_empty_sources', lambda: verify({}), True)
        expect('reject_missing_source', lambda: verify(incomplete), True)
        expect('reject_extra_source', lambda: verify(sources | {'extra.c': '0' * 64}), True)
        expect('reject_changed_source', lambda: verify(sources | {'Makefile': '0' * 64}), True)

        head[next(iter(head))] = b'changed'
        expect('reject_different_head', lambda: verify(sources), True)

    path = Path(__file__).resolve()
    inputs = {str(path): hashlib.sha256(path.read_bytes()).hexdigest()}
    stale = {str(path): '0' * 64}

    def check_inputs(before, after, reviewed=inputs):
        module.verify_proof_inputs(
            'SECURE-DATA', {'inputs': reviewed}, {'inputs': before, 'inputs_after': after}
        )

    expect('proof_inputs_match', lambda: check_inputs(inputs, inputs))
    expect(
        'reject_missing_snapshots',
        lambda: module.verify_proof_inputs('SECURE-DATA', {'inputs': inputs}, {}),
        True,
    )
    expect('reject_empty_inputs', lambda: check_inputs({}, {}, {}), True)
    expect('reject_changed_inputs', lambda: check_inputs(inputs, stale), True)
    expect('reject_unreviewed_inputs', lambda: check_inputs(stale, stale), True)
    expect('reject_stale_inputs', lambda: check_inputs(stale, stale, stale), True)

    raw = bit_fixture()
    expect('synthetic_e310_bit', lambda: module.bit_header(raw))
    expect('truncated_bit', lambda: module.bit_header(raw[:40]), True)
    expect(
        'wrong_part', lambda: module.bit_header(raw.replace(b'7z020clg400', b'7z030clg400')), True
    )
    expect('wrong_top', lambda: module.bit_header(raw.replace(b'system_top', b'system_BAD')), True)
    expect(
        'no_native_sync',
        lambda: module.bit_header(raw.replace(bytes.fromhex('aa995566'), bytes(4))),
        True,
    )
    expect('trailing_bit_bytes', lambda: module.bit_header(raw + b'x'), True)
    elf = bytearray(84)
    elf[:7] = b'\x7fELF\x01\x01\x01'
    struct.pack_into('<HH', elf, 16, 2, 40)
    struct.pack_into('<I', elf, 28, 52)
    struct.pack_into('<HH', elf, 42, 32, 1)
    struct.pack_into('<I', elf, 52, 1)
    expect('static_arm_header', lambda: module.check_elf(elf, True))
    for ptype in (2, 3):
        variant = bytearray(elf)
        struct.pack_into('<I', variant, 52, ptype)
        expect('reject_dynamic_header_' + str(ptype), lambda: module.check_elf(variant, True), True)
    expect('truncated_elf', lambda: module.check_elf(elf[:32], True), True)
    expect('executable_is_not_module', lambda: module.check_elf(elf, False), True)
    variant = bytearray(elf)
    struct.pack_into('<H', variant, 18, 183)
    expect('aarch64_is_not_arm32', lambda: module.check_elf(variant, True), True)
    fit_path = check_package(module, args.package) if args.package else args.fit
    fit_hash = check_fit(module, fit_path, args.fit_sha256) if fit_path else None
    report = {
        'board': 'e310',
        'fit_sha256': fit_hash,
        'checks': checks,
        'passed': all(c['passed'] for c in checks),
        'package_sha256': hashlib.sha256(
            (ROOT / 'build-support/fpga/pl_io/board-candidate/package.py').read_bytes()
        ).hexdigest(),
        'limit': 'Container and refusal tests; no fabricated ready candidate and no board actions',
    }
    if args.out is not None:
        (out / 'summary.json').write_text(json.dumps(report, indent=2) + '\n')
    print(json.dumps(report))
    return not report['passed']


if __name__ == '__main__':
    raise SystemExit(main())
