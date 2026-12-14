#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""Finite runtime A1/A2 RX comparison, with independent GF(2) CRC division."""

import argparse
import json
from pathlib import Path
import re

import sys

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parents[1]))
from sim_runner import Runner, workspace, hashes, oracle_inputs, RTL, PHY


def remainder(value, polynomial):
    while value.bit_length() >= polynomial.bit_length():
        value ^= polynomial << (value.bit_length() - polynomial.bit_length())
    return value


def crc(bits, width, poly, init):
    message = 0
    for bit in bits:
        message = (message << 1) | bit
    return remainder(
        ((init & ((1 << width) - 1)) << len(bits)) ^ (message << width), (1 << width) | poly
    )


def low_bits(value, count):
    return [(value >> n) & 1 for n in range(count)]


def check_vector(line):
    k, conn, wide, length, empty, lid, seed, initial, info, n, bitstr = line.split()
    k, conn, wide, length, empty, seed, n = map(int, (k, conn, wide, length, empty, seed, n))
    lid, initial, info = (int(v, 16) for v in (lid, initial, info))
    # Independent polynomial construction, not the C helper's byte-array BCH.
    a = (lid << 2) | 1
    code = a | (remainder(a << 5, 0x25) << 26)
    r, mask = [1] * 5, 0
    for i in range(31):
        mask |= r[4] << i
        r = [r[1] ^ r[4]] + r[:4]
    sync = code ^ mask
    header = low_bits(info, 20)
    payload = sum((low_bits((j * 29 + k * 17 + length) & 255, 8) for j in range(length)), [])
    hc = crc(header, 12, 0x80F, sync & 0xFFF)
    width = 32 if wide else 24
    bc = crc(payload, width, 0x04C11DB7 if wide else 0x65B, initial)
    plain = header + low_bits(hc, 12)[::-1] + payload + low_bits(bc, width)[::-1]
    state = low_bits(seed, 7)
    result = low_bits(sync, 32)
    for bit in plain:
        out = state[6]
        result.append(bit ^ out)
        state = [out, state[0], state[1], state[2], state[3] ^ out, state[4], state[5]]
    assert len(bitstr) == n == 64 + length * 8 + width
    assert bitstr == ''.join(map(str, result)), f'GF2 mismatch case {k}'
    return dict(
        id=k,
        connect=conn,
        crc32=wide,
        length=length,
        empty=empty,
        lid=lid,
        seed=seed,
        initial=initial,
        info=info,
        count=n,
        sync=sync,
        bits=bitstr,
    )


def sync_reference(lid):
    a = (lid << 2) | 1
    code = a | (remainder(a << 5, 0x25) << 26)
    state, mask = [1] * 5, 0
    for bit in range(31):
        mask |= state[4] << bit
        state = [state[1] ^ state[4]] + state[:4]
    return code ^ mask


def check_config_bounds(out, sim, rtl_sources):
    # Boundary words come from independent GF(2) construction. Generated
    # words start/end in zero, so transition counts are even: 24/26, not 25/26.
    configs = [(1, 0, 0x66A275, seed, 0x551234) for seed in (0, 63, 64, 127)]
    configs += [
        (1, 0, lid, 77, 0x551234)
        for lid in (0, 1, 0xFFFFFE, 0xFFFFFF, 0x19, 0x0E, 0xDF83CF, 0xDF83CD)
    ]
    configs += [
        (1, 1, 0x66A275, 77, 0xD3A51234),
        (0, 0, 0xFFFFFF, 77, 0x555555),
        (0, 0, 0, 77, 0x555555),
        (0, 1, 0xFFFFFF, 77, 0x555555),
        (0, 0, 0xFFFFFF, 77, 0),
        (1, 0, 0x66A275, 77, 0x551234),
    ]
    rows = []
    with (out / 'config-bounds.txt').open('w') as f:
        f.write(f'{len(configs)}\n')
        for conn, wide, lid, seed, initial in configs:
            sync = sync_reference(lid)
            bits = low_bits(sync, 32)
            longest = current = 1
            for a, b in zip(bits, bits[1:]):
                current = current + 1 if a == b else 1
                longest = max(longest, current)
            transitions = sum(a != b for a, b in zip(bits, bits[1:]))
            error = (
                int(lid != 0xFFFFFF or wide or initial != 0x555555)
                if not conn
                else 2 if lid == 0xFFFFFF else 3 if longest >= 7 or transitions >= 26 else 0
            )
            f.write(f'{conn} {wide} {lid:x} {seed} {initial:x} {error} {sync:x}\n')
            rows.append(
                dict(
                    connect=conn,
                    crc32=wide,
                    lid=lid,
                    seed=seed,
                    initial=initial,
                    sync=sync,
                    max_run=longest,
                    transitions=transitions,
                    pl_error=error,
                )
            )
    c_cases = [(r['lid'], r['seed'], 32 if r['crc32'] else 24, 255) for r in rows if r['connect']]
    c_cases += [
        (0x1000000, 77, 24, 255),
        (0x66A275, 128, 24, 255),
        (0x66A275, 255, 24, 255),
        (0x66A275, 77, 16, 255),
        (0x66A275, 77, 24, 2048),
    ]
    binary = sim.oracle(HERE / "oracle.c", "-DFRAME_RX_CONFIG_BOUNDS")
    observed = sim.run(
        "bounds-c",
        [binary],
        ''.join(f'{lid:x} {seed} {crc_type} {limit}\n' for lid, seed, crc_type, limit in c_cases),
    )
    c_rows = []
    for spec, line in zip(c_cases, observed.splitlines(), strict=True):
        lid, seed, crc_type, limit, status, sync = line.split()
        actual = int(lid, 16), int(seed), int(crc_type), int(limit)
        assert actual == spec
        status = int(status)
        if actual[0] > 0xFFFFFF or actual[1] > 127 or actual[2] not in (24, 32) or actual[3] > 2047:
            assert status == 8, 'C field-width/type boundary must reject'
        if actual[0] <= 0xFFFFFF:
            assert int(sync, 16) == sync_reference(actual[0]), 'independent C BCH boundary'
        c_rows.append(
            dict(
                lid=actual[0],
                seed=actual[1],
                crc_type=actual[2],
                max_payload=actual[3],
                status=status,
                sync=int(sync, 16),
            )
        )
    image = sim.compile(
        "tb_frame_rx", [HERE / "tb_frame_rx.sv", *rtl_sources], parameters={"CONFIG_BOUNDS": 1}
    )
    text = sim.simulate(image, "+BOUNDS=config-bounds.txt")
    expected = (
        f"PASS config_bounds cases={len(rows)} rejected={sum(r['pl_error'] != 0 for r in rows)}"
    )
    assert expected in text
    return dict(
        scope='finite configuration admission and generic C input-domain characterization; no frame/RF/standard profile qualification',
        pl=rows,
        c=c_rows,
        summary=text.strip(),
    )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--out', type=Path)
    parser.add_argument('--bounds-only', action='store_true')
    parser.add_argument(
        '--read-clock', action='store_true', help='8MHz decoder / 20MHz payload reads'
    )
    args = parser.parse_args()
    if args.read_clock and args.bounds_only:
        parser.error('--read-clock requires the full receiver check')
    with workspace(args.out) as out:
        check(args, out)


