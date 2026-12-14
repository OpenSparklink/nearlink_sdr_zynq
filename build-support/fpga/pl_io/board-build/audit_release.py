#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""Audit E310 release evidence or inventory local build results."""

import argparse
from collections import Counter
import hashlib
import json
from pathlib import Path
import re

from summarize_reports import TIMING_COLUMNS, read_build, resources, routed_report_metrics

ROOT = Path(__file__).resolve().parents[4]

ARTIFACTS = {
    'system_top.bit',
    'sle-io.itb',
    'sle_pl_io_rx.ko',
    'sle_io_probe',
    'sle_pl_io_gnode',
    'sle_pl_io_tnode',
}
REPORTS = {
    'timing-route.rpt',
    'utilization-route.rpt',
    'route-status.rpt',
    'check-timing.rpt',
    'bus-skew.rpt',
    'cdc-route.rpt',
    'drc-route.rpt',
    'methodology-route.rpt',
}
PACKAGE_TIMING = (
    'wns_ns',
    'tns_ns',
    'setup_failing',
    'setup_total',
    'whs_ns',
    'ths_ns',
    'hold_failing',
    'hold_total',
    'wpws_ns',
    'tpws_ns',
    'pulse_failing',
    'pulse_total',
)


def check_inventory(directory, recorded, required):
    issues = []
    if not isinstance(recorded, dict):
        return ['missing SHA-256 inventory']
    issues.extend(
        f'{name}: hash missing from inventory' for name in sorted(required - recorded.keys())
    )
    for name, digest in sorted(recorded.items()):
        path = directory / name
        if (
            path.parent != directory
            or name in ('', '.', '..')
            or not isinstance(digest, str)
            or re.fullmatch('[0-9a-f]{64}', digest) is None
        ):
            issues.append(f'{name}: invalid inventory entry')
            continue
        if not path.is_file() or path.resolve().parent != directory.resolve():
            issues.append(f'{name}: file missing from archive directory')
            continue
        if sha(path) != digest:
            issues.append(f'{name}: SHA-256 mismatch')
    return issues


def routed_checks(build):
    timing = build['summary']
    route = build['route']
    slack = {
        kind: timing[f'{kind} failing'] == 0
        and (timing[f'{kind} total'] or 0) > 0
        and timing[key] is not None
        and timing[key] >= 0
        for kind, key in (('Setup', 'WNS'), ('Hold', 'WHS'), ('Pulse', 'WPWS'))
    }
    bus = build['bus_skew']
    comparable = [row['slack_ns'] for row in bus or [] if row['slack_ns'] is not None]
    return {
        'timing_no_failed_endpoints': all(slack.values()),
        'fully_routed': (
            route.get('nets with routing errors') == 0
            and route['fully routed nets'] == route['routable nets']
        ),
        'comparable_bus_skew_met': bool(comparable)
        and min(comparable) >= 0
        and all(row['slack_ns'] is not None or row['endpoints'] == 1 for row in bus),
        'internal_clock_coverage': all(
            build['checks'].get(key) == 0
            for key in ('no_clock', 'unconstrained_internal_endpoints')
        ),
        'drc_no_error_or_critical_warning': not any(
            row['severity'] in ('Error', 'Critical Warning') for row in build['findings']['DRC']
        ),
    }


def critical_cdc_without_exception(report, rules):
    critical = re.findall(
        r'^ *\d+ +(CDC-\d+) +Critical +.+? {2,}\d+ {2,}(\S.*?) {2,}\S', report, re.M
    )
    expected = {row['rule']: row['count'] for row in rules if row['severity'] == 'Critical'}
    if 'CDC Report' not in report or Counter(rule for rule, _ in critical) != expected:
        raise ValueError('cdc-route.rpt: missing CDC report or inconsistent Critical detail rows')
    return sum(exception == 'None' for _, exception in critical)


def frozen_checks(directory, inventory):
    reports = {
        Path(name).stem: (directory / name).read_text()
        for name in (REPORTS | {'utilization-device.rpt', 'timing-gate.tsv'}) & inventory.keys()
    }
    build = routed_report_metrics(reports)
    checks = routed_checks(build)
    if 'route-status' not in reports:
        checks['fully_routed'] = None
    else:
        checks['fully_routed'] = checks['fully_routed'] and build['route']['routable nets'] > 0
    resources(reports['utilization-device'])

    gate = dict(line.split('\t') for line in reports['timing-gate'].splitlines())
    timing = build['summary']
    checks['timing_matches_gate'] = all(
        float(gate[kind]) == timing[column] for kind, column in (('setup', 'WNS'), ('hold', 'WHS'))
    )
    build['critical_cdc_without_exception'] = critical_cdc_without_exception(
        reports['cdc-route'], build['findings']['CDC']
    )
    checks['no_unconstrained_critical_cdc'] = build['critical_cdc_without_exception'] == 0

    drc_total = re.search(r'^\s*Checks found:\s*(\d+)\s*$', reports['drc-route'], re.M)
    if drc_total is None or int(drc_total[1]) != sum(
        row['count'] for row in build['findings']['DRC']
    ):
        raise ValueError('drc-route.rpt: missing or inconsistent DRC check count')
    return build, checks


