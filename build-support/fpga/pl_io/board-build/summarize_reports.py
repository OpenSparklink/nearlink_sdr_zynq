#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""Generate a comparison from existing routed Vivado reports."""

import argparse
import csv
import json
from pathlib import Path
import re

NUMBER = r'[+-]?\d+(?:\.\d+)?'
TIMING_COLUMNS = (
    'WNS',
    'TNS',
    'Setup failing',
    'Setup total',
    'WHS',
    'THS',
    'Hold failing',
    'Hold total',
    'WPWS',
    'TPWS',
    'Pulse failing',
    'Pulse total',
)
RESOURCE_NAMES = {
    'Slice LUTs': 'LUT',
    'LUT as Logic': 'Logic LUT',
    'LUT as Memory': 'Memory LUT',
    'LUT as Distributed RAM': 'LUTRAM',
    'LUT as Shift Register': 'SRL',
    'Register as Flip Flop': 'FF',
    'Slice': 'Slice',
    'F7 Muxes': 'F7 MUX',
    'F8 Muxes': 'F8 MUX',
    'Block RAM Tile': 'BRAM tile',
    'RAMB36/FIFO*': 'RAMB36 / FIFO',
    'RAMB18': 'RAMB18',
    'DSPs': 'DSP',
    'Bonded IOB': 'IOB',
    'Unique Control Sets': 'Control sets',
}
REPORTS = (
    'timing-route',
    'utilization-device',
    'utilization-route',
    'utilization-hier-deep',
    'bus-skew',
    'check-timing',
    'route-status',
    'cdc-route',
    'drc-route',
    'methodology-route',
    'critical-setup',
    'critical-hold',
    'congestion-complexity',
    'setup-path-analysis',
    'setup-by-group',
    'control-sets',
)


def value(cell):
    if cell in ('', 'NA', 'N/A', '-'):
        return None
    return float(cell) if '.' in cell else int(cell)


def timing_table(report, section, prefix=()):
    section_match = re.search(
        rf'^\| {section}[ \t]*\n(.*?)(?=^\| (?!-)|\Z)',
        report,
        re.M | re.S,
    )
    if section_match is None:
        raise ValueError(f'missing {section}')
    match = re.search(
        r'^[^\n]*WNS\(ns\)[^\n]*\n([ \t-]+\n)(.*?)(?=^[ \t]*$|\Z)',
        section_match[1],
        re.M | re.S,
    )
    if match is None:
        raise ValueError(f'missing columns for {section}')
    # The underline delimits fixed-width columns. Splitting on whitespace would
    # shift pulse-width values into setup fields when setup and hold are blank.
    fields = list(re.finditer(r'-+', match[1]))
    ends = [
        fields[i + 1].start() if i < len(prefix) else field.end() for i, field in enumerate(fields)
    ]
    columns = (*prefix, *TIMING_COLUMNS[: len(ends) - len(prefix)])
    rows = []
    for line in match[2].splitlines():
        cells = [line[start:end].strip() for start, end in zip([0, *ends], ends)]
        row = dict(zip(prefix, cells))
        row.update(zip(columns[len(prefix) :], map(value, cells[len(prefix) :])))
        rows.append(row)
    return rows


