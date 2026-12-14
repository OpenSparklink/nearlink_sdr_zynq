# SPDX-License-Identifier: AGPL-3.0-only
"""Finite synthetic channel; no receiver decision algorithm or bit oracle here."""

import math

FS = 4_000_000
PAD = 32


def quantize(value):
    """Nearest integer, exact half ties away from zero; signed-16 saturation."""
    rounded = math.floor(value + 0.5) if value >= 0 else math.ceil(value - 0.5)
    return max(-32768, min(32767, rounded)), not -32768 <= rounded <= 32767


def sample_at(iq, n, fraction, cfo):
    """Unquantized complex channel sample; sample time, never handshake clock."""

    def at(k):
        return complex(*iq[k]) if 0 <= k < len(iq) else 0j

    sample = (1 - fraction) * at(n) + fraction * at(n + 1)
    phase = 2 * math.pi * (cfo * (4 * n + int(4 * fraction)) % (4 * FS)) / (4 * FS)
    return sample * complex(math.cos(phase), math.sin(phase))


def channel(iq, fraction, cfo):
    """y[n]=Q16(lerp(x[n],x[n+1],a)*exp(j*2*pi*f*(n+a)/Fs)).

    x is zero extended. n=-PAD..len(x)+PAD-1, tag=n+PAD. Gain=1.
    Positive fraction samples later, not a delay; phase zero is TX index 0.
    Double precision math, one final quantization per component, no SRO/noise.
    """
    if fraction not in (0, 0.25, 0.5, 0.75) or cfo not in (0, -150000, 150000):
        raise ValueError('outside preregistered grid')
    rows, saturated = [], 0
    for n in range(-PAD, len(iq) + PAD):
        sample = sample_at(iq, n, fraction, cfo)
        i, si = quantize(sample.real)
        q, sq = quantize(sample.imag)
        rows.append((i, q))
        saturated += si + sq
    return rows, saturated


def payload(trial, length, tag=0xE0144001):
    """Independent Python check of the synthetic C payload pattern."""
    prefix = b'SLEF' + tag.to_bytes(4, 'little') + trial.to_bytes(2, 'little')
    return prefix + bytes(
        ((73 * i) ^ (i >> 3) ^ (i >> 8) ^ 0x5A ^ (29 * trial) ^ (tag >> (8 * (i & 3)))) & 255
        for i in range(10, length)
    )


def compare_bits(decisions, golden, anchor, fraction):
    """Compare at anchor+4*k; golden comes from software framing, not FM."""
    errors = []
    for k, expected in enumerate(golden):
        sample = anchor + 4 * k
        actual = decisions[sample]
        if actual != expected:
            errors.append(
                dict(
                    bit=k,
                    sample=sample,
                    tx_position=sample - PAD + fraction,
                    expected=expected,
                    actual=actual,
                    field=(
                        'sync'
                        if k < 32
                        else (
                            'header'
                            if k < 52
                            else (
                                'header_crc'
                                if k < 64
                                else 'payload' if k < len(golden) - 24 else 'body_crc'
                            )
                        )
                    ),
                )
            )
    return dict(
        compared_bits=len(golden), errors=len(errors), first_error=errors[0] if errors else None
    )


def require(condition, message):
    if not condition:
        raise ValueError(message)


def validate_events(events, result):
    require(
        not any(e['event'] == 'truncated' for e in events), 'truncated candidate; fixture invalid'
    )
    require(
        all(e['segment'] == 1 and 0 <= e['lane'] < 4 for e in events), 'event segment/lane invalid'
    )
    require(
        sum(e['event'] == 'body_fail' for e in events) == result['crc24'],
        'body event/count mismatch',
    )
    require(
        sum(e['event'] == 'header_fail' for e in events) == result['crc12'],
        'header event/count mismatch',
    )
    require(
        sum(e['event'] == 'body_ok' for e in events) == result['frames'] + result['duplicates'],
        'successful candidate/frame/duplicate conservation mismatch',
    )
    require(
        result['gap'] == 1 and result['overflow'] == result['unsupported'] == result['crc32'] == 0,
        'unexpected gap/overflow/unsupported/CRC32; fixture invalid',
    )
    seen_sync, headers, stages = {}, {}, {}
    for e in events:
        key = (e['lane'], e['segment'], e['sync'])
        require(e['sample'] % 4 == e['lane'] and e['sync'] % 4 == e['lane'], 'event/lane mismatch')
        if e['event'] == 'sync':
            require(
                key not in seen_sync and e['sample'] == e['sync'] + 124, 'sync tag/duplicate event'
            )
            seen_sync[key] = e
            stages[key] = 'sync'
        else:
            require(key in seen_sync, 'verdict missing prior sync context')
            if e['event'] in ('header_ok', 'header_fail'):
                require(stages[key] == 'sync', 'duplicate/out-of-order header event')
                stages[key] = e['event']
                require(e['sample'] == e['sync'] + 4 * 63, 'header event alignment')
                if e['event'] == 'header_ok':
                    headers[key] = e
            else:
                require(e['event'] in ('body_ok', 'body_fail'), 'unknown event')
                require(stages[key] == 'header_ok', 'duplicate/out-of-order body event')
                stages[key] = e['event']
                require(
                    key in headers and headers[key]['info'] == e['info'],
                    'body missing matching header',
                )
                require(
                    e['sample'] == e['sync'] + 4 * (87 + 8 * (e['info'] >> 9)),
                    'body event alignment',
                )


def validate_deliveries(frames, events):
    """Every delivered frame belongs to one unique, fully observed good candidate."""
    good = {
        (e['lane'], e['segment'], e['sync'], e['info']) for e in events if e['event'] == 'body_ok'
    }
    delivered = set()
    for frame in frames:
        require(
            all(type(frame[k]) is int for k in ('lane', 'segment', 'sync', 'info', 'length')),
            'delivered identity types',
        )
        require(
            0 <= frame['lane'] < 4
            and frame['segment'] == 1
            and 0 <= frame['sync'] < 2**64
            and frame['sync'] % 4 == frame['lane'],
            'delivered identity/range/phase',
        )
        require(
            0 < frame['length'] <= 2047 and frame['info'] >> 9 == frame['length'],
            'delivered length/header mismatch',
        )
        key = (frame['lane'], frame['segment'], frame['sync'], frame['info'])
        require(
            key in good and key not in delivered, 'delivery missing unique successful candidate'
        )
        delivered.add(key)
