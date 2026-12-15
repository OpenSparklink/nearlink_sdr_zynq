#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""Run PL I/O control, synthetic payload and transport simulations."""

import sys

sys.dont_write_bytecode = True

import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import re
import shutil

HERE = Path(__file__).resolve().parent
FPGA = HERE.parents[1]
sys.path.insert(0, str(FPGA))
import frame_helpers
from sim_runner import (
    RX_HEADERS,
    Runner,
    aes8_sources,
    hashes,
    require_icarus_break,
    workspace,
    control_file,
    phy_file,
    rtl_dirs,
    rtl_sources,
)

SEC = FPGA / 'phy/sec_subsystem'

FRAME_RX = [
    'sle_phy_ft1_rx_config.v',
    'sle_phy_rx_publish_arbiter.v',
    'sle_phy_rx_group_aggregate.v',
    'sle_phy_frame_rx.v',
]
RX_QUEUE = [
    'sle_phy_rx_slot_owner.v',
    'sle_phy_rx_observation.v',
    'sle_phy_rx_payload_store.v',
    'sle_phy_rx_frame_queue.v',
]
RX_CONTROL = [
    control_file('sle_pl_io_rx_control.v'),
    control_file('sle_pl_io_rx_phy_datapath.v'),
    control_file('sle_pl_io_rx_payload_ram.v'),
    control_file('sle_pl_io_rx_profile_check.v'),
    control_file('sle_pl_io_rx_window_arb.v'),
]
TX_PHY = [
    phy_file('sle_phy_tx_wave_select.v'),
    phy_file('sle_phy_reply_tx_history.v'),
]
PHY = [
    'sle_phy_lag1.v',
    'sle_phy_fm_discriminator.v',
    *FRAME_RX,
    'sle_phy_rx_frame_chain.v',
    *RX_QUEUE,
    'sle_lmac_plain_owner.v',
    'sle_lmac_context_store.v',
    'sle_lmac_rx_commit.v',
    'sle_lmac_tx_commit.v',
]


def control_check(sim):
    observer = control_file('sle_pl_io_epoch_observer.v')
    image = sim.compile('tb_epoch_observer', [HERE / 'tb_epoch_observer.sv', observer])
    sim.simulate(image, marker='PASS_EPOCH_OBSERVER')
    sources = [*RX_CONTROL, observer, *(phy_file(name) for name in PHY)]
    inputs = [
        *sources,
        *RX_HEADERS,
        Path(frame_helpers.__file__),
        *sorted(HERE.glob('*.sv')),
        Path(__file__).resolve(),
    ]
    before = hashes(inputs)
    image = sim.compile('tb_control', [HERE / 'tb_control.sv', *sources])
    text = sim.simulate(image)
    summary = re.search(r'SUMMARY cases=(\d+) checks=(\d+) errors=0', text)
    if not summary:
        raise RuntimeError('missing zero-error summary')
    print(summary.group(0), flush=True)
    payload_check(sim, sources)
    if before != hashes(inputs):
        raise RuntimeError('control sources changed during simulation')
    manifest = dict(result='PASS', inputs=before, cases=int(summary[1]), checks=int(summary[2]))
    (sim.out / 'manifest.json').write_text(json.dumps(manifest, indent=2) + '\n')


def fullpayload_vectors(out):
    cases = [
        (1, 0, 255, None),
        (1, 0, 256, None),
        (1, 0, 2047, None),
        (1, 0, 1, None),
        (1, 1, 2047, None),
        (0, 0, 0, None),
        (1, 0, 1, 'header'),
        (1, 0, 1, 'body'),
        (1, 1, 1, 'body'),
        (1, 1, 1, None),
    ]
    samples = 0
    for k, (conn, wide, length, corrupt) in enumerate(cases):
        payload = bytes(((73 * j) ^ (j >> 3) ^ (j >> 8) ^ 0x5A) & 255 for j in range(length))
        bits = frame_helpers.frame_bits(payload, conn, wide=wide)
        if corrupt:
            bits[52 if corrupt == 'header' else len(bits) - 1] ^= 1
        # Prime the actual discriminator, then four continuous IQ samples per bit.
        # This is synthetic quadrature FSK, not a GFSK/RF waveform acceptance test.
        iq = [(1000, 0)]
        quadrant = 0
        points = [(1000, 0), (0, 1000), (-1000, 0), (0, -1000)]
        for bit in bits:
            for _ in range(4):
                quadrant = (quadrant + (1 if bit else 3)) % 4
                iq.append(points[quadrant])
        iq += [points[quadrant]] * 16
        (out / f'iq-{k}.txt').write_text(''.join(f'{i} {q}\n' for i, q in iq))
        samples += len(iq)
    (out / 'vectors.json').write_text(
        json.dumps(
            dict(
                cases=cases,
                stored_samples=samples,
                payload='((73*i) xor (i>>3) xor (i>>8) xor 0x5a)&255',
                oracle='GF(2) polynomial division; synthetic IQ into real RX',
            ),
            indent=2,
        )
        + '\n'
    )


