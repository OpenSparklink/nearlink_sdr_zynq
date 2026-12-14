# SPDX-License-Identifier: AGPL-3.0-only
"""Encode 720p30 and adapt the target to verified delivery over encrypted FT2."""

import argparse
from contextlib import contextmanager
from ctypes import CDLL, POINTER, byref, c_int, c_size_t, c_void_p, string_at
import struct
import sys

NV12_BYTES = 1280 * 720 * 3 // 2

# Keep capture timestamps finer than the nominal 30 Hz camera clock. Closely
# spaced frames would otherwise round to the same DTS in the rawvideo muxer.
NV12_OUTPUT = "-an -pix_fmt nv12 -fps_mode passthrough -enc_time_base 1:1000000 -f rawvideo pipe:1"


@contextmanager
def encoder(library, kbps):
    api = CDLL(str(library))
    api.hevc_open.argtypes = [c_int]
    api.hevc_open.restype = c_void_p
    api.hevc_encode.argtypes = [c_void_p, c_void_p, c_size_t, c_int, POINTER(c_void_p)]
    api.hevc_encode.restype = c_int
    api.hevc_close.argtypes = [c_void_p]
    api.hevc_close.restype = None
    handle = api.hevc_open(kbps)
    if not handle:
        raise RuntimeError('hevc_qsv initialization failed')

    def encode(raw, rate):
        if handle is None:
            raise RuntimeError("encoder already closed")
        ptr = c_void_p()
        size = api.hevc_encode(handle, raw, len(raw), rate, byref(ptr))
        if size <= 0:
            raise RuntimeError(f'hevc_qsv returned {size}')
        return string_at(ptr, size)

    try:
        yield encode
    finally:
        api.hevc_close(handle)
        handle = None


# FT2's tested 1524-byte offer carries three variable SSAP notifications.
# Prefer 480-byte chunks, using up to 494 only when it saves an event.
def frame_groups(frame, sequence):
    size = len(frame)
    if not size:
        raise ValueError("empty HEVC access unit")
    capacity = 3 * 494
    events = (size + capacity - 1) // capacity
    chunk = max(480, (size + events * 3 - 1) // (events * 3))
    for start in range(0, size, chunk * 3):
        group = []
        for offset in range(start, min(start + chunk * 3, size), chunk):
            group.append(struct.pack("<I", sequence & 0xFFFFFFFF) + frame[offset : offset + chunk])
            sequence += 1
        yield group


class VideoRate:
    """Use the queue observed before submission and arrival of verified frames."""

    def __init__(self):
        self.kbps = 1150
        self.window = []
        self.overload = 0
        self.hold = 0

    def feedback(self, queued, first_ms, last_ms):
        """Report once per verified frame. Times start at first submission."""
        # A large IDR can occupy several events. React fast to sustained congestion,
        # otherwise use one second of frame delivery before changing the target.
        self.hold = max(0, self.hold - 1)
        self.window.append((queued, first_ms, last_ms))
        self.overload = self.overload + 1 if queued >= 30 or last_ms > 90 else 0
        if self.overload >= 3:
            self.kbps = max(800, self.kbps - 200)
            self.window.clear()
            self.overload = 0
            self.hold = 90
            return 'backlog'
        if len(self.window) < 30:
            return None
        queued, first, last = map(sorted, zip(*self.window))
        self.window.clear()
        if queued[15] > 7 or first[15] > 22 or last[26] > 66:
            self.kbps = max(800, self.kbps - 100)
            self.hold = 60
            return 'reduce'
        if (
            not self.hold
            and queued[15] <= 4
            and first[15] < 18
            and last[26] < 55
            and last[-1] < 100
        ):
            self.kbps = min(1550, self.kbps + 50)
            return 'raise'
        return 'steady'


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="Encode 720p30 NV12 stdin as Annex B HEVC stdout.")
    parser.add_argument("--library", required=True, help="path to the compiled sle_hevc.so")
    parser.add_argument("--kbps", type=int, default=1150, help="target bitrate (1 to 2000)")
    args = parser.parse_args()
    if not 1 <= args.kbps <= 2000:
        parser.error("--kbps must be between 1 and 2000")
    with encoder(args.library, args.kbps) as encode:
        while raw := sys.stdin.buffer.read(NV12_BYTES):
            if len(raw) != NV12_BYTES:
                raise SystemExit("incomplete NV12 frame")
            sys.stdout.buffer.write(encode(raw, args.kbps))
            sys.stdout.buffer.flush()
