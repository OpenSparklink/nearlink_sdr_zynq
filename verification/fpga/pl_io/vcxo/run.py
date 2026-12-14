#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""Run actual VCXO increment and original ADI snapshot-module regressions."""

import argparse, hashlib, json, os, pathlib, subprocess


def sha(p):
    return hashlib.sha256(p.read_bytes()).hexdigest()


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument('--out', help='new output directory')
    ap.add_argument(
        '--s00-axi',
        type=pathlib.Path,
        default=os.getenv('SLE_VCXO_S00_AXI'),
        help='original ANT library/axi_vcxo_ctrl/src/axi_vcxo_ctrl_v1_0_S00_AXI.v',
    )
    a = ap.parse_args()
    root = pathlib.Path(__file__).resolve().parents[4]
    vcxo = root / 'gateware/clocking/vcxo'
    manifest = json.loads((vcxo / 'manifest.json').read_text())
    filename = 'axi_vcxo_ctrl_v1_0_S00_AXI.v'
    expected = next(
        row['sha256']
        for row in manifest['unchanged_required']
        if row['target'] == 'src/' + filename
    )
    if not a.s00_axi or not a.s00_axi.is_file():
        ap.error(
            f'Obtain library/axi_vcxo_ctrl/src/{filename} from the ANT HDL distribution '
            f'and set --s00-axi or SLE_VCXO_S00_AXI (SHA-256 {expected})'
        )
    axi = a.s00_axi.resolve()
    if sha(axi) != expected:
        ap.error(f'{filename} SHA-256 mismatch, expected {expected}')
    for row in manifest['files']:
        if sha(root / row['source']) != row['patched_sha256']:
            ap.error(f"SHA-256 mismatch for {row['source']}")
    if not a.out:
        ap.error('specify a new output directory with --out')
    out = pathlib.Path(a.out).resolve()
    out.mkdir(parents=True, exist_ok=False)
    t = pathlib.Path(__file__).resolve().parent
    v = vcxo / 'prepared/src'
    adi = vcxo / 'dependencies/up_xfer_cntrl.v'
    results = []

    def run(name, top, sources, params=(), reject=False):
        target = out / (name + '.vvp')
        cmd = [
            'iverilog',
            '-g2012',
            '-s',
            top,
            *params,
            '-o',
            str(target),
            *[str(p) for p in sources],
        ]
        compile = subprocess.run(cmd, capture_output=True, text=True)
        (out / (name + '-compile.log')).write_text(compile.stdout + compile.stderr)
        if compile.returncode:
            raise RuntimeError(f'{name} compile failed')
        result = subprocess.run(['vvp', str(target)], capture_output=True, text=True, timeout=30)
        (out / (name + '.log')).write_text(result.stdout + result.stderr)
        okay = (
            result.returncode != 0 if reject else result.returncode == 0 and 'PASS' in result.stdout
        )
        results.append(
            {
                'name': name,
                'command': cmd,
                'simulation_command': ['vvp', str(target)],
                'compile_rc': compile.returncode,
                'rc': result.returncode,
                'expected_rejection': reject,
                'okay': okay,
                'output': result.stdout.strip(),
            }
        )
        if not okay:
            raise RuntimeError(f'{name} wrong result {result.returncode}: {result.stdout}')

    for aa, ss in [(10, 5), (7, 13), (19, 4)]:
        run(
            f'cdc-{aa}-{ss}',
            'cdc_tb',
            [t / 'cdc_tb.sv', v / 'pl_io_vcxo_cdc.v', adi],
            [f'-Pcdc_tb.AP={aa}', f'-Pcdc_tb.SP={ss}'],
        )
    run('spi', 'spi_tb', [t / 'spi_tb.sv', v / 'ltc2630_spi.v'])
    run('reference', 'ref_tb', [t / 'ref_tb.sv', v / 'b205_ref_pll.v', v / 'ltc2630_spi.v'])
    run(
        'top-axi',
        'top_tb',
        [t / 'top_tb.sv', *v.glob('*.v'), adi, axi],
    )
    # Mutation gates must reject the two defects the hardening is meant to avoid.
    badspi = out / 'bad-spi.v'
    badspi.write_text(
        (v / 'ltc2630_spi.v')
        .read_text()
        .replace("{4'b0011, 4'b0000, compared_data}", "{4'b0011, 4'b0000, data}")
    )
    run('mutation-live-load', 'spi_tb', [t / 'spi_tb.sv', badspi], reject=True)
    badcdc = out / 'bad-cdc.v'
    badcdc.write_text(
        (v / 'pl_io_vcxo_cdc.v')
        .read_text()
        .replace('axi_ready[2] && sample_ready_axi[1]', 'axi_ready[2]')
        .replace('sample_ready[2] && axi_ready_sample[1]', 'sample_ready[2]')
    )
    run('mutation-uncoordinated-reset', 'cdc_tb', [t / 'cdc_tb.sv', badcdc, adi], reject=True)
    bador = out / 'bad-adi.v'
    bador.write_text(
        adi.read_text().replace(
            'up_xfer_data <= up_data_cntrl;', 'up_xfer_data <= up_xfer_data | up_data_cntrl;'
        )
    )
    run(
        'mutation-or-values',
        'cdc_tb',
        [t / 'cdc_tb.sv', v / 'pl_io_vcxo_cdc.v', bador],
        reject=True,
    )
    hashes = {
        str(p.relative_to(root)): sha(p)
        for p in [
            *v.glob('*.v'),
            adi,
            *t.glob('*.sv'),
            pathlib.Path(__file__).resolve(),
            root / 'gateware/clocking/vcxo/pl_io_vcxo_cdc_constr.xdc',
        ]
    }
    if sha(axi) != expected:
        raise RuntimeError('external AXI file changed during simulation')
    hashes[filename] = expected
    summary = {
        'results': results,
        'hashes': hashes,
        'boundary': 'digital RTL simulation; simulation PLL model and explicit reference fixture initialization; no physical CDC/MTBF/STA/board proof',
    }
    (out / 'summary.json').write_text(json.dumps(summary, indent=2) + '\n')
    print(
        json.dumps(
            {'cases': len(results), 'all_okay': all(r['okay'] for r in results), 'out': str(out)},
            indent=2,
        )
    )


if __name__ == '__main__':
    main()
