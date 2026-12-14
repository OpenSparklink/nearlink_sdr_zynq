#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""Check production DMA descriptors, CQ ownership and control-register contracts."""

import argparse, json, os, re
from pathlib import Path
from tempfile import TemporaryDirectory
import subprocess, sys

sys.dont_write_bytecode = True
HERE = Path(__file__).resolve().parent
REPO = HERE.parents[4]
DRIVER = REPO / 'platforms/e310/linux/pl_io-driver'


def extract(source, name):
    # Select top-level static definitions in kernel or user-space brace style;
    # fail if a prototype/call is mistaken for a definition.
    matches = list(
        re.finditer(
            r'^static\s+[^;{}=]*?\b' + re.escape(name) + r'\s*\([^;{}]*?\)\s*\{', source, re.M
        )
    )
    if len(matches) != 1:
        raise ValueError(f'{name}: expected one definition, got {len(matches)}')
    start = matches[0].start()
    closing = re.search(r'^}\s*$', source[matches[0].end() :], re.M)
    if closing is None:
        raise ValueError(f'{name}: no standalone closing brace')
    end = matches[0].end() + closing.end()
    return source[start:end].rstrip()


def io_register_map_checks(source):
    """RETAINED addendum section 2: base, width and overlap with existing registers."""
    expected = {
        'END_SESSION': (0x088, 4),
        'TIME_WORDS': (0x180, 40),
        'TRANSPORT_REVISION': (0x1B8, 4),
        'RECEIVE_STATE': (0x1BC, 4),
        'STOP_SW_COMMIT': (0x210, 4),
        'STOP_SW_FREEZE': (0x214, 4),
        'STOP_SW_DRAIN': (0x218, 4),
        'STOP_SW_CLEAR': (0x21C, 4),
        'STOP_SW_COMPLETION': (0x220, 4),
        'STOP_SW_FAULT': (0x224, 4),
        'SELF_MASK_TAIL': (0x2AC, 4),
    }
    uapi = (DRIVER.parent / 'uapi/sle_io_uapi.h').read_text()
    registers = dict(re.findall(r'\b(SLIO_(?:K|REG)_\w+)\s*=\s*(0x[0-9a-f]+)', source + uapi))
    # Existing aggregate definitions own their entire byte span, not just base.
    widths = {
        'K_SESSION': 8,
        'K_EPOCH': 8,
        'REG_INSTANCE': 16,
        'REG_BUILD': 32,
        'REG_IMPLEMENTED': 16,
    }
    widths.update({'K_' + key: size for key, (_, size) in expected.items()})
    occupied = {}
    for name, value in registers.items():
        offset = int(value, 16)
        assert offset % 4 == 0, name
        for word in range(offset, offset + widths.get(name[5:], 4), 4):
            assert word not in occupied, (name, occupied.get(word), hex(word))
            occupied[word] = name
    for name, (offset, _) in expected.items():
        assert int(registers['SLIO_K_' + name], 16) == offset, name
    assert all(word not in occupied for word in range(0x1A8, 0x1B8, 4))
    assert all(word not in occupied for word in (0x060, 0x064, 0x068, 0x074, 0x0DC, 0x1000, 0x2000))
    assert occupied[0x1BC] == 'SLIO_K_RECEIVE_STATE'
    print(
        'PASS RETAINED register offsets/widths, reserved compact-map words and no existing-map collision'
    )


