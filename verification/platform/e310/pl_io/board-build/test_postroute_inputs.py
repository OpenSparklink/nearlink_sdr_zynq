#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""Offline checks for board build provenance and the production IRQ contract."""

import copy
import hashlib
import importlib.util
import json
from pathlib import Path
import struct
import sys
import tempfile
import unittest
import libfdt

sys.dont_write_bytecode = True
SUPPORT = Path(__file__).resolve().parents[5] / 'build-support/fpga/pl_io'
sys.path.insert(0, str(SUPPORT / 'board-build'))
from integrate import DMA_CONTRACT, IRQ_ROUTES, image_capabilities, io_build_target
from run import ROOT, sha, postroute_generated_inputs, checked_prepared_identity

dt_spec = importlib.util.spec_from_file_location(
    'prepare_dt', SUPPORT / 'board-driver/prepare_dt.py'
)
dt = importlib.util.module_from_spec(dt_spec)
dt_spec.loader.exec_module(dt)


class Checks(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='pl_io-postroute-input-test-')
        self.root = Path(self.temp.name)
        self.source = self.root / 'results'
        self.source.mkdir()
        self.rel = 'ipcache/0/0/003416dacca772f1/stats.txt'
        p = self.source / self.rel
        p.parent.mkdir(parents=True)
        p.write_text('NumberHits:1\nTimestamp: before\n')
        self.before = sha(p)
        (self.source / 'source-inputs.json').write_text(json.dumps({self.rel: self.before}))
        p.write_text('NumberHits:2\nTimestamp: after\n')
        self.record = self.root / 'results-manifest.json'
        self.record.write_text(json.dumps({self.rel: sha(p)}))
        self.review = dict(
            schema=1,
            source_results=str(self.source),
            source_inputs_sha256=sha(self.source / 'source-inputs.json'),
            files={
                self.rel: dict(
                    input_sha256=self.before, output_sha256=sha(p), reason='generated stats'
                )
            },
        )
        self.path = self.root / 'review.json'

    def tearDown(self):
        self.temp.cleanup()

    def check(self, review=None):
        self.path.write_text(json.dumps(self.review if review is None else review))
        return postroute_generated_inputs(self.source, self.record, self.path)

    def test_drift_requires_explicit_review(self):
        with self.assertRaisesRegex(ValueError, 'input drift'):
            postroute_generated_inputs(self.source, self.record, None)
        self.assertEqual(self.check()['review'], self.review)

    def test_identity_set_and_hash_must_match(self):
        for kind in ('source', 'manifest', 'missing', 'extra', 'before', 'after'):
            d = copy.deepcopy(self.review)
            if kind == 'source':
                d['source_results'] = 'wrong'
            elif kind == 'manifest':
                d['source_inputs_sha256'] = '0' * 64
            elif kind == 'missing':
                d['files'] = {}
            elif kind == 'extra':
                d['files']['extra'] = d['files'][self.rel]
            else:
                d['files'][self.rel][dict(before='input_sha256', after='output_sha256')[kind]] = (
                    '0' * 64
                )
            with self.subTest(kind=kind), self.assertRaises(ValueError):
                self.check(d)

    def test_review_cannot_exempt_hdl(self):
        p = self.source / 'library/design.v'
        p.parent.mkdir()
        p.write_text('changed HDL')
        (self.source / 'source-inputs.json').write_text(
            json.dumps({'library/design.v': self.before})
        )
        self.review.update(
            source_inputs_sha256=sha(self.source / 'source-inputs.json'),
            files={
                'library/design.v': dict(
                    input_sha256=self.before, output_sha256=sha(p), reason='not allowed'
                )
            },
        )
        with self.assertRaisesRegex(ValueError, 'not an allowed generated input'):
            self.check()

    def test_mutated_result_cannot_use_forged_review(self):
        p = self.source / self.rel
        p.write_text('changed after build')
        self.review['files'][self.rel]['output_sha256'] = sha(p)
        with self.assertRaisesRegex(ValueError, 'differs from verified'):
            self.check()

    def test_source_escape_rejected(self):
        p = self.root / 'outside'
        p.write_text('outside')
        (self.source / 'source-inputs.json').write_text(json.dumps({'../outside': sha(p)}))
        with self.assertRaisesRegex(ValueError, 'escapes source'):
            postroute_generated_inputs(self.source, self.record, None)

    def test_prepared_strategy_must_be_bound_before_build(self):
        project = self.source / 'system_project.tcl'
        project.write_text('place_design -directive ExtraNetDelay_high\n')
        target, rtl, transform = io_build_target()
        manifest = {
            'inputs': {'system_project.tcl': sha(project), target: sha(rtl)},
            'tool_contracts': {
                'build-support/fpga/pl_io/board-build/run.py': sha(SUPPORT / 'board-build/run.py')
            },
        }
        identity = hashlib.sha256(json.dumps(manifest, sort_keys=True).encode()).hexdigest()
        (self.source / 'candidate-integration.json').write_text(
            json.dumps({'io_v1': {'build_id': identity, 'manifest': manifest}})
        )
        staged = self.source / target
        staged.parent.mkdir(parents=True)
        staged.write_text(transform(rtl.read_text(), bytes.fromhex(identity)))
        checked_prepared_identity(self.source)
        project.write_text('place_design\n')
        with self.assertRaisesRegex(ValueError, 'input changed after BUILD_ID'):
            checked_prepared_identity(self.source)