def payload_check(sim, sources):
    fullpayload_vectors(sim.out)
    image = sim.compile(
        'tb_transport_payload', [HERE / 'tb_io_transport.sv', *sources], headers=RX_HEADERS
    )
    text = sim.simulate(image, '+DIR=.', marker='PASS_FULLPAYLOAD')
    marker = re.findall(
        r'^PASS_FULLPAYLOAD checks=(\d+) cycles=(\d+) windows=(\d+) pops=(\d+)$', text, re.M
    )
    rows = re.findall(
        r'^CASE fullpayload id=(\d+) length=(\d+) flags=(\d+) epoch=(\d+) seq=(\d+)$',
        text,
        re.M,
    )
    assert (
        len(marker) == 1 and len(rows) == 13 and tuple(map(int, marker[0][2:])) == (13, 8)
    ), 'missing bounded proof'
    assert [(int(r[1]), int(r[2])) for r in rows] == [
        (0, 0),
        (255, 39),
        (256, 39),
        (2047, 39),
        (1, 39),
        (0, 0),
        (0, 0),
        (0, 0),
        (1, 39),
        (2047, 55),
        (0, 0),
        (1, 55),
        (0, 7),
    ]
    print("PASS_FULLPAYLOAD checks=%s cycles=%s windows=%s pops=%s" % marker[0], flush=True)


def pairing_vectors(out):
    from cryptography.hazmat.primitives.ciphers.aead import AESCCM
    from phy.sec_subsystem.vectors import p256_vectors

    p256_vectors(out)
    first, second, pair = (out / "p256.txt").read_text().splitlines()
    vector = [bytes.fromhex(field) for field in pair.split()]
    context, check, tag, params, key, iv = (vector[i] for i in (1, 9, 10, 11, 12, 13))
    ccm = AESCCM(key, tag_length=4)
    wire = ccm.encrypt(bytes.fromhex("0600000082") + iv, b"QRST", b"\0")
    peer_wire = ccm.encrypt(bytes.fromhex("0600000001") + iv, b"QRST", b"\0")
    publics = [bytes.fromhex(line.split()[1]) for line in (first, second)]
    fields = (*publics, context, check + tag, params, key, iv, wire[::-1], peer_wire[::-1])
    (out / "transport_sec.txt").write_text(" ".join(value.hex() for value in fields) + "\n")


def link_vectors(out):
    from cryptography.hazmat.primitives.ciphers.aead import AESCCM

    ccm = AESCCM(bytes(range(16)), tag_length=4)
    peer = bytes((0x51 + i) % 256 for i in range(251))
    local = b"".join((0x54535251 + i).to_bytes(4, "little") for i in range(63))[:251]
    for role, direction in (("gateway", 1), ("terminal", 0)):
        frames = ((peer, direction ^ 1, 0), (local, direction, 0), (local, direction, 1))
        wire = bytearray()
        for frame, tx, count in frames:
            nonce = ((tx << 39) | count).to_bytes(5, "little") + bytes(8)
            wire.extend(ccm.encrypt(nonce, frame, bytes(1)))
        (out / f"{role}.mem").write_text(wire.hex(" "))


def ft2_oracle(sim, action, length, *args):
    label = f'oracle-{len(sim.commands)}'
    print(
        sim.run(
            label,
            [
                sys.executable,
                '-B',
                HERE / 'check_ft2_connection.py',
                action,
                sim.out,
                length,
                *args,
            ],
        ).strip()
    )