def bus_skew(report):
    details = re.search(r'^2\. Bus Skew Report Per Constraint\n-+\n', report, re.M)
    if details is None:
        if re.search(r'no bus skew constraints', report, re.I):
            return []
        raise ValueError('missing bus-skew constraint details')
    summary = report[: details.start()]
    header = re.search(r'^Id +Position +From +To +Corner .*\n-+.*\n', summary, re.M)
    if header is None:
        raise ValueError('missing bus-skew summary')
    endpoints = {
        int(key): int(count)
        for key, count in re.findall(
            r'^Id: (\d+)\n.*?^Endpoints: (\d+)\s*$', report[details.end() :], re.M | re.S
        )
    }
    rows = []
    ids = list(re.finditer(r'^(\d+) +\d+ +\S', summary[header.end() :], re.M))
    body = summary[header.end() :]
    metric = rf'(\S+) +({NUMBER}) +({NUMBER}|NA) +({NUMBER}|NA)\s*$'
    for current, following in zip(ids, [*ids[1:], None]):
        key = int(current[1])
        block = body[current.start() : following.start() if following else len(body)]
        result = re.search(metric, block)
        if result is None:
            raise ValueError(f'missing bus-skew metrics for constraint {key}')
        corner, requirement, actual, slack = result.groups()
        rows.append(
            dict(
                id=key,
                endpoints=endpoints[key],
                corner=corner,
                requirement_ns=value(requirement),
                actual_ns=value(actual),
                slack_ns=value(slack),
            )
        )
    if {row['id'] for row in rows} != endpoints.keys():
        raise ValueError('bus-skew summary and detail IDs differ')
    return rows


def pipe_rows(report, *, preserve_spaces=False):
    for line in report.splitlines():
        if line.startswith('|') and line.endswith('|'):
            cells = line[1:-1].split('|')
            yield cells if preserve_spaces else [cell.strip() for cell in cells]


def resources(report):
    rows = {}
    for cells in pipe_rows(report):
        if len(cells) == 6 and cells[0] in RESOURCE_NAMES:
            rows.setdefault(
                RESOURCE_NAMES[cells[0]],
                dict(
                    zip(
                        ('used', 'available', 'util_percent'),
                        map(value, (cells[1], cells[4], cells[5])),
                    )
                ),
            )
    if not rows:
        raise ValueError('missing routed utilization table')
    return rows


