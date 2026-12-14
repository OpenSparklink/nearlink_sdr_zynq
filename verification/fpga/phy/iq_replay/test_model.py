# SPDX-License-Identifier: AGPL-3.0-only
import unittest
from model import PAD, channel, compare_bits, quantize, sample_at


class ModelTests(unittest.TestCase):
    def test_identity_and_zero_extension(self):
        iq = [(100, -300), (-200, 400)]
        rows, clips = channel(iq, 0, 0)
        self.assertEqual(rows, [(0, 0)] * PAD + iq + [(0, 0)] * PAD)
        self.assertEqual(clips, 0)
        rows, _ = channel(iq, 0.25, 0)
        self.assertEqual(rows[PAD - 1 : PAD + 2], [(25, -75), (25, -125), (-150, 300)])

    def test_rotation_at_fractional_time(self):
        import math

        for cfo in (-150000, 150000):
            rows, _ = channel([(10000, 0)] * 3, 0.5, cfo)
            angle = 2 * math.pi * cfo * 1.5 / 4000000
            self.assertEqual(
                rows[PAD + 1], (round(10000 * math.cos(angle)), round(10000 * math.sin(angle)))
            )

    def test_rounding_saturation_and_bounds(self):
        self.assertEqual(
            [quantize(x) for x in (0.5, -0.5, 32767.5, -32768.5)],
            [(1, False), (-1, False), (32767, True), (-32768, True)],
        )
        with self.assertRaises(ValueError):
            channel([(0, 0)], 0.125, 0)

    def test_unquantized_differential_cfo(self):
        import cmath
        import math

        iq = [(900, -700), (1200, 300), (400, 1100)]
        for cfo in (-150000, 150000):
            base = sample_at(iq, 1, 0.25, 0) * sample_at(iq, 0, 0.25, 0).conjugate()
            shifted = sample_at(iq, 1, 0.25, cfo) * sample_at(iq, 0, 0.25, cfo).conjugate()
            self.assertAlmostEqual(
                cmath.phase(shifted / base), math.radians(13.5) * cfo / 150000, places=12
            )

    def test_known_bit_alignment(self):
        bits = [0, 1, 1, 0]
        decisions = {80 + 4 * k: b for k, b in enumerate(bits)}
        self.assertIsNone(compare_bits(decisions, bits, 80, 0.25)['first_error'])
        decisions[88] = 0
        self.assertEqual(
            compare_bits(decisions, bits, 80, 0.25)['first_error'],
            dict(bit=2, sample=88, tx_position=56.25, expected=1, actual=0, field='sync'),
        )
        bits = [0] * 89
        decisions = {80 + 4 * k: b for k, b in enumerate(bits)}
        decisions[80 + 4 * 64] = 1
        error = compare_bits(decisions, bits, 80, 0)['first_error']
        self.assertEqual((error['bit'], error['field'], error['sample']), (64, 'payload', 336))

    def test_candidate_context_rejects(self):
        from copy import deepcopy
        from model import validate_events

        result = dict(
            crc24=1, crc12=0, crc32=0, gap=1, overflow=0, unsupported=0, frames=0, duplicates=0
        )
        events = [
            dict(event=e, lane=0, segment=1, sync=80, sample=80 + 4 * j, info=256 << 9)
            for e, j in [('sync', 31), ('header_ok', 63), ('body_fail', 87 + 8 * 256)]
        ]
        validate_events(events, result)
        for key, value in [
            ('segment', 2),
            ('sync', 80 - 124),
            ('info', 257 << 9),
            ('event', 'truncated'),
        ]:
            bad = deepcopy(events)
            bad[-1][key] = value
            with self.subTest(key=key), self.assertRaises(ValueError):
                validate_events(bad, result)
        for key in ('gap', 'overflow'):
            bad_result = dict(result, **{key: result[key] + 1})
            with self.subTest(counter=key), self.assertRaises(ValueError):
                validate_events(events, bad_result)

    def test_success_evidence_completeness(self):
        from copy import deepcopy
        from model import validate_events, validate_deliveries

        result = dict(
            crc24=0, crc12=0, crc32=0, gap=1, overflow=0, unsupported=0, frames=1, duplicates=0
        )
        events = [
            dict(event=e, lane=0, segment=1, sync=80, sample=80 + 4 * j, info=256 << 9)
            for e, j in [('sync', 31), ('header_ok', 63), ('body_ok', 87 + 8 * 256)]
        ]
        frame = dict(lane=0, segment=1, sync=80, info=256 << 9, length=256)
        validate_events(events, result)
        validate_deliveries([frame], events)
        for bad in (
            [events[0]],
            events[:2],
            [events[0], events[-1]],
            events[:2] + [events[1], events[-1]],
        ):
            with self.subTest(events=bad), self.assertRaises(ValueError):
                validate_events(bad, result)
        with self.assertRaises(ValueError):
            validate_events(events + [events[-1]], dict(result, duplicates=1))
        for key, value in [
            ('lane', 99),
            ('sync', 999999),
            ('sync', 84),
            ('segment', 2),
            ('info', 257 << 9),
        ]:
            bad = deepcopy(frame)
            bad[key] = value
            with self.subTest(key=key, value=value), self.assertRaises(ValueError):
                validate_deliveries([bad], events)
        with self.assertRaises(ValueError):
            validate_deliveries([frame, frame], events)


if __name__ == '__main__':
    unittest.main()
