# SPDX-License-Identifier: AGPL-3.0-only
"""Synthetic halted-RAM fixtures for the independent v1 wire layout."""

import json
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import unittest

import ws63_trace_decode as decoder

# Keep the fixture layout literal so format-size mistakes in the decoder are caught.
HEADER_LAYOUT = '<IHHHHIIIII'
RECORD_LAYOUT = '<QIHH6I'
HEADER_SIZE = 32
RECORD_SIZE = 40
CAPACITY = 256


def dump(records=(), *, dropped=0, enabled=1, **header_changes):
    fields = dict(
        magic=0x534C4554,
        version=1,
        header_bytes=HEADER_SIZE,
        record_bytes=RECORD_SIZE,
        capacity=CAPACITY,
        count=len(records),
        dropped=dropped,
        next_sequence=len(records) + dropped,
        enabled=enabled,
        clock_id=1,
    )
    fields.update(header_changes)
    data = bytearray(HEADER_SIZE + CAPACITY * RECORD_SIZE)
    struct.pack_into(HEADER_LAYOUT, data, 0, *fields.values())
    for index, (time_us, event, role, args) in enumerate(records):
        struct.pack_into(
            RECORD_LAYOUT,
            data,
            HEADER_SIZE + RECORD_SIZE * index,
            time_us,
            index,
            event,
            role,
            *args
        )
    return bytes(data)


def record(time_us, event, role=1, *args):
    return time_us, event, role, (*args, *((0,) * (6 - len(args))))