def hierarchy(report):
    rows = list(pipe_rows(report, preserve_spaces=True))
    first = next(i for i, row in enumerate(rows) if row[0].strip() == 'Instance')
    columns = [cell.strip() for cell in rows[first]]
    entries = []
    for row in rows[first + 1 :]:
        if len(row) == len(columns):
            instance = row[0]
            indent = len(instance) - len(instance.lstrip())
            entries.append(dict(zip(columns, (cell.strip() for cell in row)), Level=indent // 2))
    return entries


def congestion_metrics(report):
    levels = []
    complexity = []
    columns = []
    for cells in pipe_rows(report):
        if cells[0] in ('Direction', 'Module'):
            columns = cells
        elif len(cells) == len(columns):
            row = dict(zip(columns, cells))
            if row.get('Level', '').isdigit():
                levels.append(int(row['Level']))
            if re.fullmatch(NUMBER, row.get('Rent', '')):
                complexity.append(row)
    empty_windows = re.findall(
        r'No (?:initial estimated )?congestion windows are found above level (\d+)', report
    )
    return dict(
        max_reported_level=max(levels, default=None),
        empty_window_thresholds=list(map(int, empty_windows)),
        complexity=complexity,
    )


def rule_counts(report):
    return [
        dict(rule=rule, severity=severity, count=int(count), description=description)
        for rule, severity, description, count in (
            cells for cells in pipe_rows(report) if len(cells) == 4 and cells[-1].isdigit()
        )
    ]


def worst_paths(report):
    starts = list(re.finditer(rf'^Slack \((\w+)\)\s*:\s*({NUMBER})ns', report, re.M))
    rows = {}
    for current, following in zip(starts, [*starts[1:], None]):
        block = report[current.end() : following.start() if following else len(report)]
        fields = dict(re.findall(r'^  ([\w ]+):[ \t]*(.*)$', block, re.M))
        if not {'Path Group', 'Path Type', 'Source', 'Destination'} <= fields.keys():
            continue
        key = (fields['Path Group'], fields['Path Type'].split(' (')[0])
        delay = re.search(
            rf'^({NUMBER})ns.*?logic ({NUMBER})ns.*?route ({NUMBER})ns',
            fields.get('Data Path Delay', ''),
        )
        path = dict(
            group=key[0],
            path_type=key[1],
            condition=fields['Path Type'],
            status=current[1],
            slack_ns=float(current[2]),
            source=fields['Source'],
            destination=fields['Destination'],
            delay=[float(part) for part in delay.groups()] if delay else None,
            levels=fields.get('Logic Levels', '').split('  ')[0] or None,
            skew=fields.get('Clock Path Skew', '').split(' ')[0] or None,
        )
        if key not in rows or path['slack_ns'] < rows[key]['slack_ns']:
            rows[key] = path
    return list(rows.values())


def routed_report_metrics(reports):
    timing = reports['timing-route']
    header = dict(re.findall(r'^\| ([\w ]+?)\s+:\s+([^\n]+)', timing, re.M))
    route = {
        key: int(count)
        for key, count in re.findall(
            r'^\s*# of ([^.]+)\.+\s*:\s*(\d+)', reports.get('route-status', ''), flags=re.M
        )
    }
    state = header.get('Design State')
    if state == 'Physopt postRoute':
        if (
            not route.get('routable nets')
            or route.get('fully routed nets') != route['routable nets']
            or route.get('nets with routing errors') != 0
        ):
            raise ValueError('route-status.rpt: expected complete post-route physical optimization')
    elif state not in ('Routed', 'Fully Routed'):
        raise ValueError('timing-route.rpt: expected routed design')
    (summary,) = timing_table(timing, 'Design Timing Summary')
    if tuple(summary) != TIMING_COLUMNS:
        raise ValueError('timing-route.rpt: expected setup, hold and pulse-width fields')
    skew = bus_skew(reports['bus-skew']) if 'bus-skew' in reports else None
    checks = dict(
        re.findall(r'^\d+\. checking (\w+) \((\d+)\)', reports.get('check-timing', timing), re.M)
    )
    cdc = [
        dict(rule=rule, severity=severity, count=int(count), description=description)
        for rule, severity, count, description in re.findall(
            r'^(CDC-\d+)\s+(\S+)\s+(\d+)\s+(.+)$', reports.get('cdc-route', ''), re.M
        )
    ]
    return dict(
        header=header,
        summary=summary,
        bus_skew=skew,
        checks={key: int(count) for key, count in checks.items()},
        route=route,
        findings={
            'CDC': cdc,
            'DRC': rule_counts(reports.get('drc-route', '')),
            'Methodology': rule_counts(reports.get('methodology-route', '')),
        },
    )


def read_build(path):
    candidates = (path, path / 'full-reports', path / 'results/reports')
    directory = next((item for item in candidates if (item / 'timing-route.rpt').is_file()), None)
    if directory is None:
        raise ValueError(f'{path}: 找不到 timing-route.rpt')
    package_path = directory.parent / 'package.json'
    package = json.loads(package_path.read_text()) if package_path.is_file() else {}
    root = directory.parent.parent if directory.parent.name == 'results' else directory.parent
    integration_path = root / 'candidate-integration.json'
    integration = json.loads(integration_path.read_text()) if integration_path.is_file() else {}
    run_path = root / 'summary.json'
    run = json.loads(run_path.read_text()) if run_path.is_file() else {}
    reports = {}
    for name in REPORTS:
        source = directory / f'{name}.rpt'
        if source.is_file():
            reports[name] = source.read_text()
    slices_file = directory / 'slices-by-ip.tsv'
    slices = []
    if slices_file.is_file():
        with slices_file.open(newline='') as stream:
            slices = list(csv.DictReader(stream, delimiter='\t'))

    metrics = routed_report_metrics(reports)
    header = metrics.pop('header')
    timing = reports['timing-route']
    path_reports = {
        name: reports[name] for name in ('critical-setup', 'critical-hold') if name in reports
    }
    # Use only reports from this input directory so path data keeps its provenance.
    targeted = {
        source.stem: source.read_text()
        for source in sorted(directory.glob('post-release-*.rpt'))
        if source.stem.endswith(('-setup', '-hold'))
    }
    if 'setup-by-group' in reports:
        targeted['setup-by-group'] = reports['setup-by-group']
    paths = [
        dict(report=f'{name}.rpt', **path_row)
        for name, raw_report in ((path_reports or {'timing-route': timing}) | targeted).items()
        for path_row in worst_paths(raw_report)
    ]
    build_id = package.get('build_id') or (integration.get('io_v1') or {}).get('build_id')
    label_path = directory
    if directory.name == 'full-reports':
        label_path = directory.parent
    elif directory.name == 'reports' and directory.parent.name == 'results':
        label_path = directory.parent.parent
    board = package.get('board') or run.get('board')
    label = f'{board} {build_id[:8]}' if build_id and board else label_path.name
    clock_rows = re.findall(
        r'^\s*(\S+)\s+\{[^}]+\}\s+(\S+)\s+(\S+)[ \t]*$',
        timing[timing.index('| Clock Summary') : timing.index('| Intra Clock Table')],
        re.M,
    )
    return dict(
        label=label,
        build_id=build_id,
        board=board,
        directory=str(directory),
        package=str(package_path) if package else None,
        report_source=package.get('report_source'),
        device=' '.join(filter(None, (header.get('Device'), header.get('Speed File')))),
        tool=header.get('Tool Version'),
        date=header.get('Date'),
        reports=sorted(f'{name}.rpt' for name in reports | targeted),
        summary=metrics['summary'],
        clocks=[
            dict(name=name, period_ns=value(period), mhz=value(freq))
            for name, period, freq in clock_rows
        ],
        intra=timing_table(timing, 'Intra Clock Table', ('Clock',)),
        inter=timing_table(timing, 'Inter Clock Table', ('From', 'To')),
        other=timing_table(timing, 'Other Path Groups Table', ('Group', 'From', 'To')),
        # The board flow writes hierarchy to utilization-route and device
        # totals to utilization-device. Some archives contain only the totals.
        resources=resources(
            reports.get('utilization-device', reports.get('utilization-route', ''))
        ),
        slices=slices,
        hierarchy=(
            hierarchy(reports['utilization-hier-deep'])
            if 'utilization-hier-deep' in reports
            else []
        ),
        bus_skew=metrics['bus_skew'],
        checks=metrics['checks'],
        route=metrics['route'],
        findings=metrics['findings'],
        congestion=(
            congestion_metrics(reports['congestion-complexity'])
            if 'congestion-complexity' in reports
            else None
        ),
        paths=paths,
    )


def markdown(builds):
    def resource_cell(resource):
        if resource is None or resource['util_percent'] is None:
            return 'NA'
        return f'{resource["used"]:,}（{resource["util_percent"]:.2f}%）'

    def table_line(cells):
        return '| ' + ' | '.join(cell.replace('|', r'\|') for cell in cells) + ' |'

    columns = ['资源', *(b['label'] for b in builds)]
    lines = [
        '# 布线后资源占用',
        '',
        '![布线后资源占用及比例](comparison.png)',
        '',
        table_line(columns),
        table_line(['---'] * len(columns)),
    ]
    for name in dict.fromkeys(RESOURCE_NAMES.values()):
        cells = [resource_cell(b['resources'].get(name)) for b in builds]
        if any(cell != 'NA' for cell in cells):
            lines.append(table_line([name, *cells]))
    return '\n'.join(lines) + '\n'


def plot(builds, output):
    from matplotlib.backends.backend_agg import FigureCanvasAgg
    from matplotlib.figure import Figure

    names = ('LUT', 'FF', 'Slice', 'BRAM tile', 'DSP')
    fig = Figure(figsize=(10, max(4.3, 2.1 + len(builds) * 0.95)), layout='constrained')
    FigureCanvasAgg(fig)
    ax = fig.subplots()
    height = 0.72 / len(builds)
    for i, build in enumerate(builds):
        offset = (i - (len(builds) - 1) / 2) * height
        bars = [
            (j + offset, resource)
            for j, name in enumerate(names)
            if (resource := build['resources'].get(name)) and resource['util_percent'] is not None
        ]
        if not bars:
            continue
        positions, resources = zip(*bars)
        percentages = [row['util_percent'] for row in resources]
        ax.barh(positions, percentages, height, label=build['label'], color=f'C{i % 10}')
        for y, row in bars:
            percent = row['util_percent']
            ax.annotate(
                f'{row["used"]:,}  ({percent:.2f}%)',
                (percent, y),
                xytext=(5, 0),
                textcoords='offset points',
                va='center',
                fontsize=9,
            )
    ax.set_yticks(range(len(names)), names)
    ax.invert_yaxis()
    ax.set_xticks(range(0, 101, 20))
    ax.set_xlim(0, max(100, ax.get_xlim()[1]))
    ax.set_xlabel('Used device capacity (%)')
    ax.set_title('Routed resource utilization', loc='left', weight='bold')
    ax.grid(axis='x', alpha=0.25)
    ax.set_axisbelow(True)
    ax.spines[['top', 'right']].set_visible(False)
    handles, labels = ax.get_legend_handles_labels()
    if handles:
        fig.legend(
            handles, labels, loc='outside lower center', ncol=min(3, len(handles)), frameon=False
        )
    fig.savefig(output, dpi=160)


def baseline_delta(build, baseline):
    if build['device'] != baseline['device'] or build['clocks'] != baseline['clocks']:
        raise ValueError(f"{build['label']} and {baseline['label']} differ in device or clocks")
    if build['board'] and baseline['board'] and build['board'] != baseline['board']:
        raise ValueError(f"{build['label']} and {baseline['label']} differ in board")
    delta = {}
    for key, current in build['resources'].items():
        previous = baseline['resources'].get(key)
        if previous is None:
            continue
        row = {'used': current['used'] - previous['used']}
        if current['util_percent'] is not None and previous['util_percent'] is not None:
            row['percentage_points'] = round(current['util_percent'] - previous['util_percent'], 2)
        delta[key] = row
    return {
        'label': baseline['label'],
        'build_id': baseline['build_id'],
        'directory': baseline['directory'],
        'resources': delta,
        'timing': {
            key: round(value - before, 3)
            for key, value in build['summary'].items()
            if value is not None and (before := baseline['summary'][key]) is not None
        },
    }


def write_outputs(builds, out):
    out.mkdir(parents=True, exist_ok=True)
    plot(builds, out / 'comparison.png')
    (out / 'summary.md').write_text(markdown(builds))
    (out / 'reports.json').write_text(json.dumps(builds, ensure_ascii=False, indent=2) + '\n')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        'inputs', type=Path, nargs='+', help='report directory, build root or package root'
    )
    parser.add_argument(
        '--out', type=Path, required=True, help='output directory for Markdown, JSON and PNG'
    )
    parser.add_argument(
        '--baseline', type=Path, help='same-board reference for deltas in reports.json'
    )
    args = parser.parse_args()
    builds = []
    for path in args.inputs:
        try:
            builds.append(read_build(path))
        except (KeyError, OSError, ValueError, StopIteration) as exc:
            parser.error(f'{path}: {exc or "unrecognized Vivado table"}')
    if args.baseline:
        try:
            baseline = read_build(args.baseline)
            for build in builds:
                build['delta_from_baseline'] = baseline_delta(build, baseline)
        except (KeyError, OSError, ValueError, StopIteration) as exc:
            parser.error(f'{args.baseline}: {exc}')
    write_outputs(builds, args.out)
    print(args.out / 'summary.md')


if __name__ == '__main__':
    main()