class IrqChecks(unittest.TestCase):
    def setUp(self):
        self.io = {
            'base_experimental': '0x43c40000',
            'aperture': '0x4000',
            'irq': IRQ_ROUTES,
            'dma': DMA_CONTRACT.copy(),
        }

        self.manifest = {
            'board': 'e310',
            'transport_revision': 0x800,
            'io_v1': self.io,
            'image_capabilities': image_capabilities(False),
            'production_rx': {'record_capture': 0},
            'production_tx': {'tx_dma_present': 0},
            'phy_tx': True,
        }

    def test_manifest_matches_production_binding(self):
        caps = self.manifest['image_capabilities']
        self.assertEqual(caps['register'], '0x43c10008')
        self.assertEqual(caps['hc_irq_bit'], 16)
        self.assertEqual(caps['constant_value'], 0x10006)
        self.assertEqual(
            image_capabilities(True)['constant_value'], 0x1006E | (1 << 12) | (1 << 15)
        )
        self.assertEqual(image_capabilities(True, True)['constant_value'], 0x1FD6E)
        manifest = self.manifest
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / 'integration.json'
            path.write_text(json.dumps(manifest))
            self.assertEqual(dt.production_binding(path), manifest)
            path.write_text(json.dumps(manifest | {'board': 'other'}))
            with self.assertRaisesRegex(ValueError, 'e310'):
                dt.production_binding(path)
            self.io['irq'] = dict(IRQ_ROUTES, control=dict(IRQ_ROUTES['control'], gic_spi=57))
            path.write_text(json.dumps(manifest))
            with self.assertRaisesRegex(ValueError, 'IRQ routing'):
                dt.production_binding(path)
            self.io['irq'] = IRQ_ROUTES
            for field, value in DMA_CONTRACT.items():
                with self.subTest(field=field):
                    self.io['dma'][field] = None
                    path.write_text(json.dumps(manifest))
                    with self.assertRaisesRegex(ValueError, 'HP1 DMA contract'):
                        dt.production_binding(path)
                    self.io['dma'][field] = value
            del self.io['dma']
            path.write_text(json.dumps(manifest))
            with self.assertRaisesRegex(ValueError, 'HP1 DMA contract'):
                dt.production_binding(path)
            self.io['dma'] = DMA_CONTRACT.copy()
            caps['constant_value'] &= ~(1 << 16)
            path.write_text(json.dumps(manifest))
            with self.assertRaisesRegex(ValueError, 'image capabilities'):
                dt.production_binding(path)

    def test_active_ft2_without_passive_window(self):
        features = {
            'connected_gfsk': {},
            'access_16m': {
                'mode': 3,
                'mode_readback': 'HC_STATUS[22:20]',
                'raw_sample_hz': 16_000_000,
                'symbol_rate': 1_000_000,
            },
            'ft2_link': {'mode': 4, 'active': True, 'rx_mcs': [6, 8]},
        }
        self.manifest.update(
            aes8_source={'files_sha256': {'aes.v': '0' * 64}},
            experimental_frame_interface=features,
            image_capabilities=image_capabilities(True, True),
        )
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / 'integration.json'
            path.write_text(json.dumps(self.manifest))
            self.assertEqual(dt.production_binding(path), self.manifest)
            for key in ('ft2_rx', 'factory_1m'):
                features[key] = {}
                path.write_text(json.dumps(self.manifest))
                with self.subTest(key=key), self.assertRaisesRegex(ValueError, 'retired passive'):
                    dt.production_binding(path)
                del features[key]
            del self.manifest['aes8_source']
            path.write_text(json.dumps(self.manifest))
            with self.assertRaisesRegex(ValueError, 'secure multirate E310'):
                dt.production_binding(path)

    def test_bd_irq_routes(self):
        script = (ROOT / 'platforms/e310/fpga/ant/io_transport_bd.tcl').read_text()
        self.assertEqual(
            [line for line in script.splitlines() if line.startswith('ad_cpu_interrupt ')],
            [
                'ad_cpu_interrupt ps-13 mb-13 sle_io_transport/irq',
                'ad_cpu_interrupt ps-12 mb-12 sle_pl_io_rx_control/irq',
            ],
        )

    def test_bd_hp1_direct_connection(self):
        root = ROOT / 'platforms/e310/fpga/ant'
        rx = (root / 'production_rx_bd.tcl').read_text()
        self.assertIn('CONFIG.PCW_USE_S_AXI_HP1 [get_bd_cells sys_ps7]] != 0', rx)
        script = (root / 'io_transport_bd.tcl').read_text()
        for command in (
            'ad_ip_parameter sle_io_transport CONFIG.DMA_MASTER 1',
            'set_property CONFIG.PCW_USE_S_AXI_HP1 {1} [get_bd_cells sys_ps7]',
            'set_property CONFIG.PCW_S_AXI_HP1_DATA_WIDTH {64} [get_bd_cells sys_ps7]',
            'ad_connect sys_cpu_clk sys_ps7/S_AXI_HP1_ACLK',
            'connect_bd_intf_net [get_bd_intf_pins sle_io_transport/M_AXI_DMA] '
            '[get_bd_intf_pins sys_ps7/S_AXI_HP1]',
            'assign_bd_address -target_address_space /sle_io_transport/M_AXI_DMA '
            '[get_bd_addr_segs sys_ps7/S_AXI_HP1/HP1_DDR_LOWOCM] -force',
            'foreach cell {axi_ad9361_adc_dma axi_ad9361_dac_dma cpack upack axi_hp1_interconnect}',
            '[lsort [get_bd_intf_pins -of_objects $dma_net]] ne [lsort [concat $dma_pin $hp1_pin]]',
            '$hp1_clk ne $dma_clk',
        ):
            self.assertIn(command, script)
            self.assertLess(script.index(command), script.index('validate_bd_design'))
        self.assertNotRegex(
            script, r'\b(?:ad_ip_instance|create_bd_cell)\b[^\n]*(?:smartconnect|axi_interconnect)'
        )
        package = (root / 'package_io_transport.tcl').read_text()
        self.assertIn('PROTOCOL AXI3 DATA_WIDTH 64 ID_WIDTH 1 ADDR_WIDTH 32', package)
        self.assertIn('set_property value ${busname}:M_AXI_DMA $cp', package)

    def test_dtb_irq_properties_and_parent(self):
        for parent, dangling in ((None, None), (1, None), (2, None), (1, 26), (1, 28)):
            with self.subTest(parent=parent, dangling=dangling):
                tree = libfdt.Fdt.create_empty_tree(4096)
                tree.setprop_u32(0, 'interrupt-parent', 1)
                tree.add_subnode(0, 'axi')
                gic = tree.add_subnode(tree.path_offset('/axi'), dt.GIC.rsplit('/', 1)[1])
                tree.setprop_u32(gic, 'phandle', 1)
                bus = tree.add_subnode(0, 'fpga-axi')
                for provider, consumer, base, phandle, core in (
                    (dt.TX, dt.DDS, 0x7C420000, 28, 'interpolation'),
                    (dt.DMA, dt.ADC, 0x7C400000, 26, 'decimation'),
                ):
                    dev = tree.add_subnode(bus, consumer.rsplit('/', 1)[1])
                    tree.setprop(dev, 'dmas', struct.pack('>II', phandle, 0))
                    tree.setprop(dev, 'dma-names', b'channel\0')
                    tree.setprop(dev, f'adi,axi-{core}-core-available', b'')
                    dma = tree.add_subnode(bus, provider.rsplit('/', 1)[1])
                    tree.setprop(dma, 'reg', struct.pack('>II', base, 0x10000))
                    tree.setprop_u32(dma, 'phandle', phandle)
                    tree.setprop_u32(dma, '#dma-cells', 1)
                    tree.setprop(dma, 'interrupts', struct.pack('>III', 0, 57, 4))
                if parent is not None:
                    tree.setprop_u32(dma, 'interrupt-parent', parent)
                if dangling:
                    tree.setprop_u32(0, 'unexpected-provider', dangling)
                    with self.assertRaisesRegex(ValueError, 'dangling DMA phandle'):
                        dt.install_production_owner(tree, dt.inventory(tree), self.manifest)
                    continue
                before = dt.inventory(tree)
                expected = copy.deepcopy(before)
                if parent == 2:
                    with self.assertRaisesRegex(ValueError, 'Zynq GIC'):
                        dt.install_production_owner(tree, expected, self.manifest)
                    continue
                dt.install_production_owner(tree, expected, self.manifest)
                after = dt.inventory(tree)
                self.assertEqual(after, expected)
                owner = after.pop(dt.PRODUCTION)
                self.assertEqual(
                    owner['interrupts'], struct.pack('>IIIIII', 0, 57, 4, 0, 56, 4).hex()
                )
                self.assertEqual(owner['interrupt-names'], b'io\0control\0'.hex())
                self.assertEqual(owner['sle,irq-f2p'], '')
                self.assertEqual(owner['sle,dma-hp1'], '')
                self.assertNotIn('dma-coherent', owner)
                self.assertEqual(
                    owner.get('interrupt-parent'), None if parent is None else '00000001'
                )
                self.assertEqual(owner['compatible'], b'sle,phy-frame\0'.hex())
                self.assertEqual(owner['reg-names'], b'control\0io\0'.hex())
                self.assertEqual(
                    owner['reg'], struct.pack('>IIII', 0x43C10000, 0x1000, 0x43C40000, 0x4000).hex()
                )
                self.assertEqual(owner['sle,production-rx'], '')
                self.assertEqual(owner['sle,production-tx'], '')
                for key in ('#dma-cells', 'phandle', 'linux,phandle', 'sle,ft2-rx'):
                    self.assertNotIn(key, owner)
                del before[dt.DMA]
                del before[dt.TX]
                before[dt.ADC] = {}
                before[dt.DDS] = {}
                self.assertEqual(after, before)


if __name__ == '__main__':
    unittest.main()