class DecodeTests(unittest.TestCase):
    def test_layout_names_init_wait_and_temporal_callback(self):
        binary = dump(
            [
                record(100, 1),
                record(120, 2),
                record(130, 3),
                record(140, 4),
                record(160, 5),
                record(200, 10, 1, 4, 7),
                record(205, 22),
                record(220, 11, 1, 4, 0, 8),
                record(230, 24),
                record(300, 10, 1, 3),
                record(312, 11, 1, 3, 1),
                record(320, 21),
                record(400, 10, 1, 6),
                record(450, 11, 1, 6, 0),
                record(500, 25),
            ]
        )
        self.assertEqual(len(binary), 10272)
        result = decoder.decode_trace(binary)
        self.assertEqual(result['header']['count'], 15)
        self.assertEqual(result['events'][5]['event'], 'SLE_T_API_BEGIN')
        self.assertEqual(result['events'][5]['api'], 'SLE_A_STOP_SEEK')
        self.assertEqual(result['events'][5]['role'], 'client')
        self.assertEqual(result['events'][5]['time_us'], 200)
        self.assertEqual(result['events'][5]['rawargs'], [4, 7, 0, 0, 0, 0])
        self.assertEqual(result['events'][7]['params'], [8, 0, 0, 0])
        self.assertEqual(result['events'][7]['return_code'], 0)
        self.assertEqual([s['delta_us'] for s in result['initialization']['stages']], [20, 10, 10])
        self.assertEqual(result['initialization']['wait_intervals'][0]['delta_us'], 20)
        self.assertEqual([c['delta_us'] for c in result['api_calls']], [20, 12, 50])
        self.assertEqual(
            [c['return_to_callback_us'] for c in result['callback_candidates']], [10, None, 50]
        )
        self.assertEqual(result['callback_candidates'][1]['return_code'], 1)
        self.assertIn('submission failed', result['callback_candidates'][1]['qualification'])
        self.assertTrue('temporal' in result['callback_candidates'][0]['qualification'])

    def test_disabled_empty_and_unknown_values_are_preserved(self):
        empty = decoder.decode_trace(dump(enabled=0))
        self.assertFalse(empty['header']['enabled'])
        self.assertEqual(empty['events'], [])
        result = decoder.decode_trace(
            dump(
                [
                    record(20, 999, 9, 0xABCDEF01),
                    record(21, 10, 9, 700),
                    record(22, 11, 9, 700, 0xFFFFFFFF),
                ],
                enabled=0,
            )
        )
        self.assertEqual(result['events'][0]['event'], 'UNKNOWN_EVENT_999')
        self.assertEqual(result['events'][0]['rawargs'][0], 0xABCDEF01)
        self.assertEqual(result['events'][1]['api'], 'UNKNOWN_API_700')
        self.assertEqual(result['api_calls'][0]['return_code'], 0xFFFFFFFF)

    def test_full_buffer_retains_earliest_records_and_reports_drops(self):
        rows = [record(i * 2, 22, 1, i) for i in range(CAPACITY)]
        result = decoder.decode_trace(dump(rows, dropped=7))
        self.assertEqual(result['header']['count'], 256)
        self.assertEqual(result['header']['dropped'], 7)
        self.assertEqual(result['header']['next_sequence'], 263)
        self.assertEqual(result['events'][-1]['sequence'], 255)
        self.assertEqual(result['events'][-1]['rawargs'][0], 255)

    def test_rejects_truncation_and_corrupt_header_fields(self):
        good = dump([record(10, 22)])
        for bad in (good[:-1], good[:20], good + b'\0'):
            with self.subTest(length=len(bad)), self.assertRaisesRegex(
                decoder.TraceFormatError, 'length'
            ):
                decoder.decode_trace(bad)
        for changes, expected in [
            ({'magic': 0}, 'magic'),
            ({'version': 2}, 'version'),
            ({'header_bytes': 28}, 'header_bytes'),
            ({'record_bytes': 36}, 'record_bytes'),
            ({'capacity': 255}, 'capacity'),
            ({'count': 257}, 'count'),
            ({'enabled': 2}, 'enabled'),
            ({'dropped': 1}, 'dropped'),
            ({'next_sequence': 3}, 'next_sequence'),
        ]:
            with self.subTest(changes=changes), self.assertRaisesRegex(
                decoder.TraceFormatError, expected
            ):
                decoder.decode_trace(dump([record(10, 22)], **changes))
        with self.assertRaisesRegex(decoder.TraceFormatError, 'next_sequence'):
            decoder.decode_trace(
                dump([record(i, 22) for i in range(256)], dropped=2, next_sequence=256)
            )

    def test_single_pending_sequence_decodes_only_published_records(self):
        # A partially initialized slot after count is garbage, not another
        # event. Halt can stop at any field store before count publication.
        raw = bytearray(dump([record(10, 22)], next_sequence=2))
        raw[HEADER_SIZE + RECORD_SIZE : HEADER_SIZE + 2 * RECORD_SIZE] = b'\xff' * RECORD_SIZE
        result = decoder.decode_trace(raw)
        self.assertEqual(len(result['events']), 1)
        self.assertEqual(result['events'][0]['sequence'], 0)
        self.assertEqual(
            result['integrity'],
            dict(
                status='incomplete_tail',
                interrupted_producer=True,
                pending_sequence=1,
                pending_operation='record_publication',
                published_records=1,
            ),
        )
        self.assertTrue(result['warnings'])
        empty = decoder.decode_trace(dump(next_sequence=1))
        self.assertEqual(empty['events'], [])
        self.assertEqual(empty['integrity']['pending_sequence'], 0)
        for next_sequence in (0, 3, 10):
            with self.subTest(next_sequence=next_sequence), self.assertRaises(
                decoder.TraceFormatError
            ):
                decoder.decode_trace(dump([record(10, 22)], next_sequence=next_sequence))

    def test_pending_drop_at_full_capacity_is_not_fabricated(self):
        retained = [record(i, 22) for i in range(CAPACITY)]
        result = decoder.decode_trace(dump(retained, dropped=7, next_sequence=264))
        self.assertEqual(len(result['events']), CAPACITY)
        self.assertEqual(result['header']['dropped'], 7)  # Pending drop not counted yet.
        self.assertEqual(result['integrity']['pending_operation'], 'dropped_increment')
        self.assertEqual(result['integrity']['pending_sequence'], 263)
        with self.assertRaises(decoder.TraceFormatError):
            decoder.decode_trace(dump(retained, dropped=7, next_sequence=265))
        with self.assertRaisesRegex(decoder.TraceFormatError, 'dropped'):
            decoder.decode_trace(dump([record(10, 22)], dropped=1, next_sequence=3))
        complete = decoder.decode_trace(dump(retained, dropped=7))
        self.assertEqual(complete['integrity']['status'], 'complete')
        self.assertEqual(complete['warnings'], [])

    def test_rejects_record_sequence_and_time_reversal(self):
        data = bytearray(dump([record(100, 22), record(110, 23)]))
        struct.pack_into('<I', data, HEADER_SIZE + RECORD_SIZE + 8, 3)
        with self.assertRaisesRegex(decoder.TraceFormatError, 'sequence'):
            decoder.decode_trace(data)
        data = bytearray(dump([record(100, 22), record(99, 23)]))
        with self.assertRaisesRegex(decoder.TraceFormatError, 'time_us'):
            decoder.decode_trace(data)

    def test_overlapping_same_api_is_ambiguous_not_lifo_paired(self):
        result = decoder.decode_trace(
            dump(
                [
                    record(1, 10, 1, 6),
                    record(2, 10, 1, 6),
                    record(3, 11, 1, 6, 0),
                    record(4, 11, 1, 6, 0),
                    record(5, 11, 1, 6, 0),
                    record(6, 10, 2, 6),
                    record(9, 11, 2, 6, 0),
                    record(10, 25, 2),
                ]
            )
        )
        self.assertEqual(
            [c['status'] for c in result['api_calls']],
            ['ambiguous_overlap', 'ambiguous_overlap', 'orphan_end', 'paired'],
        )
        self.assertEqual([c['delta_us'] for c in result['api_calls']], [None, None, None, 3])
        self.assertEqual(len(result['callback_candidates']), 1)
        self.assertEqual(result['callback_candidates'][0]['role'], 'server')

    def test_cli_json_jsonl_and_nonzero_on_bad_input(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            binary, output, jsonl = (
                root / name for name in ('raw.bin', 'decoded.json', 'events.jsonl')
            )
            binary.write_bytes(dump([record(9, 22)]))
            command = [
                sys.executable,
                str(Path(decoder.__file__)),
                str(binary),
                '--output',
                str(output),
                '--events-jsonl',
                str(jsonl),
            ]
            done = subprocess.run(command, capture_output=True, text=True)
            self.assertEqual(done.returncode, 0, done.stderr)
            self.assertEqual(json.loads(output.read_text())['header']['count'], 1)
            self.assertEqual(json.loads(jsonl.read_text())['event'], 'SLE_T_SCAN_RESULT')
            output.unlink()
            binary.write_bytes(binary.read_bytes()[:-1])
            failed = subprocess.run(command, capture_output=True, text=True)
            self.assertNotEqual(failed.returncode, 0)
            self.assertIn('length', failed.stderr)
            self.assertFalse(output.exists())


if __name__ == '__main__':
    unittest.main()
