#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""Minimally edit the exact proven DTB, verify every unrelated node/property."""

import argparse
import hashlib
import json
from pathlib import Path
import struct

DMA = '/fpga-axi/dma-controller@7c400000'
ADC = '/fpga-axi/cf-ad9361-lpc@79020000'
PROVEN_SHA = 'df9043e312f8d4ba40b14bf9934db757b67ffa06469af4b17bcd70b329a45ab1'
PRODUCTION = '/fpga-axi/sle-rx@43c10000'
TX = '/fpga-axi/dma-controller@7c420000'
DDS = '/fpga-axi/cf-ad9361-dds-core-lpc@79024000'
GIC = '/axi/interrupt-controller@f8f01000'
IRQ_ROUTES = {
    'io_v1': {'ps_index': 13, 'gic_spi': 57, 'trigger': 'level_high'},
    'control': {'ps_index': 12, 'gic_spi': 56, 'trigger': 'level_high'},
}
DMA_CONTRACT = {
    'port': 'S_AXI_HP1',
    'protocol': 'AXI3',
    'data_width': 64,
    'clock': 'clk_fpga_0',
    'interconnect': 'direct',
    'abi': '0x00010000',
    'ring_bytes': 73728,
}


def production_binding(path):
    """Validate the two-window production owner against the integration manifest."""
    manifest = json.loads(path.read_text())
    if manifest.get('board') != 'e310':
        raise ValueError('expected an e310 integration manifest')
    if manifest.get('transport_revision') != 0x800 or not manifest.get('io_v1'):
        raise ValueError('unsupported IO transport')
    if manifest['io_v1'].get('irq') != IRQ_ROUTES:
        raise ValueError('production integration lacks matching IRQ routing')
    if manifest['io_v1'].get('dma') != DMA_CONTRACT:
        raise ValueError('production integration lacks matching HP1 DMA contract')
    if manifest.get('production_rx', {}).get('record_capture') != 0:
        raise ValueError('production integration must have RECORD_CAPTURE=0')
    if manifest.get('production_tx', {}).get('tx_dma_present') != 0 or not manifest.get('phy_tx'):
        raise ValueError('production TX requires a full PHY TX image without TX DMA')
    caps = manifest.get('image_capabilities', {})
    expected = {
        'register': '0x43c10008',
        'no_record_capture_bit': 1,
        'no_tx_dma_bit': 2,
        'hc_irq_bit': 16,
        'constant_value': 6 | (1 << 16),
    }
    features = manifest.get('experimental_frame_interface', {})
    if 'ft2_rx' in features or 'factory_1m' in features:
        raise ValueError('retired passive receiver')
    if 'unbound_rx' in features and (
        'connected_gfsk' not in features
        or features['unbound_rx']
        != {
            'adc_hz': 16_000_000,
            'symbol_rates': [2_000_000, 4_000_000],
            'frame_command': 'PHY_READ',
            'mode_readback': 'HC_STATUS[22:20]',
        }
    ):
        raise ValueError('invalid unbound GFSK profile')
    if 'connected_gfsk' in features:
        expected.update(
            multirate_rx_bit=3,
            rx_permitted_bit=4,
            multirate_link_bit=5,
            phy_reconfig_bit=12,
            ft1_a2_16_bit=15,
        )
        expected['constant_value'] |= (1 << 3) | (1 << 5) | (1 << 12) | (1 << 15)
    if 'access_16m' in features:
        if 'connected_gfsk' not in features or features['access_16m'] != {
            'mode': 3,
            'mode_readback': 'HC_STATUS[22:20]',
            'raw_sample_hz': 16_000_000,
            'symbol_rate': 1_000_000,
        }:
            raise ValueError('invalid 16 MS/s digital access profile')
        expected['access_16m_bit'] = 6
        expected['constant_value'] |= 64
    if 'ft2_link' in features:
        link = features['ft2_link']
        if not (
            'access_16m' in features
            and manifest.get('aes8_source')
            and link.get('mode') == 4
            and link.get('active') is True
            and link.get('rx_mcs') == [6, 8]
        ):
            raise ValueError('FT2 link requires secure multirate E310 and active START2 mode 4')
        expected.update(
            ft2_link_bit=8,
            ft2_extended_bit=10,
            ft2_multirate_bit=11,
            ft2_rx_mcs8_bit=13,
            ft2_rx_no_data_pilot_bit=14,
        )
        expected['constant_value'] |= (1 << 8) | (0x1F << 10)
    if caps != expected:
        raise ValueError('production integration lacks matching image capabilities')
    return manifest


def add_radio_binding(tree, expected, manifest, owner):
    if not manifest or not manifest.get('timed_fastlock'):
        return {}
    radios = [
        path
        for path, props in expected.items()
        if set(bytes.fromhex(props.get('compatible', '')).split(b'\0'))
        & {b'adi,ad9361', b'adi,ad9364'}
    ]
    if len(radios) != 1 or manifest.get('board') != 'e310':
        raise RuntimeError('timed Fastlock requires one existing E310 AD9361 node')
    edits = {
        radios[0]: ('adi,rx-fastlock-pincontrol-enable', 'adi,tx-fastlock-pincontrol-enable'),
        owner: ('sle,timed-fastlock',),
    }
    for node, names in edits.items():
        for name in names:
            if name in expected[node]:
                raise RuntimeError('timed Fastlock property already present: ' + name)
            tree.setprop(tree.path_offset(node), name, b'')
            expected[node][name] = ''
    return edits


