#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""Replay exactly 73728 LE I16/Q16 samples through the existing RX RTL."""

import argparse
import collections
import csv
import hashlib
import json
import math
from pathlib import Path
import struct
import sys

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parents[1]))
from sim_runner import ROOT, Runner, workspace, oracle_inputs
from model import channel, payload as fixture_payload, validate_events, validate_deliveries

RX = [
    ROOT / "gateware/rtl/phy" / name
    for name in (
        "sle_phy_lag1.v",
        "sle_phy_fm_discriminator.v",
        "sle_phy_ft1_rx_config.v",
        "sle_phy_rx_publish_arbiter.v",
        "sle_phy_rx_group_aggregate.v",
        "sle_phy_frame_rx.v",
        "sle_phy_rx_frame_chain.v",
    )
]
COUNT = 73728
GUARD = 1024


def save(path, value):
    path.write_text(json.dumps(value, indent=2, sort_keys=True) + "\n")


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def require(ok, message):
    if not ok:
        raise ValueError(message)


def json_rows(path):
    return [json.loads(line) for line in path.read_text().splitlines()]


def csv_rows(path):
    with path.open(newline="") as source:
        return [
            {k: (v if k == "kind" else int(v)) for k, v in row.items()}
            for row in csv.DictReader(source)
        ]


