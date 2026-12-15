#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
# fmt: off
"""Public repository tidiness checks. Read-only; exit 1 on FAIL.

  1. relative Markdown links resolve (tracked and untracked, not ignored, .md)
  2. tracked files: no build/raw-capture types, no oversized files, no logs
"""
# fmt: on

import re, subprocess, sys
from pathlib import Path
from urllib.parse import unquote

ROOT = Path(__file__).resolve().parents[2]
WARN_BYTES = 1 << 20
FAIL_BYTES = 8 << 20
RAW_TYPES = {
    '.iq',
    '.cf32',
    '.cs16',
    '.cs8',
    '.sigmf-data',
    '.wav',
    '.npy',
    '.npz',
    '.bin',
    '.bit',
    '.dcp',
    '.xsa',
    '.dtb',
    '.dtbo',
    '.fwpkg',
    '.img',
    '.o',
    '.a',
    '.so',
    '.elf',
    '.ko',
    '.zip',
    '.tar',
    '.gz',
    '.tgz',
    '.xz',
    '.7z',
}
LOG_TYPES = {'.log', '.stdout', '.stderr'}
LINK = re.compile(r'\]\(\s*<?([^)>\s]+)>?(?:\s+"[^"]*")?\)')

failures = warnings = 0


def report(level, msg):
    global failures, warnings
    if level == 'FAIL':
        failures += 1
    else:
        warnings += 1
    print(f'{level} {msg}')


def git(*args):
    out = subprocess.run(
        ['git', '-c', 'core.quotepath=off', '-C', str(ROOT), *args],
        check=True,
        capture_output=True,
        text=True,
    ).stdout
    return [line for line in out.splitlines() if line]


def check_links():
    docs = git('ls-files', '--cached', '--others', '--exclude-standard', '*.md')
    for doc in docs:
        path = ROOT / doc
        if not path.is_file():
            continue
        for m in LINK.finditer(path.read_text(encoding='utf-8', errors='replace')):
            url = m.group(1)
            target = url.split('#')[0]
            if not target or '://' in url or url.startswith('mailto:'):
                continue
            if not (path.parent / unquote(target)).exists():
                report('FAIL', f'link {doc}: {url}')


def check_tracked_files(*, allowed_logs=None):
    for name in git('ls-files'):
        path = ROOT / name
        if not path.exists() and not path.is_symlink():
            continue
        suffix = Path(name).suffix.lower()
        if suffix in RAW_TYPES:
            report('FAIL', f'tracked build/raw file: {name}')
        if suffix in LOG_TYPES and not (allowed_logs and name.startswith(allowed_logs)):
            report('FAIL', f'tracked log file: {name}')
        if path.is_file() and not path.is_symlink():
            size = path.stat().st_size
            if size > FAIL_BYTES:
                report('FAIL', f'tracked file {size >> 20} MiB: {name}')
            elif size > WARN_BYTES:
                report(
                    'WARN', f'tracked file {size >> 20}.{(size % (1 << 20)) * 10 >> 20} MiB: {name}'
                )


def main(*, extra_checks=(), allowed_logs=None):
    global failures, warnings
    failures = warnings = 0
    check_links()
    check_tracked_files(allowed_logs=allowed_logs)
    for check in extra_checks:
        check()
    print(f'tree-check: {failures} FAIL, {warnings} WARN')
    return 1 if failures else 0


if __name__ == '__main__':
    sys.exit(main())