def remove_provider(tree, expected, node):
    """Remove a provider and reject residual paths/phandles, including unknown bindings."""
    before = inventory(tree)
    removed = {p: v for p, v in before.items() if p == node or p.startswith(node + '/')}
    handles = {
        bytes.fromhex(v[n])
        for v in removed.values()
        for n in ('phandle', 'linux,phandle')
        if n in v
    }
    providers = {bytes.fromhex(v['phandle']): v for v in before.values() if 'phandle' in v}
    for path in removed:
        expected.pop(path, None)
    for path in ('/__symbols__', '/aliases'):
        for name, value in list(expected.get(path, {}).items()):
            data = bytes.fromhex(value).rstrip(b'\0')
            if data == node.encode() or data.startswith(node.encode() + b'/'):
                tree.delprop(tree.path_offset(path), name)
                del expected[path][name]
    arrays = {
        'dmas': '#dma-cells',
        'clocks': '#clock-cells',
        'resets': '#reset-cells',
        'phys': '#phy-cells',
        'power-domains': '#power-domain-cells',
        'iommus': '#iommu-cells',
        'interrupts-extended': '#interrupt-cells',
        'pwms': '#pwm-cells',
    }
    # These cells are numeric payloads, never phandle references. In particular
    # IRQ 28 and clock argument 28 are not TX DMA phandle 28.
    numeric = {'reg', 'ranges', 'dma-ranges', 'interrupts', 'phandle', 'linux,phandle'}
    for path, values in expected.items():
        for name, value in values.items():
            data = bytes.fromhex(value)
            if node.encode() in data:
                raise ValueError('remaining DMA path reference: ' + path + '/' + name)
            cells = [data[i : i + 4] for i in range(0, len(data), 4)]
            kind = '#gpio-cells' if name.endswith('-gpios') or name == 'gpios' else arrays.get(name)
            if kind:
                offset = 0
                while offset < len(cells):
                    provider = cells[offset]
                    if provider == b'\0' * 4:  # Empty phandle-list entry has no arguments.
                        offset += 1
                        continue
                    if provider in handles:
                        raise ValueError('remaining DMA consumer: ' + path + '/' + name)
                    if provider not in providers or kind not in providers[provider]:
                        raise ValueError('unknown reference provider: ' + path + '/' + name)
                    offset += 1 + int(providers[provider][kind], 16)
                if offset != len(cells) or len(data) % 4:
                    raise ValueError('malformed reference: ' + path + '/' + name)
            elif name not in numeric and any(c in handles for c in cells):
                raise ValueError('possible dangling DMA phandle: ' + path + '/' + name)
    tree.del_node(tree.path_offset(node))


def install_production_owner(tree, expected, manifest):
    """Detach both IIO consumers and replace the DMA providers with one owner."""
    for provider, consumer, base, core in (
        (DMA, ADC, 0x7C400000, 'decimation'),
        (TX, DDS, 0x7C420000, 'interpolation'),
    ):
        dma = expected[provider]
        if dma['reg'] != struct.pack('>II', base, 0x10000).hex():
            raise ValueError('unexpected DMA resource: ' + provider)
        if expected[consumer].get('dmas') != dma['phandle'] + '00000000':
            raise ValueError('unexpected DMA consumer: ' + consumer)
        for name in ('dmas', 'dma-names', f'adi,axi-{core}-core-available'):
            tree.delprop(tree.path_offset(consumer), name)
            del expected[consumer][name]

    props = dict(expected[DMA])
    del props['#dma-cells']
    for name in ('phandle', 'linux,phandle'):
        props.pop(name, None)
    io = manifest['io_v1']
    if io['base_experimental'] != '0x43c40000' or io['aperture'] != '0x4000':
        raise ValueError('unexpected IO v1 resource in integration')
    props['compatible'] = b'sle,phy-frame\0'.hex()
    props['reg'] = struct.pack('>IIII', 0x43C10000, 0x1000, 0x43C40000, 0x4000).hex()
    props['reg-names'] = b'control\0io\0'.hex()
    parent = props.get('interrupt-parent')
    if parent is None:
        parent = expected['/fpga-axi'].get(
            'interrupt-parent', expected['/'].get('interrupt-parent')
        )
    if parent is None or parent != expected.get(GIC, {}).get('phandle'):
        raise ValueError('production interrupt parent must be the Zynq GIC')
    props['interrupts'] = struct.pack('>IIIIII', 0, 57, 4, 0, 56, 4).hex()
    props['interrupt-names'] = b'io\0control\0'.hex()
    props['sle,irq-f2p'] = ''
    if io.get('dma') != DMA_CONTRACT:
        raise ValueError('production integration lacks matching HP1 DMA contract')
    if 'dma-coherent' in props:
        raise ValueError('HP1 DMA is noncoherent')
    props['sle,dma-hp1'] = ''
    props['sle,production-rx'] = ''
    props['sle,production-tx'] = ''
    if 'ft2_link' in manifest.get('experimental_frame_interface', {}):
        props['sle,ft2-link'] = ''
    expected[PRODUCTION] = props
    remove_provider(tree, expected, DMA)
    remove_provider(tree, expected, TX)
    offset = tree.add_subnode(tree.path_offset('/fpga-axi'), PRODUCTION.rsplit('/', 1)[1])
    for name, value in props.items():
        tree.setprop(offset, name, bytes.fromhex(value))


