# SPDX-License-Identifier: AGPL-3.0-only
"""HEVC packet boundaries and congestion control, without camera or radio I/O."""

import struct
import unittest

from sle_video import VideoRate, frame_groups


class VideoTest(unittest.TestCase):
    def test_exact_payload_and_sequence_wrap(self):
        for size in (1, 480, 481, 1439, 1440, 1441, 1482, 1483, 5928, 5929, 15136):
            with self.subTest(size=size):
                data = bytes(i % 256 for i in range(size))
                seq = 0xFFFFFFFE
                groups = list(frame_groups(data, seq))
                self.assertEqual(len(groups), (size + 1481) // 1482)
                recovered = bytearray()
                for group in groups:
                    self.assertTrue(1 <= len(group) <= 3)
                    for msg in group:
                        self.assertTrue(4 < len(msg) <= 498)
                        self.assertEqual(struct.unpack_from("<I", msg)[0], seq)
                        seq = (seq + 1) & 0xFFFFFFFF
                        recovered.extend(msg[4:])
                self.assertEqual(recovered, data)

    def test_recovery_after_congestion(self):
        rate = VideoRate()
        for _ in range(300):
            rate.feedback(0, 10, 38)
        self.assertEqual(rate.kbps, 1550)
        rate.feedback(0, 10, 110)
        rate.feedback(1, 11, 38)
        self.assertEqual(rate.kbps, 1550)
        for _ in range(3):
            rate.feedback(31, 25, 82)
        self.assertEqual(rate.kbps, 1350)
        for _ in range(89):
            rate.feedback(0, 10, 38)
        self.assertEqual(rate.kbps, 1350)
        rate.feedback(0, 10, 38)
        self.assertEqual(rate.kbps, 1400)

    def test_sustained_tail_delay(self):
        rate = VideoRate()
        for _ in range(30):
            rate.feedback(2, 14, 70)
        self.assertEqual(rate.kbps, 1050)
        for _ in range(30):
            rate.feedback(32, 70, 120)
        self.assertEqual(rate.kbps, 800)


if __name__ == "__main__":
    unittest.main()
