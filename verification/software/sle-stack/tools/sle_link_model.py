#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""Print the independent G-node model trace for a text scenario.

Keep this model independent of the production link state machine and trace driver.
"""

from __future__ import annotations

import sys
import struct
from dataclasses import dataclass
from pathlib import Path
from typing import List, Optional, Tuple

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "inputs/vectors"))
import sle_sync  # noqa: E402

MASK = 0x3FFFFFFF  # BASELINE: 30-bit slot counter
PREAMBLE_NS = 10_000  # BASELINE
SLOT_US_TABLE = (25, 50, 75, 100, 125)  # BASELINE: sched_slot 0..4 -> slot length


BROADCAST_PHYS_TO_RF = {76: 0, 77: 22, 78: 78}


def phys_to_rf(phys: int) -> int:
    """GB/T 46803.1 Table 25 (2.4 GHz, 1 MHz): physical channel -> RF channel."""
    if phys in BROADCAST_PHYS_TO_RF:
        return BROADCAST_PHYS_TO_RF[phys]
    if 0 <= phys <= 20:
        return phys + 1
    if 21 <= phys <= 75:
        return phys + 2
    raise ValueError("physical channel out of range 0..78")


_RF_TO_PHYS = {phys_to_rf(p): p for p in range(79)}


def rf_to_phys(rf: int) -> int:
    if rf not in _RF_TO_PHYS:
        raise ValueError("rf channel out of range 0..78")
    return _RF_TO_PHYS[rf]


def phys_to_mhz(phys: int) -> int:
    return 2402 + phys_to_rf(phys)


def mhz_to_phys(freq_mhz: int) -> int:
    if not 2402 <= freq_mhz <= 2480:
        raise ValueError(f"{freq_mhz} MHz is not a 2.4 GHz SLE physical channel")
    return rf_to_phys(freq_mhz - 2402)


def sync32_from_lid(lid: int) -> int:
    """32-bit sync word as an integer whose bit i is the i-th transmitted bit."""
    return sum(b << i for i, b in enumerate(sle_sync.sync_from_lid(lid)))


def _rev_bytes16(x: int) -> int:
    lo = int(f"{x & 0xFF:08b}"[::-1], 2)
    hi = int(f"{x >> 8 & 0xFF:08b}"[::-1], 2)
    return lo | hi << 8


def hop_prng(slot: int, sync32: int, rounds: int = 3) -> int:
    p1 = slot & 0xFFFF
    p2 = (sync32 & 0xFFFF) ^ (sync32 >> 16 & 0xFFFF)
    x = p1 ^ p2
    for _ in range(rounds):
        x = (_rev_bytes16(x) * 17 + p2) & 0xFFFF
    return x ^ p2


def used_phys_channels(hop_map: bytes) -> List[int]:
    """Hop map bit n = RF channel n (2402+n MHz); return usable physical channels sorted."""
    return sorted(p for p in range(76) if hop_map[phys_to_rf(p) // 8] >> (phys_to_rf(p) % 8) & 1)


def hop_channel(r: int, hop_map: bytes) -> int:
    used = used_phys_channels(hop_map)
    p = r % 76
    if p in used:
        return p
    return used[(r * len(used)) >> 16]


def after_eq(a: int, b: int) -> bool:
    """BASELINE: modular 'a is at or after b' on a 30-bit counter."""
    return ((a - b) & MASK) < (1 << 29)


def whitening_seed(slot: int) -> int:
    return 0x40 | (slot & 0x3F)


# --------------------------------------------------------------------------
# Link state
# --------------------------------------------------------------------------
@dataclass
class Pdu:
    ptype: int
    data: bytes
    is_disc: bool = False
    disc_reason: int = 0
    request_id: int = 0


def control_pdu(ctrl_type: int, payload: bytes) -> bytes:
    """LINK_PROCEDURES control PDU framing `type_lo, type_hi, len, data[len]`."""
    return bytes([ctrl_type & 0xFF, (ctrl_type >> 8) & 0xFF, len(payload)]) + payload


class LinkModel:
    def __init__(self) -> None:
        # schedule (set by `init`, mutated by an applied `param`)
        self.t0_ns = 0
        self.base_slot = 0
        self.period = 1
        self.slot_ns = 125_000
        self.k_first = 0
        self.map10 = b"\x00" * 10
        self.sync32 = 0
        self.timeout_ms = 0
        self.intra_us = 0

        self.last_k = -1
        self.last_t_ns: Optional[int] = None

        # Two TX FIFOs -- control queue `cq` (hopmap/param/disc PDUs)
        # and data queue `q` (`push`); `cq` has priority when popping `cur`.
        self.cq: List[Pdu] = []
        self.q: List[Pdu] = []
        self.cur: Optional[Pdu] = None
        # G trace profile: GB/T 46803.2 tables 32/37, no crypto runtime.
        self.features = bytes([2, 0, 0, 0, 0x12, 0, 0, 1, 0, 0])  # Table 32: 1,33,36,56
        self.version = (1, 0xFFFF, 1)
        self.pending = None
        self.param_request = None
        self.request_id = 0
        self.sent_ns = None
        self.request_timeout_ns = 40_000_000_000
        self.length = (2047, 16474, 2047, 16474)
        self.peer_length = None
        self.peer_power = None
        self.effective_tx = self.effective_rx = 2047

        self.tx_sn = 0
        self.rx_nesn = 0

        self.last_valid_ns = 0
        self.state: object = "UP"  # "UP" or ("DOWN", reason)

        self.pend_map: Optional[Tuple[int, bytes]] = None  # (instant, map10)
        self.pend_param: Optional[dict] = None

        # True right after a TX line has been printed for a not-yet-replied
        # event; consumed by the next `rx bodyfail`/`rx ok` (LINK_PROCEDURES rx section:
        # "Only valid after a TX line").
        self.awaiting_reply = False

        self.out: List[str] = []

    def emit(self, line: str) -> None:
        self.out.append(line)

    # ---- Link event computation -------------------------------------------
    def event(self, k: int) -> dict:
        j = k - self.k_first
        t = self.t0_ns + j * self.period * self.slot_ns
        slot = (self.base_slot + j * self.period) & MASK
        r = hop_prng(slot, self.sync32)
        phys = hop_channel(r, self.map10)
        seed = whitening_seed(slot)
        return {"k": k, "t": t, "slot": slot, "phys": phys, "mhz": phys_to_mhz(phys), "seed": seed}

    def recompute_phys(self, ev: dict) -> None:
        """Recompute phys/mhz for an already-built event after the hop map
        changes (slot/seed/PRNG output r are unaffected by the map)."""
        r = hop_prng(ev["slot"], self.sync32)
        phys = hop_channel(r, self.map10)
        ev["phys"] = phys
        ev["mhz"] = phys_to_mhz(phys)

    # ---- LINK_PROCEDURES commands ------------------------------------------------------
    def cmd_init(self, args: List[str]) -> None:
        t0_ns, base_slot, period, sched_slot, lid_hex, map_hex20, timeout_10ms, intra_us = args
        self.t0_ns = int(t0_ns)
        self.base_slot = int(base_slot) & MASK
        self.period = int(period)
        slot_us = SLOT_US_TABLE[int(sched_slot)]
        self.slot_ns = slot_us * 1000
        self.k_first = 0
        lid = int(lid_hex, 16)
        self.map10 = bytes.fromhex(map_hex20)
        self.sync32 = sync32_from_lid(lid)
        self.timeout_ms = int(timeout_10ms) * 10
        self.intra_us = int(intra_us)
        self.last_valid_ns = self.t0_ns
        # no output

    def cmd_push(self, args: List[str]) -> None:
        ptype, hexdata = args
        data = bytes.fromhex(hexdata)
        self.q.append(Pdu(int(ptype), data))
        # no output

    def cmd_request(self, args: List[str]) -> None:
        op = int(args[0], 0)
        if (
            self.pending
            or op not in (10, 13, 14, 25, 32)
            or len(self.cq) >= 32
            or self.state != "UP"
        ):
            raise ValueError("LL request unavailable")
        spec, company, subversion = self.version
        if op == 32:
            body = bytes.fromhex(args[1])
            r = struct.unpack("<HHHHBI6HBB", body)
            if self.pend_param or self.pend_map or not self.choose_param(r, self.last_k + 1):
                raise ValueError("parameter request unavailable")
            self.param_request = r
        else:
            body = (
                self.features
                if op == 10
                else (
                    bytes([spec]) + company.to_bytes(2, "little") + subversion.to_bytes(2, "little")
                    if op == 13
                    else (
                        bytes([0xC0, 0, 127])
                        if op == 25
                        else b"".join(v.to_bytes(2, "little") for v in self.length)
                    )
                )
            )
        self.pending = (op, {10: 11, 13: 13, 14: 15, 25: 26, 32: 33}[op])
        self.request_id += 1
        self.sent_ns = None
        self.cq.append(Pdu(3, control_pdu(op, body), request_id=self.request_id))

    def cmd_hopmap(self, args: List[str]) -> None:
        instant_s, map_hex20 = args
        instant = int(instant_s) & MASK
        new_map = bytes.fromhex(map_hex20)
        if self.pend_map is not None or self.pend_param is not None or self.state != "UP":
            self.emit("ERR hopmap")
            return
        if len(used_phys_channels(new_map)) < 2:
            self.emit("ERR hopmap")
            return
        slot_next = self.event(self.last_k + 1)["slot"]
        if not after_eq(instant, slot_next):
            self.emit("ERR hopmap")
            return
        data = new_map + instant.to_bytes(4, "little")
        self.cq.append(Pdu(3, control_pdu(0x0013, data)))
        self.pend_map = (instant, new_map)
        self.emit("QUEUED 0x0013")

    def cmd_param(self, args: List[str]) -> None:
        (
            ref_slot_s,
            offset_s,
            period_s,
            intra_us_s,
            inter_us_s,
            latency_s,
            timeout_10ms_s,
            sched_slot_s,
            first_second_s,
        ) = args
        ref_slot = int(ref_slot_s) & MASK
        offset = int(offset_s)
        period = int(period_s)
        intra_us = int(intra_us_s)
        inter_us = int(inter_us_s)
        latency = int(latency_s)
        timeout_10ms = int(timeout_10ms_s)
        sched_slot = int(sched_slot_s)
        first_second = int(first_second_s)

        if self.pend_param is not None or self.pend_map is not None or self.state != "UP":
            self.emit("ERR param")
            return
        if offset < 1:
            self.emit("ERR param")
            return
        if period < 1:
            self.emit("ERR param")
            return
        if sched_slot > 4:
            self.emit("ERR param")
            return
        d = (ref_slot - self.base_slot) & MASK
        if d % self.period != 0:
            self.emit("ERR param")
            return
        k_ref = self.k_first + d // self.period
        if not (k_ref > self.last_k):
            self.emit("ERR param")
            return

        # LINK_PROCEDURES `param`: LSB-first continuous little-endian packing.
        # The field widths sum to 136 bits (17 bytes).
        packed_int = 0
        pos = 0
        for value, width in (
            (ref_slot, 32),
            (offset, 16),
            (period, 16),
            (intra_us, 16),
            (inter_us, 16),
            (latency, 16),
            (timeout_10ms, 16),
            (sched_slot, 3),
            (first_second, 1),
            (0, 4),
        ):
            packed_int |= (value & ((1 << width) - 1)) << pos
            pos += width
        assert pos % 8 == 0
        data = packed_int.to_bytes(pos // 8, "little")
        self.cq.append(Pdu(3, control_pdu(0x003A, data)))
        self.pend_param = {
            "k_ref": k_ref,
            "ref_slot": ref_slot,
            "offset": offset,
            "period": period,
            "intra_us": intra_us,
            "timeout_10ms": timeout_10ms,
            "sched_slot": sched_slot,
        }
        self.emit("QUEUED 0x003A")

    def cmd_disc(self, args: List[str]) -> None:
        (reason_s,) = args
        reason = int(reason_s)
        data = self._lid_bytes() + bytes([reason])
        self.cq.append(Pdu(3, control_pdu(0x001E, data), is_disc=True, disc_reason=reason))
        self.emit("QUEUED 0x001E")

    def _lid_bytes(self) -> bytes:
        return self._lid.to_bytes(3, "little")

    def cmd_tx(self, args: List[str]) -> None:
        now_ns_s, lead_ns_s = args
        now_ns = int(now_ns_s)
        lead_ns = int(lead_ns_s)

        if isinstance(self.state, tuple) and self.state[0] == "DOWN":
            self.emit(f"DOWN reason={self.state[1]}")
            self.awaiting_reply = False
            return

        k = self.last_k + 1
        while True:
            # LINK_PROCEDURES tx step 2a: param switch, checked against the *old*
            # schedule's k_ref before recomputing anything for k.
            if self.pend_param is not None and k > self.pend_param["k_ref"]:
                self._apply_param_switch()

            ev = self.event(k)

            # LINK_PROCEDURES tx step 2b: hop map applied at/after its instant.
            if self.pend_map is not None:
                instant, new_map = self.pend_map
                if after_eq(ev["slot"], instant):
                    self.map10 = new_map
                    self.pend_map = None
                    self.emit(f"APPLY hopmap k={k}")
                    self.recompute_phys(ev)

            if ev["t"] - PREAMBLE_NS >= now_ns + lead_ns:
                break
            k += 1

        if (
            self.pending
            and self.sent_ns is not None
            and ev["t"] - self.sent_ns >= self.request_timeout_ns
        ):
            self.pending = None
        # LINK_PROCEDURES tx step 3: supervision timeout.
        if ev["t"] - self.last_valid_ns > self.timeout_ms * 1_000_000:
            self.state = ("DOWN", 7)
            self.emit("DOWN reason=7")
            self.awaiting_reply = False
            return  # last_k unchanged

        # LINK_PROCEDURES tx step 4: dequeue if idle; control queue has priority.
        if self.cur is None:
            if self.cq:
                self.cur = self.cq.pop(0)
            elif self.q:
                self.cur = self.q.pop(0)

        # LINK_PROCEDURES tx step 5: frame fields.
        if self.cur is not None:
            if self.pending and self.cur.request_id == self.request_id and self.sent_ns is None:
                self.sent_ns = ev["t"]
            ptype = self.cur.ptype
            empty = 0
            sn = self.tx_sn
            length = len(self.cur.data)
            data_hex = self.cur.data.hex()
        else:
            ptype = 0
            empty = 1
            sn = 0
            length = 0
            data_hex = "-"
        nesn = self.rx_nesn
        flow = 1 if (self.cq or self.q) else 0

        # LINK_PROCEDURES tx step 6.
        self.last_k = k
        self.last_t_ns = ev["t"]
        self.awaiting_reply = True
        self.emit(
            f"TX k={ev['k']} t={ev['t']} slot={ev['slot']} phys={ev['phys']} "
            f"mhz={ev['mhz']} seed={ev['seed']} ptype={ptype} empty={empty} "
            f"sn={sn} nesn={nesn} flow={flow} len={length} data={data_hex}"
        )

    def _apply_param_switch(self) -> None:
        p = self.pend_param
        old_ev = self.event(p["k_ref"])
        t_ref = old_ev["t"]
        old_slot_ns = self.slot_ns

        new_slot_us = SLOT_US_TABLE[p["sched_slot"]]
        new_t0_ns = t_ref + p["offset"] * old_slot_ns
        new_k_first = p["k_ref"] + 1
        if new_slot_us == 125:
            new_base_slot = (p["ref_slot"] + p["offset"]) & MASK
        else:
            new_base_slot = 0

        self.t0_ns = new_t0_ns
        self.base_slot = new_base_slot
        self.period = p["period"]
        self.slot_ns = new_slot_us * 1000
        self.k_first = new_k_first
        self.intra_us = p["intra_us"]
        self.timeout_ms = p["timeout_10ms"] * 10
        self.pend_param = None
        self.emit(f"APPLY param k={new_k_first}")

    def take_length(self, body: bytes) -> None:
        self.peer_length = tuple(int.from_bytes(body[i : i + 2], "little") for i in range(0, 8, 2))
        self.effective_tx = min(self.length[2], self.peer_length[0])
        self.effective_rx = min(self.length[0], self.peer_length[2])

    def choose_param(self, r: tuple, current: int) -> Optional[list]:
        """Profileless G trace policy: six old groups, first legal multiple.

        Table 78 anchor candidates are relative to the request reference;
        use their phase in the new period, or keep the next old anchor.
        """
        low, high, latency, timeout, unit, reference, *tail = r
        if not low or low > high or not timeout or reference > MASK or tail[7] > 1:
            return None
        step = unit or 1
        period = ((low + step - 1) // step) * step
        while period <= high and tail[6] > period:
            period += step
        if period > high or current < 0 or not 0 < self.period <= 65535:
            return None
        instant = self.event(current + 6)["slot"]
        d = (instant - self.base_slot) & MASK
        if d % self.period or self.k_first + d // self.period != current + 6:
            return None
        delta = (reference - instant) & MASK
        if delta >= 1 << 29:
            delta -= 1 << 30
        offset = self.period
        for candidate in tail[:6]:
            if candidate < period:
                offset = (delta + candidate) % period or period
                break
        return [
            instant,
            offset,
            period,
            self.intra_us,
            0,
            latency,
            timeout,
            self.slot_ns // 25000 - 1,
            1,
        ]

    def queue_chosen_param(self, p: list) -> bool:
        if len(self.cq) >= 32:
            return False
        before = len(self.cq)
        self.cmd_param([str(v) for v in p])
        self.out.pop()  # RX-created controls have no CLI QUEUED/ERR line.
        return len(self.cq) > before

    def control_response(self, data: bytes) -> None:
        """Generic LL responders, independent of the existing instant codecs."""
        if len(data) < 2:
            return  # no complete opcode to echo
        op = int.from_bytes(data[:2], "little")
        if op in (0x001E, 0x003A) or (op == 0x0013 and len(data) == 17 and data[2] == 14):
            return  # legacy owner; malformed 0x0013 now receives 0x000C
        # Mirror descriptors including role-disallowed T rows; this trace actor is G.
        rows = {
            0x0003: (3, 3),
            0x000A: (3, 10),
            0x000B: (3, 10),
            0x000C: (3, 2),
            0x000D: (3, 5),
            0x000E: (3, 8),
            0x000F: (3, 8),
            0x0014: (1, 2),
            0x0017: (1, 4),
            0x0018: (2, 8),
            0x0019: (3, 3),
            0x001A: (3, 4),
            0x001B: (3, 4),
            0x0020: (3, 27),
            0x0021: (1, 27),
        }
        roles, size = rows.get(op, (0, None))
        if not roles & 1:
            size = None
        if size is not None and len(data) == size + 3 and data[2] == size and op in (25, 26, 27):
            b = data[3:]
            signed = lambda v: v if v < 128 else v - 256
            self.peer_power = (
                op,
                b[0] if op != 26 else 0,
                (b[1] if op == 27 else b[0]) & 3 if op != 25 else 0,
                signed(b[2] if op == 27 else b[1]),
                signed(b[3] if op == 27 else b[2]),
                b[3] if op == 26 else 0,
            )
        if size is None or len(data) != size + 3 or data[2] != size:
            response = control_pdu(0x000C, data[:2])
        elif op == 23:
            response = control_pdu(3, bytes([23, 0, 14]))
        elif op == 20:
            phy, minimum = data[3:]
            reason = 0
            if not 2 <= minimum <= 76 or (phy & 15) > 13 or ((phy >> 4) & 3) == 3:
                reason = 15
            elif self.pend_map or self.pend_param or (self.pending and self.pending[0] == 32):
                reason = 25
            elif self.slot_ns != 125000 or not self.period or self.period * 6 >= 1 << 29:
                reason = 15
            elif len(self.cq) >= 32:
                reason = 25
            if reason:
                response = control_pdu(3, bytes([20, 0, reason]))
            else:
                new_map = bytearray(10)
                channels = set(used_phys_channels(self.map10))
                for phys in range(76):
                    if len(channels) >= minimum:
                        break
                    channels.add(phys)
                for phys in channels:
                    rf = phys_to_rf(phys)
                    new_map[rf // 8] |= 1 << (rf % 8)
                instant = self.event(self.last_k + 6)["slot"]
                self.cmd_hopmap([str(instant), new_map.hex()])
                self.out.pop()
                return
        elif op == 32:
            r = struct.unpack("<HHHHBI6HBB", data[3:])
            busy = self.pend_param or self.pend_map or (self.pending and self.pending[0] == 32)
            p = None if busy else self.choose_param(r, self.last_k)
            if p and self.queue_chosen_param(p):
                return  # T request -> G indication, never G response 0x0021.
            response = control_pdu(3, bytes([32, 0, 25 if busy or p else 15]))
        elif op == 33:
            if self.pending and self.pending[0] == 32 and self.sent_ns is not None:
                r = struct.unpack("<HHHHBI6HBB", data[3:])
                asked = self.param_request
                if (
                    not self.pend_param
                    and not self.pend_map
                    and r[0] >= asked[0]
                    and r[1] <= asked[1]
                    and r[2:4] == asked[2:4]
                    and r[-2:] == asked[-2:]
                ):
                    for period in range(r[0], r[1] + 1):
                        if (asked[4] and period % asked[4]) or (r[4] and period % r[4]):
                            continue
                        p = self.choose_param((period, period) + r[2:], self.last_k)
                        if p and self.queue_chosen_param(p):
                            break
                self.pending = None
            return
        elif (
            self.pending
            and self.sent_ns is not None
            and (
                op == self.pending[1]
                or (op in (3, 12) and int.from_bytes(data[3:5], "little") == self.pending[0])
            )
        ):
            if op == 15:
                self.take_length(data[3:])
            self.pending = None
            return
        elif op == 0x000E:
            self.take_length(data[3:])
            response = control_pdu(15, b"".join(v.to_bytes(2, "little") for v in self.length))
        elif op == 25:
            response = control_pdu(26, bytes([0, 0, 127, 0]))
        elif op == 0x000A:
            response = control_pdu(0x000B, self.features)
        elif op == 0x000D:
            spec, company, subversion = self.version
            response = control_pdu(
                op, bytes([spec]) + company.to_bytes(2, "little") + subversion.to_bytes(2, "little")
            )
        else:
            if op == 15:
                self.take_length(data[3:])
            if op == 3 and data[3:5] == b"\x3a\x00":
                self.pend_param = None
            if op == 3 and data[3:5] == b"\x13\x00":
                self.pend_map = None
            return  # valid response/unknown/reject: consume, no reply loop
        if len(self.cq) >= 32:
            if op not in (19, 20, 23, 24, 25, 32, 33):
                self.state = ("DOWN", 6)
                self.emit("DOWN reason=6")
        else:
            self.cq.append(Pdu(3, response))

    def cmd_rx(self, args: List[str]) -> None:
        kind = args[0]
        rest = args[1:]
        if kind in ("none", "hdrfail"):
            # LINK_PROCEDURES: no state change, no output, unconditionally.
            return

        # bodyfail / ok: only valid after a TX line, and only if not DOWN.
        if isinstance(self.state, tuple) and self.state[0] == "DOWN":
            return
        if not self.awaiting_reply:
            return
        self.awaiting_reply = False

        if kind == "bodyfail":
            empty, sn, nesn, flow, ptype, length = rest
            empty = int(empty)
            sn = int(sn)
            nesn = int(nesn)
        elif kind == "ok":
            empty, sn, nesn, flow, ptype, hexdata = rest
            empty = int(empty)
            sn = int(sn)
            nesn = int(nesn)
            ptype = int(ptype)
        else:
            raise ValueError(f"unknown rx kind {kind!r}")

        # LINK_PROCEDURES rx step 1.
        self.last_valid_ns = self.last_t_ns

        # LINK_PROCEDURES rx step 2: ack.
        if self.cur is not None and nesn != self.tx_sn:
            self.emit(f"ACK sn={self.tx_sn}")
            self.tx_sn ^= 1
            if self.cur.is_disc:
                self.state = ("DOWN", self.cur.disc_reason)
                self.emit(f"DOWN reason={self.cur.disc_reason}")
            self.cur = None

        if isinstance(self.state, tuple) and self.state[0] == "DOWN":
            return  # LINK_PROCEDURES rx step 3 preamble: skip payload handling if DOWN

        # LINK_PROCEDURES rx step 3: payload.
        if kind == "bodyfail":
            if empty == 0:
                self.emit("BADBODY")
            # empty == 1: nothing.
        else:  # ok
            if empty == 0:
                if sn == self.rx_nesn:
                    self.rx_nesn ^= 1
                    data = bytes.fromhex(hexdata) if hexdata != "-" else b""
                    self.emit(f"DELIVER ptype={ptype} data={data.hex()}")
                    if (
                        ptype == 3
                        and len(data) == 7
                        and data[0] == 0x1E
                        and data[1] == 0x00
                        and data[2] == 0x04
                    ):
                        reason = data[6]
                        self.state = ("DOWN", reason)
                        self.emit(f"DOWN reason={reason}")
                    elif ptype == 3:
                        self.control_response(data)
                else:
                    self.emit(f"DUP sn={sn}")
            # empty == 1: nothing.


# --------------------------------------------------------------------------
# driver
# --------------------------------------------------------------------------
def run(lines: List[str]) -> List[str]:
    m = LinkModel()
    # init needs the LID kept around for `disc`'s LID field; stash it on the
    # model instance the first time we see `init`.
    for raw in lines:
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        parts = line.split()
        cmd, args = parts[0], parts[1:]
        if cmd == "init":
            m._lid = int(args[4], 16)
            m.cmd_init(args)
        elif cmd == "push":
            m.cmd_push(args)
        elif cmd == "request":
            m.cmd_request(args)
        elif cmd == "hopmap":
            m.cmd_hopmap(args)
        elif cmd == "param":
            m.cmd_param(args)
        elif cmd == "disc":
            m.cmd_disc(args)
        elif cmd == "tx":
            m.cmd_tx(args)
        elif cmd == "rx":
            m.cmd_rx(args)
        else:
            raise ValueError(f"unknown command {cmd!r}: {line!r}")
    return m.out


def main() -> None:
    if len(sys.argv) != 2:
        print("usage: sle_link_model.py SCENARIO.txt", file=sys.stderr)
        raise SystemExit(2)
    path = Path(sys.argv[1])
    lines = path.read_text().splitlines()
    for line in run(lines):
        print(line)


if __name__ == "__main__":
    main()
