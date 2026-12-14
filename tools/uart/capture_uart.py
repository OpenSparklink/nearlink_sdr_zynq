#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""Capture a UART without transmitting, reopening it after USB reconnects."""

import argparse
import datetime
import json
import os
from pathlib import Path
import select
import termios
import time


def now():
    return datetime.datetime.now().astimezone().isoformat()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--port", required=True)
    parser.add_argument("--baud", type=int, choices=[115200, 921600], default=115200)
    parser.add_argument("--seconds", type=float, default=60)
    parser.add_argument("--log", type=Path, required=True)
    args = parser.parse_args()
    if args.seconds <= 0:
        parser.error("--seconds must be positive")
    args.log.parent.mkdir(parents=True, exist_ok=True)
    report = dict(port=args.port, baud=args.baud, started_at=now(), sent_bytes=0, events=[])
    fd = None
    saved = None
    count = 0
    deadline = time.monotonic() + args.seconds
    with args.log.open("xb", buffering=0) as log:
        try:
            while time.monotonic() < deadline:
                if fd is None:
                    try:
                        fd = os.open(args.port, os.O_RDWR | os.O_NOCTTY | os.O_NONBLOCK)
                        saved = termios.tcgetattr(fd)
                        attr = termios.tcgetattr(fd)
                        attr[0] = attr[1] = attr[3] = 0
                        attr[2] = termios.CS8 | termios.CLOCAL | termios.CREAD
                        attr[4] = attr[5] = getattr(termios, "B" + str(args.baud))
                        attr[6][termios.VMIN] = attr[6][termios.VTIME] = 0
                        termios.tcsetattr(fd, termios.TCSANOW, attr)
                        report["events"].append(dict(event="open", at=now()))
                        print("UART opened:", args.port, flush=True)
                    except OSError:
                        if fd is not None:
                            os.close(fd)
                        fd = None
                        time.sleep(0.25)
                        continue
                try:
                    if select.select([fd], [], [], 0.25)[0]:
                        data = os.read(fd, 65536)
                        if not data:
                            raise OSError("UART disconnected")
                        log.write(data)
                        count += len(data)
                        print(data.decode("utf-8", errors="replace"), end="", flush=True)
                except OSError:
                    os.close(fd)
                    fd = None
                    report["events"].append(dict(event="disconnect", at=now()))
        finally:
            if fd is not None:
                try:
                    termios.tcsetattr(fd, termios.TCSANOW, saved)
                except OSError:
                    pass
                os.close(fd)
            report.update(bytes=count, finished_at=now())
            args.log.with_suffix(args.log.suffix + ".json").write_text(
                json.dumps(report, ensure_ascii=False, indent=2) + "\n"
            )
            print("\nCaptured bytes:", count, flush=True)


if __name__ == "__main__":
    main()
