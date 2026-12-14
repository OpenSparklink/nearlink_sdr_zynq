#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""Decode a halted WS63 SLE v1 trace RAM dump (not a coherent live read).

The v1 format is defined by platforms/ws63/firmware/nearlink/modules/diagnostics/sle_debug_trace.h.
Times use the device-local clock_id, never host wall time. A successful API return
means submission succeeded; it does not establish asynchronous completion.
"""

import argparse
import json
from pathlib import Path
import struct
import sys

MAGIC = 0x534C4554
VERSION = 1
CAPACITY = 256
HEADER = struct.Struct('<IHHHHIIIII')
RECORD = struct.Struct('<QIHH6I')
BUFFER_BYTES = HEADER.size + CAPACITY * RECORD.size

EVENTS = {
    1: 'SLE_T_ENTRY',
    2: 'SLE_T_TASK',
    3: 'SLE_T_INIT',
    4: 'SLE_T_WAIT_BEGIN',
    5: 'SLE_T_WAIT_END',
    10: 'SLE_T_API_BEGIN',
    11: 'SLE_T_API_END',
    20: 'SLE_T_ENABLE_CB',
    21: 'SLE_T_SCAN_ENABLE_CB',
    22: 'SLE_T_SCAN_RESULT',
    23: 'SLE_T_NAME_MATCH',
    24: 'SLE_T_SCAN_DISABLE_CB',
    25: 'SLE_T_CONN_CB',
    26: 'SLE_T_PEER',
    27: 'SLE_T_PAIR_CB',
    28: 'SLE_T_EXCHANGE_CB',
    29: 'SLE_T_SERVICE_CB',
    30: 'SLE_T_PROPERTY_CB',
    31: 'SLE_T_DISCOVERY_DONE_CB',
    32: 'SLE_T_WRITE_CB',
    33: 'SLE_T_NOTIFY_CB',
    34: 'SLE_T_INDICATE_CB',
    35: 'SLE_T_ADV_ENABLE_CB',
    36: 'SLE_T_ADV_DISABLE_CB',
    37: 'SLE_T_READ_CB',
    38: 'SLE_T_SERVICE_START_CB',
    39: 'SLE_T_INVALID_INPUT',
    40: 'SLE_T_AUTH_CB',
}
APIS = {
    1: 'SLE_A_ENABLE',
    2: 'SLE_A_SET_SEEK',
    3: 'SLE_A_START_SEEK',
    4: 'SLE_A_STOP_SEEK',
    5: 'SLE_A_REMOVE_PAIR',
    6: 'SLE_A_CONNECT',
    7: 'SLE_A_PAIR',
    8: 'SLE_A_EXCHANGE',
    9: 'SLE_A_FIND',
    10: 'SLE_A_WRITE',
    11: 'SLE_A_NOTIFY',
    12: 'SLE_A_DISCOVERY_CALLBACKS',
    13: 'SLE_A_CONNECTION_CALLBACKS',
    14: 'SLE_A_SSAP_CALLBACKS',
    15: 'SLE_A_SET_ADV_PARAM',
    16: 'SLE_A_SET_ADV_DATA',
    17: 'SLE_A_START_ADV',
    18: 'SLE_A_SET_ADDR',
    19: 'SLE_A_REGISTER_SERVER',
    20: 'SLE_A_ADD_SERVICE',
    21: 'SLE_A_ADD_PROPERTY',
    22: 'SLE_A_ADD_DESCRIPTOR',
    23: 'SLE_A_START_SERVICE',
    24: 'SLE_A_SET_DEFAULT_EXCHANGE',
}
ROLES = {0: 'unknown', 1: 'client', 2: 'server'}
CALLBACKS = {
    3: 21,  # START_SEEK -> SCAN_ENABLE_CB
    4: 24,  # STOP_SEEK -> SCAN_DISABLE_CB
    6: 25,  # CONNECT -> CONN_CB
    17: 35,  # START_ADV -> ADV_ENABLE_CB
}


class TraceFormatError(ValueError):
    """Invalid or incomplete v1 RAM buffer."""


def _pair_intervals(events, begin_id, end_id, key_fn):
    """Pair only isolated begins. Overlap with the same key is ambiguous without thread IDs."""
    pending = {}
    intervals = []
    for event in events:
        if event['event_id'] == begin_id:
            key = key_fn(event)
            group = pending.setdefault(key, [])
            if group:
                for item in group:
                    item['status'] = 'ambiguous_overlap'
            interval = dict(
                role=event['role'],
                begin_sequence=event['sequence'],
                begin_time_us=event['time_us'],
                end_sequence=None,
                end_time_us=None,
                delta_us=None,
                status='ambiguous_overlap' if group else 'incomplete',
            )
            if begin_id == 10:
                interval.update(api_id=event['api_id'], api=event['api'])
            group.append(interval)
            intervals.append(interval)
        elif event['event_id'] == end_id:
            key = key_fn(event)
            group = pending.get(key, [])
            if not group:
                interval = dict(
                    role=event['role'],
                    begin_sequence=None,
                    begin_time_us=None,
                    end_sequence=event['sequence'],
                    end_time_us=event['time_us'],
                    delta_us=None,
                    status='orphan_end',
                )
                if begin_id == 10:
                    interval.update(api_id=event['api_id'], api=event['api'])
                    interval['return_code'] = event['return_code']
                intervals.append(interval)
                continue
            # The most recent begin is only a bookkeeping choice for ambiguous
            # windows; neither its end nor its elapsed time is asserted.
            interval = group.pop()
            if interval['status'] == 'ambiguous_overlap':
                if begin_id == 10:
                    interval['possible_end_sequences'] = [event['sequence']]
                continue
            interval['end_sequence'] = event['sequence']
            interval['end_time_us'] = event['time_us']
            interval['delta_us'] = event['time_us'] - interval['begin_time_us']
            interval['status'] = 'paired'
            if begin_id == 10:
                interval['return_code'] = event['return_code']
    return intervals


def _initialization(events, waits):
    stages = []
    for role in sorted({event['role_id'] for event in events}):
        landmarks = []
        for event_id in (1, 2, 3, 4):
            item = next(
                (e for e in events if e['role_id'] == role and e['event_id'] == event_id), None
            )
            if item:
                landmarks.append(item)
        ordered = []
        for item in landmarks:
            if not ordered or item['sequence'] > ordered[-1]['sequence']:
                ordered.append(item)
        landmarks = ordered
        for start, end in zip(landmarks, landmarks[1:]):
            stages.append(
                dict(
                    role=ROLES.get(role, f'unknown({role})'),
                    from_event=start['event'],
                    to_event=end['event'],
                    from_sequence=start['sequence'],
                    to_sequence=end['sequence'],
                    delta_us=end['time_us'] - start['time_us'],
                    qualification='first observed landmarks in the same role',
                )
            )
    return dict(stages=stages, wait_intervals=waits)


def _callback_candidates(events, calls):
    candidates = []
    for call in calls:
        if call['status'] != 'paired' or call['api_id'] not in CALLBACKS:
            continue
        callback_id = CALLBACKS[call['api_id']]
        # A subsequent same-API invocation bounds the temporal search window.
        later_begins = [
            e
            for e in events
            if e['role'] == call['role']
            and e['event_id'] == 10
            and e['api_id'] == call['api_id']
            and e['sequence'] > call['end_sequence']
        ]
        limit = later_begins[0]['sequence'] if later_begins else None
        matching = [
            e
            for e in events
            if call['return_code'] == 0
            and e['role'] == call['role']
            and e['event_id'] == callback_id
            and e['sequence'] > call['end_sequence']
            and (limit is None or e['sequence'] < limit)
        ]
        row = dict(
            role=call['role'],
            api=call['api'],
            begin_sequence=call['begin_sequence'],
            end_sequence=call['end_sequence'],
            submit_to_return_us=call['delta_us'],
            return_code=call['return_code'],
            callback_event=EVENTS[callback_id],
            callback_sequence=None,
            return_to_callback_us=None,
            submit_to_callback_us=None,
            qualification=(
                'same-role temporal candidate only; no causal or connection attribution'
                if call['return_code'] == 0
                else 'nonzero return: submission failed; no callback candidate assigned'
            ),
        )
        if matching:
            first = matching[0]
            row['callback_sequence'] = first['sequence']
            row['return_to_callback_us'] = first['time_us'] - call['end_time_us']
            row['submit_to_callback_us'] = first['time_us'] - call['begin_time_us']
            row['candidate_count'] = len(matching)
        candidates.append(row)
    return candidates


def decode_trace(data: bytes) -> dict:
    """Return parsed v1 dump as JSON-compatible data; raise TraceFormatError on corruption.

    Expects the complete 10,272-byte RAM object captured while the CPU is halted.
    Unused/unpublished record slots are ignored. The first retained sequence is
    zero in v1. A halt can interrupt the single serialized producer after its
    sequence reservation and before count/dropped publication; exactly one
    pending sequence is reported as an incomplete tail, never as an event.
    """
    if len(data) != BUFFER_BYTES:
        raise TraceFormatError(
            f'length {len(data)} != {BUFFER_BYTES} bytes (complete RAM buffer required)'
        )
    (
        magic,
        version,
        header_bytes,
        record_bytes,
        capacity,
        count,
        dropped,
        next_sequence,
        enabled,
        clock_id,
    ) = HEADER.unpack_from(data)
    for name, got, expected in (
        ('magic', magic, MAGIC),
        ('version', version, VERSION),
        ('header_bytes', header_bytes, HEADER.size),
        ('record_bytes', record_bytes, RECORD.size),
        ('capacity', capacity, CAPACITY),
    ):
        if got != expected:
            raise TraceFormatError(f'{name}: {got:#x} != {expected:#x}')
    if count > CAPACITY:
        raise TraceFormatError(f'count {count} exceeds capacity {CAPACITY}')
    if enabled not in (0, 1):
        raise TraceFormatError(f'enabled must be 0 or 1, got {enabled}')
    if dropped and count != CAPACITY:
        raise TraceFormatError('dropped is nonzero before the non-overwriting buffer is full')
    gap = next_sequence - (count + dropped)
    if gap not in (0, 1):
        raise TraceFormatError(
            f'next_sequence {next_sequence} inconsistent with count+dropped {count + dropped}; expected gap 0 or 1'
        )
    incomplete_tail = gap == 1
    integrity = dict(
        status='incomplete_tail' if incomplete_tail else 'complete',
        interrupted_producer=incomplete_tail,
        pending_sequence=next_sequence - 1 if incomplete_tail else None,
        pending_operation=(
            ('record_publication' if count < CAPACITY else 'dropped_increment')
            if incomplete_tail
            else None
        ),
        published_records=count,
    )
    warnings = (
        [
            'One reserved sequence is not published; halt may have interrupted the producer. Only count-published records are decoded; no pending event is fabricated.'
        ]
        if incomplete_tail
        else []
    )
    events = []
    previous_time = None
    for index in range(count):
        time_us, sequence, event_id, role_id, *args = RECORD.unpack_from(
            data, HEADER.size + index * RECORD.size
        )
        if sequence != index:
            raise TraceFormatError(f'record {index}: sequence {sequence} != {index}')
        if previous_time is not None and time_us < previous_time:
            raise TraceFormatError(f'record {index}: time_us {time_us} precedes {previous_time}')
        previous_time = time_us
        item = dict(
            sequence=sequence,
            time_us=time_us,
            event_id=event_id,
            event=EVENTS.get(event_id, f'UNKNOWN_EVENT_{event_id}'),
            role_id=role_id,
            role=ROLES.get(role_id, f'unknown({role_id})'),
            rawargs=args,
        )
        if event_id in (10, 11):
            item['api_id'] = args[0]
            item['api'] = APIS.get(args[0], f'UNKNOWN_API_{args[0]}')
            if event_id == 11:
                item['return_code'] = args[1]
                item['params'] = args[2:]
            else:
                item['params'] = args[1:]
        events.append(item)
    calls = _pair_intervals(events, 10, 11, lambda e: (e['role_id'], e['api_id']))
    waits = _pair_intervals(events, 4, 5, lambda e: e['role_id'])
    return dict(
        format='ws63-sle-trace-v1',
        integrity=integrity,
        warnings=warnings,
        header=dict(
            magic=magic,
            version=version,
            header_bytes=header_bytes,
            record_bytes=record_bytes,
            capacity=capacity,
            count=count,
            dropped=dropped,
            next_sequence=next_sequence,
            enabled=bool(enabled),
            clock_id=clock_id,
        ),
        events=events,
        api_calls=calls,
        initialization=_initialization(events, waits),
        callback_candidates=_callback_candidates(events, calls),
        limitations=[
            'Halted dump required; live reads can be inconsistent.',
            'Device-local time_us is not host time.',
            'API return indicates submission, not asynchronous completion.',
            'No thread or connection ID in v1: overlapping same-API calls cannot be paired; callback candidates are temporal only.',
        ],
    )


def decode_file(path: str | Path) -> dict:
    """Convenience entry point for a later dump tool."""
    return decode_trace(Path(path).read_bytes())


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('binary', type=Path, help='complete halted RAM buffer binary')
    parser.add_argument('--output', type=Path, required=True, help='decoded JSON path')
    parser.add_argument('--events-jsonl', type=Path, help='optional event-per-line JSON')
    args = parser.parse_args(argv)
    try:
        decoded = decode_file(args.binary)
        args.output.write_text(json.dumps(decoded, ensure_ascii=False, indent=2) + '\n')
        if args.events_jsonl:
            args.events_jsonl.write_text(
                ''.join(json.dumps(e, ensure_ascii=False) + '\n' for e in decoded['events'])
            )
    except (OSError, TraceFormatError) as exc:
        print(f'ws63_trace_decode: {exc}', file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
