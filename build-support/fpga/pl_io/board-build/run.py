#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""Prepare and run isolated fixed ant sources on the pinned local container Vivado."""

import argparse
import hashlib
import importlib.util
import json
from pathlib import Path
import re
import shutil
import sys

ROOT = Path(__file__).resolve().parents[4]
sys.path.insert(0, str(ROOT / 'build-support/fpga'))
import vivado_local

sys.path.insert(0, str(ROOT / 'build-support/fpga/pl_io/ant'))
import board


def sha(p):
    return hashlib.sha256(p.read_bytes()).hexdigest()


def checked_prepared_identity(root):
    """Reject BUILD_ID/script drift before spending a whole-board build."""
    manifest_path = root / 'candidate-integration.json'
    if not manifest_path.is_file():
        return
    manifest = json.loads(manifest_path.read_text())
    io = manifest.get('io_v1')
    if not io:
        return
    build_id = io['build_id']
    if hashlib.sha256(json.dumps(io['manifest'], sort_keys=True).encode()).hexdigest() != build_id:
        raise ValueError('prepared BUILD_ID manifest mismatch')
    spec = importlib.util.spec_from_file_location(
        'prepared_integrate', Path(__file__).with_name('integrate.py')
    )
    integrate = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(integrate)
    target, source, transform = integrate.io_build_target()
    if target not in io['manifest']['inputs']:
        raise ValueError('prepared IO target differs from manifest')
    for name, expected in io['manifest']['inputs'].items():
        data = (root / name).read_bytes()
        if name == target:
            original = source.read_text()
            if data != transform(original, bytes.fromhex(build_id)).encode():
                raise ValueError('prepared IO BUILD_ID transform mismatch')
            data = original.encode()
        if hashlib.sha256(data).hexdigest() != expected:
            raise ValueError('prepared input changed after BUILD_ID: ' + name)
    for name, expected in io['manifest']['tool_contracts'].items():
        if sha(ROOT / name) != expected:
            raise ValueError('prepared bound tool changed: ' + name)


def checked_checkpoint(source, checkpoint, selected_board):
    """Bind a checkpoint and its E310 identity to the local result manifest."""
    board.require_board(source, selected_board)
    summary = json.loads((source.parent / 'summary.json').read_text())
    record = source.parent / 'results-manifest.json'
    if sha(record) != summary.get('results_manifest_sha256'):
        raise ValueError('checkpoint result manifest changed')
    hashes = json.loads(record.read_text())
    rels = [
        str(path.relative_to(source))
        for path in (
            checkpoint,
            source / 'ant-preparation.json',
            source / 'candidate-integration.json',
        )
    ]
    for name in rels:
        expected = hashes.get(name)
        if expected is None or sha(source / name) != expected:
            raise ValueError('checkpoint/board identity differs from completed result: ' + name)
    return record


def checkpoint_report_inputs(checkpoint, selected_board):
    """Recover report configuration from the authenticated execution tree."""
    checkpoint = checkpoint.resolve(strict=True)
    if (
        checkpoint.suffix != '.dcp'
        or not checkpoint.is_file()
        or checkpoint.parent.parts[-5:] != ('results', 'projects', 'ant', 'ant.runs', 'impl_1')
    ):
        raise ValueError('report DCP must be under <build>/results/projects/ant/ant.runs/impl_1/')
    source = checkpoint.parents[4]
    record = checked_checkpoint(source, checkpoint, selected_board)
    # Audited across platforms/e310/fpga/ant/*.tcl. Only diag-trimmed and
    # request-trace are read by board_reports today; retain all build tags,
    # including absent ones, so reports cannot silently select another mode.
    names = {
        'diag-trimmed.tag',
        'request-trace.tag',
        'timed_reply-service-enabled.tag',
        'baseline-bd-only.tag',
        'ant-preparation.json',
        'candidate-integration.json',
        'reused-ip-metadata.json',
        'schematic-views.txt',
        'pl_io-ant/vcxo_cdc.xdc',
        'pl_io-ant/cpu-period-ns.txt',
    }
    recorded_names = json.loads(record.read_text())
    names.update(n for n in recorded_names if '/' not in n and n.endswith('.tag'))
    names.update(p.name for p in source.glob('*.tag'))
    files, absent = {}, []
    for name in sorted(names):
        expected = recorded_names.get(name)
        path = source / name
        if expected is None and not path.exists() and not path.is_symlink():
            absent.append(name)
            continue
        if (
            expected is None
            or not path.is_file()
            or not path.resolve().is_relative_to(source)
            or sha(path) != expected
        ):
            raise ValueError('report input differs from completed result: ' + name)
        files[name] = expected
    return {
        'source': str(checkpoint),
        'sha256': sha(checkpoint),
        'source_build': str(source.parent),
        'source_results': str(source),
        'board': selected_board,
        'copied_files': files,
        'absent_files': absent,
    }