def check(args, out):
    sim = Runner(out)
    bench = HERE / 'tb_frame_rx.sv'
    rtl_sources = [
        RTL / name
        for name in (
            'sle_phy_frame_rx.v',
            'sle_phy_rx_frame_chain.v',
            'sle_phy_lag1.v',
            'sle_phy_fm_discriminator.v',
        )
    ]
    sources = [
        Path(__file__).resolve(),
        HERE / 'oracle.c',
        bench,
        *oracle_inputs(),
        PHY / 'sle_phy.h',
        *rtl_sources,
    ]

    before = hashes(sources)
    (out / "inputs.json").write_text(json.dumps(before, indent=2) + "\n")
    result = dict(status="FAIL", input_hashes_unchanged=False, cases=[])
    try:
        if args.bounds_only:
            result.update(check_config_bounds(out, sim, rtl_sources))
            result['input_hashes_unchanged'] = before == hashes(sources)
            assert result['input_hashes_unchanged']
            result['status'] = 'PASS'
            print(result['summary'])
            return
        binary = sim.oracle(HERE / "oracle.c")
        vectors = [check_vector(line) for line in sim.run("oracle", [binary]).splitlines()]
        assert len(vectors) == 9
        with (out / 'vectors.txt').open('w') as f:
            f.write('9\n')
            for v in vectors:
                f.write(
                    f"{v['id']} {v['connect']} {v['crc32']} {v['length']} {v['empty']} "
                    f"{v['lid']:x} {v['seed']} {v['initial']:x} {v['info']:x} {v['count']} {v['sync']:x}\n"
                )
                f.write('\n'.join(v['bits']) + '\n')
        (out / 'gf2.json').write_text(
            json.dumps(
                dict(
                    status='PASS',
                    vectors=9,
                    method='integer polynomial long division; not production CRC32 frame support',
                ),
                indent=2,
            )
            + '\n'
        )
        params = (
            dict(PAYLOAD_READ_CLOCK=1, SOURCE_HALF=62.5, PROCESS_HALF=25) if args.read_clock else {}
        )
        image = sim.compile(bench.stem, [bench, *rtl_sources], parameters=params)
        text = sim.simulate(image, "+VECTORS=vectors.txt")
        match = re.findall(r'PASS frame_rx cycles=(\d+) transactions=(\d+)', text)
        assert len(match) == 1
        result['input_hashes_unchanged'] = before == hashes(sources)
        assert result['input_hashes_unchanged']
        result['cases'] = [
            dict(name='frame_rx', cycles=int(match[0][0]), transactions=int(match[0][1]))
        ]
        result['status'] = 'PASS'
        result['summary'] = text.strip()
        print(text.strip())
    finally:
        filename = 'bounds-result.json' if args.bounds_only else 'result.json'
        (out / filename).write_text(json.dumps(result, indent=2) + '\n')


if __name__ == '__main__':
    main()
