# SPDX-License-Identifier: AGPL-3.0-only
"""Measure verified FT2 application delivery or exercise the framing locally."""

import argparse
from collections import deque
import hashlib
import json
import math
import os
from queue import Empty, Queue
import struct
import sys
from threading import Thread
import time


def group(index, payload, *, seed='ft2'):
    """Three notifications. The negotiated 1524 B includes LL, DTAP/SSAP and MIC."""
    if payload not in (1440, 1470, 1472):
        raise ValueError('use 1440, 1470 or 1472 net bytes per group')
    block = hashlib.shake_256(f'{seed}-{index}'.encode()).digest(payload)
    return tuple(
        struct.pack('<I', index * 3 + i) + block[i * payload // 3 : (i + 1) * payload // 3]
        for i in range(3)
    )


def latency_summary(delays):
    """Nearest-rank delivery latency in ms. Compute after stopping the throughput clock."""
    ordered = sorted(delays)
    return {
        key: 1000 * ordered[math.ceil(len(ordered) * pct / 100) - 1]
        for key, pct in [('p50', 50), ('p95', 95), ('p99', 99), ('max', 100)]
    }


def measure(tx, notifications, *, groups=12000, window=18, payload=1440, timeout=2, seed='ft2'):
    """Call after FT2_TX_READY. The peer reader queues (monotonic time, TERM RX hex).

    Use an unbuffered binary writer and a buffered line reader on the peer.
    The three records in a group share the timestamp before their common write.
    Each ends at its own peer read, including any in-flight queueing delay.
    The caller owns the connection timeout, STOP and final peer drain.
    """
    if window not in (9, 18, 27) or not 1 <= groups <= 0xFFFFFFFF // 3:
        raise ValueError('invalid in-flight window or group count')
    if not notifications.empty():
        raise ValueError('pending notifications before measurement')
    expected = deque()
    digest = hashlib.sha256()
    samples = []
    delays = []
    sent = 0
    # Start immediately before the first write. Refill one group at a time.
    start = None
    for received in range(groups):
        while sent < groups and len(expected) < window:
            records = group(sent, payload, seed=seed)
            packet = b''.join(struct.pack('<H', len(m)) + m for m in records)
            issued = time.monotonic()
            if start is None:
                start = last = previous = issued
            if tx.write(packet) != len(packet):
                raise OSError('short binary stdin write')
            expected.extend((issued, message) for message in records)
            sent += 1
        for i in range(3):
            stamp, line = notifications.get(timeout=timeout)
            message = bytes.fromhex(line.decode('ascii'))
            issued, original = expected.popleft()
            if stamp < last or stamp < issued or message != original:
                sequence = int.from_bytes(message[:4], 'little') if len(message) >= 4 else None
                raise ValueError(
                    f'expected notification {3 * received + i}, got {sequence}, '
                    f'bytes={len(message)}, ordered_time={stamp >= max(last, issued)}, '
                    f'content_match={message == original}'
                )
            delays.append(stamp - issued)
            digest.update(message[4:])
            last = stamp
        if (received + 1) % 400 == 0:
            if last <= previous:
                raise ValueError('invalid segment timestamps')
            samples.append(400 * payload * 8 / (last - previous))
            previous = last
    verified = time.monotonic()
    if expected or not notifications.empty() or not start < last <= verified:
        raise ValueError('extra data or invalid delivery timestamps')
    bits = groups * payload * 8
    return {
        'groups': groups,
        'window': window,
        'net_bytes': groups * payload,
        'sha256': digest.hexdigest(),
        'elapsed_s': last - start,
        'verified_s': verified - start,
        'delivery_ms': latency_summary(delays),
        'net_bps': bits / (last - start),
        'verified_bps': bits / (verified - start),
        'segments_400_groups_bps': samples,
        'meets_2mbps': bits >= 2_000_000 * (verified - start),
    }


class Loopback:
    """Unpack the binary stream into the same hex lines as a peer reader."""

    def __init__(self, notifications):
        self.notifications = notifications

    def write(self, packet):
        pos = 0
        while pos < len(packet):
            size = struct.unpack_from('<H', packet, pos)[0]
            pos += 2
            line = packet[pos : pos + size].hex().encode('ascii')
            self.notifications.put((time.monotonic(), line))
            pos += size
        return pos


def read_peer(notifications, count):
    # Keep the blocking reader independent of stdin's interpreter shutdown lock.
    with os.fdopen(os.dup(sys.stdin.fileno()), 'rb') as peer:
        for _ in range(count):
            line = peer.readline()
            if not line:
                return
            notifications.put((time.monotonic(), line.strip().removeprefix(b'TERM RX ')))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument('--loopback', action='store_true', help='offline framing check, no radio I/O')
    mode.add_argument('--stdio', action='store_true', help='binary TX on stdout, peer hex on stdin')
    parser.add_argument('--groups', type=int, default=12000)
    parser.add_argument('--window', type=int, choices=(9, 18, 27), default=18)
    parser.add_argument('--payload', type=int, choices=(1440, 1470, 1472), default=1440)
    parser.add_argument('--timeout', type=float, default=2, help='seconds per peer notification')
    args = parser.parse_args()
    if not 1 <= args.groups <= 0xFFFFFFFF // 3 or not 0 < args.timeout < math.inf:
        parser.error('invalid group count or timeout')
    notifications = Queue(maxsize=args.window)
    if args.stdio:
        tx = os.fdopen(os.dup(sys.stdout.fileno()), 'wb', buffering=0)
        Thread(target=read_peer, args=(notifications, 3 * args.groups), daemon=True).start()
    else:
        tx = Loopback(notifications)
    try:
        result = measure(
            tx,
            notifications,
            groups=args.groups,
            window=args.window,
            payload=args.payload,
            timeout=args.timeout,
        )
    except Empty:
        raise SystemExit('peer notification timed out or input closed') from None
    except (OSError, ValueError) as exc:
        raise SystemExit(str(exc)) from None
    result['mode'] = 'stdio' if args.stdio else 'loopback'
    if args.loopback:
        del result['meets_2mbps']
    print(json.dumps(result), file=sys.stderr if args.stdio else sys.stdout)


if __name__ == '__main__':
    main()
