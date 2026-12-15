#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""Integrate real source-domain ownership control into a NEW ant candidate."""

import argparse
import hashlib
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[4]
sys.path.insert(0, str(ROOT / 'build-support/fpga/pl_io/ant'))
import board
from board import DMA_CONTRACT, IRQ_ROUTES, sha
from prepare import PRODUCTION_GUARD, omit_bd_commands, replace_once

RX_RTL = (
    'sle_phy_lag1.v',
    'sle_phy_fm_discriminator.v',
    'sle_phy_ft1_rx_config.v',
    'sle_phy_rx_publish_arbiter.v',
    'sle_phy_rx_group_aggregate.v',
    'sle_phy_frame_rx.v',
    'sle_phy_rx_frame_chain.v',
    'sle_phy_rx_slot_owner.v',
    'sle_phy_rx_observation.v',
    'sle_phy_rx_payload_store.v',
    'sle_phy_rx_frame_queue.v',
)
FT2_LINK_RX_RTL = (
    'sle_phy_ft2_sync.v',
    'sle_phy_ft2_front.v',
    'sle_phy_ft2_capture_score.v',
    'sle_phy_ft2_candidate_rank.v',
    'sle_phy_ft2_confirm_core.v',
    'sle_phy_ft2_timing_loop.v',
    'sle_phy_ft2_llr_pack.v',
    'sle_phy_ft2_rate_norm.v',
    'sle_phy_ft2_llr_fifo.v',
    'sle_phy_ft2_symbol_rx.v',
    'sle_phy_ft2_raw_rx.v',
    'sle_phy_ft2_capture.v',
    'sle_phy_ft2_product.v',
    'sle_phy_ft2_channel_filter.v',
    'sle_phy_ft2_cosine.v',
    'sle_phy_ft2_carrier.v',
    'sle_phy_ft2_iq_history.v',
    'sle_phy_ft2_rx.v',
    'sle_phy_ft2_rx_shared.v',
    'sle_phy_ft2_eye_phase.v',
    'sle_phy_ft2_layout.v',
    'sle_phy_polar_sc.v',
    'sle_phy_polar_rank.v',
)
FT2_TX_RTL = (
    'sle_phy_ft2_tx.v',
    'sle_phy_ft2_shape.v',
    'sle_phy_ft2_layout.v',
    'sle_phy_ft2_sync.v',
    'sle_phy_polar_rank.v',
)
TX_ROM = ('gfsk_dphase.mem', 'gfsk_sine.mem', 'gfsk_envelope.mem')


def image_capabilities(multirate_link, ft2_link=False):
    caps = {
        'register': '0x43c10008',
        'no_record_capture_bit': 1,
        'no_tx_dma_bit': 2,
        'hc_irq_bit': 16,
        'constant_value': 6 | (1 << 16),
    }
    if multirate_link:
        # START checks 3/4 for all nonzero modes. Bit 4 is a live permit.
        caps.update(
            multirate_rx_bit=3,
            rx_permitted_bit=4,
            multirate_link_bit=5,
            access_16m_bit=6,
            phy_reconfig_bit=12,
            ft1_a2_16_bit=15,
        )
        caps['constant_value'] |= (1 << 3) | (1 << 5) | (1 << 6) | (1 << 12) | (1 << 15)
    if ft2_link:
        caps.update(
            ft2_link_bit=8,
            ft2_extended_bit=10,
            ft2_multirate_bit=11,
            ft2_rx_mcs8_bit=13,
            ft2_rx_no_data_pilot_bit=14,
        )
        caps['constant_value'] |= (1 << 8) | (3 << 10) | (3 << 13)
    return caps


def omit_unused_tdd_and_tx(bd):
    """Remove the unused hierarchy from the pinned BD before Tcl creates it."""
    cells = {
        'axi_tdd',
        'axi_tdd_0',
        'logic_inv',
        'logic_or',
        'logic_or_1',
        'interp_slice',
        'tx_fir_interpolator',
        'tx_upack',
    }
    return omit_bd_commands(
        bd,
        lambda command: cells.intersection(re.findall(r'\w+', command))
        or command.startswith('set TDD_'),
        (
            'source $ad_hdl_dir/library/axi_tdd/',
            'set TDD_',
            'ad_tdd_gen_create ',
            'ad_add_interpolation_filter ',
            'ad_ip_instance ',
            'ad_connect ',
        ),
        46,
    )