def inventory(fdt):
    import libfdt

    result = {}

    def visit(offset, path):
        props = {}
        prop = fdt.first_property_offset(offset, quiet=(libfdt.NOTFOUND,))
        while prop >= 0:
            value = fdt.get_property_by_offset(prop)
            props[value.name] = bytes(value).hex()
            prop = fdt.next_property_offset(prop, quiet=(libfdt.NOTFOUND,))
        result[path] = props
        child = fdt.first_subnode(offset, quiet=(libfdt.NOTFOUND,))
        while child >= 0:
            name = fdt.get_name(child)
            visit(child, path.rstrip('/') + '/' + name)
            child = fdt.next_subnode(child, quiet=(libfdt.NOTFOUND,))

    visit(0, '/')
    return result


def production_tree(raw, manifest):
    """Bind the pinned 6.18 PS tree to the routed PL, checking every other property."""
    import libfdt

    if hashlib.sha256(raw).hexdigest() != PROVEN_SHA:
        raise ValueError('not the verified E310 LTS base DTB')
    fdt = libfdt.Fdt(bytearray(raw))
    fdt.resize(len(raw) + 8192)
    expected = inventory(fdt)
    phy = '/axi/spi@e0006000/ad9361-phy@0'
    clock = expected['/axi/slcr@f8000000/clkc@100']
    names = bytes.fromhex(clock['clock-output-names']).split(b'\0')
    if expected[DMA]['clocks'] != clock['phandle'] + '0000000f' or names[15] != b'fclk0':
        raise ValueError('PL owner requires FCLK0')

    def put(node, key, value):
        value = value.encode() + b'\0'
        fdt.setprop(fdt.path_offset(node), key, value)
        expected[node][key] = value.hex()

    # Avoid the Zynq QSPI controller's quad transfer with 4-byte read opcodes.
    flash = '/axi/spi@e000d000/flash@0'
    fdt.setprop_u32(fdt.path_offset(flash), 'spi-rx-bus-width', 1)
    expected[flash]['spi-rx-bus-width'] = struct.pack('>I', 1).hex()

    # Match the existing 2R2T boot fixup without writing to a stale /amba path.
    put(phy, 'compatible', 'adi,ad9361')
    # The project owns the VCXO. The generic DAC driver would program it at probe.
    put('/fpga-axi/mp5660@43c00000', 'status', 'disabled')
    for index, node in enumerate((phy, '/axi/adc@f8007100', DDS, ADC)):
        if node not in expected:
            raise ValueError('missing IIO device ' + node)
        put('/aliases', f'iio{index}', node)
    install_production_owner(fdt, expected, manifest)
    add_radio_binding(fdt, expected, manifest, PRODUCTION)
    fdt.pack()
    if inventory(fdt) != expected:
        raise RuntimeError('unrelated DT properties changed')
    return bytes(fdt.as_bytearray())


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument('--base', type=Path, required=True)
    ap.add_argument('--out', type=Path, required=True)
    ap.add_argument('--integration', type=Path, required=True)
    args = ap.parse_args()
    try:
        import libfdt
    except ImportError as exc:
        ap.error(f'python-libfdt is required: {exc}')
    manifest = production_binding(args.integration)
    if args.out.exists():
        ap.error('output directory must be new')
    raw = args.base.read_bytes()
    before = inventory(libfdt.Fdt(raw))
    data = production_tree(raw, manifest)
    after = inventory(libfdt.Fdt(data))
    args.out.mkdir(parents=True)
    candidate = args.out / 'pl_io-record-candidate.dtb'
    candidate.write_bytes(data)
    result = {
        'base': str(args.base.resolve()),
        'base_sha256': PROVEN_SHA,
        'candidate': str(candidate.resolve()),
        'sha256': hashlib.sha256(candidate.read_bytes()).hexdigest(),
        'node_count_before': len(before),
        'node_count_after': len(after),
        'all_non_target_properties_equal': True,
        'scope': 'Exact proven-base minimal DT edit; address map and new binding still require candidate PL and board validation',
        'before': before,
        'after': after,
    }
    result.update(
        production_rx=True,
        production_tx=True,
        integration_sha256=hashlib.sha256(args.integration.read_bytes()).hexdigest(),
    )
    (args.out / 'dt-manifest.json').write_text(json.dumps(result, indent=2) + '\n')
    print(candidate)


if __name__ == '__main__':
    main()