def describe(values):
    ordered = sorted(values)
    return dict(
        min=min(values),
        max=max(values),
        mean=sum(values) / len(values),
        rms=math.sqrt(sum(x * x for x in values) / len(values)),
        p01=ordered[(len(values) - 1) // 100],
        p50=ordered[(len(values) - 1) // 2],
        p99=ordered[(len(values) - 1) * 99 // 100],
    )


def analyze(out, samples, first, terminal, test_gap, smooth=True):
    decisions = csv_rows(out / "decisions.csv")
    events, frames, lanes = [
        json_rows(out / name) for name in ("events.jsonl", "frames.jsonl", "lanes_final.jsonl")
    ]
    taps = csv_rows(out / "taps.csv")
    expected = []
    ims = []
    # Independent unbounded integer reference, with raw gap boundaries first.
    history = []
    previous_filtered = None
    first_decision = True
    for n, value in enumerate(samples):
        if n == test_gap:
            history = []
            previous_filtered = None
            first_decision = True
        history.append(value)
        if smooth:
            if len(history) < 3:
                continue
            current = tuple(
                sum(weight * history[-1 - k][c] for k, weight in enumerate((1, 2, 1))) // 4
                for c in range(2)
            )
        else:
            current = value
        if previous_filtered is None:
            previous_filtered = current
            continue
        i, q = current
        pi, pq = previous_filtered
        im, re = q * pi - i * pq, i * pi + q * pq
        tag = first + n - int(smooth) + (2 if test_gap >= 0 and n >= test_gap else 0)
        expected.append(
            dict(
                sample=tag,
                raw_bit=int(im > 0 or (im == 0 and re < 0)),
                discontinuity=int(first_decision),
            )
        )
        ims.append(im)
        previous_filtered, first_decision = current, False
    require(decisions == expected, "RTL decision/sample trace differs from exact integer IQ pairs")
    require(
        terminal["samples"] == COUNT and terminal["decisions"] == len(expected), "terminal counts"
    )
    require(
        len(frames) == terminal["frames_held"] <= 1 and len(lanes) == 4, "held frame/lane count"
    )
    require(terminal["duplicates"] == 0, "unexpected dedup consumption without any frame pop")
    for e in events:
        require(0 <= e["lane"] < 4 and e["sync"] % 4 == e["lane"], "event lane/sync alignment")
        require(
            first <= e["sync"] <= first + COUNT - 1 + (2 if test_gap >= 0 else 0),
            "event outside capture",
        )
        if e["event"] != "truncated":
            require(e["terminal"] % 4 == e["lane"], "event terminal phase")
    counts = collections.Counter(e["event"] for e in events)
    require(
        counts["header_fail"] == terminal["crc12"]
        and counts["body_fail"] == terminal["crc24"]
        and counts["fullslot_sync"] == terminal["overflow"],
        "event/counter mismatch",
    )
    require(terminal["full_mask"] == sum(l["full"] << l["lane"] for l in lanes), "final full mask")
    for f in frames:
        require(
            any(
                e["event"] == "body_ok"
                and all(e[k] == f[k] for k in ("lane", "segment", "sync", "rawinfo"))
                for e in events
            ),
            "held frame lacks matching success event",
        )
    candidates = {}
    for e in events:
        if e["event"] == "fullslot_sync":
            continue  # exact sync while full is NOT a parsed candidate
        key = (e["lane"], e["segment"], e["sync"])
        c = candidates.setdefault(
            key,
            dict(
                lane=key[0],
                replay_segment=key[1],
                sync=key[2],
                guard_pass=key[2] >= first + GUARD,
                hardware_segment_mapping="unproved",
                events=[],
                payload_bits=0,
                crc_bits=0,
            ),
        )
        c["events"].append(e)
    seen = set()
    for t in taps:
        key = (t["lane"], t["segment"], t["sync"])
        require(
            key in candidates and t["plain"] in (0, 1) and t["raw_bit"] in (0, 1),
            "tap identity/bit",
        )
        require(t["kind"] in ("payload", "crc"), "tap kind")
        pos = t["bit_index"]
        if t["kind"] == "crc":
            length = t["rawinfo"] >> (9 if terminal["connect"] else 12)
            pos += 8 * length
        require(
            t["sample"] == t["sync"] + 256 + 4 * pos and t["sample"] % 4 == t["lane"],
            "tap absolute alignment",
        )
        identity = (*key, t["kind"], t["bit_index"])
        require(identity not in seen, "duplicate tap")
        seen.add(identity)
        candidates[key][t["kind"] + "_bits"] += 1
    stats = dict(
        i=describe([i for i, _ in samples]),
        q=describe([q for _, q in samples]),
        magnitude=describe([math.hypot(i, q) for i, q in samples]),
        clipping_definition="component equals signed I16 endpoint -32768 or +32767",
        i_endpoint_count=sum(i in (-32768, 32767) for i, _ in samples),
        q_endpoint_count=sum(q in (-32768, 32767) for _, q in samples),
        im=describe(ims),
        im_negative=sum(x < 0 for x in ims),
        im_zero=ims.count(0),
        im_positive=sum(x > 0 for x in ims),
    )
    return dict(
        terminal=terminal,
        event_counts=dict(counts),
        taps=len(taps),
        frames_held=frames,
        candidates=list(candidates.values()),
        lanes_at_window_end=lanes,
        window_end_pending=[l for l in lanes if not l["full"] and l["state"] in (1, 2, 3, 4)],
        stats=stats,
        absolute_decisions_verified=True,
        scope="Diagnostics only; guard_pass is necessary, not proof of hardware candidate identity or root cause",
    )


def replay(args, sim, image, *, test_gap=-1):
    smooth = args.smooth
    require(
        0 <= args.first <= 2**64 - COUNT - (2 if test_gap >= 0 else 0), "sample range overflows u64"
    )
    require(
        0 <= args.lid <= 0xFFFFFF and 0 <= args.seed <= 0x7F and 0 <= args.crc_init <= 0xFFFFFF,
        "LID/seed/CRC24 value out of range",
    )
    if args.broadcast:
        require((args.lid, args.crc_init) == (0xFFFFFF, 0x555555), "invalid A1 LID/CRC24")
    require(test_gap == -1 or 0 < test_gap < COUNT - 1, "invalid synthetic test gap")
    source = args.iq.resolve(strict=True)
    require(
        source.stat().st_size == COUNT * 4,
        "IQ must contain exactly 73728 LE I16/Q16 samples (294912 bytes)",
    )
    out = args.out
    result = dict(
        status="FAIL",
        out=str(out),
        hardware_segment_mapping="unproved",
        input_hashes_unchanged=False,
    )
    inputs = [
        *(sim.out / "sources").glob("*"),
        HERE / "run.py",
        HERE / "model.py",
        HERE.parents[1] / "sim_runner.py",
        source,
    ]
    before = {}
    try:
        for path in inputs:
            data = path.read_bytes()
            before[str(path)] = hashlib.sha256(data).hexdigest()
            if path == source:
                iq_data = data
        save(out / "inputs.json", before)
        metadata = dict(
            schema=1,
            iq_path=str(source),
            iq_sha256=before[str(source)],
            first_sample=args.first,
            last_sample=args.first + COUNT - 1 + (2 if test_gap >= 0 else 0),
            samples=COUNT,
            format="little-endian signed I16,Q16",
            lid=args.lid,
            seed=args.seed,
            crc_init=args.crc_init,
            connect=not args.broadcast,
            crc32=False,
            frame_ready=0,
            sample_cadence_clocks=2,
            association_guard_samples=GUARD,
            association_min_sync=args.first + GUARD,
            initial_parser_state="reset at window start; actual hardware state unknown",
            assumed_capture_protection_samples=4096,
            hardware_segment_mapping="unproved",
            test_gap_at=test_gap,
            synthetic_test=args.selftest,
            invocation=sys.argv,
        )
        metadata.update(
            iq_smooth=smooth,
            algorithm='binomial3_floor_then_lag1' if smooth else 'lag1',
            tag_delay_samples=int(smooth),
            rf_validated=False,
        )
        save(out / "metadata.json", metadata)
        samples = list(struct.iter_unpack("<hh", iq_data))
        (out / "iq.txt").write_text("".join(f"{i} {q}\n" for i, q in samples))
        argv = [
            f"+IQ={out/'iq.txt'}",
            f"+OUT={out}",
            f"+FIRST={args.first:016x}",
            f"+COUNT={COUNT}",
            f"+LID={args.lid:x}",
            f"+SEED={args.seed:x}",
            f"+INIT={args.crc_init:x}",
            f"+CONNECT={int(not args.broadcast)}",
        ]
        if test_gap >= 0:
            argv.append(f"+TEST_GAP_AT={test_gap}")
        log = sim.simulate(image, *argv)
        terminal = [json.loads(line) for line in log.splitlines() if line.startswith('{')]
        require(
            len(terminal) == 1 and terminal[0]["event"] == "replay_done",
            "missing completion marker",
        )
        terminal[0]["connect"] = int(not args.broadcast)
        analysis = analyze(out, samples, args.first, terminal[0], test_gap, smooth)
        save(out / "analysis.json", analysis)
        require(
            all(sha(Path(p)) == digest for p, digest in before.items()),
            "inputs changed during replay",
        )
        result.update(
            status="PASS",
            input_hashes_unchanged=True,
            terminal=terminal[0],
            candidates=len(analysis["candidates"]),
            taps=analysis["taps"],
        )
    except Exception as exc:
        result["error"] = str(exc)
    finally:
        result["artifact_sha256"] = {
            str(p.relative_to(out)): sha(p) for p in sorted(out.rglob('*')) if p.is_file()
        }
        save(out / "result.json", result)
    print(
        json.dumps({k: v for k, v in result.items() if k != "artifact_sha256"}),
        flush=True,
    )
    return result


def quadrature(bits, sps):
    # Limit phase steps to pi/8 so the binomial filter preserves all four lanes.
    points = [
        (round(10000 * math.cos(j * math.pi / 8)), round(10000 * math.sin(j * math.pi / 8)))
        for j in range(16)
    ]
    frame = [points[0]] * 16
    phase = 0
    for bit in bits:
        for _ in range(sps):
            phase = (phase + (1 if bit else -1)) % 16
            frame.append(points[phase])
    return frame + [frame[-1]] * 16


def check_profiles(c, out, sim):
    sys.path.insert(0, str(HERE.parent / "tx_chain"))
    from check_frame_tx import expected_frame

    length = 37
    golden = [((j * 29 + length) >> bit) & 1 for j in range(length) for bit in range(8)]
    for profile, sps in enumerate((4, 8, 4, 16)):
        connect = profile != 3
        info = length << (9 if connect else 12)
        lid, init = (0x654321, 0x1256BA) if connect else (0xFFFFFF, 0x555555)
        bits = expected_frame(connect, length, info, 71, lid, False, init)
        # Access samples are selected every fourth ADC tick.
        stride = 1 if connect else 4
        frame = quadrature(bits, sps // stride)
        samples = [point for point in frame for _ in range(stride)]
        folder = out / f"profile-{profile}"
        folder.mkdir()
        iq = folder / "input.txt"
        iq.write_text("".join(f"{i} {q}\n" for i, q in samples))
        log = c.simulate(
            sim,
            f"+IQ={iq}",
            f"+OUT={folder}",
            "+FIRST=0",
            f"+COUNT={len(samples)}",
            f"+LID={lid:x}",
            "+SEED=47",
            f"+INIT={init:x}",
            f"+CONNECT={int(connect)}",
            f"+RATE={profile}",
            label=folder.name,
        )
        [summary] = [json.loads(line) for line in log.splitlines() if line.startswith("{")]
        require(
            summary["full_mask"] == 15 and not summary["crc12"] and not summary["crc24"],
            f"{profile}: four-phase CRC failure",
        )
        [sealed] = json_rows(folder / "frames.jsonl")
        require(
            sealed["rawinfo"] == info
            and sealed["length"] == length
            and sealed["connect"] == connect,
            f"{profile}: wrong metadata",
        )
        taps = csv_rows(folder / "taps.csv")
        for lane in range(4):
            actual = [t["plain"] for t in taps if t["kind"] == "payload" and t["lane"] == lane]
            require(actual == golden, f"{profile}: payload mismatch on lane {lane}")


def selftest(c, image, smooth):
    out = c.out
    inputs = [
        *RX,
        *oracle_inputs(),
        HERE.parent / "tx_chain/check_frame_tx.py",
        HERE / "fixture.c",
        *HERE.glob("*.*"),
    ]
    before = {str(p): sha(p) for p in inputs if p.is_file()}
    save(out / "inputs.json", before)
    result = dict(
        status="FAIL",
        out=str(out),
        runs=[],
        synthetic=True,
        scope="C-encoded bits mapped to quadrature IQ; two fractional/CFO probes, no RF",
    )
    try:
        fixture = c.oracle(HERE / "fixture.c")
        lines = c.run("fixture", [fixture, "1"]).splitlines()
        trial, length, lid, seed, init, rawinfo, nbits = map(int, lines[0].split())
        require(
            (trial, length, lid, seed, init, rawinfo, nbits)
            == (1, 256, 0x66A275, 0x4C, 0xA5C3E1, 131080, 2136),
            "C fixture changed",
        )
        payload = bytes.fromhex(lines[1])
        bits = list(map(int, lines[2]))
        require(len(payload) == length and len(bits) == nbits, "fixture size")
        check_profiles(c, out, image)
        require(payload == fixture_payload(trial, length), "payload fixture changed")
        frame = quadrature(bits, 4)
        # Probe interpolated, CFO-rotated samples with the same compiled receiver.
        for fraction, cfo in ((0.25, 150000), (0.5, -150000)):
            rows, clipped = channel(frame, fraction, cfo)
            require(not clipped, "unexpected channel clipping")
            folder = out / f"channel{cfo:+d}"
            folder.mkdir()
            iq = folder / "iq.txt"
            iq.write_text("".join(f"{i} {q}\n" for i, q in rows))
            log = c.simulate(
                image,
                f"+IQ={iq}",
                f"+OUT={folder}",
                "+FIRST=0",
                f"+COUNT={len(rows)}",
                f"+LID={lid:x}",
                f"+SEED={seed:x}",
                f"+INIT={init:x}",
                "+CONNECT=1",
                marker="replay_done",
            )
            [summary] = [json.loads(line) for line in log.splitlines() if line.startswith("{")]
            require(summary["frames_held"] == 1, "channel replay did not deliver")
            taps = csv_rows(folder / "taps.csv")
            [held] = json_rows(folder / "frames.jsonl")
            events = [
                dict(e, sample=e["terminal"], info=e["rawinfo"])
                for e in json_rows(folder / "events.jsonl")
            ]
            # No pop: each accepted candidate stays in its lane and only one is presented.
            validate_events(events, dict(summary, frames=summary["full_mask"].bit_count()))
            validate_deliveries([dict(held, info=held["rawinfo"])], events)
            actual = [
                t["plain"] for t in taps if t["kind"] == "payload" and t["lane"] == held["lane"]
            ]
            require(
                actual == [(b >> j) & 1 for b in payload for j in range(8)],
                "channel payload mismatch",
            )
        full = [frame[0]] * 4096 + frame + [frame[-1]] * 128 + frame
        full += [full[-1]] * (COUNT - len(full))
        eof = [frame[0]] * (COUNT - 600) + frame[:600]
        for name, rows in (("full", full), ("eof", eof)):
            (out / f"{name}.iq").write_bytes(b''.join(struct.pack('<hh', *v) for v in rows))
        analyses = {}
        for name, first, iq, gap in (
            ("full", 1000003, "full", -1),
            ("shifted", 1000014, "full", -1),
            ("gap", 1000003, "full", 4096 + 400),
            ("eof", 1000003, "eof", -1),
        ):
            dest = out / name
            dest.mkdir()
            args = argparse.Namespace(
                iq=out / f"{iq}.iq",
                first=first,
                lid=lid,
                seed=seed,
                crc_init=init,
                broadcast=False,
                out=dest,
                smooth=smooth,
                selftest=True,
            )
            r = replay(args, c, image, test_gap=gap)
            require(r["status"] == "PASS", f"{name}: replay failed")

            a = json.loads((dest / "analysis.json").read_text())
            analyses[name] = a
            result["runs"].append(
                dict(name=name, out=str(dest), result_sha256=sha(dest / "result.json"))
            )
            if name in ("full", "shifted"):
                require(
                    a["terminal"]["full_mask"] == 15
                    and a["terminal"]["frames_held"] == 1
                    and a["event_counts"].get("body_ok") == 4
                    and a["terminal"]["overflow"] >= 4
                    and a["terminal"]["duplicates"] == 0,
                    "no-POLL fullslot behavior",
                )
                require(
                    all(c["guard_pass"] and c["replay_segment"] == 1 for c in a["candidates"]),
                    "guard/local segment",
                )
                taps = csv_rows(dest / "taps.csv")
                golden = [(b >> j) & 1 for b in payload for j in range(8)]
                for lane in range(4):
                    rows = [t for t in taps if t["lane"] == lane and t["kind"] == "payload"]
                    require(
                        [t["plain"] for t in rows] == golden
                        and [t["bit_index"] for t in rows] == list(range(2048)),
                        "payload tap bits/order",
                    )
            if name == "gap":
                require(
                    a["event_counts"].get("truncated") == 4 and a["terminal"]["gap"] == 2,
                    "real RTL truncated pulses",
                )
                require(
                    any(c["replay_segment"] == 2 for c in a["candidates"]),
                    "gap increments local segment",
                )
            if name == "eof":
                require(
                    a["terminal"]["frames_held"] == 0
                    and len(a["window_end_pending"]) == 4
                    and a["event_counts"].get("header_ok") == 4
                    and a["event_counts"].get("truncated", 0) == 0,
                    "EOF must retain pending candidates without inventing a gap",
                )

        # Absolute +11 shift rotates phases by 3; relative candidate/tap content must agree.
        def normalize(a, first):
            return sorted(
                (
                    e["event"],
                    (e["lane"] - first) % 4,
                    e["sync"] - first,
                    e["terminal"] - first,
                    e["rawinfo"],
                )
                for c in a["candidates"]
                for e in c["events"]
            )

        require(
            normalize(analyses["full"], 1000003) == normalize(analyses["shifted"], 1000014),
            "nonaligned absolute shift invariance",
        )
        require(all(sha(Path(p)) == v for p, v in before.items()), "selftest inputs changed")
        result.update(
            status="PASS",
            input_hashes_unchanged=True,
            fixture_sha256=sha(out / "full.iq"),
            checks=[
                "four-phase connection and access profiles",
                "real C fixture payload tap equality",
                "fractional sample and carrier frequency offsets",
                "u64 absolute tags/non-four-aligned phase rotation",
                "73728-sample no-pop fullslots",
                "real gap truncation",
                "EOF pending not truncation",
            ],
        )
    except Exception as exc:
        result["error"] = str(exc)
        save(out / "result.json", result)
        raise
    save(out / "result.json", result)
    print(result, flush=True)
    return 0 if result["status"] == "PASS" else 1


def main():
    p = argparse.ArgumentParser(description=__doc__)
    mode = p.add_mutually_exclusive_group(required=True)
    mode.add_argument("--selftest", action="store_true")
    mode.add_argument("--iq", type=Path)
    for option in ("first", "lid", "seed", "crc-init"):
        p.add_argument("--" + option, type=lambda s: int(s, 0))
    p.add_argument("--out", type=Path, help="fresh result directory")
    p.add_argument("--broadcast", action="store_true")
    p.add_argument("--smooth", action=argparse.BooleanOptionalAction, default=True)
    args = p.parse_args()
    if args.iq and None in (args.first, args.lid, args.seed, args.crc_init, args.out):
        p.error("replay requires --first, --lid, --seed, --crc-init and --out")
    with workspace(args.out) as out:
        args.out = out
        sim = Runner(out)
        # Compile a single immutable snapshot for all inputs in this invocation.
        snapshot = out / "sources"
        snapshot.mkdir()
        sources = []
        for path in [*RX, HERE / "tb_replay.sv"]:
            copy = snapshot / path.name
            copy.write_bytes(path.read_bytes())
            sources.append(copy)
        image = sim.compile("tb_replay", sources, parameters={"IQ_SMOOTH": int(args.smooth)})
        if args.selftest:
            return selftest(sim, image, args.smooth)
        return 0 if replay(args, sim, image)["status"] == "PASS" else 1


if __name__ == "__main__":
    raise SystemExit(main())