class BuildIdTemplate:
    """In-memory source for the generated module, hashed before digest installation."""

    def read_text(self):
        return """// SPDX-License-Identifier: AGPL-3.0-only
module sle_io_build_id (
    output wire [255:0] value
);
  localparam [255:0] BUILD_ID = 0;
  assign value = BUILD_ID;
endmodule
"""

    def read_bytes(self):
        return self.read_text().encode()


def install_build_id(template, digest):
    return replace_once(template, 'BUILD_ID = 0;', f"BUILD_ID = 256'h{digest[::-1].hex()};")


def io_build_target():
    return 'library/sle_io_transport/sle_io_build_id.v', BuildIdTemplate(), install_build_id


def stage_io_transport(out, ft2_link, aes8_sources):
    dest = out / 'library/sle_io_transport'
    dest.mkdir()
    name, template, _ = io_build_target()
    (out / name).write_bytes(template.read_bytes())
    for name in (
        'transport',
        'mmio_read',
        'result_ring',
        'tx_bank_store',
        'event_fsm',
        'sec_snapshots',
        'time_window',
        'staging_ram',
        'coordinator',
        'retire',
        'rx_owner',
        'tx_owner',
        'context_dispatch',
        'phy_instant',
        'fastlock',
        'axi_dma',
    ):
        shutil.copy2(ROOT / 'gateware/rtl/control' / f'sle_io_{name}.v', dest)
    control = ROOT / 'gateware/rtl/control'
    for name in (
        'sle_io_sec_tx.v',
        'sle_io_security.v',
        'sle_sec_regs.v',
        'sle_sec_dispatch.v',
        'sle_sec_aes_arbiter.v',
        'sle_sec_staging.v',
        'sle_sec_subsystem.v',
    ):
        shutil.copy2(control / name, dest)
    for name in ('aes8', 'cmac', 'kdf', 'key_vault', 'p256_field', 'ecdh_p256', 'drbg', 'trng'):
        shutil.copy2(ROOT / 'gateware/rtl/phy' / f'sle_sec_{name}.v', dest)
    for source in aes8_sources:
        shutil.copy2(source, dest)
    phy = ROOT / 'gateware/rtl/phy'
    for name in (
        'sle_lmac_context_mailbox.v',
        'sle_phy_lmac_tx.v',
        'sle_phy_tx_wave_select.v',
        'sle_phy_reply_exec.v',
        'sle_phy_reply_tx_history.v',
        'sle_phy_dac_stream.v',
        'sle_phy_dac_hold.v',
        'sle_phy_dac_boundary.v',
        'sle_phy_frame_tx_bits.v',
        'sle_phy_tx_frame_chain.v',
        'sle_phy_gfsk_tx.v',
        'model_generated/lmac_Transition.v',
        'model_generated/lmac_sle_lmac_offer_control.v',
        *(FT2_TX_RTL if ft2_link else ()),
        *TX_ROM,
    ):
        shutil.copy2(phy / name, dest)


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--board', choices=(board.BOARD,), default=board.BOARD)
    p.add_argument('--out', type=Path, required=True)
    p.add_argument(
        '--generate-only',
        action='store_true',
        help='offline source/BD review without functional proofs; output cannot run Vivado',
    )
    p.add_argument(
        '--baseline', type=Path, help='fixed-source view; retains full pinned baseline verification'
    )
    p.add_argument('--control', type=Path)
    p.add_argument('--cdc', type=Path)
    p.add_argument(
        '--baseline-bd',
        action='store_true',
        help='fixed ant BD/IP-generation compatibility probe only',
    )
    p.add_argument(
        '--vcxo-clock',
        action='store_true',
        help='add only the actual 40MHz input timing constraint; preserve VCXO logic',
    )
    p.add_argument(
        '--reuse-ip-cache',
        type=Path,
        help='copy previous hash-checked packaged result IP cache into the new tree',
    )
    p.add_argument(
        '--disable-power-opt',
        action='store_true',
        help='disable both impl_1 power optimization steps, including the ADI override',
    )
    p.add_argument(
        '--control-set-opt-threshold',
        type=int,
        help='synth_design threshold for mapping synchronous controls into logic',
    )
    p.add_argument(
        '--merge-control-sets',
        action='store_true',
        help='add an opt_design pass to merge equivalent control sets and drivers',
    )
    p.add_argument(
        '--enable-phys-opt', action='store_true', help='enable impl_1 post-place phys_opt_design'
    )
    p.add_argument(
        '--enable-post-route-phys-opt',
        action='store_true',
        help='enable impl_1 post-route phys_opt_design',
    )
    for step in ('opt', 'place', 'phys', 'route', 'post-route-phys'):
        p.add_argument(
            '--%s-directive' % step,
            help='impl_1 directive for this step; RTL and constraints are unchanged',
        )
    p.add_argument('--secure-aes8-source', type=Path, help='pinned 8-bit AES source')
    p.add_argument(
        '--multirate-rx',
        action='store_true',
        help='enable the unbound GFSK 2M/4M PHY_READ window',
    )
    p.add_argument(
        '--ft2-link',
        action='store_true',
        help='enable connected 2M FT2/A2 RX and TX on the secure E310 image',
    )
    p.add_argument('--timed-fastlock', action='store_true', help='E310 two-profile pin recall')
    p.add_argument(
        '--long-tx', action='store_true', help='encrypted FT2 4M DATA up to 1524 wire bytes'
    )
    p.add_argument(
        '--vcxo-manifest',
        type=Path,
        help='reviewed frozen VCXO SPI/CDC increment, verified then copied only into this disposable tree',
    )
    p.add_argument(
        '--packaged',
        type=Path,
        help='reuse packaged IP from previous results with identical prepared HDL',
    )
    p.add_argument(
        '--self-mask-tail-pairs',
        type=int,
        help='board-measured reply self-mask tail (D-REPLY-TAIL), 0..4000 pairs; default unknown tail',
    )
    p.add_argument(
        '--cpu-period-ns',
        type=int,
        choices=(10, 12),
        default=10,
        help='FCLK0 period; 12ns requires matching pre-load PS clock configuration',
    )
    a = p.parse_args()
    if a.control_set_opt_threshold is not None and a.control_set_opt_threshold < 0:
        p.error('--control-set-opt-threshold must be nonnegative')
    impl_directives = {
        'OPT_DESIGN': a.opt_directive,
        'PLACE_DESIGN': a.place_directive,
        'PHYS_OPT_DESIGN': a.phys_directive,
        'ROUTE_DESIGN': a.route_directive,
        'POST_ROUTE_PHYS_OPT_DESIGN': a.post_route_phys_directive,
    }
    if any(
        value and not re.fullmatch(r'[a-zA-Z][a-zA-Z0-9_]*', value)
        for value in impl_directives.values()
    ):
        p.error('implementation directives must be single Vivado directive names')
    impl_steps = {}
    if a.disable_power_opt:
        impl_steps.update(POWER_OPT_DESIGN=False, POST_PLACE_POWER_OPT_DESIGN=False)
    if a.enable_phys_opt or a.phys_directive:
        impl_steps['PHYS_OPT_DESIGN'] = True
    if a.enable_post_route_phys_opt or a.post_route_phys_directive:
        impl_steps['POST_ROUTE_PHYS_OPT_DESIGN'] = True
    if a.long_tx and not a.ft2_link:
        p.error('--long-tx requires --ft2-link')
    if a.timed_fastlock and (not a.ft2_link or a.baseline_bd):
        p.error('--timed-fastlock requires the production E310 --ft2-link profile')
    if a.ft2_link and (a.baseline_bd or not a.secure_aes8_source):
        p.error('--ft2-link requires production E310 with --secure-aes8-source')
    if a.multirate_rx and a.baseline_bd:
        p.error('--multirate-rx requires a production image')

    if not a.baseline_bd and not a.secure_aes8_source:
        p.error('production images require --secure-aes8-source for the SEC subsystem')
    if a.generate_only and (a.packaged or a.reuse_ip_cache):
        p.error('--generate-only excludes reused IP')
    if not a.baseline_bd and (not a.control or not a.cdc):
        p.error('candidate requires --control and --cdc')
    control = a.control.resolve(strict=True) if a.control else None
    cdc = a.cdc.resolve(strict=True) if a.cdc else None
    aes8_manifest = None
    if a.secure_aes8_source:
        aes8_manifest = json.loads((ROOT / 'build-support/fpga/sec/aes8-source.json').read_text())
        a.secure_aes8_source = a.secure_aes8_source.resolve(strict=True)
        for name, digest in aes8_manifest['files_sha256'].items():
            if sha(a.secure_aes8_source / name) != digest:
                p.error('SECURE AES8 source mismatch: ' + name)
    if a.self_mask_tail_pairs is not None and (
        a.baseline_bd or not 0 <= a.self_mask_tail_pairs <= 4000
    ):
        p.error('--self-mask-tail-pairs requires a production image and 0..4000 pairs')
    out = a.out.resolve()
    subprocess.run(
        [sys.executable, str(ROOT / 'build-support/fpga/pl_io/ant/prepare.py'), '--out', str(out)]
        + (['--baseline', str(a.baseline)] if a.baseline else [])
        + ['--board', a.board]
        + (['--baseline-bd'] if a.baseline_bd else []),
        check=True,
    )
    subprocess.run(
        [
            sys.executable,
            str(ROOT / 'build-support/fpga/pl_io/ant/audit.py'),
            str(out),
            '--board',
            a.board,
        ],
        check=True,
    )
    preparation = board.require_board(out, a.board)
    if a.packaged:
        old = a.packaged.resolve(strict=True)
        reused = {}
        directories = ['util_cdc', 'util_axis_fifo', 'axi_ad9361']
        if a.baseline_bd:
            directories += ['axi_dmac', 'axi_tdd', 'util_pack/util_cpack2', 'util_pack/util_upack2']
        for directory in directories:
            source = old / 'library' / directory
            if not (source / 'component.xml').is_file():
                raise ValueError('missing packaged dependency ' + directory)
            if directory == 'util_cdc' and any(
                name not in (source / 'component.xml').read_text()
                for name in ['sync_event.v', 'sync_gray.v']
            ):
                raise ValueError(
                    'util_cdc metadata omitted library modules; use a full repackage run'
                )
            # Metadata reuse is valid only for byte-identical prepared HDL.
            for f in (out / 'library' / directory).rglob('*'):
                if f.is_file():
                    ref = source / f.relative_to(out / 'library' / directory)
                    if not ref.is_file() or sha(f) != sha(ref):
                        raise ValueError('reused dependency differs: ' + str(f))
            shutil.copytree(source, out / 'library' / directory, dirs_exist_ok=True)
            reused[directory] = sha(source / 'component.xml')
        (out / 'reused-ip-metadata.json').write_text(json.dumps(reused, indent=2) + '\n')
    if a.reuse_ip_cache:
        cache_root = a.reuse_ip_cache.resolve(strict=True)
        if not a.packaged or cache_root != a.packaged.resolve(strict=True):
            raise ValueError(
                'cache reuse requires identical source-verified --packaged results root'
            )
        shutil.copytree(cache_root / 'ipcache', out / 'ipcache')
        (out / 'reused-ip-cache.json').write_text(
            json.dumps(
                {
                    str(f.relative_to(cache_root / 'ipcache')): sha(f)
                    for f in sorted((cache_root / 'ipcache').rglob('*'))
                    if f.is_file()
                },
                indent=2,
            )
            + '\n'
        )
    if a.baseline_bd:
        return
    dest = out / 'library/sle_pl_io_rx_control'
    dest.mkdir()
    rx_sources = RX_RTL + (FT2_LINK_RX_RTL if a.ft2_link else ())
    for phy_name in rx_sources + (
        'sle_lmac_plain_owner.v',
        'sle_lmac_context_store.v',
        'sle_lmac_rx_commit.v',
        'sle_lmac_tx_commit.v',
    ):
        shutil.copy2(ROOT / 'gateware/rtl/phy' / phy_name, dest / phy_name)
    if aes8_manifest:
        for name in (
            'sle_sec_aes8.v',
            'sle_sec_ccm_word_ram.v',
            'sle_sec_ccm.v',
            'sle_sec_aes8_cdc.v',
            'sle_sec_shared_ccm.v',
            'sle_sec_tx_seal.v',
            'sle_lmac_tx_wire_cache.v',
            'sle_sec_queue_crypto.v',
            'sle_sec_rx_packet.v',
        ):
            shutil.copy2(ROOT / 'gateware/rtl/phy' / name, dest / name)
        for pattern in ('tx_seal_*.v', 'rx_auth_*.v'):
            for source in (ROOT / 'gateware/rtl/control/model_generated').glob(pattern):
                shutil.copy2(source, dest / source.name)
        for name in aes8_manifest['files_sha256']:
            if name.endswith('.v') or name == 'LICENSE':
                shutil.copy2(a.secure_aes8_source / name, dest / Path(name).name)
    shutil.copy2(control, dest / 'sle_pl_io_rx_control.v')
    for name in (
        'sle_pl_io_epoch_observer.v',
        'sle_pl_io_rx_phy_datapath.v',
        'sle_pl_io_rx_payload_ram.v',
        'sle_pl_io_rx_profile_check.v',
        'sle_pl_io_rx_window_arb.v',
    ):
        shutil.copy2(ROOT / 'gateware/rtl/control' / name, dest)
    shutil.copy2(cdc, out / 'pl_io-ant/control_cdc.tcl')
    bd = out / 'projects/ant/system_bd.tcl'
    s = bd.read_text()
    if a.cpu_period_ns == 12:
        s = replace_once(
            s, 'PCW_FPGA0_PERIPHERAL_FREQMHZ 100.0', 'PCW_FPGA0_PERIPHERAL_FREQMHZ 83.333333'
        )
        # The fixed ant top XDC overrides the PS IP-generated clock. Update
        # only that FCLK0 declaration in the disposable tree; held bundles
        # and Gray crossings keep their independent 10ns datapath bounds.
        clock_xdc = out / 'projects/ant/system_constr.xdc'
        clock_xdc.write_text(
            replace_once(
                clock_xdc.read_text(),
                'create_clock -name clk_fpga_0 -period 10 [get_pins',
                'create_clock -name clk_fpga_0 -period 12 [get_pins',
            )
        )
    (out / 'pl_io-ant/cpu-period-ns.txt').write_text(f'{a.cpu_period_ns:.3f}\n')
    old = 'ad_connect rx_fir_decimator/active decim_slice/Dout'
    s = replace_once(s, old, '# PL_IO control: replaced ' + old)
    s = replace_once(
        s,
        PRODUCTION_GUARD,
        'source $ad_hdl_dir/pl_io-ant/production_rx_bd.tcl',
    )
    # IQ correction and DC filter stay enabled: disabling them shortens
    # the fixed RX/TX pipeline latency the sample tags are calibrated to.
    s = replace_once(
        s,
        'ad_ip_parameter axi_ad9361 CONFIG.ADC_INIT_DELAY 21',
        'ad_ip_parameter axi_ad9361 CONFIG.ADC_INIT_DELAY 21\n'
        'ad_ip_parameter axi_ad9361 CONFIG.DAC_DDS_DISABLE 1\n'
        'ad_ip_parameter axi_ad9361 CONFIG.TDD_DISABLE 1',
    )
    # Omit the allocation itself: later masters retain their addresses but
    # move down one MI index. Deleting only the TDD cell leaves an idle port.
    s = replace_once(
        s,
        'ad_cpu_interconnect 0x7C440000 axi_tdd_0',
        '# PL_IO platform trim: no external TDD AXI master port',
    )
    s = omit_unused_tdd_and_tx(s)
    s += '\nsource $ad_hdl_dir/pl_io-ant/platform_trim_bd.tcl\n'
    # The DMA allocation is omitted before ADI helpers number the AXI ports.
    s = 'set pl_io_production_tx 1\n' + s
    (out / 'production-tx.tag').write_text('TX_DMA_PRESENT=0; DT sle,production-tx required.\n')
    (out / 'production-rx.tag').write_text('RECORD_CAPTURE=0; DT sle,production-rx required.\n')
    (out / 'diag-trimmed.tag').write_text(
        'opcodes 8..11 SLVERR; failure contexts and reply counters 3..7 disabled\n'
    )
    bd.write_text(s)
    multirate_link = bool(aes8_manifest)
    aes8_sources = [
        a.secure_aes8_source / name for name in aes8_manifest['files_sha256'] if name.endswith('.v')
    ]
    stage_io_transport(out, a.ft2_link, aes8_sources)
    if a.timed_fastlock:
        top = out / 'projects/ant/system_top.v'
        top.write_bytes(board.fastlock_top(top.read_bytes()))
    with bd.open('a') as f:
        if a.ft2_link:
            f.write('set transport_ft2_link 1\n')
        if a.long_tx:
            f.write('set transport_long_tx 1\n')
        if a.timed_fastlock:
            f.write('set transport_timed_fastlock 1\n')
        f.write(f'set transport_multirate_link {int(multirate_link)}\n')
        f.write(f'set transport_multirate_rx {int(a.multirate_rx)}\n')
        if a.self_mask_tail_pairs is not None:
            f.write(f'\nset transport_tail_pairs {a.self_mask_tail_pairs}\n')
            (out / 'self-mask-tail.tag').write_text(
                f'SELF_MASK_TAIL_PAIRS={a.self_mask_tail_pairs}\n'
            )
        f.write('\nsource $ad_hdl_dir/pl_io-ant/io_transport_bd.tcl\n')
    if a.vcxo_clock:
        clock = out / 'pl_io-ant/vcxo_clock.xdc'
        clock.write_text(
            '# Fixed ant VCXO is 40MHz, and the PLL declares CLKIN1_PERIOD=25ns.\n'
            'create_clock -name vcxo_40m -period 25.000 [get_ports CLK_40MHz_FPGA]\n'
        )
        project = out / 'projects/ant/system_project.tcl'
        project.write_text(
            replace_once(
                project.read_text(),
                'adi_project_run ant',
                'add_files -norecurse -fileset constrs_1 $ad_hdl_dir/pl_io-ant/vcxo_clock.xdc\nadi_project_run ant',
            )
        )
    with bd.open('a') as f:
        for step, enabled in impl_steps.items():
            f.write(
                '\nset_property STEPS.%s.IS_ENABLED %s [get_runs impl_1]\n'
                % (step, str(enabled).lower())
            )
        for step, value in impl_directives.items():
            if value:
                f.write(
                    '\nset_property STEPS.%s.ARGS.DIRECTIVE %s [get_runs impl_1]\n' % (step, value)
                )
        if a.merge_control_sets:
            merge_script = out / 'pl_io-ant/board_merge_control_sets.tcl'
            merge_script.write_text('opt_design -control_set_merge -merge_equivalent_drivers\n')
            f.write(
                '\nset_property STEPS.OPT_DESIGN.TCL.POST '
                '$ad_hdl_dir/pl_io-ant/board_merge_control_sets.tcl [get_runs impl_1]\n'
            )
    resume_args = {
        step: f'-directive {impl_directives[step]}'
        for step in ('OPT_DESIGN', 'PLACE_DESIGN', 'PHYS_OPT_DESIGN', 'ROUTE_DESIGN')
        if impl_directives[step]
    }
    if resume_args:
        (out / 'pl_io-ant/board_resume_directives.tcl').write_text(
            ''.join(
                f'set pl_io_resume_args({step}) {{{args}}}\n' for step, args in resume_args.items()
            )
        )
    if a.control_set_opt_threshold is not None:
        # OOC runs are created after system_bd.tcl by adi_project_create.
        project = out / 'projects/ant/system_project.tcl'
        project.write_text(
            replace_once(
                project.read_text(),
                'adi_project_run ant',
                'set_property STEPS.SYNTH_DESIGN.ARGS.CONTROL_SET_OPT_THRESHOLD '
                f'{a.control_set_opt_threshold} [get_runs -filter {{IS_SYNTHESIS}}]\n'
                'adi_project_run ant',
            )
        )
    if a.disable_power_opt:
        # adi_project_run may overwrite both run properties before launching impl_1.
        project = out / 'projects/ant/system_project.tcl'
        project.write_text(
            replace_once(
                project.read_text(),
                'adi_project_run ant',
                'set ADI_POWER_OPTIMIZATION 0\nadi_project_run ant',
            )
        )
    vcxo_manifest_hash = None
    if a.vcxo_manifest:
        manifest_path = a.vcxo_manifest.resolve(strict=True)
        increment = json.loads(manifest_path.read_text())
        if increment['schema_version'] != 1:
            raise ValueError('unsupported VCXO manifest schema')
        vcxo_root = out / 'library/axi_vcxo_ctrl'
        for entry in increment['unchanged_required']:
            if sha(vcxo_root / entry['target']) != entry['sha256']:
                raise ValueError('VCXO unchanged source mismatch')
        for entry in increment['files']:
            target = (vcxo_root / entry['target']).resolve()
            if not target.is_relative_to(vcxo_root.resolve()):
                raise ValueError('VCXO target outside increment library')
            source = (ROOT / entry['source']).resolve(strict=True)
            if sha(source) != entry['patched_sha256']:
                raise ValueError('VCXO frozen source changed: ' + entry['source'])
            if entry['baseline_sha256'] is None:
                if target.exists():
                    raise ValueError('VCXO new target already exists: ' + entry['target'])
            elif not target.is_file() or sha(target) != entry['baseline_sha256']:
                raise ValueError('VCXO target baseline differs: ' + entry['target'])
            shutil.copy2(source, target)
        constraints = increment['constraints']
        source = ROOT / constraints['source']
        if sha(source) != constraints['sha256']:
            raise ValueError('VCXO constraints freeze mismatch')
        shutil.copy2(source, out / 'pl_io-ant/vcxo_cdc.xdc')
        vcxo_manifest_hash = sha(manifest_path)
        shutil.copy2(manifest_path, out / 'vcxo-increment.json')
    m = {
        'timed_fastlock': a.timed_fastlock,
        'kind': 'PL_IO ant complete control candidate - unvalidated',
        'deployment_allowed': False,
        'implementation_strategy': {
            'enabled_overrides': impl_steps,
            'directives': {step: value for step, value in impl_directives.items() if value},
        },
        'cpu_clock': {
            'period_ns': a.cpu_period_ns,
            'frequency_hz': 1e9 / a.cpu_period_ns,
            'source': 'IO PLL 1000 MHz',
            'divisors': [4, 3] if a.cpu_period_ns == 12 else [5, 2],
            'requires_preload_clock_setup': a.cpu_period_ns != 10,
            'hardware_verified': False,
        },
        'control_sha256': sha(control),
        'epoch_observer_sha256': sha(dest / 'sle_pl_io_epoch_observer.v'),
        'phy_rx_sources_sha256': {n: sha(dest / n) for n in rx_sources},
        'experimental_frame_interface': {
            'control_version': '0x0001000c',
            'rx_queue_depth': 2,
            'frame_version': '0x00010003',
            'seed_offset': '0x078',
            'link_offset': '0x07c',
            'init_offset': '0x080',
            'phy_enable_opcode': 6,
        },
        'request_trace': False,
        'retained_diagnostics': False,
        'lmac_rx_owner': True,
        'lmac_bidirectional': None,
        'secure_security': None,
        'aes8_source': aes8_manifest,
        'sec_subsystem': True,
        'transport_revision': 0x800,
        'diag_trimmed': True,
        'adi_dds_tdd_disabled': True,
        'platform_trimmed': True,
        'platform_trim': {
            'rx_fir_removed': True,
            'external_tdd_removed': True,
            'ad9361_mode_1r1t': False,
            'channels_2_3_retained_reason': (
                'Disabled channel registers do not ACK; up_axi returns 0xdeaddead. '
                'Kernel four-channel digital tune and project RX/TX profile readback depend on them.'
            ),
            'bd_sha256': sha(out / 'pl_io-ant/platform_trim_bd.tcl'),
        },
        'cdc_sha256': sha(cdc),
        'mmio_candidate': {'base': '0x43c10000', 'size': '0x1000'},
        'profile': 'fixed CMOS 2R2T, mask0011 and FIR bypass; two l_clk cycles per pair after INIT anchor; FCLK0 health threshold 1024; configure and read back the ADC profile before INIT',
        'vcxo_feedback_select_increment': False,
        'vcxo_clock_constraint_increment': a.vcxo_clock,
        'vcxo_spi_cdc_increment_manifest_sha256': vcxo_manifest_hash,
        'board': a.board,
        'board_profile': board.identity(out, a.board),
        'top_unchanged': sha(out / board.TOP) == preparation['unchanged_top_sha256'],
        'xdc_unchanged': sha(out / board.XDC) == preparation['unchanged_board_xdc_sha256'],
    }
    if a.control_set_opt_threshold is not None:
        m['implementation_strategy']['control_set_opt_threshold'] = a.control_set_opt_threshold
    if a.merge_control_sets:
        m['implementation_strategy']['merge_control_sets'] = True
    m['production_rx'] = {
        'record_capture': 0,
        'dt_marker': 'sle,production-rx',
        'removed_cells': ['axi_ad9361_adc_dma', 'cpack'],
        'bd_sha256': sha(out / 'pl_io-ant/production_rx_bd.tcl'),
    }
    m['trust_boundary'] = (
        'Control image capabilities must match DT before DMA MMIO; TX/reply STOP and '
        'control STOP/FLUSH ACKs still required before isolation/reuse'
    )
    m['production_tx'] = {
        'tx_dma_present': 0,
        'dt_marker': 'sle,production-tx',
        'removed_cells': [
            'axi_ad9361_dac_dma',
            'tx_fir_interpolator',
            'tx_upack',
            'interp_slice',
            'logic_or',
            'logic_or_1',
        ],
        'bd_sha256': sha(out / 'pl_io-ant/production_tx_bd.tcl'),
        'axi_cpu_master_count': 4,
    }
    m['image_capabilities'] = image_capabilities(multirate_link, a.ft2_link)
    if a.ft2_link:
        m['experimental_frame_interface']['ft2_link'] = {
            'mode': 4,
            'active': True,
            'binding_phy': 0x102,
            'event_mode': 5,
            'raw_sample_hz': 16_000_000,
            'symbol_rate': 2_000_000,
            'header': 'A2',
            'modulation': 'QPSK',
            'mcs': 6,
            'rx_mcs': [6, 8],
            'rx_no_data_pilot': 'HC_PHY_SEED[7] in ordinary A2 mode',
            'pilot_period': 16,
            'max_protected_plaintext': 251,
            'max_4m_tx_data_plaintext': 1520 if a.long_tx else 251,
        }
    if multirate_link:
        m['experimental_frame_interface']['access_16m'] = {
            'mode': 3,
            'mode_readback': 'HC_STATUS[22:20]',
            'raw_sample_hz': 16_000_000,
            'symbol_rate': 1_000_000,
        }
        m['experimental_frame_interface']['connected_gfsk'] = {
            'phy_link_owner_bit': 29,
            'mode_readback': 'HC_STATUS[23]',
            'raw_sample_hz_by_msym': {'1': 4_000_000, '2': 16_000_000, '4': 16_000_000},
            'max_protected_plaintext': 251,
        }
    if a.multirate_rx:
        m['experimental_frame_interface'].update(
            frame_offset='0x100',
            frame_bytes=2144,
            payload_bytes=2048,
            max_payload=2047,
            last_word='0x95c',
            phy_read_opcode=7,
        )
        m['experimental_frame_interface']['unbound_rx'] = {
            'adc_hz': 16_000_000,
            'symbol_rates': [2_000_000, 4_000_000],
            'frame_command': 'PHY_READ',
            'mode_readback': 'HC_STATUS[22:20]',
        }
    m['lmac_rx_owner'] = True
    m['phy_tx'] = {
        'reply_mask': {
            'profile': 'UNKNOWN' if a.self_mask_tail_pairs is None else 'BOARD',
            'tail': '0xffffffff' if a.self_mask_tail_pairs is None else a.self_mask_tail_pairs,
        }
    }

    if a.generate_only:
        m['generation_only'] = True
        (out / 'generation-only.tag').write_text(
            'Unqualified offline review; regenerate with proofs.\n'
        )
        # Fail even when invoked directly, without the Python build runner.
        stage = out / 'pl_io-ant/board_stage.tcl'
        stage.write_text(
            'error "Generation-only tree: regenerate with current proofs before Vivado"\n'
            + stage.read_text()
        )

    # Hash prepared source/configuration inputs before installing the digest;
    # omit bitstream/image hashes to avoid circular identity.
    # This is an unqualified experimental build, never a release manifest.
    io_manifest = {
        'board': a.board,
        'abi': '1.1',
        'retained_diagnostics': False,
        'qualification': None,
        'preparation_manifest': sha(out / 'ant-preparation.json'),
        'tool_contracts': {
            name: sha(ROOT / name)
            for name in (
                'build-support/fpga/vivado_local.py',
                'build-support/fpga/pl_io/ant/board.py',
                'build-support/fpga/pl_io/ant/prepare.py',
                'build-support/fpga/pl_io/board-build/run.py',
                'build-support/fpga/pl_io/board-build/integrate.py',
            )
        },
        'candidate': json.loads(json.dumps(m)),
        'baseline_manifest': sha(ROOT / 'build-support/fpga/pl_io/reset/baseline-sha256.json'),
        'inputs': {
            str(f.relative_to(out)): sha(f)
            for directory in (
                'library/sle_pl_io_rx_control',
                'library/sle_io_transport',
                'pl_io-ant',
                'projects/ant',
            )
            for f in sorted((out / directory).rglob('*'))
            if f.is_file()
        },
    }
    digest = hashlib.sha256(json.dumps(io_manifest, sort_keys=True).encode()).digest()
    # Keep the 256-bit digest out of BD parameters and the transport RTL.
    name, _, transform = io_build_target()
    io_rtl = out / name
    io_rtl.write_text(transform(io_rtl.read_text(), digest))
    m['io_v1'] = {
        'build_id': digest.hex(),
        'manifest': io_manifest,
        'base_experimental': '0x43c40000',
        'aperture': '0x4000',
        'irq': IRQ_ROUTES,
        'dma': DMA_CONTRACT,
        'event_scope': 'Integrated transport retained RX/TX transport',
    }

    # Replayable command line: paths under the repo become repo-relative so the record survives checkout moves.
    def rel(arg):
        q = Path(arg).resolve()
        return (
            str(q.relative_to(ROOT))
            if q.is_relative_to(ROOT) and (q.exists() or '/' in arg)
            else arg
        )

    m['invocation'] = {
        'cwd': '<repo>',
        'argv': ['python3', 'build-support/fpga/pl_io/board-build/integrate.py']
        + [rel(x) if x[:1] != '-' else x for x in sys.argv[1:]],
    }
    (out / 'candidate-integration.json').write_text(json.dumps(m, indent=2) + '\n')
    board.require_board(out, a.board)
    print(json.dumps(m, indent=2))


if __name__ == '__main__':
    main()
