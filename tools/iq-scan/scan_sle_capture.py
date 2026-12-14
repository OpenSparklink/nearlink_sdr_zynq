#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""Scan IQ16 for FT1 broadcasts, or run a C scanner for connection frames.

For each 1 MHz channel inside the capture: digital downconversion, low-pass,
FM discriminator, hard bits at every sample phase, exact sync search, then
decode with sle_frame_reference.decode_frame (CRC12/CRC24 checked). Whitening
seed defaults to the physical channel number per GB/T 46803.1 table 25.
Only frames whose sync matches exactly are reported; this is not a complete
receiver and says nothing about missed frames.
"""

import argparse
import json
from pathlib import Path
import subprocess
import sys

import numpy as np

sys.path.insert(
    0, str(Path(__file__).resolve().parents[2] / 'verification/software/sle-stack/tools')
)
import sle_frame_reference as ref  # noqa: E402


def seed_for(freq_mhz: int) -> int:
    if freq_mhz == 2402:
        return 76
    if 2403 <= freq_mhz <= 2423:
        return freq_mhz - 2403
    if freq_mhz == 2424:
        return 77
    if 2425 <= freq_mhz <= 2479:
        return freq_mhz - 2404
    if freq_mhz == 2480:
        return 78
    raise ValueError(f"{freq_mhz} MHz is not a 2.4 GHz SLE physical channel")


def lowpass(x, fs, cutoff=700e3, taps=63):
    n = np.arange(taps) - (taps - 1) / 2
    h = np.sinc(2 * cutoff / fs * n) * np.hamming(taps)
    h /= h.sum()
    return np.convolve(x, h.astype(np.float32), mode='same')


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument('capture_dir', type=Path)
    ap.add_argument('--iq-file', type=Path, help='override capture_dir/capture.iq16')
    ap.add_argument('--scanner', type=Path, help='path to sle_capture_scan for connection frames')
    ap.add_argument('--lid', help='connection LID in hex')
    ap.add_argument('--crc-init', help='connection CRC seed (decimal or 0x...)')
    ap.add_argument('--start', type=float, default=0.0, help='seconds into file')
    ap.add_argument('--dur', type=float, default=None)
    ap.add_argument('--channels', type=int, nargs='*', default=None, help='MHz list')
    ap.add_argument('--sync', default=ref.SYNC_BITS)
    ap.add_argument('--seed', type=int, help='override whitening seed (0..127)')
    ap.add_argument('--chunk', type=float, help='broadcast scan chunk in seconds (default 1)')
    ap.add_argument('--out', type=Path, default=None)
    args = ap.parse_args()
    meta = json.loads((args.capture_dir / 'metadata.json').read_text())
    fs, lo = meta['fs'], meta['lo_hz']
    iq_path = args.iq_file or args.capture_dir / 'capture.iq16'
    if args.scanner:
        if not args.lid or not args.crc_init:
            ap.error('--scanner requires --lid and --crc-init')
        if (
            args.start
            or args.dur is not None
            or args.seed is not None
            or args.chunk is not None
            or args.sync != ref.SYNC_BITS
            or len(args.channels or []) > 1
        ):
            ap.error(
                'connection mode scans the entire file on all channels or one selected channel'
            )
        cmd = [args.scanner.resolve(), iq_path, str(int(fs)), str(int(lo)), args.lid, args.crc_init]
        if args.channels:
            cmd.append(str(args.channels[0]))
        if args.out:
            with args.out.open('x') as output:
                return subprocess.call(cmd, stdout=output)
        return subprocess.call(cmd)
    if args.lid is not None or args.crc_init is not None:
        ap.error('--lid and --crc-init require --scanner')
    if args.start < 0 or (args.dur is not None and args.dur <= 0):
        ap.error('--start must be nonnegative and --dur positive')
    if args.seed is not None and not 0 <= args.seed <= 127:
        ap.error('--seed must be in 0..127')
    if len(args.sync) != 32 or set(args.sync) - {'0', '1'}:
        ap.error('--sync must contain 32 binary digits')
    sps = fs / 1e6
    if sps < 2 or abs(sps - round(sps)) > 1e-9:
        raise SystemExit('need integer samples per symbol')
    sps = int(round(sps))
    if iq_path.stat().st_size % 4:
        ap.error('truncated IQ sample')
    raw = np.memmap(iq_path, dtype='<i2', mode='r')
    total = raw.size // 2
    half = fs / 2 - 0.6e6
    chans = args.channels or [f for f in range(2402, 2481) if abs(f * 1e6 - lo) <= half]
    for f in chans:
        try:
            seed_for(f)
        except ValueError as exc:
            ap.error(str(exc))
    skeleton = int(args.start * fs)
    baseline = total if args.dur is None else min(total, skeleton + int(args.dur * fs))
    step = int(fs if args.chunk is None else args.chunk * fs)
    if step <= 0:
        ap.error('--chunk must span at least one sample')
    guard = 4000 * sps
    sync = args.sync
    found = []
    for c0 in range(skeleton, baseline, step):
        a = max(skeleton, c0 - guard)
        # Look ahead to decode frames starting just before the next chunk.
        b = min(baseline, c0 + step + guard)
        seg = raw[2 * a : 2 * b].astype(np.float32).view(np.complex64)
        t = np.arange(a, b) / fs
        for f in chans:
            x = seg * np.exp(-2j * np.pi * (f * 1e6 - lo) * t).astype(np.complex64)
            x = lowpass(x, fs)
            d = np.angle(x[1:] * np.conj(x[:-1]))
            for ph in range(sps):
                bits = (d[ph::sps] > 0).astype(np.uint8)
                s = (bits + ord('0')).tobytes().decode('ascii')
                idx = s.find(sync)
                while idx >= 0:
                    sample = a + 1 + ph + idx * sps
                    if c0 <= sample < min(baseline, c0 + step):
                        seed = args.seed if args.seed is not None else seed_for(f)
                        rec = {
                            't_s': round(sample / fs, 7),
                            'sample': int(sample),
                            'freq_mhz': f,
                            'phase': ph,
                            'seed': seed,
                        }
                        try:
                            frame = s[idx : idx + 32 + 32 + 255 * 8 + 24]
                            dec = ref.decode_frame(frame, white_seed=seed)
                            header = ref.xor_bits(frame[32:38], ref.whitening_bits(6, seed=seed))
                            rec.update(
                                crc12=dec['header_crc12_ok'],
                                crc24=dec['payload_crc24_ok'],
                                length=len(dec['payload_hex']) // 2,
                                btype=ref.lsb_number(header[:3]),
                                ptype=ref.lsb_number(header[3:]),
                                payload=dec['payload_hex'],
                            )
                        except ValueError as exc:
                            rec['error'] = str(exc)
                        found.append(rec)
                    idx = s.find(sync, idx + 1)
    # keep one record per frame (best phase): prefer crc-ok, dedupe within 3 symbols
    found.sort(key=lambda r: (r['freq_mhz'], r['sample']))
    uniq = []
    for r in found:
        if (
            uniq
            and uniq[-1]['freq_mhz'] == r['freq_mhz']
            and abs(uniq[-1]['sample'] - r['sample']) <= 3 * sps
        ):
            if r.get('crc24') and not uniq[-1].get('crc24'):
                uniq[-1] = r
            continue
        uniq.append(r)
    uniq.sort(key=lambda r: r['sample'])
    out = {
        'capture': str(args.capture_dir),
        'fs': fs,
        'lo_hz': lo,
        'channels_mhz': chans,
        'window_s': [skeleton / fs, baseline / fs],
        'sync_bits': sync,
        'frames': uniq,
    }
    if args.out:
        args.out.write_text(json.dumps(out, indent=1) + '\n')
    for r in uniq:
        print(
            r['t_s'],
            r['freq_mhz'],
            r.get('crc12'),
            r.get('crc24'),
            r.get('btype'),
            r.get('ptype'),
            r.get('length'),
            (r.get('payload') or r.get('error', ''))[:120],
        )
    print(
        f'frames: {len(uniq)}  crc-ok: {sum(1 for r in uniq if r.get("crc12") and r.get("crc24"))}'
    )


if __name__ == '__main__':
    sys.exit(main())