def long_tx(sim, library, aes, lengths):
    # Vivado must see the same output directory as the subprocess.
    def invoke(tool, *args):
        return sim.run(f'{tool}-{len(sim.commands)}', ['bash', FPGA / 'vivado_sim.sh', tool, *args])

    sources = list(rtl_sources(rtl_dirs()))
    invoke(
        'xvlog',
        *sources,
        library / 'common/ad_mem.v',
        library / 'util_axis_fifo/util_axis_fifo.v',
        library / 'util_axis_fifo/util_axis_fifo_address_generator.v',
        library / 'util_cdc/sync_gray.v',
        *aes,
    )
    invoke('xvlog', '-sv', '-i', FPGA, HERE / 'axi3_dma_memory.sv', HERE / 'tb_io_transport.sv')
    for length in lengths:
        params = [
            'SECURE=1',
            'LONG_TX=1',
            'LONG_PEER=1',
            'DAC_CHECK=1',
            'FT2_LINK=1',
            f'TX_PLAIN_BYTES={length}',
        ]
        ft2_oracle(sim, 'generate', 251, '--tx-length', length)
        invoke(
            'xelab',
            'tb_io_transport',
            '--timescale',
            '1ns/1ps',
            '--mt',
            '3',
            *(arg for value in params for arg in ('--generic_top', value)),
            '-s',
            'ft2_wire',
        )
        for case, option in [('ft2_retry', '--retry'), ('corrupt_mic', '--bad-mic')]:
            if case == 'corrupt_mic' and length != 508:
                continue
            log = invoke(
                'xsim',
                'ft2_wire',
                '-runall',
                '-testplusarg',
                'link_rate=1',
                '-testplusarg',
                'ft2_rate=2',
                '-testplusarg',
                'terminal',
                '-testplusarg',
                case,
            )
            if 'PASS encrypted session teardown' not in log:
                raise RuntimeError('missing encrypted teardown')
            ft2_oracle(sim, 'check', 251, '--tx-length', length, '--terminal', '--rate', 4, option)


CCM_CASES = (
    "upgrade first_install retransmit empty lookahead seal_abort cipher_abort revoke migration "
    "resident resident_mic resident_remote switch_fence switch_stop switched_stop"
).split()


def independent_cases(sim, image, cases):
    # Keep vectors and captured DAC words local to each case. A missing
    # waveform must never be satisfied by a previous run's IQ file.
    def simulate(opts):
        folder = sim.out / ('-'.join(opts) or 'session')
        folder.mkdir()
        for rom in sim.out.glob('*.mem'):
            shutil.copy(rom, folder)
        runner = Runner(folder, timeout=sim.timeout)
        result = runner.simulate(image, *('+' + opt for opt in opts), marker='PASS')
        print(result.strip(), flush=True)
        return runner

    with ThreadPoolExecutor(max_workers=min(6, os.cpu_count() or 1)) as pool:
        return list(pool.map(simulate, cases))


