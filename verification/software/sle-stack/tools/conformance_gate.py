#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""Conformance gate: PASS and explicitly fingerprinted XFAIL are distinct.

Raw probes retain failure exit codes. This gate fails on XPASS, missing/extra
cases, changed failure diagnostics, crashes, timeouts and unregistered failure.
It is evidence of reproducibility, never a certificate of standard compliance.
"""

import argparse
import hashlib
import json
from pathlib import Path
import subprocess


def fingerprint(stdout, stderr):
    return hashlib.sha256((stdout + '\0' + stderr).encode()).hexdigest()


def evaluate(case_id, policy, returncode, stdout, stderr):
    lines = [line.split() for line in stdout.splitlines() if line.split()[:1] == [case_id]]
    if len(lines) != 1 or len(lines[0]) < 2 or lines[0][1] not in ('PASS', 'FAIL'):
        return 'ERROR', 'missing or ambiguous result'
    observed = lines[0][1]
    if returncode != (0 if observed == 'PASS' else 1):
        return 'ERROR', 'exit code disagrees with assertion (or process crashed)'
    if policy['expected'] == 'PASS':
        return observed, '' if observed == 'PASS' else 'unregistered failure'
    if observed == 'PASS':
        return 'XPASS', 'remove XFAIL only with reviewed fix and evidence'
    if fingerprint(stdout, stderr) != policy['failure_sha256']:
        return 'FAIL', 'failure changed from registered diagnostic'
    return 'XFAIL', policy['issue']


def validate(manifest):
    if (
        manifest.get('version') != 1
        or not isinstance(manifest.get('suites'), dict)
        or not manifest['suites']
    ):
        raise ValueError('invalid or empty manifest')
    for suite in manifest['suites'].values():
        if not suite.get('cases') or not isinstance(suite.get('case_args'), list):
            raise ValueError('suite needs cases and case_args')
        if not all(isinstance(x, str) for x in suite['case_args']):
            raise ValueError('invalid case args')
        for case_id, policy in suite['cases'].items():
            if not case_id or any(c in case_id for c in '*?[]\n '):
                raise ValueError('invalid case ID')
            if policy.get('expected') not in ('PASS', 'XFAIL'):
                raise ValueError('only PASS or explicit XFAIL is supported')
            if policy['expected'] == 'XFAIL':
                if not all(
                    isinstance(policy.get(k), str) and policy[k].strip()
                    for k in ('issue', 'evidence', 'failure_sha256')
                ):
                    raise ValueError('XFAIL must have issue, evidence and diagnostic hash')
                if len(policy['failure_sha256']) != 64 or any(
                    c not in '0123456789abcdef' for c in policy['failure_sha256']
                ):
                    raise ValueError('invalid SHA-256')


def run(manifest, binaries, runner=()):
    validate(manifest)
    if set(binaries) != set(manifest['suites']):
        raise ValueError('binary suite inventory differs from manifest')
    results = []
    for name, suite in manifest['suites'].items():
        prefix = [*runner, str(Path(binaries[name]).resolve())]
        listed = subprocess.run([*prefix, '--list'], capture_output=True, text=True, timeout=20)
        ids = listed.stdout.splitlines()
        if listed.returncode or len(ids) != len(set(ids)) or set(ids) != set(suite['cases']):
            raise ValueError(f'{name}: missing/extra/duplicate cases or failed --list')
        for case_id, policy in suite['cases'].items():
            command = [*prefix, *suite['case_args'], case_id]
            proc = subprocess.run(command, capture_output=True, text=True, timeout=20)
            status, reason = evaluate(case_id, policy, proc.returncode, proc.stdout, proc.stderr)
            results.append(
                dict(
                    suite=name,
                    case=case_id,
                    status=status,
                    reason=reason,
                    command=command,
                    returncode=proc.returncode,
                    stdout=proc.stdout,
                    stderr=proc.stderr,
                )
            )
    return results


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--manifest', type=Path, required=True)
    p.add_argument('--binary', action='append', required=True, help='SUITE=PATH')
    p.add_argument('--runner', help='optional emulator executable; no shell')
    p.add_argument('--output', type=Path)
    args = p.parse_args()
    report = {'status': 'ERROR', 'results': []}
    try:
        pairs = [item.split('=', 1) for item in args.binary]
        binaries = dict(pairs)
        if len(binaries) != len(pairs):
            raise ValueError('duplicate suite')
        report['results'] = run(
            json.loads(args.manifest.read_text()), binaries, [args.runner] if args.runner else []
        )
        report['status'] = (
            'PASS' if all(r['status'] in ('PASS', 'XFAIL') for r in report['results']) else 'FAIL'
        )
    except (ValueError, OSError, subprocess.TimeoutExpired) as exc:
        report['error'] = str(exc)
    for r in report['results']:
        print(f"{r['case']} {r['status']} {r['reason']}")
    report['counts'] = {
        s: sum(r['status'] == s for r in report['results'])
        for s in ('PASS', 'XFAIL', 'XPASS', 'FAIL', 'ERROR')
    }
    print(json.dumps({k: v for k, v in report.items() if k != 'results'}, sort_keys=True))
    if args.output:
        args.output.parent.mkdir(parents=True, exist_ok=True)
        args.output.write_text(json.dumps(report, indent=2) + '\n')
    return 0 if report['status'] == 'PASS' else 1


if __name__ == '__main__':
    raise SystemExit(main())