def audit(path):
    package = json.loads((path / 'package.json').read_text())
    legacy = package.get('package_type') == 'physical-archive'
    if not (
        legacy or ('package_type' not in package and {'artifacts', 'reports'} <= package.keys())
    ):
        raise ValueError('expected a physical-archive or a frozen package')
    board = package.get('board')
    if board != 'e310':
        raise ValueError('invalid archive board')
    integration = json.loads((path / 'candidate-integration.json').read_text())['io_v1']
    if not re.fullmatch('[0-9a-f]{64}', package.get('build_id', '')):
        raise ValueError('invalid archive BUILD_ID')

    if legacy:
        artifact_errors = check_inventory(path, package.get('sha256'), ARTIFACTS)
        report_dir = path / 'full-reports'
        report_errors = check_inventory(report_dir, package['report_source'].get('sha256'), REPORTS)
    else:
        artifact_errors = check_inventory(path, package['artifacts'], ARTIFACTS)
        report_dir = path / 'reports'
        inventory = package['reports']
        # A frozen package can retain only the device totals and routed timing.
        optional = {'route-status.rpt', 'utilization-route.rpt'}
        missing = {name for name in optional if not (report_dir / name).exists()}
        required_reports = (REPORTS - missing) | {'timing-gate.tsv', 'utilization-device.rpt'}
        if report_dir.resolve().parent != path.resolve():
            report_errors = ['reports: directory outside package']
        else:
            report_errors = check_inventory(report_dir, inventory, required_reports)
    if integration['manifest'].get('board') != board:
        artifact_errors.append('board differs between package and integration manifest')

    derived = hashlib.sha256(
        json.dumps(integration['manifest'], sort_keys=True).encode()
    ).hexdigest()
    recorded_id = (path / 'build_id').read_text().strip()
    if not package['build_id'] == recorded_id == integration['build_id'] == derived:
        artifact_errors.append(
            'BUILD_ID differs between package, build_id and integration manifest'
        )
    build = None
    checks = {'report_inventory_verified': False}
    if not report_errors:
        if legacy:
            build = read_build(report_dir)
            timing = build['summary']
            match = all(
                package.get('routed_timing', {}).get(key) == timing[column]
                and timing[column] is not None
                for key, column in zip(PACKAGE_TIMING, TIMING_COLUMNS)
            )
            checks = {'timing_matches_package': match, **routed_checks(build)}
        else:
            build, checks = frozen_checks(report_dir, inventory)
    pending = [
        'structural_cdc_and_external_io_review',
        'independent_rf_deadline',
        'sustained_operation_and_fault_recovery',
        'reproducible_build_validation',
        'matching_ft1_board_record',
    ]
    if artifact_errors or report_errors or False in checks.values():
        pending.append('repair_failed_archive_checks')
    result = {
        'package': str(path),
        'board': package['board'],
        'build_id': package['build_id'],
        'artifact_errors': artifact_errors,
        'report_errors': report_errors,
        'routed_checks': checks,
        'constraint_notes': (
            {
                name: build['checks'].get(name)
                for name in (
                    'no_input_delay',
                    'no_output_delay',
                    'partial_input_delay',
                    'partial_output_delay',
                )
            }
            if build
            else None
        ),
        'pending_qualification': pending,
    }
    if not legacy:
        result['missing_reports'] = sorted(missing)
        if build:
            result['routed_timing'] = build['summary']
            result['bus_skew'] = build['bus_skew']
            result['critical_cdc_without_exception'] = build['critical_cdc_without_exception']
    return result


def sha(path):
    with path.open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def inventory_runs(output):
    rows = []
    for run in sorted((ROOT / 'local/build').glob('pl_io-board-build-*')):
        summary = run / 'summary.json'
        if not summary.is_file():
            continue  # Never archive an active or incomplete run as complete.
        metadata = json.loads(summary.read_text())
        if metadata.get('board', 'e310') != 'e310' or metadata.get('vivado_rc') is None:
            continue
        artifacts = []
        for path in sorted(run.iterdir()):
            if path.is_file() and (
                path.suffix in ('.json', '.raw') or path.name.endswith(('.stdout', '.stderr'))
            ):
                artifacts.append(
                    {'file': path.name, 'bytes': path.stat().st_size, 'sha256': sha(path)}
                )
        rows.append(
            {
                'run': run.name,
                'path': str(run),
                'summary': metadata,
                'artifacts': artifacts,
            }
        )
    output.write_text(json.dumps(rows, indent=2) + '\n')
    print(f'{len(rows)} completed runs inventoried')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('packages', nargs='*', type=Path)
    parser.add_argument(
        '--inventory',
        type=Path,
        metavar='OUTPUT',
        help='write an inventory of completed local/build/pl_io-board-build-* runs',
    )
    args = parser.parse_args()
    if args.inventory:
        if args.packages:
            parser.error('--inventory cannot be combined with package paths')
        inventory_runs(args.inventory)
        return 0
    if not args.packages:
        parser.error('specify packages or --inventory OUTPUT')
    results = []
    failed = False
    for path in args.packages:
        try:
            result = audit(path)
        except (KeyError, OSError, TypeError, ValueError, StopIteration) as exc:
            results.append(dict(package=str(path), error=str(exc)))
            failed = True
            continue
        results.append(result)
        failed |= bool(result['artifact_errors'] or result['report_errors'])
        failed |= False in result['routed_checks'].values()
    print(json.dumps(results, ensure_ascii=False, indent=2))
    return int(failed)


if __name__ == '__main__':
    raise SystemExit(main())