def transport(sim, args):
    from sim_runner import ROMS

    library = args.hdl_library.resolve()
    aes = aes8_sources(args.aes8_source)
    shutil.copy(HERE / 'peer_ccm_251.mem', sim.out)
    for rom in ROMS:
        shutil.copy(rom, sim.out)
    if args.long_tx:
        return long_tx(sim, library, aes, args.long_tx)

    folders = (
        library / 'common',
        library / 'util_axis_fifo',
        library / 'util_cdc',
    )
    flags = ['-g2005-sv', *(arg for folder in folders for arg in ('-y', str(folder)))]
    sources = [
        *aes,
        *RX_CONTROL,
        *TX_PHY,
        control_file('sle_io_mmio_read.v'),
        control_file('sle_io_result_ring.v'),
        control_file('sle_io_tx_bank_store.v'),
        control_file('sle_io_event_fsm.v'),
        control_file('sle_io_sec_snapshots.v'),
        control_file('sle_io_time_window.v'),
        *(phy_file(name) for name in PHY),
        control_file('sle_sec_regs.v'),
        control_file('sle_sec_dispatch.v'),
        control_file('sle_sec_aes_arbiter.v'),
        control_file('sle_sec_staging.v'),
        control_file('sle_sec_subsystem.v'),
        phy_file('sle_phy_ft2_rx.v'),
        phy_file('sle_phy_ft2_rx_shared.v'),
        phy_file('sle_phy_ft2_eye_phase.v'),
        phy_file('sle_phy_ft2_front.v'),
        phy_file('sle_phy_ft2_capture_score.v'),
        phy_file('sle_phy_ft2_candidate_rank.v'),
        phy_file('sle_phy_ft2_confirm_core.v'),
        phy_file('sle_phy_ft2_timing_loop.v'),
        phy_file('sle_phy_ft2_llr_pack.v'),
        phy_file('sle_phy_ft2_rate_norm.v'),
        phy_file('sle_phy_ft2_llr_fifo.v'),
        phy_file('sle_phy_ft2_symbol_rx.v'),
        phy_file('sle_phy_ft2_raw_rx.v'),
        phy_file('sle_phy_ft2_capture.v'),
        phy_file('sle_phy_ft2_product.v'),
        phy_file('sle_phy_ft2_channel_filter.v'),
        phy_file('sle_phy_ft2_cosine.v'),
        phy_file('sle_phy_ft2_carrier.v'),
        phy_file('sle_phy_ft2_iq_history.v'),
        HERE / 'axi3_dma_memory.sv',
        HERE / 'tb_io_transport.sv',
    ]

    def design(**params):
        if args.with_ft2_link:
            params.update(FT2_LINK=1, FT2_PEER=0)
        return sim.compile(
            'tb_io_transport',
            sources,
            headers=RX_HEADERS,
            flags=flags,
            parameters=dict(DMA=1, SECURE=1, **params),
        )

    def run(image, *opts):
        print(sim.simulate(image, *('+' + opt for opt in opts), marker='PASS').strip(), flush=True)

    if args.mode == 'transport':
        from phy.sec_subsystem.vectors import write_ccm

        reply = sim.compile(
            'tb_reply_exec',
            [*TX_PHY, *(phy_file(name) for name in FRAME_RX), FPGA / 'phy/reply/tb_reply_exec.sv'],
            flags=flags,
        )
        run(reply)
        queue = sim.compile(
            'tb_sec_rx_queue',
            [
                *aes,
                phy_file('sle_lmac_context_store.v'),
                *(phy_file(name) for name in RX_QUEUE),
                SEC / 'tb_sec_rx_queue.sv',
            ],
            flags=flags,
            parameters=dict(RESIDENT_CACHE=1, FAST_AES=1),
        )
        run(
            queue,
            'length=251',
            f'vector={write_ccm(sim.out,251,1,6)}',
            f'tx_vector={write_ccm(sim.out,251,0,6)}',
        )
        image = design()
        cases = [
            (),
            ('dma_checks',),
            ('dma_checks', 'plain_access'),
            ('plain_access',),
            ('transport_irq',),
            ('corrupt_mic',),
        ]
        cases.extend(('ccm_case=' + case,) for case in CCM_CASES)
        independent_cases(sim, image, cases)
        run(design(TIMED_FASTLOCK=1), 'transport_irq')
    elif args.mode == 'dma':
        run(design(), 'dma_checks', 'plain_access')
    elif args.mode == 'dma-secure':
        run(design(), 'dma_checks')
    elif args.mode == 'secure-start':
        run(design(), 'ccm_case=start_handoff')
    elif args.mode == 'sec-subsystem':
        pairing_vectors(sim.out)
        image = design(PUBLIC_PAIRING=1)
        run(image, 'entropy_failure')
        run(image)
    elif args.mode == 'secure':
        link_vectors(sim.out)
        image = design(LONG_PEER=1, DAC_CHECK=1)
        run(image, 'resident_deadline')
        run(image, 'resident_deadline', 'link_rate=2')
    elif args.mode == 'secure-251':
        run(design(LONG_PEER=1))
    elif args.mode == 'multirate-link':
        link_vectors(sim.out)
        image = design(LONG_PEER=1, DAC_CHECK=1)
        cases = [
            (f'link_rate={rate}', variant)
            for rate in (1, 2, 3)
            for variant in ('access16', 'terminal', 'corrupt_mic')
        ]
        independent_cases(sim, image, cases)
        for case in ('empty', 'upgrade'):
            run(design(), 'link_rate=3', f'ccm_case={case}')
        run(design(LONG_PEER=1, DAC_CHECK=1, MASK_TAIL=513), 'link_rate=2', 'access16', 'terminal')
    elif args.mode == 'multirate-rx':
        opts = []
        for rate in (2, 4):
            source = args.iq_dir / f'iq_{rate}m.mem'
            shutil.copy(source, sim.out)
            opts.append(f'samples{rate}={len(source.read_text().split())}')
        run(design(LONG_PEER=1), 'fast_rx', *opts)
    elif args.mode == 'phy-instant':
        ft2_oracle(sim, 'generate', 4)
        image = design(FT2_LINK=1, FT2_PEER=0, DAC_CHECK=1, RECONFIG=1, TIMED_PHY=1)
        opts = ['link_rate=3', 'ft2_rate=2']
        run(image, *opts, 'instant_negative')
        run(image, *opts)
        ft2_oracle(sim, 'check', 4, '--rate', 4, '--instant')
        run(image, *opts, 'ft2_pilot4', 'instant_wrap', 'terminal')
        ft2_oracle(sim, 'check', 4, '--rate', 4, '--pilot', 4, '--instant', '--terminal')
    elif args.mode == 'ft2-link':
        for length in (9, 251):
            ft2_oracle(sim, 'generate', length)
            image = design(LONG_PEER=1, DAC_CHECK=1, FT2_LINK=1, FT2_PLAIN_BYTES=length)
            cases = (
                [
                    (['access16', 'terminal', 'ft2_retry'], ['--terminal', '--retry']),
                    (['terminal', 'ft2_slot'], ['--terminal']),
                    (['ft2_rate=0', 'ft2_pilot4'], ['--rate', 1, '--pilot', 4]),
                    (['ft2_rate=2', 'ft2_pilot4'], ['--rate', 4, '--pilot', 4]),
                    (['corrupt_mic'], ['--bad-mic']),
                ]
                if length == 9
                else [([], [])]
            )
            runners = independent_cases(sim, image, [('link_rate=1', *opts) for opts, _ in cases])
            for runner, (_, check) in zip(runners, cases, strict=True):
                ft2_oracle(runner, 'check', length, *check)
        image = design(FT2_LINK=1, FT2_PEER=0, RECONFIG=1)
        run(image, 'link_rate=1')
        run(image, 'link_rate=1', 'a2_reconfig')


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    modes = ap.add_mutually_exclusive_group()
    for mode in (
        'control',
        'timed-fastlock',
        'transport',
        'dma',
        'dma-secure',
        'secure',
        'secure-start',
        'secure-251',
        'multirate-link',
        'multirate-rx',
        'ft2-link',
        'phy-instant',
        'sec-subsystem',
    ):
        modes.add_argument('--' + mode, action='store_const', const=mode, dest='mode')
    ap.add_argument('--out', type=Path, help='new log and simulation directory')
    ap.add_argument('--aes8-source', type=Path, default=os.getenv('SLE_AES8_SOURCE'))
    ap.add_argument('--hdl-library', type=Path, default=os.getenv('SLE_FPGA_HDL_LIBRARY'))
    ap.add_argument('--iq-dir', type=Path, help='directory with iq_2m.mem and iq_4m.mem')
    ap.add_argument('--with-ft2-link', action='store_true')
    ap.add_argument('--long-tx', nargs='*', type=int, metavar='BYTES')
    args = ap.parse_args()
    if args.with_ft2_link and args.mode not in ('multirate-link', 'multirate-rx', 'secure-251'):
        ap.error('--with-ft2-link requires a multirate mode or --secure-251')
    if args.long_tx is not None:
        if args.mode != 'ft2-link' or not args.out:
            ap.error('--long-tx requires --ft2-link and a container-visible --out directory')
        args.long_tx = args.long_tx or [508, 1020, 1476, 1520]
        if any(n < 1 or n > 1520 for n in args.long_tx):
            ap.error('TX length outside 1..1520')
    if args.mode == 'multirate-rx' and not args.iq_dir:
        ap.error('--multirate-rx requires --iq-dir')
    if args.iq_dir and args.mode != 'multirate-rx':
        ap.error('--iq-dir requires --multirate-rx')
    if args.mode not in (None, 'control', 'timed-fastlock'):
        if not args.hdl_library or not (args.hdl_library / 'common/ad_mem.v').is_file():
            ap.error('provide the ADI HDL library with --hdl-library or SLE_FPGA_HDL_LIBRARY')
        if not args.aes8_source or not (args.aes8_source / 'AES128').is_dir():
            ap.error('provide the AES128 parent with --aes8-source or SLE_AES8_SOURCE')
    if args.mode != 'timed-fastlock' and not args.long_tx:
        require_icarus_break(ap)
    with workspace(args.out) as out:
        sim = Runner(out, timeout=1800)
        if args.mode in (None, 'timed-fastlock'):
            image = sim.compile(
                'tb_io_fastlock', [control_file('sle_io_fastlock.v'), HERE / 'tb_io_fastlock.sv']
            )
            print(sim.simulate(image, marker="PASS Fastlock").strip())
        if args.mode in (None, 'control'):
            control_check(sim)
        elif args.mode != 'timed-fastlock':
            transport(sim, args)


if __name__ == '__main__':
    main()