def production_static_checks():
    """Audit the complete RX MMIO caller set and the HP1-only admission fences."""
    source = (DRIVER / 'sle_pl_io_rx.c').read_text()
    names = re.findall(r'^static\s+[^;{}=]*?\b(pl_io_\w+)\s*\([^;{}]*?\)\s*\{', source, re.M)
    bodies = {name: extract(source, name) for name in names}
    assert not re.search(
        r'\b(?:dma_map_single|request_irq|pl_io_record_read|pl_io_submit_locked)\b', source
    )
    compact = lambda name: re.sub(r'\s+', ' ', re.sub(r'/\*.*?\*/', '', bodies[name], flags=re.S))
    probe = compact('pl_io_probe')
    assert 'of_property_read_bool(pdev->dev.of_node, "sle,production-rx")' in probe
    assert probe.index('!rx->production_rx') < probe.index('request_mem_region(')
    assert 'of_property_read_bool(pdev->dev.of_node, "sle,production-tx")' in probe
    assert probe.index('pl_io_probe_image(rx)') < probe.index('slio_probe(pdev, rx)')
    image = compact('pl_io_probe_image')
    assert image.index('HC_ID') < image.index('HC_VERSION') < image.index('HC_BUSY')
    assert 'if (!pl_io_image_matches(rx, capabilities))' in image and 'return -ENODEV;' in image
    # Production topology must be selected and identified before it is exposed.
    assert 'ret = slio_probe(pdev, rx); if (ret) goto unmap_transport;' in probe
    assert 'ret = slio_dma_probe(rx); if (ret)' in probe
    assert probe.index('slio_dma_probe(rx)') < probe.index('pl_io_stop_locked(rx)')
    dma = (DRIVER / 'pl_io_dma.h').read_text()
    assert 'dma_enable' not in source + dma
    assert 'sle,dma-hp1' in dma and 'dma_alloc_coherent' in dma
    core = (DRIVER / 'pl_io_core.h').read_text()
    assert '"sle-io"' in source and '.name = "sle-io"' in core
    assert 'BIT(SLIO_CAP_MMIO) | BIT(SLIO_CAP_DMA_OBJECTS)' in core
    assert probe.index('slio_probe(pdev, rx)') < probe.index('pl_io_stop_locked(rx)')
    assert probe.index('pl_io_stop_locked(rx)') < probe.index('misc_register(&rx->misc)')
    ioctl = bodies['pl_io_ioctl']
    admission = ioctl.split('mutex_lock(&rx->mutex)', 1)[0]
    for operation in ('PL_IO_ALLOC', 'PL_IO_START', 'PL_IO_SUBMIT', 'PL_IO_FREE', 'PL_IO_INFO'):
        assert 'cmd == ' + operation in admission and 'return -EOPNOTSUPP' in admission
    refused = ioctl.split('switch (cmd) {', 1)[1].split('ret = -EOPNOTSUPP;', 1)[0]
    assert 'case PL_IO_INJECT:' in refused
    stop = compact('pl_io_stop_locked')
    assert stop.index('HC_STOP') < stop.index('HC_FLUSH') < stop.index('rx->stop_proven = true')
    start = compact('pl_io_phy_start2_locked')
    assert start.index('!rx->stop_proven') < start.index('HC_INIT')
    assert 'HC_START' not in start and 'pl_io_alloc_locked' not in start
    for name in ('pl_io_core.h', 'pl_io_phy_tx.h', 'pl_io_transport.h', 'pl_io_security.h'):
        text = (DRIVER / name).read_text()
        assert not re.search(r'\bpl_io_(?:read|write)\(rx,|rx->base\b', text), name

    def constant(text, name):
        value = (
            re.search(r'^#define ' + name + r' (.+)$', text, re.M)
            .group(1)
            .strip('()')
            .replace('u', '')
            .replace('U', '')
        )
        terms = value.split('<<')
        return int(terms[0], 0) if len(terms) == 1 else int(terms[0], 0) << int(terms[1], 0)

    private = (DRIVER / 'pl_io_control.h').read_text()
    canonical = (REPO / 'verification/fpga/pl_io/control/pl_io_control_regs.h').read_text()
    pairs = {
        'HEALTH': 'HEALTH',
        'HEALTH_LIMIT': 'HEALTH_LIMIT',
        'TEST': 'TEST',
        'ID': 'ID',
        'VERSION': 'VERSION',
        'BUSY': 'MAILBOX',
        'ACK': 'ACK',
        'COMMAND': 'COMMAND',
        'EPOCH_LO': 'EPOCH_LO',
        'EPOCH_HI': 'EPOCH_HI',
        'FLAGS': 'FLAGS',
        'STATUS': 'STATE',
        'MONITORS': 'MONITORS',
        'ANCHOR_LO': 'BASE_LO',
        'ANCHOR_HI': 'BASE_HI',
        'ANCHORED': 'ANCHORED',
        'SAMPLES_LO': 'SAMPLES_LO',
        'SAMPLES_HI': 'SAMPLES_HI',
        'OBS_PAIRS_LO': 'OBS_PAIRS_LO',
        'OBS_PAIRS_HI': 'OBS_PAIRS_HI',
        'OBS_CLOCKS_LO': 'OBS_CLOCKS_LO',
        'OBS_CLOCKS_HI': 'OBS_CLOCKS_HI',
        'OBS_FLAGS': 'OBS_FLAGS',
        'CURRENT_LO': 'SNAP_EPOCH_LO',
        'CURRENT_HI': 'SNAP_EPOCH_HI',
        'ID_VALUE': 'ID_VALUE',
        'VERSION_VALUE': 'VERSION_VALUE',
        'INIT': 'INIT',
        'STOP': 'STOP_CAPTURE',
        'FLUSH': 'FLUSH',
        'PHY_ENABLE': 'PHY_ENABLE',
        'PHY_ENABLED': 'PHY_ENABLED',
        'IRQ_CAPABLE': 'IRQ_CAPABLE',
        'IRQ_STATUS': 'IRQ_STATUS',
        'IRQ_MASK': 'IRQ_MASK',
        'IRQ_CLEAR': 'IRQ_CLEAR',
        'SNAPSHOT': 'SNAPSHOT',
        'ENABLED': 'CAPTURE_ENABLED',
        'EPOCH_VALID': 'EPOCH_VALID',
        'FAULT': 'FAULT',
        'RESET': 'CPACK_RESET',
        'PROFILE': 'PROFILE_VALID',
        'ALIGNED': 'ALIGNED',
        'SLOTS': 'SLOT_MASK',
        'SEQUENCE_MAX': 'SEQ_MAX',
    }
    for left, right in pairs.items():
        assert constant(private, 'HC_' + left) == constant(canonical, 'PL_IO_CTRL_' + right), (
            left,
            right,
        )

    print('PASS production topology, PHY ownership fences and register constants')


