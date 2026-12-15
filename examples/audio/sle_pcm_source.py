# SPDX-License-Identifier: AGPL-3.0-only
"""Copy stereo PCM from a PipeWire sink monitor to stdout in FT2-sized groups."""

import argparse
import os
import subprocess as sp
import sys
import time

SOURCE = "sle_music"
GROUP_BYTES = 3 * 120 * 4  # three notifications, 120 S16LE stereo frames each


def _ports(direction, prefix):
    listing = sp.check_output(["pw-link", direction], text=True, timeout=4)
    ports = {}
    for line in listing.splitlines():
        number, _, name = line.strip().partition(" ")
        if name in (prefix + "FL", prefix + "FR"):
            channel = name[len(prefix) :]
            if channel in ports:
                raise RuntimeError(f"ambiguous monitor port: {name}")
            ports[channel] = number
    return ports


def capture(monitor=SOURCE):
    """Return a pw-cat process linked only to the specified stereo output."""
    node = f"sle-wire-source-{os.getpid()}"
    # pw-cat's default 4096-byte pipe flush releases up to three groups at once.
    # Request a short graph cycle and let the reader assemble exactly one group.
    process = sp.Popen(
        [
            "stdbuf",
            "-o0",
            "pw-cat",
            "--record",
            "--target",
            "0",
            "--properties",
            f"{{ node.name = {node} node.dont-reconnect = true }}",
            "--raw",
            "--rate",
            "44100",
            "--channels",
            "2",
            "--format",
            "s16",
            "--latency",
            "3ms",
            "-",
        ],
        stdin=sp.DEVNULL,
        stdout=sp.PIPE,
    )
    try:
        source = _ports("-oI", monitor + ":monitor_")
        if len(source) != 2:
            raise RuntimeError("missing stereo music monitor")
        for _ in range(35):
            if process.poll() is not None:
                raise RuntimeError(f"pw-cat exited with {process.returncode}")
            inputs = _ports("-iI", node + ":input_")
            if len(inputs) == 2:
                break
            time.sleep(0.05)
        else:
            raise TimeoutError("pw-cat stereo ports unavailable")
        for side in ("FL", "FR"):
            sp.run(["pw-link", source[side], inputs[side]], check=True, timeout=4)
        return process
    except BaseException:
        process.terminate()
        process.wait(timeout=3)
        raise


def read_group(process):
    """Accumulate short graph writes, without waiting for another full group."""
    block = process.stdout.read(GROUP_BYTES)
    if len(block) != GROUP_BYTES:
        raise EOFError("music monitor ended")
    return block


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "monitor", help="sink name before :monitor_FL and :monitor_FR in pw-link -o"
    )
    args = parser.parse_args()
    process = capture(args.monitor)
    try:
        while True:
            sys.stdout.buffer.write(read_group(process))
            sys.stdout.buffer.flush()
    except (KeyboardInterrupt, BrokenPipeError):
        pass
    finally:
        process.terminate()
        process.wait(timeout=3)