def postroute_generated_inputs(source, record, review_path):
    """Bind explicitly reviewed tool outputs; never exempt RTL/XDC inputs."""
    inputs = json.loads((source / 'source-inputs.json').read_text())
    drift = {}
    for rel, want in inputs.items():
        path = (source / rel).resolve(strict=True)
        if not path.is_relative_to(source):
            raise ValueError('postroute input escapes source: ' + rel)
        got = sha(path)
        if got != want:
            drift[rel] = (want, got)
    if review_path is None:
        if drift:
            raise ValueError('postroute input drift: ' + next(iter(drift)))
        return None
    review = json.loads(review_path.read_text())
    if (
        review.get('schema') != 1
        or review.get('source_results') != str(source)
        or review.get('source_inputs_sha256') != sha(source / 'source-inputs.json')
        or set(review.get('files', {})) != set(drift)
    ):
        raise ValueError('generated-input review identity/difference set mismatch')
    generated = {
        'library/axi_vcxo_ctrl/component.xml',
        'library/axi_vcxo_ctrl/xgui/axi_vcxo_ctrl_v1_0.tcl',
    }
    hashes = json.loads(record.read_text())
    for rel, (before, after) in drift.items():
        if rel not in generated and not re.fullmatch(
            r'ipcache/[0-9a-f]/[0-9a-f]/[0-9a-f]+/stats\.txt', rel
        ):
            raise ValueError('not an allowed generated input: ' + rel)
        row = review['files'][rel]
        if (
            row.get('input_sha256') != before
            or row.get('output_sha256') != after
            or not isinstance(row.get('reason'), str)
            or not row['reason'].strip()
        ):
            raise ValueError('generated-input review hash/reason mismatch: ' + rel)
        if hashes.get(rel) is None:
            raise ValueError('generated input missing from results manifest: ' + rel)
        if hashes[rel] != after:
            raise ValueError('generated input differs from verified results manifest: ' + rel)
    return {'review_sha256': sha(review_path), 'review': review}


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument(
        '--summary',
        action='store_true',
        help='export routed reports under <out>/report-summary after a successful build',
    )
    p.add_argument('--board', choices=(board.BOARD,), default=board.BOARD)
    p.add_argument(
        '--dry-run',
        action='store_true',
        help='validate prepared board or report-checkpoint inputs; no Vivado and no writes',
    )
    p.add_argument('--out', type=Path, required=True)
    p.add_argument(
        '--prepared',
        action='store_true',
        help='use preexisting disposable tree after reviewed candidate integration',
    )
    p.add_argument(
        '--report-checkpoint',
        type=Path,
        help='new isolated read-only reports from an existing routed DCP',
    )
    p.add_argument(
        '--minimal-artifacts',
        action='store_true',
        help='bitstream with timing/resource/route/DRC summaries; no full CDC/bus-skew analysis',
    )
    p.add_argument(
        '--finish-checkpoint',
        action='store_true',
        help='with report-checkpoint: write bitstream after complete reports and timing checks',
    )
    p.add_argument(
        '--schematic-result',
        type=Path,
        help='new isolated Vivado schematic exports from a completed results directory',
    )
    p.add_argument(
        '--schematic-project-result',
        type=Path,
        help='source-verified original project for a procedural resumed checkpoint schematic',
    )
    p.add_argument(
        '--schematic-label',
        default='routed; eligibility unestablished',
        help='evidence status label saved with native diagram inputs',
    )
    p.add_argument(
        '--schematic-views',
        help='comma-separated native schematic view names; defaults to all standard views',
    )
    p.add_argument(
        '--interactive-desktop',
        action='store_true',
        help='Vivado GUI mode on this desktop (needs DISPLAY) for native diagram export',
    )
    p.add_argument(
        '--timeout',
        type=int,
        default=6 * 3600,
        help='seconds before the container Vivado is killed',
    )
    p.add_argument(
        '--resume-synthesis-result',
        type=Path,
        help='use source-verified fully linked synthesis checkpoint; new complete opt/place/route',
    )
    p.add_argument(
        '--postroute-opt-result',
        type=Path,
        help='one physical optimization pass on an existing routed result in a fresh tree; preserves its constraints',
    )
    p.add_argument(
        '--postroute-generated-inputs',
        type=Path,
        help='exact reviewed hashes for generated-only input differences in --postroute-opt-result',
    )
    p.add_argument(
        '--postroute-route-cleanup',
        action='store_true',
        help='with postroute-opt-result: one NoTimingRelaxation route cleanup instead of physical optimization',
    )
    a = p.parse_args()
    if not (a.prepared or a.report_checkpoint or a.schematic_result or a.postroute_opt_result):
        p.error('build requires --prepared after candidate integration')
    if a.minimal_artifacts and not (a.prepared or (a.report_checkpoint and a.finish_checkpoint)):
        p.error(
            '--minimal-artifacts requires --prepared or --report-checkpoint --finish-checkpoint'
        )
    if a.finish_checkpoint and not a.report_checkpoint:
        p.error('--finish-checkpoint requires full --report-checkpoint reports')
    if a.postroute_generated_inputs and not a.postroute_opt_result:
        p.error('--postroute-generated-inputs requires --postroute-opt-result')
    if a.postroute_route_cleanup and not a.postroute_opt_result:
        p.error('--postroute-route-cleanup requires --postroute-opt-result')
    if a.postroute_opt_result and (
        a.prepared or a.report_checkpoint or a.schematic_result or a.resume_synthesis_result
    ):
        p.error(
            'postroute optimization requires its own new output and cannot be combined with other execution modes'
        )
    if a.report_checkpoint and any(
        (a.prepared, a.schematic_result, a.schematic_project_result, a.resume_synthesis_result)
    ):
        p.error(
            'report-checkpoint requires its own new output and cannot be combined with other execution modes'
        )
    if a.interactive_desktop and not a.schematic_result:
        p.error('interactive desktop is limited to schematic export')
    out = a.out.resolve()
    if (out / 'generation-only.tag').exists():
        p.error('generation-only tree: regenerate with current proofs before Vivado')
    if out.parent != ROOT / 'local/build' or not out.name.startswith('pl_io-board-build-'):
        p.error('out must be local/build/pl_io-board-build-*')
    # Board checks precede all checkpoint copies and tool calls.
    for source in (
        a.schematic_result,
        a.schematic_project_result,
        a.postroute_opt_result,
        a.resume_synthesis_result,
    ):
        if source:
            board.require_board(source.resolve(strict=True), a.board)
    if a.prepared:
        try:
            board.require_board(out, a.board)
            checked_prepared_identity(out)
        except (ValueError, OSError) as exc:
            p.error(str(exc))
    if a.report_checkpoint:
        if out.exists():
            p.error('report output must be new')
        try:
            checkpoint_input = checkpoint_report_inputs(a.report_checkpoint, a.board)
        except (ValueError, OSError) as exc:
            p.error(str(exc))
    if a.dry_run:
        if not (a.prepared or a.report_checkpoint) or any(
            (
                a.schematic_result,
                a.schematic_project_result,
                a.postroute_opt_result,
                a.resume_synthesis_result,
            )
        ):
            p.error('--dry-run requires only --prepared or --report-checkpoint')
        result = {
            'board': a.board,
            'out': str(out),
            'deployment_allowed': False,
            'vivado_executed': False,
        }
        if a.report_checkpoint:
            result['checkpoint_input'] = checkpoint_input
        print(json.dumps(result))
        return 0
    stage = 'pl_io-ant/board_stage.tcl'
    if a.schematic_result:
        if out.exists():
            p.error('schematic output must be new')
        source = a.schematic_result.resolve(strict=True)
        project_source = (a.schematic_project_result or a.schematic_result).resolve(strict=True)
        if a.schematic_project_result:
            ancestor = source
            visited = set()
            while ancestor != project_source:
                if ancestor in visited:
                    p.error('cycle in schematic source lineage')
                visited.add(ancestor)
                lineage = next(
                    (
                        ancestor / n
                        for n in (
                            'postroute-input.json',
                            'resume-input.json',
                            'checkpoint-input.json',
                        )
                        if (ancestor / n).is_file()
                    ),
                    None,
                )
                if lineage is None:
                    p.error('schematic project must be a recorded source ancestor')
                lineage_data = json.loads(lineage.read_text())
                ancestor = Path(
                    lineage_data.get('previous_results') or lineage_data['source_results']
                ).resolve(strict=True)
        bit = source / 'projects/ant/ant.runs/impl_1/system_top.bit'
        if not bit.is_file():
            p.error('schematic source must contain successfully generated native bitstream')
        out.mkdir()
        for directory in ['library', 'projects', 'scripts']:
            shutil.copytree(project_source / directory, out / directory)
        target = out / 'projects/ant/ant.runs/impl_1'
        target.mkdir(parents=True, exist_ok=True)
        checkpoint = source / 'reports/system-routed.dcp'
        if not checkpoint.is_file():
            checkpoint = source / 'projects/ant/ant.runs/impl_1/system_top_routed.dcp'
        checked_checkpoint(source, checkpoint, a.board)
        shutil.copy2(checkpoint, target / 'system_top_routed.dcp')
        shutil.copy2(bit, target / 'system_top.bit')
        # The project also references integration-generated constraints such as
        # vcxo_clock.xdc. Keep those exact project files before overlaying the
        # passive export scripts; otherwise Vivado silently falls back to the
        # previous build directory when opening the copied project.
        shutil.copytree(project_source / 'pl_io-ant', out / 'pl_io-ant')
        shutil.copytree(ROOT / 'platforms/e310/fpga/ant', out / 'pl_io-ant', dirs_exist_ok=True)
        (out / 'schematic-input.json').write_text(
            json.dumps(
                {
                    'source': str(source),
                    'project_source': str(project_source),
                    'stage': a.schematic_label,
                    'bit_sha256': sha(bit),
                    'routed_checkpoint_sha256': sha(checkpoint),
                    'source_inputs_sha256': sha(source / 'source-inputs.json'),
                    'project_source_inputs_sha256': sha(project_source / 'source-inputs.json'),
                },
                indent=2,
            )
            + '\n'
        )
        if a.schematic_views:
            allowed = {
                'ant-bd',
                'pl_io-transport',
                'pl_io-epoch',
                'vcxo-spi-ref-cdc',
                'vcxo-hierarchy',
                'phy-rx-front',
                'phy-rx-queue',
                'secure-prepare',
                'secure-transmit',
                'retained-io',
                'retained-stop',
            }
            views = a.schematic_views.split(',')
            if not views or any(v not in allowed for v in views):
                p.error('unknown schematic view')
            (out / 'schematic-views.txt').write_text(' '.join(views) + '\n')
        stage = 'pl_io-ant/board_schematics.tcl'
    elif a.postroute_opt_result:
        if out.exists():
            p.error('postroute output must be new')
        source = a.postroute_opt_result.resolve(strict=True)
        summary = json.loads((source.parent / 'summary.json').read_text())
        if summary.get('inputs_unchanged') is not True:
            p.error('postroute source must have verified results and unchanged inputs')
        manifest = json.loads((source / 'candidate-integration.json').read_text())
        for rel, key in [
            ('gateware/rtl/control/sle_pl_io_rx_control.v', 'control_sha256'),
            ('gateware/rtl/control/constraints.tcl', 'cdc_sha256'),
        ]:
            if sha(ROOT / rel) != manifest[key]:
                p.error('postroute source differs from current control/constraint input: ' + rel)
        checkpoint = source / 'reports/system-routed.dcp'
        if not checkpoint.is_file():
            checkpoint = source / 'reports/system-routed-early.dcp'
        # The upstream ant flow can reject negative timing after completing
        # route/write_bitstream, before our extra reports are reached. Reuse
        # only its native routed checkpoint, with the same manifest and
        # source-provenance checks below; never fall back to a placed DCP.
        if not checkpoint.is_file():
            checkpoint = source / 'projects/ant/ant.runs/impl_1/system_top_routed.dcp'
        checkpoint = checkpoint.resolve(strict=True)
        record = checked_checkpoint(source, checkpoint, a.board)
        hashes = json.loads(record.read_text())
        # Tags select the report contracts. Detect additions and removals.
        feature_markers = sorted(source.glob('*.tag'))
        tags = {n for n in hashes if '/' not in n and n.endswith('.tag')}
        if tags != {marker.name for marker in feature_markers}:
            p.error('postroute feature tags differ from results manifest')
        for rel in sorted(tags | {'source-inputs.json'}):
            if hashes.get(rel) != sha(source / rel):
                p.error('postroute evidence differs from results manifest: ' + rel)
        try:
            generated_review = postroute_generated_inputs(
                source, record, a.postroute_generated_inputs
            )
        except (ValueError, OSError) as exc:
            p.error(str(exc))
        out.mkdir()
        for marker in feature_markers:
            shutil.copy2(marker, out / marker.name)
        for directory in ['library', 'projects', 'scripts']:
            # Generated implementation files must not become inputs that this
            # new optimization overwrites. The original tree remains untouched.
            shutil.copytree(
                source / directory,
                out / directory,
                ignore=shutil.ignore_patterns('ant.runs', 'ant.cache', 'ant.sdk', 'ant.hw'),
            )
        for name in [
            'ant-preparation.json',
            'candidate-integration.json',
            'cpu-address-map.tsv',
            'cpu-address-map-properties.rpt',
            'ps-tx-ip-properties.tsv',
            'generated-system-bd.tcl',
        ]:
            shutil.copy2(source / name, out / name)
        shutil.copytree(source / 'pl_io-ant', out / 'pl_io-ant')
        # Keep generated constraint increments as provenance; only the new
        # optimization/report scripts are read by this mode, never reapply XDC.
        shutil.copytree(ROOT / 'platforms/e310/fpga/ant', out / 'pl_io-ant', dirs_exist_ok=True)
        shutil.copy2(checkpoint, out / 'system-routed-input.dcp')
        operation = 'phys_opt_design -directive AggressiveExplore'
        if a.postroute_route_cleanup:
            operation = 'route_design -directive NoTimingRelaxation -tns_cleanup'
            script = out / 'pl_io-ant/board_postroute_opt.tcl'
            script.write_text(
                script.read_text().replace(
                    'phys_opt_design -directive AggressiveExplore', operation
                )
            )
        (out / 'postroute-input.json').write_text(
            json.dumps(
                {
                    'previous_results': str(source),
                    'routed_checkpoint_sha256': sha(checkpoint),
                    'previous_source_inputs_sha256': sha(source / 'source-inputs.json'),
                    'candidate_integration_sha256': sha(source / 'candidate-integration.json'),
                    'reviewed_generated_inputs': generated_review,
                    'operation': f'one {operation}; no constraint reload or RTL changes',
                    'deployment_allowed': False,
                },
                indent=2,
            )
            + '\n'
        )
        stage = 'pl_io-ant/board_postroute_opt.tcl'
    elif a.report_checkpoint:
        checkpoint = Path(checkpoint_input['source'])
        source = Path(checkpoint_input['source_results'])
        out.mkdir()
        shutil.copytree(ROOT / 'platforms/e310/fpga/ant', out / 'pl_io-ant')
        for name, expected in checkpoint_input['copied_files'].items():
            (out / name).parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(source / name, out / name)
            if sha(out / name) != expected:
                p.error('report input changed during copy: ' + name)
        shutil.copy2(checkpoint, out / 'system-routed-input.dcp')
        if sha(out / 'system-routed-input.dcp') != checkpoint_input['sha256']:
            p.error('report DCP changed during copy')
        (out / 'checkpoint-input.json').write_text(json.dumps(checkpoint_input, indent=2) + '\n')
        script = (
            'set root [pwd]\n'
            'set_param general.maxThreads [expr {[info exists ::env(SLE_VIVADO_THREADS)] ? $::env(SLE_VIVADO_THREADS) : 4}]\n'
            'set pl_io_report_checkpoint $root/system-routed-input.dcp\n'
            + (
                'source $root/pl_io-ant/board_minimal_reports.tcl\n'
                if a.minimal_artifacts
                else 'source $root/pl_io-ant/board_reports.tcl\n'
            )
        )
        if a.finish_checkpoint:
            script += '''foreach kind {setup hold} {
  set path [get_timing_paths -$kind -max_paths 1]
  if {[llength $path] != 1 || [get_property SLACK $path] < 0} {
    error "Recovered checkpoint failed $kind timing"
  }
}
if {![file exists $root/minimal-artifacts.tag]} {
set f [open $root/reports/bus-skew.rpt r]
set skew_report [read $f]
close $f
if {[string trim $skew_report] eq "" || [string match *VIOLATED* $skew_report]} {
  error "Recovered checkpoint bus-skew report missing or violated"
}
}
set_property BITSTREAM.GENERAL.COMPRESS TRUE [current_design]
file mkdir $root/projects/ant/ant.runs/impl_1
write_bitstream -force $root/projects/ant/ant.runs/impl_1/system_top.bit
puts "PASS_PL_IO_RECOVERED_BITSTREAM no deployment claim"
'''
        (out / 'pl_io-ant/postroute_reports.tcl').write_text(script + 'exit 0\n')
        stage = 'pl_io-ant/postroute_reports.tcl'
    elif not (out / 'ant-preparation.json').is_file():
        p.error('prepared tree manifest absent')
    if a.resume_synthesis_result:
        if not a.prepared:
            p.error('resume requires reviewed prepared tree')
        previous = a.resume_synthesis_result.resolve(strict=True)
        old_manifest = json.loads((previous / 'candidate-integration.json').read_text())
        current_manifest = json.loads((out / 'candidate-integration.json').read_text())
        for key in [
            'control_sha256',
            'epoch_observer_sha256',
            'mmio_candidate',
            'profile',
            'vcxo_feedback_select_increment',
            'vcxo_clock_constraint_increment',
        ]:
            if key not in current_manifest or current_manifest[key] != old_manifest.get(key):
                p.error('resume source/config differs: ' + key)
        if current_manifest.get('vcxo_spi_cdc_increment_manifest_sha256') != old_manifest.get(
            'vcxo_spi_cdc_increment_manifest_sha256'
        ):
            p.error('resume cannot reuse a checkpoint from a different VCXO source increment')
        if not current_manifest.get('io_v1') or current_manifest['io_v1'] != old_manifest.get(
            'io_v1'
        ):
            p.error('resume requires the same installed IO BUILD_ID')
        checked = {}
        for f in sorted((out / 'library').rglob('*')):
            if f.is_file() and f.suffix in ['.v', '.vh', '.sv']:
                ref = previous / f.relative_to(out)
                if not ref.is_file() or sha(f) != sha(ref):
                    p.error('resume HDL differs: ' + str(f))
                checked[str(f.relative_to(out))] = sha(f)
        for name in [
            'projects/ant/system_top.v',
            'projects/ant/system_constr.xdc',
            'projects/ant/system_bd.tcl',
            'projects/ant/system_project.tcl',
        ]:
            if sha(out / name) != sha(previous / name):
                p.error('resume board/config source differs: ' + name)
            checked[name] = sha(out / name)
        checkpoint = previous / 'projects/ant/ant.runs/impl_1/system_top.dcp'
        if not checkpoint.is_file():
            checkpoint = previous / 'system-linked-synthesis-input.dcp'
        checked_checkpoint(previous, checkpoint, a.board)
        shutil.copy2(checkpoint, out / 'system-linked-synthesis-input.dcp')
        reused_dcps = {
            str(f.relative_to(previous)): sha(f)
            for f in sorted((previous / 'projects/ant/ant.runs').rglob('*.dcp'))
        }
        (out / 'resume-input.json').write_text(
            json.dumps(
                {
                    'previous_results': str(previous),
                    'fully_linked_checkpoint_sha256': sha(checkpoint),
                    'previous_source_inputs_sha256': sha(previous / 'source-inputs.json'),
                    'checked_unchanged_hdl_board': checked,
                    'previous_ooc_and_top_checkpoints': reused_dcps,
                    'previous_cdc_sha256': old_manifest['cdc_sha256'],
                    'current_cdc_sha256': current_manifest['cdc_sha256'],
                    'previous_board_cdc_sha256': sha(previous / 'pl_io-ant/board_cdc.tcl'),
                    'current_board_cdc_sha256': sha(out / 'pl_io-ant/board_cdc.tcl'),
                    'reused_netlist_no_blackboxes_required': True,
                },
                indent=2,
            )
            + '\n'
        )
        for name in [
            'cpu-address-map.tsv',
            'cpu-address-map-properties.rpt',
            'ps-tx-ip-properties.tsv',
            'generated-system-bd.tcl',
        ]:
            shutil.copy2(previous / name, out / name)
        stage = 'pl_io-ant/board_resume_impl.tcl'
    if any((out / n).exists() for n in ('commands.json', 'results')):
        p.error('never reuse a previous execution tree')
    if a.interactive_desktop and not (
        vivado_local.os.environ.get('DISPLAY') or vivado_local.os.environ.get('WAYLAND_DISPLAY')
    ):
        p.error('interactive desktop export needs DISPLAY or WAYLAND_DISPLAY')
    if a.minimal_artifacts:
        (out / 'minimal-artifacts.tag').write_text(
            'User-selected limited analysis; full CDC/bus-skew qualification remains open.\n'
        )
    inputs = {str(f.relative_to(out)): sha(f) for f in sorted(out.rglob('*')) if f.is_file()}
    (out / 'source-inputs.json').write_text(json.dumps(inputs, indent=2) + '\n')
    # Execute in a copy so the prepared inputs stay a checkable reference.
    work = out / 'results'
    for name in list(inputs) + ['source-inputs.json']:
        (work / name).parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(out / name, work / name)
    commands = []
    mode = 'gui' if a.interactive_desktop else 'batch'
    # Propagate the already checked identity through board_stage and all
    # checkpoint entry points to board_review_reports.tcl.
    command = vivado_local.batch(stage, timeout=a.timeout, mode=mode) + ['-tclargs', a.board]
    rc = vivado_local.call(out, commands, 'vivado', command, a.timeout + 300, cwd=work)
    if rc == 0 and vivado_local.abnormal(work / 'vivado.log'):
        rc = 97
    manifest = {str(f.relative_to(work)): sha(f) for f in sorted(work.rglob('*')) if f.is_file()}
    (out / 'results-manifest.json').write_text(json.dumps(manifest, indent=2) + '\n')
    summary = {
        'board': a.board,
        'vivado_rc': rc,
        'results_manifest_sha256': sha(out / 'results-manifest.json'),
        'inputs_unchanged': all(sha(out / n) == s for n, s in inputs.items()),
        'deployment_allowed': False,
        'minimal_artifacts': a.minimal_artifacts,
        **vivado_local.settings(),
    }
    (out / 'summary.json').write_text(json.dumps(summary, indent=2) + '\n')
    if rc == 0 and a.summary:
        reports = work / 'reports'
        if (reports / 'timing-route.rpt').is_file():
            try:
                from summarize_reports import read_build, write_outputs

                destination = out / 'report-summary'
                write_outputs([read_build(reports)], destination)
                print(destination / 'summary.md')
            except (ImportError, KeyError, OSError, ValueError, StopIteration, RuntimeError) as exc:
                print(f'Vivado succeeded but report export failed: {exc}', file=sys.stderr)
                return 2
        else:
            print('No routed timing report to summarize', file=sys.stderr)
    return int(rc != 0)


if __name__ == '__main__':
    raise SystemExit(main())