def tool_checks():
    driver = REPO / 'platforms/e310/linux/pl_io-driver'
    cli = (REPO / 'platforms/e310/runtime/pl_probe_cli.rs').read_text()
    node = re.search(r'\.name = "([^"]+)"', (driver / 'pl_io_core.h').read_text())
    assert node and node[1] == 'sle-io' and f'c"/dev/{node[1]}"' in cli
    for check in ('legacy-retained-reject', 'diagnostic-disabled'):
        assert check in cli
    source = (driver / 'sle_pl_io_rx.c').read_text()
    source = source[source.index('struct pl_io_info {') : source.index('struct pl_io_rx {')]
    source += (driver / 'pl_io_phy_tx.h').read_text()
    mirror = (REPO / 'platforms/e310/linux/uapi/pl_io_uapi.h').read_text()

    def abi_definitions(text):
        text = re.sub(r'/\*.*?\*/', '', text, flags=re.S)
        declarations = re.findall(r'^struct pl_io_\w+ \{.*?^\};', text, re.M | re.S)
        macros = re.findall(r'^#define PL_IO_.*(?:\\\n[^\n]*)*', text, re.M)
        return sorted(''.join(definition.split()) for definition in declarations + macros)

    assert abi_definitions(source) == abi_definitions(mirror), 'UAPI mirror drift'
    print("PASS UAPI mirror and sle_io_probe CLI device and refusal modes")


def compile_test(out, name, source, include, link=()):
    binary = out / name
    subprocess.run(
        [
            'cc',
            '-std=gnu11',
            '-Wall',
            '-Wextra',
            '-Werror',
            '-x',
            'c',
            *['-I' + str(path) for path in include],
            source,
            '-x',
            'none',
            *link,
            '-o',
            binary,
        ],
        check=True,
    )
    return binary


def driver_checks(out, exchange):
    core = (DRIVER / 'pl_io_core.h').read_text()
    io_register_map_checks(core)
    transport = (DRIVER / 'pl_io_transport.h').read_text()
    # Only GPL source enters this header. Skip the kernel MMIO shims.
    pure = core[: core.index('/* The host wire-contract')]
    pure += core[core.index('/* RETAINED pure lifecycle') : core.index('/* The reason the driver')]
    pure += transport[: transport.index('#ifdef __KERNEL__')]
    for kind, words in [('context', 8), ('frame', 4), ('event', 10)]:
        function = extract(transport, f'slio_transport_{kind}_encode')
        assert f'u32 w[{words}]' in function
        pure += function + '\n'
    (out / 'driver-functions.h').write_text(pure)
    dma = (DRIVER / 'pl_io_dma.h').read_text()
    owner = (DRIVER / 'sle_pl_io_rx.c').read_text()
    members = owner[owner.index('void *dma_cpu;') : owner.index('void __iomem *io;')]
    (out / 'dma-fields.h').write_text(members)
    (out / 'dma-functions.h').write_text(
        dma[: dma.index('static int slio_transport_fetch')]
        + extract(core, 'slio_retained_quarantined')
        + '\n'
        + '\n'.join(extract(dma, f'slio_dma_{name}') for name in ('pending', 'drain_cq', 'enqueue'))
    )
    driver = compile_test(
        out, 'driver-validation', HERE / 'retained_vectors.h', [out, DRIVER.parent / 'uapi']
    )
    subprocess.run([driver, exchange], check=True)


def runtime_checks(out, exchange, library):
    if library:
        link = [library, '-Wl,--gc-sections', '-lm']
    else:
        sys.path.insert(0, str(REPO / 'build-support/software/sle-stack'))
        from rust_support import rust_link

        link = rust_link(REPO)
    runtime = compile_test(
        out,
        'runtime-validation',
        HERE / 'host_cases.c.inc',
        [REPO / 'platforms/e310/runtime'],
        link,
    )
    subprocess.run([runtime, exchange], check=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--out', type=Path, help='retain binaries in a new directory')
    parser.add_argument(
        '--runtime-lib',
        type=Path,
        default=os.getenv('SLE_PHY_ARCHIVE'),
        help='prebuilt host libsle_codec_ffi.a',
    )
    parser.add_argument(
        '--radio-plan', action='store_true', help='only check radio ABI and requests'
    )
    args = parser.parse_args()
    if args.runtime_lib and not args.runtime_lib.is_file():
        parser.error('--runtime-lib requires a host static archive')
    with TemporaryDirectory() as tmp:
        out = args.out.resolve() if args.out else Path(tmp) / 'checks'
        out.mkdir(parents=True, exist_ok=False)
        radio = compile_test(
            out, 'radio-plan', HERE / 'test_radio_plan.c', [DRIVER, DRIVER.parent / 'uapi']
        )
        subprocess.run([radio], check=True)
        if args.radio_plan:
            return
        production_static_checks()
        tool_checks()
        exchange = out / 'driver-output.bin'
        driver_checks(out, exchange)
        runtime_checks(out, exchange, args.runtime_lib)
        (out / 'result.json').write_text(
            json.dumps({'result': 'PASS', 'bytes': exchange.stat().st_size}) + '\n'
        )


if __name__ == '__main__':
    main()
