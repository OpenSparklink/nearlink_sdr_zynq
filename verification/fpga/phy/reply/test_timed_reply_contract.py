#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""Independent, finite unittest checks of the TIMED_REPLY semantic model, on stdout.

See reply/CONTRACT.md
and verification/fpga/phy/tx_chain/CONTRACT.md. This does not execute RTL,
encode/check CRC bytes, authenticate MICs, prove latency bounds, or operate RF.
Explicit skips retain the major unimplemented acceptance classes as NOT RUN.
All wire bytes below are deliberately synthetic, including their MIC4 suffix.
"""

from dataclasses import FrozenInstanceError, fields, replace
from itertools import groupby
import sys
import unittest

import timed_reply_contract as timed_reply

# Specification limits, intentionally not imported from the implementation.
U64 = (1 << 64) - 1
COUNTERS = 1 << 39
BAD_UINT = (None, float("nan"), float("inf"), True, False, -1, 1.0, "1", U64 + 1)
BUDGET_FIELDS = ("rx_decision", "sec_rx", "lmac", "sec_tx", "tx_prepare", "cdc_gate", "guard")


def identity():
    return timed_reply.Identity(
        "device-A", "build-A", "session-A", 3, "sample-domain", 5, 7, "common-digital-observation"
    )


def context():
    return timed_reply.SecurityContext(identity(), 11, "key-slot-A", b"12345678", 0)


def a1(length=0, **changes):
    return replace(timed_reply.FrameSpec("A1", length, length << 12, 0xFFFFFF, 77), **changes)


def a2(length=1, **changes):
    return replace(timed_reply.FrameSpec("A2", length, length << 9, 0x66A275, 77), **changes)


def budget(**changes):
    return replace(timed_reply.DeclaredBudget(identity(), 1, 2, 3, 4, 5, 6, 7), **changes)


def different_identities():
    base = identity()
    for field in fields(base):
        old = getattr(base, field.name)
        yield field.name, replace(
            base, **{field.name: old + 1 if type(old) is int else old + "-other"}
        )


def different_refs(ref):
    for name, ident in different_identities():
        yield name, replace(ref, context=replace(ref.context, identity=ident))
    for name, value in (
        ("security_generation", 12),
        ("key_id", "key-slot-B"),
        ("iv", b"87654321"),
        ("direction", 1),
    ):
        yield name, replace(ref, context=replace(ref.context, **{name: value}))
    yield "object_id", replace(ref, object_id="packet-other")
    yield "generation", replace(ref, generation=ref.generation + 1)


class ContractTest(unittest.TestCase):
    def rejects(self, error, reason, action):
        """Check the particular gate, never just 'some exception happened'."""
        with self.assertRaisesRegex(error, reason) as caught:
            action()
        self.assertIs(type(caught.exception), error)

    def unchanged_rejection(self, model, error, reason, action):
        before = model.snapshot
        self.rejects(error, reason, action)
        self.assertEqual(model.snapshot, before)


class FrameTests(ContractTest):
    def test_literal_counts_at_all_endpoints_and_crc_modes(self):
        cases = (
            (a1(0), 88, 408, 102000),
            (a1(255), 2128, 8568, 2142000),
            (a2(1), 96, 440, 110000),
            (a2(1, crc_width=32), 104, 472, 118000),
            (a2(2047), 16464, 65912, 16478000),
            (a2(2047, crc_width=32), 16472, 65944, 16486000),
        )
        for spec, bits, pairs, ns in cases:
            with self.subTest(kind=spec.kind, length=spec.wire_len, crc=spec.crc_width):
                result = timed_reply.frame_layout(spec)
                self.assertEqual(
                    (result.bit_count, result.sample_pairs, result.duration_ns), (bits, pairs, ns)
                )
                self.assertEqual((result.wire_len, result.mic_len), (spec.wire_len, 0))

    def test_every_finite_wire_length_uses_exact_byte_increment(self):
        # Independent endpoint counts plus one byte = 8 symbols = 32 pairs.
        for factory, lengths, width, first in (
            (a1, range(256), 24, (88, 408, 102000)),
            (a2, range(1, 2048), 24, (96, 440, 110000)),
            (a2, range(1, 2048), 32, (104, 472, 118000)),
        ):
            bits, pairs, ns = first
            for length in lengths:
                with self.subTest(kind=factory.__name__, length=length, crc=width):
                    result = timed_reply.frame_layout(factory(length, crc_width=width))
                    self.assertEqual(
                        (result.bit_count, result.sample_pairs, result.duration_ns),
                        (bits, pairs, ns),
                    )
                bits, pairs, ns = bits + 8, pairs + 32, ns + 8000

    def test_a1_raw_header_length_and_other_bits(self):
        for low in range(4096):
            with self.subTest(low=low):
                self.assertEqual(
                    timed_reply.frame_layout(a1(12, info=(12 << 12) | low)).wire_len, 12
                )
        for claimed in (0, 11, 13, 255):
            self.rejects(
                timed_reply.ValidationError,
                "A1 header length",
                lambda: timed_reply.frame_layout(a1(12, info=claimed << 12)),
            )

    def test_a1_wrapper_requires_broadcast_lid_fixed_init_crc24(self):
        for changes in ({"lid": 0x66A275}, {"lid": 0}, {"crc_init": 0}, {"crc_init": 0xAB555555}):
            with self.subTest(changes=changes):
                self.rejects(
                    timed_reply.ValidationError,
                    "broadcast LID and fixed CRC init",
                    lambda: timed_reply.frame_layout(a1(1, **changes)),
                )
        self.rejects(
            timed_reply.CapabilityError,
            "A1 length/CRC",
            lambda: timed_reply.frame_layout(a1(1, crc_width=32)),
        )
        # Keep the raw header in range so this reaches the A1 capability gate.
        self.rejects(
            timed_reply.CapabilityError,
            "A1 length/CRC",
            lambda: timed_reply.frame_layout(a1(1, wire_len=256)),
        )

    def test_a2_raw_header_length_type_and_unconstrained_bits(self):
        for low in range(512):
            if low & 4:
                continue
            with self.subTest(low=low):
                self.assertEqual(
                    timed_reply.frame_layout(a2(12, info=(12 << 9) | low)).wire_len, 12
                )
        for claimed in (0, 11, 13, 2047):
            self.rejects(
                timed_reply.ValidationError,
                "A2 header length/type",
                lambda: timed_reply.frame_layout(a2(12, info=claimed << 9)),
            )
        self.rejects(
            timed_reply.ValidationError,
            "A2 header length/type",
            lambda: timed_reply.frame_layout(a2(12, info=(12 << 9) | 4)),
        )

    def test_crc_initial_value_projection_is_independent_of_length(self):
        for initial, narrow, wide in (
            (0, 0, 0),
            (0xAB123456, 0x123456, 0xAB123456),
            (0xFFFFFFFF, 0xFFFFFF, 0xFFFFFFFF),
        ):
            for length in (1, 2047):
                for width, expected in ((24, narrow), (32, wide)):
                    with self.subTest(initial=initial, length=length, crc=width):
                        self.assertEqual(
                            timed_reply.frame_layout(
                                a2(length, crc_width=width, crc_init=initial)
                            ).crc_init,
                            expected,
                        )

    def test_supported_matrix_and_reduced_caps(self):
        caps = timed_reply.FrameCaps(max_a1_wire=7, max_a2_wire=9, protected_a2=False)
        self.assertEqual(timed_reply.frame_layout(a1(7), caps).wire_len, 7)
        self.assertEqual(timed_reply.frame_layout(a2(9), caps).wire_len, 9)
        self.rejects(
            timed_reply.CapabilityError,
            "A1 length/CRC",
            lambda: timed_reply.frame_layout(a1(8), caps),
        )
        self.rejects(
            timed_reply.CapabilityError,
            "nonempty bounded",
            lambda: timed_reply.frame_layout(a2(10), caps),
        )
        self.rejects(
            timed_reply.CapabilityError,
            "protected capability",
            lambda: timed_reply.frame_layout(
                a2(5, protected=True, plaintext_len=1, algorithm="AES-128-CCM"), caps
            ),
        )
        self.assertEqual(
            timed_reply.frame_layout(a1(0), timed_reply.FrameCaps(max_a1_wire=0)).wire_len, 0
        )
        self.rejects(
            timed_reply.CapabilityError,
            "nonempty bounded",
            lambda: timed_reply.frame_layout(a2(1), timed_reply.FrameCaps(max_a2_wire=0)),
        )

    def test_unknown_abi_rejected_at_caps_and_call_gate(self):
        for abi in ("timed_reply-offline-v2", "production", "", None, True, 1):
            with self.subTest(abi=abi):
                self.rejects(
                    timed_reply.CapabilityError, "ABI", lambda: timed_reply.FrameCaps(model_abi=abi)
                )
                self.rejects(
                    timed_reply.CapabilityError,
                    "ABI",
                    lambda: timed_reply.frame_layout(a2(), model_abi=abi),
                )

    def test_unsupported_frame_crc_algorithm_and_empty_a2(self):
        for kind in ("B", "A3", "a1", "", None, True):
            self.rejects(
                timed_reply.CapabilityError,
                "only A1 and nonempty A2",
                lambda: timed_reply.frame_layout(a2(kind=kind)),
            )
        for width in (0, 12, 16, 31):
            self.rejects(
                timed_reply.CapabilityError,
                "only CRC24/CRC32",
                lambda: timed_reply.frame_layout(a2(crc_width=width)),
            )
        self.rejects(
            timed_reply.CapabilityError, "nonempty bounded", lambda: timed_reply.frame_layout(a2(0))
        )
        self.rejects(
            timed_reply.CapabilityError,
            "protected capability",
            lambda: timed_reply.frame_layout(
                a1(5, protected=True, plaintext_len=1, algorithm="AES-128-CCM")
            ),
        )
        for algorithm in ("AES-128-CCM", "AES-GCM", "", None, True):
            self.rejects(
                timed_reply.CapabilityError,
                "unprotected frames require",
                lambda: timed_reply.frame_layout(a2(algorithm=algorithm)),
            )
        for algorithm in ("none", "AES-GCM", "", None, True):
            self.rejects(
                timed_reply.CapabilityError,
                "require AES-128-CCM",
                lambda: timed_reply.frame_layout(
                    a2(5, protected=True, plaintext_len=1, algorithm=algorithm)
                ),
            )

    def test_integer_and_width_validation_cannot_hide_behind_other_gates(self):
        maxima = {
            "wire_len": 2047,
            "info": (1 << 20) - 1,
            "lid": (1 << 24) - 1,
            "white_seed": 127,
            "crc_width": 32,
            "crc_init": (1 << 32) - 1,
        }
        for name, maximum in maxima.items():
            for value in BAD_UINT + (maximum + 1,):
                with self.subTest(field=name, value=value):
                    self.rejects(
                        timed_reply.ValidationError,
                        name,
                        lambda: timed_reply.frame_layout(a2(**{name: value})),
                    )
        for name, maximum in (("max_a1_wire", 255), ("max_a2_wire", 2047)):
            for value in BAD_UINT + (maximum + 1,):
                with self.subTest(cap=name, value=value):
                    self.rejects(
                        timed_reply.ValidationError,
                        name,
                        lambda: timed_reply.FrameCaps(**{name: value}),
                    )
        for value in (None, 0, 1, "true"):
            self.rejects(
                timed_reply.ValidationError,
                "protected",
                lambda: timed_reply.frame_layout(a2(protected=value)),
            )
            self.rejects(
                timed_reply.ValidationError,
                "protected_a2",
                lambda: timed_reply.FrameCaps(protected_a2=value),
            )

    def test_lid_admission_fixed_sync_fixtures_and_boundaries(self):
        # Frozen LSB-first sync words from the BCH(31,26)/m-sequence contract.
        # Fixtures were independently expanded via a serial parity recurrence;
        # no model-private admission function or runtime model oracle is used.
        fixtures = (
            (0x000000, "01111001101001000010101110011000", 4, 16, True),
            (0x000001, "01011001101001000010101110010010", 4, 20, True),
            (0x66A275, "01010010001101010111001000111000", 3, 18, True),
            (0x000019, "01011111101001000010101110001000", 6, 16, True),
            (0x00000E, "01100101101001000010101110000000", 7, 16, False),
            (0x0003FD, "01010110010101000010101110101010", 4, 24, True),
            (0x00200D, "01010101101001010010101110101010", 3, 26, False),
        )
        for lid, sync, run, transitions, admitted in fixtures:
            with self.subTest(lid=hex(lid), run=run, transitions=transitions):
                self.assertEqual(max(len(list(g)) for _, g in groupby(sync)), run)
                self.assertEqual(sum(a != b for a, b in zip(sync, sync[1:])), transitions)
                if admitted:
                    self.assertEqual(timed_reply.frame_layout(a2(lid=lid)).wire_len, 1)
                else:
                    self.rejects(
                        timed_reply.CapabilityError,
                        "LID fails primitive sync admission",
                        lambda: timed_reply.frame_layout(a2(lid=lid)),
                    )

    def test_a2_rejects_reserved_broadcast_sync_even_when_run_rules_pass(self):
        # LID ffffff produces 5a2bda62: its longest run is only four and
        # transition count twenty, but the primitive reserves it for A1.
        self.rejects(
            timed_reply.CapabilityError,
            "LID fails primitive sync admission",
            lambda: timed_reply.frame_layout(
                timed_reply.FrameSpec("A2", 1, 1 << 9, 0xFFFFFF, 0x4C)
            ),
        )
        self.assertEqual(timed_reply.frame_layout(a1(1)).wire_len, 1)

    def test_every_explicit_primitive_seed_including_zero(self):
        # Only seven-bit primitive admission is claimed, not negotiated legality.
        for seed in range(128):
            for spec in (a1(1, white_seed=seed), a2(1, white_seed=seed)):
                with self.subTest(kind=spec.kind, seed=seed):
                    self.assertEqual(timed_reply.frame_layout(spec).sample_pairs, 440)

    def test_mic4_counts_on_wire_and_caps_apply_after_mic(self):
        for plain, wire, bits, pairs, ns in (
            (1, 5, 128, 568, 142000),
            (2043, 2047, 16464, 65912, 16478000),
        ):
            for width, extra in ((24, 0), (32, 8)):
                result = timed_reply.frame_layout(
                    a2(
                        wire,
                        protected=True,
                        plaintext_len=plain,
                        algorithm="AES-128-CCM",
                        crc_width=width,
                    )
                )
                self.assertEqual(
                    (
                        result.wire_len,
                        result.mic_len,
                        result.bit_count,
                        result.sample_pairs,
                        result.duration_ns,
                    ),
                    (wire, 4, bits + extra, pairs + extra * 4, ns + extra * 1000),
                )
        spec = a2(5, protected=True, plaintext_len=1, algorithm="AES-128-CCM")
        self.assertEqual(
            timed_reply.frame_layout(spec, timed_reply.FrameCaps(max_a2_wire=5)).wire_len, 5
        )
        self.rejects(
            timed_reply.CapabilityError,
            "nonempty bounded",
            lambda: timed_reply.frame_layout(spec, timed_reply.FrameCaps(max_a2_wire=4)),
        )

    def test_protected_length_errors_reach_their_specific_gate(self):
        for wire in (1, 4, 6):
            self.rejects(
                timed_reply.ValidationError,
                "exactly four MIC bytes",
                lambda: timed_reply.frame_layout(
                    a2(wire, protected=True, plaintext_len=1, algorithm="AES-128-CCM")
                ),
            )
        self.rejects(
            timed_reply.CapabilityError,
            "empty protected plaintext",
            lambda: timed_reply.frame_layout(
                a2(4, protected=True, plaintext_len=0, algorithm="AES-128-CCM")
            ),
        )
        for value in BAD_UINT + (2044,):
            self.rejects(
                timed_reply.ValidationError,
                "plaintext_len",
                lambda: timed_reply.frame_layout(
                    a2(5, protected=True, plaintext_len=value, algorithm="AES-128-CCM")
                ),
            )
        self.assertEqual(timed_reply.frame_layout(a2(7, plaintext_len=7)).mic_len, 0)
        self.rejects(
            timed_reply.ValidationError,
            "plaintext_len must equal",
            lambda: timed_reply.frame_layout(a2(7, plaintext_len=6)),
        )
        for value in BAD_UINT[1:] + (2048,):
            self.rejects(
                timed_reply.ValidationError,
                "plaintext_len",
                lambda: timed_reply.frame_layout(a2(7, plaintext_len=value)),
            )

    def test_public_frame_object_types_are_checked(self):
        self.rejects(timed_reply.ValidationError, "spec", lambda: timed_reply.frame_layout(None))
        self.rejects(
            timed_reply.ValidationError, "caps", lambda: timed_reply.frame_layout(a2(), None)
        )


class IdentityBudgetTests(ContractTest):
    def test_every_identity_field_independently_binds_both_anchors_and_budget(self):
        baseline = budget()
        for field, changed in different_identities():
            for position in ("rx", "tx", "budget"):
                with self.subTest(field=field, position=position):
                    rx = timed_reply.Stamp(changed if position == "rx" else identity(), 100)
                    tx = timed_reply.Stamp(changed if position == "tx" else identity(), 128)
                    bound = (
                        replace(baseline, identity=changed) if position == "budget" else baseline
                    )
                    self.rejects(
                        timed_reply.IdentityError,
                        "identical complete identities",
                        lambda: timed_reply.admit_budget(rx, tx, bound),
                    )

    def test_identity_validates_each_field_and_accepts_numeric_endpoints(self):
        for name in ("device", "build", "session", "domain", "observation"):
            for value in (None, True, 0, "", " \t\n"):
                with self.subTest(field=name, value=value):
                    self.rejects(
                        timed_reply.ValidationError,
                        name,
                        lambda: replace(identity(), **{name: value}),
                    )
        for name in ("epoch", "profile_generation", "context_generation"):
            for value in BAD_UINT:
                with self.subTest(field=name, value=value):
                    self.rejects(
                        timed_reply.ValidationError,
                        name,
                        lambda: replace(identity(), **{name: value}),
                    )
            for value in (0, U64):
                self.assertEqual(getattr(replace(identity(), **{name: value}), name), value)

    def test_budget_boundary_equality_and_one_pair_either_side(self):
        rx = timed_reply.Stamp(identity(), 100)
        self.rejects(
            timed_reply.BudgetError,
            "misses target",
            lambda: timed_reply.admit_budget(rx, timed_reply.Stamp(identity(), 127), budget()),
        )
        at = timed_reply.admit_budget(rx, timed_reply.Stamp(identity(), 128), budget())
        after = timed_reply.admit_budget(rx, timed_reply.Stamp(identity(), 129), budget())
        self.assertEqual((at.required_pairs, at.available_pairs, at.slack_pairs), (28, 28, 0))
        self.assertEqual(
            (after.required_pairs, after.available_pairs, after.slack_pairs), (28, 29, 1)
        )

    def test_all_seven_terms_participate_and_zero_is_explicit(self):
        zero = timed_reply.DeclaredBudget(identity(), 0, 0, 0, 0, 0, 0, 0)
        rx, tx = timed_reply.Stamp(identity(), 10), timed_reply.Stamp(identity(), 11)
        result = timed_reply.admit_budget(rx, tx, zero)
        self.assertEqual(
            (result.required_pairs, result.available_pairs, result.slack_pairs), (0, 1, 1)
        )
        for name in BUDGET_FIELDS:
            with self.subTest(field=name):
                self.assertEqual(
                    timed_reply.admit_budget(rx, tx, replace(zero, **{name: 1})).slack_pairs, 0
                )
                self.rejects(
                    timed_reply.BudgetError,
                    "misses target",
                    lambda: timed_reply.admit_budget(rx, tx, replace(zero, **{name: 2})),
                )

    def test_unknown_nan_bool_negative_noninteger_overflow_for_each_budget_term(self):
        for name in BUDGET_FIELDS:
            for value in BAD_UINT:
                with self.subTest(field=name, value=value):
                    self.rejects(
                        timed_reply.ValidationError, "budget term", lambda: budget(**{name: value})
                    )

    def test_target_must_be_strictly_after_rx_even_with_zero_budget(self):
        zero = timed_reply.DeclaredBudget(identity(), 0, 0, 0, 0, 0, 0, 0)
        for target in (0, 9, 10):
            self.rejects(
                timed_reply.BudgetError,
                "target must be after",
                lambda: timed_reply.admit_budget(
                    timed_reply.Stamp(identity(), 10), timed_reply.Stamp(identity(), target), zero
                ),
            )

    def test_sum_and_release_overflow_are_validation_errors(self):
        overflow_sum = timed_reply.DeclaredBudget(identity(), U64, 1, 0, 0, 0, 0, 0)
        self.rejects(
            timed_reply.ValidationError,
            "sum of declared bounds",
            lambda: timed_reply.admit_budget(
                timed_reply.Stamp(identity(), 0),
                timed_reply.Stamp(identity(), U64 - 1),
                overflow_sum,
            ),
        )
        overflow_release = timed_reply.DeclaredBudget(identity(), U64, 0, 0, 0, 0, 0, 0)
        self.rejects(
            timed_reply.ValidationError,
            "earliest release sample",
            lambda: timed_reply.admit_budget(
                timed_reply.Stamp(identity(), 1),
                timed_reply.Stamp(identity(), U64 - 1),
                overflow_release,
            ),
        )
        one = timed_reply.DeclaredBudget(identity(), 1, 0, 0, 0, 0, 0, 0)
        result = timed_reply.admit_budget(
            timed_reply.Stamp(identity(), U64 - 2), timed_reply.Stamp(identity(), U64 - 1), one
        )
        self.assertEqual(
            (result.required_pairs, result.available_pairs, result.slack_pairs), (1, 1, 0)
        )
        self.rejects(
            timed_reply.ValidationError,
            "earliest release sample",
            lambda: timed_reply.admit_budget(
                timed_reply.Stamp(identity(), U64 - 1), timed_reply.Stamp(identity(), U64 - 1), one
            ),
        )

    def test_stamp_and_budget_object_types_and_sample_range(self):
        for value in BAD_UINT + (U64,):
            self.rejects(
                timed_reply.ValidationError, "sample", lambda: timed_reply.Stamp(identity(), value)
            )
        self.assertEqual(timed_reply.Stamp(identity(), 0).sample, 0)
        self.rejects(timed_reply.ValidationError, "identity", lambda: timed_reply.Stamp(None, 0))
        self.rejects(timed_reply.ValidationError, "identity", lambda: budget(identity=None))
        args = [timed_reply.Stamp(identity(), 0), timed_reply.Stamp(identity(), 28), budget()]
        for index, name in enumerate(("rx_end", "tx_target", "budget")):
            bad = args.copy()
            bad[index] = None
            self.rejects(timed_reply.ValidationError, name, lambda: timed_reply.admit_budget(*bad))


class TxTests(ContractTest):
    def transaction(self, state="SEALING", counter=0):
        ref = timed_reply.PacketRef(context(), "packet-A", 13)
        model = timed_reply.TxCounterModel(ref.context, next_counter=counter)
        if state == "READY":
            return model, ref, None
        ticket = model.reserve(ref, b"abc")
        if state in ("SEALED", "WAIT_ACK"):
            model.seal(ticket, b"xyzMIC!")
        if state == "WAIT_ACK":
            self.assertEqual(model.transmit(ref), b"xyzMIC!")
        return model, ref, ticket

    def assert_snapshot(self, model, state, counter, pending, wire, attempts):
        snap = model.snapshot
        self.assertEqual(
            (snap.state, snap.next_counter, snap.pending, snap.wire, snap.attempts),
            (state, counter, pending, wire, attempts),
        )

    def test_reserve_seal_transmit_ack_sequence_and_exact_counter_commit(self):
        model, ref, _ = self.transaction("READY", 41)
        self.assert_snapshot(model, "READY", 41, None, None, 0)
        ticket = model.reserve(ref, b"abc")
        self.assertEqual((ticket.ref, ticket.counter, ticket.plaintext), (ref, 41, b"abc"))
        self.assert_snapshot(model, "SEALING", 41, ticket, None, 0)
        model.seal(ticket, b"xyzMIC!")
        self.assert_snapshot(model, "SEALED", 42, ticket, b"xyzMIC!", 0)
        self.assertEqual(model.transmit(ref), b"xyzMIC!")
        self.assert_snapshot(model, "WAIT_ACK", 42, ticket, b"xyzMIC!", 1)
        model.ack(ref)
        self.assert_snapshot(model, "READY", 42, None, None, 0)
        second = model.reserve(replace(ref, generation=14), b"def")
        self.assertEqual(second.counter, 42)

    def test_retransmission_preserves_original_wire_ticket_counter(self):
        model, ref, ticket = self.transaction("SEALED", 71)
        for attempts in range(1, 10):
            self.assertEqual(model.transmit(ref), b"xyzMIC!")
            self.assert_snapshot(model, "WAIT_ACK", 72, ticket, b"xyzMIC!", attempts)
        self.unchanged_rejection(
            model,
            timed_reply.StateError,
            "one unresolved",
            lambda: model.reserve(replace(ref, object_id="new-packet"), b"different"),
        )
        self.unchanged_rejection(
            model, timed_reply.StateError, "already sealed", lambda: model.seal(ticket, b"newMIC!")
        )

    def test_sealing_and_sealed_cannot_be_replaced_or_acknowledged_early(self):
        for state in ("SEALING", "SEALED"):
            model, ref, ticket = self.transaction(state)
            with self.subTest(state=state):
                self.unchanged_rejection(
                    model,
                    timed_reply.StateError,
                    "one unresolved",
                    lambda: model.reserve(replace(ref, generation=14), b"next"),
                )
                self.unchanged_rejection(
                    model,
                    timed_reply.StateError,
                    "without a modeled digital take",
                    lambda: model.ack(ref),
                )
                if state == "SEALING":
                    self.unchanged_rejection(
                        model,
                        timed_reply.StateError,
                        "only completely sealed",
                        lambda: model.transmit(ref),
                    )
                else:
                    self.unchanged_rejection(
                        model,
                        timed_reply.StateError,
                        "already sealed",
                        lambda: model.seal(ticket, b"newMIC!"),
                    )

    def test_ready_operations_have_no_matching_pending_transaction(self):
        model, ref, _ = self.transaction("READY")
        ticket = timed_reply.SealTicket(ref, 0, b"abc")
        actions = (
            lambda: model.seal(ticket, b"xyzMIC!"),
            lambda: model.transmit(ref),
            lambda: model.ack(ref),
            lambda: model.cancel(ref),
            lambda: model.discard(ref),
        )
        for action in actions:
            self.unchanged_rejection(model, timed_reply.IdentityError, "match|matching", action)

    def test_bad_reserve_arguments_do_not_retire_ref_or_consume_counter(self):
        for plaintext, error, reason in (
            (None, timed_reply.ValidationError, "immutable bytes"),
            (bytearray(b"abc"), timed_reply.ValidationError, "immutable bytes"),
            (memoryview(b"abc"), timed_reply.ValidationError, "immutable bytes"),
            (b"", timed_reply.CapabilityError, "1..2043"),
            (b"a" * 2044, timed_reply.CapabilityError, "1..2043"),
        ):
            with self.subTest(plaintext_type=type(plaintext), error=error):
                model, ref, _ = self.transaction("READY", 19)
                self.unchanged_rejection(
                    model, error, reason, lambda: model.reserve(ref, plaintext)
                )
                self.assertEqual(model.reserve(ref, b"valid").counter, 19)

    def test_invalid_wire_type_and_length_leave_ticket_retryable(self):
        for wire in (
            None,
            "xyzMIC!",
            bytearray(b"xyzMIC!"),
            memoryview(b"xyzMIC!"),
            b"",
            b"abc",
            b"abcdef",
            b"abcdefgh",
        ):
            with self.subTest(wire_type=type(wire), length=len(wire) if wire is not None else None):
                model, ref, ticket = self.transaction(counter=23)
                reason = (
                    "immutable bytes" if type(wire) is not bytes else "plaintext length plus MIC4"
                )
                self.unchanged_rejection(
                    model, timed_reply.ValidationError, reason, lambda: model.seal(ticket, wire)
                )
                model.seal(ticket, b"xyzMIC!")
                self.assert_snapshot(model, "SEALED", 24, ticket, b"xyzMIC!", 0)

    def test_each_security_time_and_object_identity_mismatch_in_all_ref_operations(self):
        # Valid state and payload in each case ensure rejection is identity-based.
        for state in ("SEALING", "SEALED", "WAIT_ACK"):
            model, ref, ticket = self.transaction(state)
            for name, other in different_refs(ref):
                for operation in ("transmit", "ack", "cancel", "discard"):
                    with self.subTest(state=state, identity=name, operation=operation):
                        self.unchanged_rejection(
                            model,
                            timed_reply.IdentityError,
                            "identity mismatch|matching pending",
                            lambda: getattr(model, operation)(other),
                        )
                with self.subTest(state=state, identity=name, operation="seal"):
                    self.unchanged_rejection(
                        model,
                        timed_reply.IdentityError,
                        "SEC response does not match",
                        lambda: model.seal(replace(ticket, ref=other), b"xyzMIC!"),
                    )

    def test_each_context_identity_difference_is_rejected_before_reserve(self):
        model, ref, _ = self.transaction("READY")
        for name, other in different_refs(ref):
            if name in ("object_id", "generation"):
                continue
            with self.subTest(identity=name):
                self.unchanged_rejection(
                    model,
                    timed_reply.IdentityError,
                    "identity mismatch",
                    lambda: model.reserve(other, b"abc"),
                )
        self.assertEqual(model.reserve(ref, b"abc").counter, 0)

    def test_sec_result_must_match_counter_and_plaintext_not_just_ref(self):
        model, _, ticket = self.transaction(counter=9)
        for other in (replace(ticket, counter=10), replace(ticket, plaintext=b"def")):
            self.unchanged_rejection(
                model,
                timed_reply.IdentityError,
                "SEC response does not match",
                lambda: model.seal(other, b"xyzMIC!"),
            )
        model.seal(ticket, b"xyzMIC!")
        self.assertEqual(model.snapshot.next_counter, 10)

    def test_late_ticket_after_ack_and_new_generation_is_rejected(self):
        model, ref, old = self.transaction("WAIT_ACK", 99)
        model.ack(ref)
        fresh_ref = replace(ref, generation=14)
        fresh = model.reserve(fresh_ref, b"def")
        self.unchanged_rejection(
            model,
            timed_reply.IdentityError,
            "SEC response does not match",
            lambda: model.seal(old, b"oldMIC!"),
        )
        for operation in ("transmit", "ack", "cancel", "discard"):
            self.unchanged_rejection(
                model,
                timed_reply.IdentityError,
                "matching pending",
                lambda: getattr(model, operation)(ref),
            )
        model.seal(fresh, b"newMIC!")
        self.assertEqual(model.transmit(fresh_ref), b"newMIC!")
        self.assertEqual(model.snapshot.next_counter, 101)

    def test_retired_identity_reuse_and_duplicate_ack_do_not_advance(self):
        model, ref, _ = self.transaction("WAIT_ACK", 7)
        model.ack(ref)
        self.unchanged_rejection(
            model, timed_reply.IdentityError, "matching pending", lambda: model.ack(ref)
        )
        for plaintext in (b"abc", b"different"):
            self.unchanged_rejection(
                model,
                timed_reply.IdentityError,
                "retired packet identity",
                lambda: model.reserve(ref, plaintext),
            )
        self.assertEqual(model.reserve(replace(ref, generation=14), b"different").counter, 8)

    def test_sealed_cancel_before_take_retains_counter_wire_and_retransmission(self):
        model, ref, ticket = self.transaction("SEALED", 5)
        before = model.snapshot
        for _ in range(3):
            model.cancel(ref, outcome="before_take")
            self.assertEqual(model.snapshot, before)
        self.unchanged_rejection(
            model,
            timed_reply.StateError,
            "one unresolved",
            lambda: model.reserve(replace(ref, generation=14), b"abc"),
        )
        self.assertEqual(model.transmit(ref), b"xyzMIC!")
        self.assert_snapshot(model, "WAIT_ACK", 6, ticket, b"xyzMIC!", 1)

    def test_cancel_outcome_validation_has_no_state_side_effects(self):
        for state in ("SEALING", "SEALED", "WAIT_ACK"):
            model, ref, _ = self.transaction(state)
            for outcome in (None, True, 0, "", "cancelled", "UNKNOWN", float("nan")):
                with self.subTest(state=state, outcome=outcome):
                    self.unchanged_rejection(
                        model,
                        timed_reply.ValidationError,
                        "cancel outcome classification",
                        lambda: model.cancel(ref, outcome=outcome),
                    )
            if state == "WAIT_ACK":
                self.unchanged_rejection(
                    model,
                    timed_reply.StateError,
                    "contradicts recorded digital take",
                    lambda: model.cancel(ref, outcome="before_take"),
                )
            else:
                self.unchanged_rejection(
                    model,
                    timed_reply.StateError,
                    "requires a recorded digital take",
                    lambda: model.cancel(ref, outcome="stopped_after_take"),
                )

    def test_unknown_cancel_and_uncertain_seal_quarantine_without_releasing_resources(self):
        cases = (
            ("SEALING", "before_take"),
            ("SEALING", "unknown"),
            ("SEALED", "unknown"),
            ("WAIT_ACK", "unknown"),
            ("WAIT_ACK", "stopped_after_take"),
        )
        for state, outcome in cases:
            with self.subTest(state=state, outcome=outcome):
                model, ref, _ = self.transaction(state, 31)
                before = model.snapshot
                model.cancel(ref, outcome=outcome)
                self.assertEqual(model.snapshot, replace(before, state="QUARANTINED"))
                self.assert_terminal(model, ref, before.pending)
        model, ref, _ = self.transaction("SEALED")
        model.cancel(ref)
        self.assertEqual(model.snapshot.state, "QUARANTINED")

    def assert_terminal(self, model, ref, ticket):
        for action in (
            lambda: model.reserve(replace(ref, generation=14), b"next"),
            lambda: model.seal(ticket, b"xyzMIC!"),
            lambda: model.transmit(ref),
            lambda: model.ack(ref),
            lambda: model.cancel(ref, outcome="before_take"),
            lambda: model.discard(ref),
        ):
            self.unchanged_rejection(model, timed_reply.StateError, "terminal", action)
        before = model.snapshot
        model.reset()
        self.assertEqual(model.snapshot, before)

    def test_discard_closes_entire_context_and_keeps_counter_evidence(self):
        for state in ("SEALING", "SEALED", "WAIT_ACK"):
            with self.subTest(state=state):
                model, ref, ticket = self.transaction(state, 67)
                before = model.snapshot
                model.discard(ref)
                self.assertEqual(model.snapshot, replace(before, state="CLOSED"))
                self.assert_terminal(model, ref, ticket)

    def test_reset_in_every_live_state_quarantines_and_rejects_late_work(self):
        for state in ("READY", "SEALING", "SEALED", "WAIT_ACK"):
            with self.subTest(state=state):
                model, ref, ticket = self.transaction(state, 17)
                before = model.snapshot
                model.reset()
                self.assertEqual(model.snapshot, replace(before, state="QUARANTINED"))
                self.assert_terminal(model, ref, ticket or timed_reply.SealTicket(ref, 17, b"abc"))

    def test_counter_zero_last_value_exhaustion_and_no_wrap(self):
        for counter in (0, COUNTERS - 1):
            with self.subTest(counter=counter):
                model, ref, ticket = self.transaction("SEALED", counter)
                self.assertEqual(ticket.counter, counter)
                self.assertEqual(model.snapshot.next_counter, counter + 1)
                self.assertEqual(model.transmit(ref), b"xyzMIC!")
                self.assertEqual(model.transmit(ref), b"xyzMIC!")
                model.ack(ref)
                if counter == COUNTERS - 1:
                    self.unchanged_rejection(
                        model,
                        timed_reply.StateError,
                        "counter exhausted",
                        lambda: model.reserve(replace(ref, generation=14), b"next"),
                    )
                    self.assertEqual(model.snapshot.next_counter, COUNTERS)
        model, ref, _ = self.transaction("READY", COUNTERS)
        self.unchanged_rejection(
            model, timed_reply.StateError, "counter exhausted", lambda: model.reserve(ref, b"abc")
        )
        for counter in BAD_UINT + (COUNTERS + 1,):
            self.rejects(
                timed_reply.ValidationError,
                "next_counter",
                lambda: timed_reply.TxCounterModel(context(), next_counter=counter),
            )

    def test_security_context_ref_and_ticket_validation_endpoints(self):
        self.rejects(
            timed_reply.ValidationError, "context", lambda: timed_reply.TxCounterModel(None)
        )
        for name, values in (
            ("identity", (None,)),
            ("security_generation", BAD_UINT),
            ("key_id", (None, True, "", " ")),
            ("iv", (None, bytearray(b"12345678"), b"", b"1234567", b"123456789")),
            ("direction", BAD_UINT + (2,)),
        ):
            for value in values:
                with self.subTest(field=name, value=value):
                    self.rejects(
                        timed_reply.ValidationError,
                        name if name != "iv" or type(value) is not bytes else "IV",
                        lambda: replace(context(), **{name: value}),
                    )
        ref = timed_reply.PacketRef(context(), "packet-A", 13)
        for name, values in (
            ("context", (None,)),
            ("object_id", (None, True, "", " ")),
            ("generation", BAD_UINT),
        ):
            for value in values:
                self.rejects(
                    timed_reply.ValidationError, name, lambda: replace(ref, **{name: value})
                )
        for length in (1, 2043):
            for counter in (0, COUNTERS - 1):
                ticket = timed_reply.SealTicket(ref, counter, b"a" * length)
                model = timed_reply.TxCounterModel(context(), next_counter=counter)
                actual = model.reserve(ref, ticket.plaintext)
                self.assertEqual(actual, ticket)
                model.seal(actual, b"w" * (length + 4))
                self.assertEqual(len(model.transmit(ref)), length + 4)
        for value in BAD_UINT + (COUNTERS,):
            self.rejects(
                timed_reply.ValidationError,
                "counter",
                lambda: timed_reply.SealTicket(ref, value, b"a"),
            )
        self.rejects(
            timed_reply.ValidationError, "ref", lambda: timed_reply.SealTicket(None, 0, b"a")
        )
        for value in (None, bytearray(b"a")):
            self.rejects(
                timed_reply.ValidationError,
                "plaintext",
                lambda: timed_reply.SealTicket(ref, 0, value),
            )
        for value in (b"", b"a" * 2044):
            self.rejects(
                timed_reply.CapabilityError,
                "1..2043",
                lambda: timed_reply.SealTicket(ref, 0, value),
            )

    def test_malformed_operation_reference_is_not_a_state_transition(self):
        for state in ("READY", "SEALING", "SEALED", "WAIT_ACK"):
            model, ref, ticket = self.transaction(state)
            for operation in ("transmit", "ack", "cancel", "discard"):
                with self.subTest(state=state, operation=operation):
                    self.unchanged_rejection(
                        model,
                        timed_reply.ValidationError,
                        "ref",
                        lambda: getattr(model, operation)(None),
                    )
            self.unchanged_rejection(
                model, timed_reply.ValidationError, "ref", lambda: model.reserve(None, b"abc")
            )
            self.unchanged_rejection(
                model, timed_reply.ValidationError, "ticket", lambda: model.seal(None, b"xyzMIC!")
            )

    def test_published_tickets_and_snapshots_are_immutable(self):
        model, _, ticket = self.transaction("SEALED")
        before = model.snapshot
        for obj, name, value in (
            (ticket, "plaintext", b"new"),
            (ticket, "counter", 99),
            (ticket.ref, "generation", 99),
            (ticket.ref.context, "direction", 1),
            (ticket.ref.context.identity, "epoch", 99),
            (before, "next_counter", 0),
            (before, "wire", b"new"),
        ):
            with self.subTest(object_type=type(obj).__name__, field=name):
                with self.assertRaises(FrozenInstanceError):
                    setattr(obj, name, value)
        self.assertEqual(model.snapshot, before)


class DualTxTests(ContractTest):
    def pair(self, next_state="PREPARED", counter=40):
        model = timed_reply.DualTxCounterModel(context(), next_counter=counter, tx_sn=1)
        a, b = [timed_reply.PacketRef(context(), name, 1) for name in ("current", "next")]
        ta = model.reserve(a, b"one")
        model.seal(ta, b"ONEtag1")
        model.prepared(a)
        tb = model.reserve(b, b"two")
        if next_state != "SEALING":
            model.seal(tb, b"TWOtag2")
        if next_state == "PREPARED":
            model.prepared(b)
        return model, a, b, ta, tb

    def test_retransmission_then_atomic_promotion_preserves_wire_nonce_sn(self):
        m, a, b, ta, tb = self.pair()
        self.assertEqual((ta.counter, tb.counter, m.snapshot.next_counter), (40, 41, 42))
        self.assertEqual((m.snapshot.current.sn, m.snapshot.lookahead.sn), (1, 0))
        for _ in range(3):
            self.assertEqual(m.transmit(a), b"ONEtag1")
        saved = m.snapshot.lookahead
        m.ack(a)
        self.assertEqual(
            (m.snapshot.current, m.snapshot.lookahead, m.snapshot.tx_sn), (saved, None, 0)
        )
        self.assertEqual(m.snapshot.next_counter, 42)
        self.assertEqual(m.transmit(b), b"TWOtag2")
        m.ack(b)
        self.assertEqual(
            (m.snapshot.current, m.snapshot.tx_sn, m.snapshot.next_counter), (None, 1, 42)
        )
        t = m.reserve(timed_reply.PacketRef(context(), "third", 1), b"3")
        self.assertEqual(t.counter, 42)

    def test_ack_during_lookahead_seal_or_prepare_never_fabricates_readiness(self):
        for state in ("SEALING", "SEALED"):
            m, a, b, _, tb = self.pair(state)
            m.transmit(a)
            m.ack(a)
            self.unchanged_rejection(
                m, timed_reply.StateError, "prepared current", lambda: m.transmit(b)
            )
            if state == "SEALING":
                self.unchanged_rejection(
                    m, timed_reply.StateError, "sealed wire", lambda: m.prepared(b)
                )
                m.seal(tb, b"TWOtag2")
            m.prepared(b)
            self.assertEqual(m.transmit(b), b"TWOtag2")
            self.assertEqual((m.snapshot.current.sn, m.snapshot.next_counter), (0, 42))

    def test_no_early_ack_or_lookahead_take_and_no_third_candidate(self):
        m, a, b, _, _ = self.pair()
        for ref in (a, b):
            self.unchanged_rejection(m, timed_reply.StateError, "actual take", lambda: m.ack(ref))
        self.unchanged_rejection(
            m, timed_reply.StateError, "prepared current", lambda: m.transmit(b)
        )
        self.unchanged_rejection(
            m,
            timed_reply.StateError,
            "both candidates",
            lambda: m.reserve(timed_reply.PacketRef(context(), "third", 1), b"x"),
        )

    def test_sealing_serialization_and_identity_binding(self):
        m, a, b, _, tb = self.pair("SEALING")
        self.unchanged_rejection(
            m,
            timed_reply.StateError,
            "unresolved sealing",
            lambda: m.reserve(timed_reply.PacketRef(context(), "third", 1), b"x"),
        )
        for ticket in (replace(tb, counter=42), replace(tb, plaintext=b"changed")):
            self.unchanged_rejection(
                m, timed_reply.IdentityError, "differs", lambda: m.seal(ticket, b"TWOtag2")
            )
        self.unchanged_rejection(
            m, timed_reply.ValidationError, "MIC4", lambda: m.seal(tb, b"short")
        )
        for _, ref in different_refs(b):
            self.unchanged_rejection(
                m, timed_reply.IdentityError, "mismatch|matching", lambda: m.prepared(ref)
            )
        m.seal(tb, b"TWOtag2")
        self.unchanged_rejection(
            m, timed_reply.StateError, "already sealed", lambda: m.seal(tb, b"TWOtag2")
        )
        m.transmit(a)
        m.ack(a)
        self.unchanged_rejection(m, timed_reply.IdentityError, "matching", lambda: m.ack(a))
        self.unchanged_rejection(m, timed_reply.IdentityError, "reused", lambda: m.reserve(a, b"x"))

    def test_last_two_legal_counters_no_wrap_and_final_retransmission(self):
        m, a, b, ta, tb = self.pair(counter=COUNTERS - 2)
        self.assertEqual(
            (ta.counter, tb.counter, m.snapshot.next_counter),
            (COUNTERS - 2, COUNTERS - 1, COUNTERS),
        )
        m.transmit(a)
        m.ack(a)
        for _ in range(3):
            self.assertEqual(m.transmit(b), b"TWOtag2")
        self.unchanged_rejection(
            m,
            timed_reply.StateError,
            "exhausted",
            lambda: m.reserve(timed_reply.PacketRef(context(), "third", 1), b"x"),
        )
        m.ack(b)
        self.assertEqual(m.snapshot.next_counter, COUNTERS)
        self.unchanged_rejection(
            m,
            timed_reply.StateError,
            "exhausted",
            lambda: m.reserve(timed_reply.PacketRef(context(), "third", 1), b"x"),
        )

    def test_confirmed_unsent_cancel_retains_both_candidates(self):
        m, a, b, _, _ = self.pair()
        before = m.snapshot
        for ref in (a, b):
            m.cancel(ref, outcome="before_take")
            self.assertEqual(m.snapshot, before)
        m.transmit(a)
        self.unchanged_rejection(
            m, timed_reply.StateError, "contradicts", lambda: m.cancel(a, outcome="before_take")
        )
        self.unchanged_rejection(
            m, timed_reply.StateError, "requires", lambda: m.cancel(b, outcome="stopped_after_take")
        )

    def test_uncertain_sealing_discard_and_reset_are_terminal_without_rollback(self):
        for action in ("sealing", "unknown", "discard", "reset"):
            m, a, b, _, _ = self.pair("SEALING" if action == "sealing" else "PREPARED")
            before = m.snapshot
            if action == "reset":
                m.reset()
            elif action == "discard":
                m.discard(b)
            else:
                m.cancel(b, outcome="before_take" if action == "sealing" else "unknown")
            self.assertEqual(
                (m.snapshot.current, m.snapshot.lookahead, m.snapshot.next_counter),
                (before.current, before.lookahead, before.next_counter),
            )
            self.assertEqual(m.snapshot.state, "CLOSED" if action == "discard" else "QUARANTINED")
            self.unchanged_rejection(m, timed_reply.StateError, "terminal", lambda: m.transmit(a))
            self.unchanged_rejection(m, timed_reply.StateError, "terminal", lambda: m.ack(a))

    def test_invalid_constructor_and_immutable_snapshot(self):
        for bad in (None, True, -1, 1.0, COUNTERS + 1):
            self.rejects(
                timed_reply.ValidationError,
                "next_counter",
                lambda: timed_reply.DualTxCounterModel(context(), next_counter=bad),
            )
        for bad in (None, True, -1, 2):
            self.rejects(
                timed_reply.ValidationError,
                "tx_sn",
                lambda: timed_reply.DualTxCounterModel(context(), tx_sn=bad),
            )
        m, _, _, _, _ = self.pair()
        with self.assertRaises(FrozenInstanceError):
            m.snapshot.current.sn = 0


class RxTests(ContractTest):
    """Design-derived RX cases; SEC/CRC inputs are assertions, not verifiers."""

    def commit(self, model, ticket):
        result = model.commit(ticket)
        model.consume_result(ticket)
        return result

    def frame(self, observation=1, sn=0, wire=b"xyzMIC!", protocol=b"peer-A/link-7/ptype-data"):
        ref = timed_reply.PacketRef(context(), f"observation-{observation}", observation)
        return timed_reply.RxFrame(ref, protocol, sn, wire)

    def publish(self, model, frame, plaintext=b"abc"):
        ticket = model.begin(frame, crc_ok=True)
        model.authenticate(ticket, success=True, plaintext=plaintext)
        self.commit(model, ticket)
        return ticket

    def assert_rx(self, model, state, counter, sn, pending=None, cached=None, deliveries=()):
        snap = model.snapshot
        self.assertEqual(
            (
                snap.state,
                snap.next_counter,
                snap.expected_sn,
                snap.pending,
                snap.cached,
                snap.deliveries,
            ),
            (state, counter, sn, pending, cached, deliveries),
        )
        self.assertEqual(
            snap.available_slots,
            snap.delivery_capacity
            - len(deliveries)
            - int(pending is not None and not pending.duplicate),
        )

    def assert_unpublished(self, model, ticket):
        for operation in (model.delivery, model.consume):
            self.unchanged_rejection(
                model,
                timed_reply.IdentityError,
                "no unconsumed delivery",
                lambda: operation(ticket),
            )

    def test_only_commit_publishes_and_advances_counter_receive_sequence_and_ack(self):
        model = timed_reply.RxCounterModel(context(), delivery_capacity=2, next_counter=19)
        self.assert_rx(model, "READY", 19, 0)
        ticket = model.begin(self.frame(), crc_ok=True)
        self.assertEqual((ticket.counter, ticket.expected_sn, ticket.duplicate), (19, 0, False))
        self.assert_rx(model, "AUTHENTICATING", 19, 0, ticket)
        self.assert_unpublished(model, ticket)
        self.unchanged_rejection(
            model,
            timed_reply.StateError,
            "authentication is unresolved",
            lambda: self.commit(model, ticket),
        )
        self.assertIsNone(model.authenticate(ticket, success=True, plaintext=b"abc"))
        self.assert_rx(model, "AUTHENTICATED", 19, 0, ticket)
        self.assert_unpublished(model, ticket)
        result = self.commit(model, ticket)
        self.assertEqual(
            (result.ticket, result.next_counter, result.expected_sn, result.success_ack_allowed),
            (ticket, 20, 1, True),
        )
        delivered = timed_reply.RxDelivery(ticket, b"abc")
        self.assert_rx(model, "READY", 20, 1, cached=ticket, deliveries=(delivered,))
        before = model.snapshot
        self.assertEqual(model.delivery(ticket), delivered)
        self.assertEqual(model.snapshot, before)
        for action in (
            lambda: self.commit(model, ticket),
            lambda: model.authenticate(ticket, success=True, plaintext=b"abc"),
        ):
            self.unchanged_rejection(
                model, timed_reply.IdentityError, "does not match current RX", action
            )

    def test_crc_rejection_does_not_acquire_slot_or_retire_observation(self):
        model = timed_reply.RxCounterModel(context(), delivery_capacity=1, next_counter=27)
        frame = self.frame()
        for _ in range(2):
            self.unchanged_rejection(
                model,
                timed_reply.StateError,
                "CRC assertion failed",
                lambda: model.begin(frame, crc_ok=False),
            )
        ticket = model.begin(frame, crc_ok=True)
        self.assertEqual((ticket.serial, ticket.counter, ticket.duplicate), (1, 27, False))
        self.assertEqual(model.snapshot.available_slots, 0)
        self.assert_unpublished(model, ticket)

    def test_capacity_reserved_before_acceptance(self):
        model = timed_reply.RxCounterModel(context(), delivery_capacity=1)
        first = self.publish(model, self.frame())
        frame = self.frame(2, sn=1, wire=b"newMIC!")
        self.unchanged_rejection(
            model,
            timed_reply.StateError,
            "no atomic delivery capacity",
            lambda: model.begin(frame, crc_ok=True),
        )
        model.consume(first)
        second = model.begin(frame, crc_ok=True)
        self.assertEqual(model.snapshot.available_slots, 0)
        model.authenticate(second, success=True, plaintext=b"def")
        self.commit(model, second)

    def test_result_credit_and_failure_are_durable(self):
        model = timed_reply.RxCounterModel(context(), delivery_capacity=2, result_capacity=1)
        first = model.begin(self.frame(), crc_ok=True)
        model.authenticate(first, success=False)
        self.unchanged_rejection(
            model,
            timed_reply.StateError,
            "result capacity",
            lambda: model.begin(self.frame(2), crc_ok=True),
        )
        self.assertEqual(model.consume_result(first), timed_reply.RxFailure(first))
        ticket = model.begin(self.frame(2), crc_ok=True)
        model.authenticate(ticket, success=True, plaintext=b"abc")
        model.commit(ticket)
        self.unchanged_rejection(
            model,
            timed_reply.StateError,
            "result capacity",
            lambda: model.begin(self.frame(3), crc_ok=True),
        )
        model.consume_result(ticket)

    def test_failed_authentication_preserves_previous_delivery_cache_and_arq(self):
        model = timed_reply.RxCounterModel(context(), delivery_capacity=2, next_counter=11)
        first = self.publish(model, self.frame())
        committed = model.snapshot
        failed = model.begin(self.frame(2, sn=1), crc_ok=True)
        self.assertIsNone(model.authenticate(failed, success=False))
        model.consume_result(failed)
        self.assertEqual(model.snapshot, committed)
        self.assert_unpublished(model, failed)
        for action in (
            lambda: self.commit(model, failed),
            lambda: model.authenticate(failed, success=True, plaintext=b"abc"),
        ):
            self.unchanged_rejection(
                model, timed_reply.IdentityError, "does not match current RX", action
            )
        self.assertEqual(model.delivery(first).plaintext, b"abc")

    def test_failed_ticket_cannot_revive_after_same_observation_retry_or_new_observation(self):
        for observation in (1, 2):
            with self.subTest(new_observation=observation):
                model = timed_reply.RxCounterModel(context(), delivery_capacity=1, next_counter=51)
                old = model.begin(self.frame(), crc_ok=True)
                model.authenticate(old, success=False)
                model.consume_result(old)
                fresh = model.begin(self.frame(observation), crc_ok=True)
                self.assertEqual((old.counter, fresh.counter), (51, 51))
                self.assertEqual(fresh.serial, old.serial + 1)
                self.assertNotEqual(old, fresh)
                for action in (
                    lambda: model.authenticate(old, success=True, plaintext=b"old"),
                    lambda: model.authenticate(old, success=False),
                    lambda: self.commit(model, old),
                ):
                    self.unchanged_rejection(
                        model, timed_reply.IdentityError, "does not match current RX", action
                    )
                model.authenticate(fresh, success=True, plaintext=b"new")
                self.commit(model, fresh)
                self.assert_rx(
                    model,
                    "READY",
                    52,
                    1,
                    cached=fresh,
                    deliveries=(timed_reply.RxDelivery(fresh, b"new"),),
                )
                self.assert_unpublished(model, old)

    def test_invalid_sec_assertions_leave_ticket_retryable_and_plaintext_unpublished(self):
        model = timed_reply.RxCounterModel(context(), delivery_capacity=1)
        ticket = model.begin(self.frame(), crc_ok=True)
        for success in (None, 0, 1, "true"):
            self.unchanged_rejection(
                model,
                timed_reply.ValidationError,
                "success",
                lambda: model.authenticate(ticket, success=success, plaintext=b"abc"),
            )
        for plaintext in (None, "abc", bytearray(b"abc"), memoryview(b"abc"), b"", b"ab", b"abcd"):
            reason = "immutable bytes" if type(plaintext) is not bytes else "bound wire length"
            self.unchanged_rejection(
                model,
                timed_reply.ValidationError,
                reason,
                lambda: model.authenticate(ticket, success=True, plaintext=plaintext),
            )
        self.unchanged_rejection(
            model,
            timed_reply.ValidationError,
            "must not supply plaintext",
            lambda: model.authenticate(ticket, success=False, plaintext=b"abc"),
        )
        self.assert_unpublished(model, ticket)
        model.authenticate(ticket, success=True, plaintext=b"abc")
        self.commit(model, ticket)
        self.assertEqual(model.delivery(ticket).plaintext, b"abc")

    def test_each_context_component_rejects_old_input_without_disturbing_published_state(self):
        model = timed_reply.RxCounterModel(context(), delivery_capacity=2)
        first = self.publish(model, self.frame())
        frame = self.frame(2, sn=1)
        for name, ref in different_refs(frame.ref):
            if name in ("object_id", "generation"):
                continue
            with self.subTest(field=name):
                self.unchanged_rejection(
                    model,
                    timed_reply.IdentityError,
                    "security/time/context identity mismatch",
                    lambda: model.begin(replace(frame, ref=ref), crc_ok=True),
                )
        ticket = model.begin(frame, crc_ok=True)
        self.assertEqual((ticket.counter, ticket.expected_sn), (1, 1))
        self.assertEqual(model.delivery(first).plaintext, b"abc")

    def test_forged_sec_and_commit_tickets_bind_every_input_and_captured_arq_field(self):
        for authenticated in (False, True):
            model = timed_reply.RxCounterModel(context(), delivery_capacity=1, next_counter=7)
            ticket = model.begin(self.frame(), crc_ok=True)
            if authenticated:
                model.authenticate(ticket, success=True, plaintext=b"abc")
            altered = [
                (name, replace(ticket, frame=replace(ticket.frame, ref=ref)))
                for name, ref in different_refs(ticket.frame.ref)
            ]
            altered += [
                (name, replace(ticket, frame=replace(ticket.frame, **{name: value})))
                for name, value in (
                    ("protocol_identity", b"peer-A/link-7/ptype-control"),
                    ("sn", 1),
                    ("wire", b"xyzMIC?"),
                )
            ]
            altered += [
                (name, replace(ticket, **{name: value}))
                for name, value in (
                    ("serial", ticket.serial + 1),
                    ("counter", 8),
                    ("expected_sn", 1),
                    ("duplicate", True),
                )
            ]
            for name, forged in altered:
                with self.subTest(authenticated=authenticated, field=name):
                    for action in (
                        lambda: model.authenticate(forged, success=True, plaintext=b"abc"),
                        lambda: model.authenticate(forged, success=False),
                        lambda: self.commit(model, forged),
                    ):
                        self.unchanged_rejection(
                            model, timed_reply.IdentityError, "does not match current RX", action
                        )
            if not authenticated:
                model.authenticate(ticket, success=True, plaintext=b"abc")
            self.commit(model, ticket)
            self.assertEqual((model.snapshot.next_counter, model.snapshot.expected_sn), (8, 1))

    def test_exact_replay_with_same_or_new_observation_needs_no_slot_or_second_delivery(self):
        for observation in (1, 2):
            with self.subTest(observation=observation):
                model = timed_reply.RxCounterModel(context(), delivery_capacity=1, next_counter=23)
                first = self.publish(model, self.frame())
                published = model.snapshot
                replay = model.begin(self.frame(observation), crc_ok=True)
                self.assertEqual(
                    (replay.counter, replay.expected_sn, replay.duplicate), (23, 1, True)
                )
                self.assertEqual(replay.frame.ref, self.frame(observation).ref)
                self.assertNotEqual(replay.serial, first.serial)
                self.assert_rx(
                    model,
                    "AUTHENTICATED",
                    24,
                    1,
                    replay,
                    first,
                    (timed_reply.RxDelivery(first, b"abc"),),
                )
                self.unchanged_rejection(
                    model,
                    timed_reply.StateError,
                    "cached replay",
                    lambda: model.authenticate(replay, success=True, plaintext=b"bad"),
                )
                self.assert_unpublished(model, replay)
                result = self.commit(model, replay)
                self.assertEqual(
                    (
                        result.ticket,
                        result.next_counter,
                        result.expected_sn,
                        result.success_ack_allowed,
                    ),
                    (replay, 24, 1, True),
                )
                self.assertEqual(model.snapshot, published)
                self.assert_unpublished(model, replay)

    def test_replay_cache_survives_consumption_without_resurrecting_delivery(self):
        model = timed_reply.RxCounterModel(context(), delivery_capacity=1)
        first = self.publish(model, self.frame())
        model.consume(first)
        replay = model.begin(self.frame(2), crc_ok=True)
        self.assertTrue(replay.duplicate)
        self.commit(model, replay)
        self.assert_rx(model, "READY", 1, 1, cached=first)
        self.assert_unpublished(model, first)
        self.assert_unpublished(model, replay)

    def test_same_sn_with_changed_protocol_ciphertext_or_mic_cannot_borrow_cache(self):
        model = timed_reply.RxCounterModel(context(), delivery_capacity=1)
        self.publish(model, self.frame())
        for frame in (
            self.frame(2, protocol=b"peer-B/link-7/ptype-data"),
            self.frame(2, protocol=b"peer-A/link-7/ptype-control"),
            self.frame(2, wire=b"XyzMIC!"),
            self.frame(2, wire=b"xyzMIC?"),
        ):
            with self.subTest(protocol=frame.protocol_identity, wire=frame.wire):
                self.unchanged_rejection(
                    model,
                    timed_reply.IdentityError,
                    "unexpected SN",
                    lambda: model.begin(frame, crc_ok=True),
                )
        # Even exact cached bytes must pass this observation's CRC assertion.
        self.unchanged_rejection(
            model,
            timed_reply.StateError,
            "CRC assertion failed",
            lambda: model.begin(self.frame(2), crc_ok=False),
        )

    def test_expected_new_sn_with_identical_bytes_requires_new_counter_and_sec(self):
        model = timed_reply.RxCounterModel(context(), delivery_capacity=2, next_counter=5)
        first = self.publish(model, self.frame())
        fresh = model.begin(self.frame(2, sn=1), crc_ok=True)
        self.assertEqual((fresh.counter, fresh.expected_sn, fresh.duplicate), (6, 1, False))
        self.assert_rx(
            model, "AUTHENTICATING", 6, 1, fresh, first, (timed_reply.RxDelivery(first, b"abc"),)
        )
        self.unchanged_rejection(
            model,
            timed_reply.StateError,
            "authentication is unresolved",
            lambda: self.commit(model, fresh),
        )
        model.authenticate(fresh, success=True, plaintext=b"def")
        self.commit(model, fresh)
        self.assertEqual((model.snapshot.next_counter, model.snapshot.expected_sn), (7, 0))
        self.assertEqual(model.delivery(fresh).plaintext, b"def")

    def test_sn_two_flips_make_older_wire_a_new_packet_with_new_counter(self):
        model = timed_reply.RxCounterModel(context(), delivery_capacity=3, next_counter=71)
        first = self.publish(model, self.frame())
        second = self.publish(model, self.frame(2, sn=1, wire=b"newMIC!"), b"def")
        self.assertEqual((model.snapshot.next_counter, model.snapshot.expected_sn), (73, 0))
        third = model.begin(self.frame(3), crc_ok=True)
        self.assertEqual((third.counter, third.expected_sn, third.duplicate), (73, 0, False))
        self.assertEqual(model.snapshot.state, "AUTHENTICATING")
        self.unchanged_rejection(
            model,
            timed_reply.StateError,
            "authentication is unresolved",
            lambda: self.commit(model, third),
        )
        self.unchanged_rejection(
            model,
            timed_reply.IdentityError,
            "does not match current RX",
            lambda: model.authenticate(first, success=True, plaintext=b"abc"),
        )
        model.authenticate(third, success=True, plaintext=b"ghi")
        result = self.commit(model, third)
        self.assertEqual((result.next_counter, result.expected_sn), (74, 1))
        self.assert_rx(
            model,
            "READY",
            74,
            1,
            cached=third,
            deliveries=(
                timed_reply.RxDelivery(first, b"abc"),
                timed_reply.RxDelivery(second, b"def"),
                timed_reply.RxDelivery(third, b"ghi"),
            ),
        )

    def test_last_counter_commits_once_and_exact_replay_works_while_full_and_exhausted(self):
        model = timed_reply.RxCounterModel(
            context(), delivery_capacity=1, next_counter=COUNTERS - 1
        )
        first = self.publish(model, self.frame())
        self.assertEqual(first.counter, COUNTERS - 1)
        full = model.snapshot
        self.assertEqual(
            (full.next_counter, full.expected_sn, full.available_slots), (COUNTERS, 1, 0)
        )
        replay = model.begin(self.frame(2), crc_ok=True)
        self.assertEqual((replay.counter, replay.duplicate), (COUNTERS - 1, True))
        result = self.commit(model, replay)
        self.assertEqual(
            (result.next_counter, result.expected_sn, result.success_ack_allowed),
            (COUNTERS, 1, True),
        )
        self.assertEqual(model.snapshot, full)
        for frame in (self.frame(3, sn=1), self.frame(3, sn=1, wire=b"newMIC!")):
            self.unchanged_rejection(
                model,
                timed_reply.StateError,
                "counter exhausted",
                lambda: model.begin(frame, crc_ok=True),
            )
        model.consume(first)
        self.unchanged_rejection(
            model,
            timed_reply.StateError,
            "counter exhausted",
            lambda: model.begin(self.frame(3, sn=1), crc_ok=True),
        )
        replay = model.begin(self.frame(4), crc_ok=True)
        self.commit(model, replay)
        self.assert_rx(model, "READY", COUNTERS, 1, cached=first)

    def test_initial_counter_and_expected_sn_endpoints_are_scenario_conditions(self):
        for sn in (0, 1):
            model = timed_reply.RxCounterModel(context(), delivery_capacity=1, expected_sn=sn)
            ticket = self.publish(model, self.frame(sn=sn))
            self.assertEqual((ticket.counter, ticket.expected_sn), (0, sn))
            self.assertEqual((model.snapshot.next_counter, model.snapshot.expected_sn), (1, 1 - sn))
        model = timed_reply.RxCounterModel(context(), delivery_capacity=1, next_counter=COUNTERS)
        self.unchanged_rejection(
            model,
            timed_reply.StateError,
            "counter exhausted",
            lambda: model.begin(self.frame(), crc_ok=True),
        )

    def test_delivery_query_is_durable_and_arbitrary_ticket_consumption_releases_exactly_one_slot(
        self,
    ):
        model = timed_reply.RxCounterModel(context(), delivery_capacity=3)
        first = self.publish(model, self.frame())
        second = self.publish(model, self.frame(2, sn=1, wire=b"newMIC!"), b"def")
        third = self.publish(model, self.frame(3, wire=b"endMIC!"), b"ghi")
        full = model.snapshot
        self.assertEqual((full.next_counter, full.expected_sn, full.available_slots), (3, 1, 0))
        for ticket, plain in ((third, b"ghi"), (first, b"abc"), (second, b"def")):
            self.assertEqual(model.delivery(ticket), timed_reply.RxDelivery(ticket, plain))
            self.assertEqual(model.snapshot, full)
        self.assertEqual(model.consume(second), timed_reply.RxDelivery(second, b"def"))
        self.assert_rx(
            model,
            "READY",
            3,
            1,
            cached=third,
            deliveries=(
                timed_reply.RxDelivery(first, b"abc"),
                timed_reply.RxDelivery(third, b"ghi"),
            ),
        )
        self.assertEqual(model.snapshot.available_slots, 1)
        self.assert_unpublished(model, second)
        self.assertEqual(model.consume(third), timed_reply.RxDelivery(third, b"ghi"))
        self.assertEqual(model.consume(first), timed_reply.RxDelivery(first, b"abc"))
        self.assert_rx(model, "READY", 3, 1, cached=third)
        self.assertEqual(
            full.deliveries,
            (
                timed_reply.RxDelivery(first, b"abc"),
                timed_reply.RxDelivery(second, b"def"),
                timed_reply.RxDelivery(third, b"ghi"),
            ),
        )

    def test_delivery_and_consume_require_complete_ticket_not_observation_or_notification(self):
        model = timed_reply.RxCounterModel(context(), delivery_capacity=1)
        ticket = self.publish(model, self.frame())
        altered = [
            replace(ticket, frame=replace(ticket.frame, ref=ref))
            for _, ref in different_refs(ticket.frame.ref)
        ]
        altered += [
            replace(ticket, **{name: value})
            for name, value in (
                ("serial", ticket.serial + 1),
                ("counter", 1),
                ("expected_sn", 1),
                ("duplicate", True),
            )
        ]
        altered += [
            replace(ticket, frame=replace(ticket.frame, **{name: value}))
            for name, value in (("protocol_identity", b"other"), ("sn", 1), ("wire", b"xyzMIC?"))
        ]
        for forged in altered:
            self.assert_unpublished(model, forged)
        for malformed in (None, ticket.serial, ticket.frame, ticket.frame.ref):
            for operation in (model.delivery, model.consume):
                self.unchanged_rejection(
                    model, timed_reply.ValidationError, "ticket", lambda: operation(malformed)
                )
        self.assertEqual(model.consume(ticket), timed_reply.RxDelivery(ticket, b"abc"))
        self.assert_unpublished(model, ticket)

    def test_snapshot_contains_only_published_plaintext_across_authentication_and_full_commit(self):
        model = timed_reply.RxCounterModel(context(), delivery_capacity=2)
        first = self.publish(model, self.frame(), b"OLD")
        pending = model.begin(self.frame(2, sn=1), crc_ok=True)
        unauthed = model.snapshot
        model.authenticate(pending, success=True, plaintext=b"NEW")
        authed = model.snapshot
        self.assertEqual(tuple(d.plaintext for d in authed.deliveries), (b"OLD",))

        # Traverse all public dataclass fields; a hidden plaintext field on a
        # snapshot or pending ticket would violate the publication barrier.
        def public_bytes(obj):
            if type(obj) is bytes:
                return (obj,)
            if isinstance(obj, tuple):
                return tuple(value for item in obj for value in public_bytes(item))
            if hasattr(type(obj), "__dataclass_fields__"):
                return tuple(
                    value
                    for field in fields(obj)
                    for value in public_bytes(getattr(obj, field.name))
                )
            return ()

        self.assertNotIn(b"NEW", public_bytes(unauthed))
        self.assertNotIn(b"NEW", public_bytes(authed))
        self.assertNotIn(b"NEW", public_bytes(model.snapshot))
        model.consume(first)
        self.commit(model, pending)
        self.assertEqual(model.delivery(pending).plaintext, b"NEW")
        self.assertEqual(tuple(d.plaintext for d in authed.deliveries), (b"OLD",))

    def test_reset_quarantines_every_stage_retains_pending_and_allows_only_committed_release(self):
        for stage, capacity in (("READY", 2), ("AUTHENTICATING", 2), ("AUTHENTICATED", 2)):
            with self.subTest(stage=stage, capacity=capacity):
                model = timed_reply.RxCounterModel(
                    context(), delivery_capacity=capacity, next_counter=30
                )
                first = self.publish(model, self.frame())
                pending = None
                if stage != "READY":
                    pending = model.begin(self.frame(2, sn=1), crc_ok=True)
                    if stage == "AUTHENTICATED":
                        model.authenticate(pending, success=True, plaintext=b"def")
                before = model.snapshot
                model.reset()
                isolated = replace(before, state="QUARANTINED")
                self.assertEqual(model.snapshot, isolated)
                target = pending or first
                for action in (
                    lambda: model.begin(self.frame(3, sn=1), crc_ok=True),
                    lambda: model.authenticate(target, success=True, plaintext=b"def"),
                    lambda: model.authenticate(target, success=False),
                    lambda: self.commit(model, target),
                ):
                    self.unchanged_rejection(model, timed_reply.StateError, "quarantined", action)
                self.assertEqual(model.delivery(first), timed_reply.RxDelivery(first, b"abc"))
                self.assertEqual(model.snapshot, isolated)
                self.assertEqual(model.consume(first), timed_reply.RxDelivery(first, b"abc"))
                self.assertEqual(model.snapshot, replace(isolated, deliveries=()))
                if pending is not None:
                    self.assert_unpublished(model, pending)
                    self.assertEqual(model.snapshot.pending, pending)
                after_release = model.snapshot
                model.reset()
                self.assertEqual(model.snapshot, after_release)
                self.unchanged_rejection(
                    model, timed_reply.StateError, "quarantined", lambda: self.commit(model, target)
                )

    def test_empty_reset_and_duplicate_pending_reset_never_restore_admission(self):
        model = timed_reply.RxCounterModel(context(), delivery_capacity=1)
        before = model.snapshot
        model.reset()
        self.assertEqual(model.snapshot, replace(before, state="QUARANTINED"))
        self.unchanged_rejection(
            model,
            timed_reply.StateError,
            "quarantined",
            lambda: model.begin(self.frame(), crc_ok=True),
        )
        model = timed_reply.RxCounterModel(context(), delivery_capacity=1)
        first = self.publish(model, self.frame())
        replay = model.begin(self.frame(2), crc_ok=True)
        before = model.snapshot
        model.reset()
        model.consume(first)
        self.assertEqual(model.snapshot, replace(before, state="QUARANTINED", deliveries=()))
        self.assert_unpublished(model, replay)
        self.unchanged_rejection(
            model, timed_reply.StateError, "quarantined", lambda: self.commit(model, replay)
        )

    def test_one_pending_transaction_blocks_replacement_at_both_sec_stages(self):
        model = timed_reply.RxCounterModel(context(), delivery_capacity=2)
        ticket = model.begin(self.frame(), crc_ok=True)
        for stage in ("AUTHENTICATING", "AUTHENTICATED"):
            self.assertEqual(model.snapshot.state, stage)
            for frame in (self.frame(), self.frame(2), self.frame(2, sn=1)):
                self.unchanged_rejection(
                    model,
                    timed_reply.StateError,
                    "one unresolved RX",
                    lambda: model.begin(frame, crc_ok=True),
                )
            if stage == "AUTHENTICATING":
                model.authenticate(ticket, success=True, plaintext=b"abc")
        self.commit(model, ticket)
        self.assertEqual((model.snapshot.next_counter, model.snapshot.expected_sn), (1, 1))

    def test_rx_constructor_frame_ticket_and_operation_argument_validation(self):
        self.rejects(
            timed_reply.ValidationError,
            "context",
            lambda: timed_reply.RxCounterModel(None, delivery_capacity=1),
        )
        for name, values in (
            ("delivery_capacity", BAD_UINT),
            ("next_counter", BAD_UINT + (COUNTERS + 1,)),
            ("expected_sn", BAD_UINT + (2,)),
        ):
            for value in values:
                args = {"delivery_capacity": 1, name: value}
                self.rejects(
                    timed_reply.ValidationError,
                    name,
                    lambda: timed_reply.RxCounterModel(context(), **args),
                )
        frame = self.frame()
        for name, values in (
            ("ref", (None,)),
            ("protocol_identity", (None, "peer", bytearray(b"peer"), b"")),
            ("sn", BAD_UINT + (2,)),
            ("wire", (None, "xyzMIC!", bytearray(b"xyzMIC!"))),
        ):
            for value in values:
                self.rejects(
                    timed_reply.ValidationError,
                    "ref|protocol|identity|sn|wire",
                    lambda: replace(frame, **{name: value}),
                )
        for length in (0, 4, 2048):
            self.rejects(
                timed_reply.CapabilityError, "5..2047", lambda: replace(frame, wire=b"w" * length)
            )
        model = timed_reply.RxCounterModel(context(), delivery_capacity=1)
        self.unchanged_rejection(
            model, timed_reply.ValidationError, "frame", lambda: model.begin(None, crc_ok=True)
        )
        for value in (None, 0, 1, "true"):
            self.unchanged_rejection(
                model,
                timed_reply.ValidationError,
                "crc_ok",
                lambda: model.begin(frame, crc_ok=value),
            )
        ticket = model.begin(frame, crc_ok=True)
        for name, values in (
            ("serial", BAD_UINT),
            ("frame", (None,)),
            ("counter", BAD_UINT + (COUNTERS,)),
            ("expected_sn", BAD_UINT + (2,)),
            ("duplicate", (None, 0, 1, "true")),
        ):
            for value in values:
                self.rejects(
                    timed_reply.ValidationError, name, lambda: replace(ticket, **{name: value})
                )
        for malformed in (None, ticket.frame, ticket.serial):
            for action in (
                lambda: self.commit(model, malformed),
                lambda: model.authenticate(malformed, success=True, plaintext=b"abc"),
            ):
                self.unchanged_rejection(model, timed_reply.ValidationError, "ticket", action)

    def test_protected_nonempty_length_endpoints_publish_exact_immutable_bytes(self):
        for length in (1, 2043):
            model = timed_reply.RxCounterModel(context(), delivery_capacity=1)
            plain = b"p" * length
            frame = self.frame(wire=b"w" * length + b"MIC!")
            ticket = self.publish(model, frame, plain)
            self.assertEqual(model.consume(ticket), timed_reply.RxDelivery(ticket, plain))
            self.assert_rx(model, "READY", 1, 1, cached=ticket)

    def test_rx_public_objects_are_immutable_and_prior_snapshots_remain_stable(self):
        model = timed_reply.RxCounterModel(context(), delivery_capacity=1)
        empty = model.snapshot
        ticket = model.begin(self.frame(), crc_ok=True)
        pending = model.snapshot
        model.authenticate(ticket, success=True, plaintext=b"abc")
        result = self.commit(model, ticket)
        published = model.snapshot
        delivery = model.delivery(ticket)
        for obj, name, value in (
            (ticket, "serial", 99),
            (ticket, "counter", 99),
            (ticket.frame, "protocol_identity", b"new"),
            (ticket.frame, "wire", b"newMIC!"),
            (delivery, "plaintext", b"new"),
            (result, "expected_sn", 0),
            (published, "deliveries", ()),
            (published, "next_counter", 0),
        ):
            with self.assertRaises(FrozenInstanceError):
                setattr(obj, name, value)
        model.consume(ticket)
        model.reset()
        self.assertEqual(
            (empty.state, empty.next_counter, empty.pending, empty.deliveries),
            ("READY", 0, None, ()),
        )
        self.assertEqual(
            (pending.state, pending.next_counter, pending.pending, pending.deliveries),
            ("AUTHENTICATING", 0, ticket, ()),
        )
        self.assertEqual(
            (published.state, published.next_counter, published.deliveries),
            ("READY", 1, (timed_reply.RxDelivery(ticket, b"abc"),)),
        )


class ContextTests(ContractTest):
    OWNERS = ("MODE", "PHY", "LMAC", "SEC", "RADIO", "IO")

    def image(self, generation=7, configuration=b"old-complete-config"):
        return timed_reply.ContextImage(
            replace(identity(), context_generation=generation), configuration
        )

    def staged(self):
        model = timed_reply.ContextInstallModel(self.image(), last_event=4)
        ticket = model.stage(self.image(8, b"new-complete-config"), event_id=10)
        return model, ticket

    def switch(self, model, ticket):
        for owner in self.OWNERS:
            model.prepared(ticket, owner)
            model.quiesced(ticket, owner)
        model.boundary(ticket, event_id=10)

    def test_values_and_constructor_validate_exact_types(self):
        for config in (None, "cfg", b"", bytearray(b"cfg")):
            self.rejects(
                timed_reply.ValidationError,
                "configuration",
                lambda: self.image(configuration=config),
            )
        self.rejects(
            timed_reply.ValidationError, "identity", lambda: timed_reply.ContextImage(None, b"cfg")
        )
        self.rejects(
            timed_reply.ValidationError, "active", lambda: timed_reply.ContextInstallModel(None)
        )
        for value in BAD_UINT:
            self.rejects(
                timed_reply.ValidationError,
                "last_event",
                lambda: timed_reply.ContextInstallModel(self.image(), last_event=value),
            )
        model, ticket = self.staged()
        for field, values in (
            ("serial", BAD_UINT),
            ("event_id", BAD_UINT),
            ("previous", (None,)),
            ("candidate", (None,)),
        ):
            for value in values:
                self.rejects(
                    timed_reply.ValidationError, field, lambda: replace(ticket, **{field: value})
                )
        for value in BAD_UINT:
            self.unchanged_rejection(
                model,
                timed_reply.ValidationError,
                "event_id",
                lambda: model.boundary(ticket, event_id=value),
            )

    def test_stage_closes_admission_without_publishing_candidate(self):
        old, new = self.image(), self.image(8, b"new")
        model = timed_reply.ContextInstallModel(old, last_event=4)
        before = model.snapshot
        self.assertTrue(before.admission_open)
        ticket = model.stage(new, event_id=10)
        self.assertEqual(
            (ticket.serial, ticket.previous, ticket.candidate, ticket.event_id), (1, old, new, 10)
        )
        self.assertEqual(model.snapshot, replace(before, state="STAGING", pending=ticket))
        self.assertFalse(model.snapshot.admission_open)

    def test_every_execution_identity_component_is_bound(self):
        model = timed_reply.ContextInstallModel(self.image())
        base = self.image(8, b"new")
        for name in ("device", "build", "session", "epoch", "domain", "observation"):
            value = getattr(base.identity, name)
            changed = value + 1 if type(value) is int else value + "-other"
            candidate = replace(base, identity=replace(base.identity, **{name: changed}))
            with self.subTest(field=name):
                self.unchanged_rejection(
                    model,
                    timed_reply.IdentityError,
                    "execution identity",
                    lambda: model.stage(candidate, event_id=10),
                )

    def test_generations_and_event_are_monotonic_without_wrap(self):
        model = timed_reply.ContextInstallModel(self.image(), last_event=4)
        for gen in (0, 6, 7):
            self.unchanged_rejection(
                model,
                timed_reply.IdentityError,
                "strictly increase",
                lambda: model.stage(self.image(gen), event_id=10),
            )
        lower = replace(
            self.image(8), identity=replace(identity(), context_generation=8, profile_generation=4)
        )
        self.unchanged_rejection(
            model,
            timed_reply.IdentityError,
            "must not decrease",
            lambda: model.stage(lower, event_id=10),
        )
        for event in (0, 3, 4):
            self.unchanged_rejection(
                model,
                timed_reply.StateError,
                "future event",
                lambda: model.stage(self.image(8), event_id=event),
            )
        for event in BAD_UINT:
            self.unchanged_rejection(
                model,
                timed_reply.ValidationError,
                "event_id",
                lambda: model.stage(self.image(8), event_id=event),
            )
        for profile in (5, 6):
            m = timed_reply.ContextInstallModel(self.image())
            candidate = replace(
                self.image(8),
                identity=replace(identity(), context_generation=8, profile_generation=profile),
            )
            self.assertEqual(m.stage(candidate, event_id=1).candidate, candidate)

    def test_only_one_staged_bundle_and_known_consumers(self):
        model, ticket = self.staged()
        self.unchanged_rejection(
            model,
            timed_reply.StateError,
            "one unresolved",
            lambda: model.stage(self.image(9), event_id=11),
        )
        for owner in (None, True, 0, "", "EVENT", "sec"):
            for method in (model.prepared, model.quiesced, model.cleared):
                self.unchanged_rejection(
                    model, timed_reply.ValidationError, "consumer", lambda: method(ticket, owner)
                )

    def test_each_missing_preparation_or_drain_blocks_exact_boundary(self):
        for phase in ("prepared", "quiesced"):
            for missing in self.OWNERS:
                with self.subTest(phase=phase, owner=missing):
                    model, ticket = self.staged()
                    for owner in self.OWNERS:
                        if not (phase == "prepared" and owner == missing):
                            model.prepared(ticket, owner)
                        if not (phase == "quiesced" and owner == missing):
                            model.quiesced(ticket, owner)
                    before = model.snapshot
                    self.rejects(
                        timed_reply.StateError,
                        "quarantined",
                        lambda: model.boundary(ticket, event_id=10),
                    )
                    self.assertEqual(
                        model.snapshot, replace(before, state="QUARANTINED", last_event=10)
                    )
                    self.assertEqual(model.snapshot.active, ticket.previous)

    def test_boundary_early_rejects_but_late_quarantines(self):
        model, ticket = self.staged()
        for owner in self.OWNERS:
            model.prepared(ticket, owner)
            model.quiesced(ticket, owner)
        self.unchanged_rejection(
            model,
            timed_reply.StateError,
            "has not arrived",
            lambda: model.boundary(ticket, event_id=9),
        )
        before = model.snapshot
        self.rejects(
            timed_reply.StateError, "quarantined", lambda: model.boundary(ticket, event_id=11)
        )
        self.assertEqual(model.snapshot, replace(before, state="QUARANTINED", last_event=11))

    def test_exact_boundary_switches_entire_bundle_and_retains_previous_for_clear(self):
        model, ticket = self.staged()
        self.switch(model, ticket)
        snap = model.snapshot
        self.assertEqual(
            (snap.state, snap.active, snap.pending, snap.last_event),
            ("CLEARING", ticket.candidate, ticket, 10),
        )
        self.assertEqual(
            (snap.prepared, snap.quiesced, snap.cleared), (self.OWNERS, self.OWNERS, ())
        )
        self.assertFalse(snap.admission_open)
        self.assertEqual(snap.pending.previous, self.image())

    def test_every_old_resource_clear_is_required_before_readmission(self):
        for last in self.OWNERS:
            model, ticket = self.staged()
            self.switch(model, ticket)
            for owner in self.OWNERS:
                if owner != last:
                    model.cleared(ticket, owner)
                    self.assertFalse(model.snapshot.admission_open)
                    self.assertEqual(model.snapshot.pending, ticket)
            model.cleared(ticket, last)
            snap = model.snapshot
            self.assertTrue(snap.admission_open)
            self.assertEqual(
                (
                    snap.state,
                    snap.active,
                    snap.pending,
                    snap.prepared,
                    snap.quiesced,
                    snap.cleared,
                    snap.last_event,
                ),
                ("READY", ticket.candidate, None, (), (), (), 10),
            )

    def test_forged_tickets_cannot_acknowledge_change_or_abort(self):
        model, ticket = self.staged()
        forged = (
            replace(ticket, serial=2),
            replace(ticket, event_id=11),
            replace(ticket, previous=self.image(configuration=b"other-old")),
            replace(ticket, candidate=self.image(9, b"other-new")),
        )
        for other in forged:
            for action in (
                lambda: model.prepared(other, "SEC"),
                lambda: model.quiesced(other, "SEC"),
                lambda: model.cleared(other, "SEC"),
                lambda: model.abort(other),
                lambda: model.boundary(other, event_id=10),
            ):
                self.unchanged_rejection(model, timed_reply.IdentityError, "context ticket", action)
        self.unchanged_rejection(
            model, timed_reply.ValidationError, "ticket", lambda: model.abort(None)
        )

    def test_wrong_phase_and_duplicate_acknowledgments_do_not_progress(self):
        model, ticket = self.staged()
        self.unchanged_rejection(
            model,
            timed_reply.StateError,
            "wrong installation phase",
            lambda: model.cleared(ticket, "SEC"),
        )
        for owner in self.OWNERS:
            for method in (model.prepared, model.quiesced):
                method(ticket, owner)
                self.unchanged_rejection(
                    model, timed_reply.StateError, "duplicate", lambda: method(ticket, owner)
                )
        model.boundary(ticket, event_id=10)
        for method in (model.prepared, model.quiesced):
            self.unchanged_rejection(
                model,
                timed_reply.StateError,
                "wrong installation phase",
                lambda: method(ticket, "SEC"),
            )
        self.unchanged_rejection(
            model,
            timed_reply.StateError,
            "outside staging",
            lambda: model.boundary(ticket, event_id=10),
        )
        model.cleared(ticket, "SEC")
        self.unchanged_rejection(
            model, timed_reply.StateError, "duplicate", lambda: model.cleared(ticket, "SEC")
        )

    def test_old_ticket_cannot_affect_next_installation(self):
        model, old = self.staged()
        self.switch(model, old)
        for owner in self.OWNERS:
            model.cleared(old, owner)
        new = model.stage(self.image(9, b"third"), event_id=20)
        self.assertEqual((new.serial, new.previous), (2, old.candidate))
        for action in (
            lambda: model.prepared(old, "SEC"),
            lambda: model.quiesced(old, "IO"),
            lambda: model.cleared(old, "SEC"),
            lambda: model.abort(old),
            lambda: model.boundary(old, event_id=20),
        ):
            self.unchanged_rejection(model, timed_reply.IdentityError, "context ticket", action)

    def assert_terminal(self, model, ticket):
        for action in (
            lambda: model.stage(self.image(9), event_id=20),
            lambda: model.prepared(ticket, "SEC"),
            lambda: model.quiesced(ticket, "IO"),
            lambda: model.cleared(ticket, "SEC"),
            lambda: model.abort(ticket),
            lambda: model.boundary(ticket, event_id=10),
        ):
            self.unchanged_rejection(model, timed_reply.StateError, "quarantined", action)
        before = model.snapshot
        model.reset()
        self.assertEqual(model.snapshot, before)

    def test_abort_at_staging_and_clearing_retains_bundles_and_is_terminal(self):
        for clearing in (False, True):
            model, ticket = self.staged()
            if clearing:
                self.switch(model, ticket)
            before = model.snapshot
            model.abort(ticket)
            self.assertEqual(model.snapshot, replace(before, state="QUARANTINED"))
            self.assert_terminal(model, ticket)

    def test_reset_at_every_stage_does_not_clear_resources_or_reopen(self):
        for phase in ("READY", "STAGING", "PARTIAL", "CLEARING"):
            model, ticket = self.staged()
            if phase == "READY":
                model = timed_reply.ContextInstallModel(self.image())
            elif phase == "PARTIAL":
                model.prepared(ticket, "SEC")
            elif phase == "CLEARING":
                self.switch(model, ticket)
                model.cleared(ticket, "IO")
            before = model.snapshot
            model.reset()
            self.assertEqual(model.snapshot, replace(before, state="QUARANTINED"))
            self.assert_terminal(model, ticket)

    def test_generation_and_event_maximum_do_not_wrap(self):
        model = timed_reply.ContextInstallModel(self.image(), last_event=U64 - 1)
        ticket = model.stage(self.image(U64), event_id=U64)
        for owner in self.OWNERS:
            model.prepared(ticket, owner)
            model.quiesced(ticket, owner)
        model.boundary(ticket, event_id=U64)
        for owner in self.OWNERS:
            model.cleared(ticket, owner)
        self.assertEqual(model.snapshot.last_event, U64)
        self.unchanged_rejection(
            model,
            timed_reply.IdentityError,
            "strictly increase",
            lambda: model.stage(self.image(0), event_id=U64),
        )

    def test_public_context_objects_and_old_snapshots_are_immutable(self):
        model, ticket = self.staged()
        before = model.snapshot
        for obj, name, value in (
            (ticket, "event_id", 11),
            (ticket.candidate, "configuration", b"other"),
            (ticket.candidate.identity, "context_generation", 99),
            (before, "state", "READY"),
        ):
            with self.assertRaises(FrozenInstanceError):
                setattr(obj, name, value)
        self.switch(model, ticket)
        self.assertEqual(
            (before.state, before.active, before.pending, before.prepared),
            ("STAGING", ticket.previous, ticket, ()),
        )


class UnimplementedAcceptanceTests(unittest.TestCase):

    @unittest.skip("NOT RUN: no RTL frame encoder, CRC byte checker or real IO queue/backpressure")
    def test_rtl_encoding_rx_and_queue_credit(self):
        pass

    @unittest.skip(
        "NOT RUN: external SEC assertions do not implement CCM/MIC or integrated RTL RX/LMAC atomicity"
    )
    def test_mic_authentication_and_rx_atomic_commit(self):
        pass

    @unittest.skip("NOT RUN: no concurrent CDC/STOP arbitration, clock failure or recovery backend")
    def test_real_cancel_race_stop_and_recovery(self):
        pass

    @unittest.skip(
        "NOT RUN: context assertions do not implement physical key installation/zeroization or integrated switching"
    )
    def test_context_key_installation_and_zeroization(self):
        pass

    @unittest.skip(
        "NOT RUN: declared budgets are not measured bounds, RF calibration or passive hardware TX gating"
    )
    def test_physical_timing_capacity_calibration_and_passive_mode(self):
        pass


class ServiceCreditTests(ContractTest):
    def token(self, name, ident=None):
        return timed_reply.CreditToken(ident or identity(), name)

    def test_atomic_lease_transfer_and_independent_stop(self):
        ledger = timed_reply.CreditLedger(identity())
        lease, one, two = (self.token(x) for x in ("lease", "one", "two"))
        ledger.reserve(lease, (0, 2, 2, 0), 10)
        before = ledger.snapshot
        self.rejects(
            timed_reply.BudgetError,
            "capacity",
            lambda: ledger.reserve(self.token("excess"), (1, 1, 0, 0), 11),
        )
        self.assertEqual(ledger.snapshot, before)
        ledger.use(lease, one, (0, 1, 1, 0), 1)
        ledger.use(lease, two, (0, 1, 1, 0), 2)
        self.assertEqual(ledger.occupancy(), (0, 2, 2, 0))
        before = ledger.snapshot
        self.rejects(
            timed_reply.BudgetError,
            "commitment",
            lambda: ledger.use(lease, self.token("third"), (0, 1, 1, 0), 3),
        )
        self.assertEqual(ledger.snapshot, before)
        stop = self.token("stop")
        ledger.reserve(stop, (0, 0, 0, 1), 20)
        ledger.use(stop, self.token("stop-result"), (0, 0, 0, 1), 3)
        ledger.transition(self.token("stop-result"), "seal")
        ledger.transition(self.token("stop-result"), "consume", "stop")
        self.assertEqual(ledger.occupancy(), (0, 2, 2, 1))
        ledger.transition(self.token("stop-result"), "settle", "stop")
        self.assertEqual(ledger.occupancy(), (0, 2, 2, 0))

    def test_expiry_renewal_and_delayed_release(self):
        ledger = timed_reply.CreditLedger(identity())
        old, new, owner = (self.token(x) for x in ("old", "new", "owner"))
        ledger.reserve(old, (0, 2, 2, 0), 10)
        ledger.use(old, owner, (0, 1, 1, 0), 1)
        before = ledger.snapshot
        self.rejects(
            timed_reply.StateError,
            "expired",
            lambda: ledger.use(old, self.token("late"), (0, 1, 1, 0), 10),
        )
        self.rejects(
            timed_reply.StateError,
            "boundary",
            lambda: ledger.close(
                old, source_closed=True, cdc_drained=False, boundary_resolved=True
            ),
        )
        self.assertEqual(ledger.snapshot, before)
        ledger.close(old, source_closed=True, cdc_drained=True, boundary_resolved=True)
        ledger.reserve(new, (0, 1, 1, 0), 20)
        self.assertEqual(ledger.occupancy(), (0, 2, 2, 0))
        ledger.transition(owner, "seal")
        ledger.transition(owner, "consume", "rx_result")
        ledger.transition(owner, "settle", "delivery")
        self.assertEqual(ledger.occupancy(), (0, 2, 2, 0))
        ledger.transition(owner, "settle", "rx_result")
        self.assertEqual(ledger.occupancy(), (0, 1, 2, 0))
        ledger.transition(owner, "consume", "delivery")
        self.assertEqual(ledger.occupancy(), (0, 1, 1, 0))
        self.rejects(
            timed_reply.StateError, "already used", lambda: ledger.reserve(old, (1, 0, 0, 0), 30)
        )

    def test_unknown_clear_identity_and_batch(self):
        ledger = timed_reply.CreditLedger(identity())
        lease, owner = self.token("batch"), self.token("owned")
        ledger.reserve(lease, (1, 2, 2, 0), 5)
        ledger.use(lease, owner, (0, 1, 1, 0), 1)
        wrong = self.token("owned", replace(identity(), epoch=identity().epoch + 1))
        before = ledger.snapshot
        self.rejects(
            timed_reply.IdentityError, "identity", lambda: ledger.transition(wrong, "clear")
        )
        self.assertEqual(ledger.snapshot, before)
        ledger.transition(owner, "unknown")
        self.rejects(
            timed_reply.StateError, "transition", lambda: ledger.transition(owner, "clear")
        )
        ledger.close(lease, source_closed=True, cdc_drained=True, boundary_resolved=True)
        self.assertEqual(ledger.occupancy(), (0, 1, 1, 0))
        other = self.token("other")
        ledger.reserve(other, (0, 1, 1, 0), 9)
        x = self.token("clear-me")
        ledger.use(other, x, (0, 1, 1, 0), 2)
        ledger.transition(x, "clear")
        self.assertEqual(ledger.occupancy(), (0, 2, 1, 0))
        ledger.transition(x, "consume", "rx_result")
        self.assertEqual(ledger.occupancy(), (0, 2, 1, 0))
        ledger.transition(x, "settle", "rx_result")
        self.assertEqual(ledger.occupancy(), (0, 1, 1, 0))

    def test_lease_half_open_window(self):
        ledger = timed_reply.CreditLedger(identity())
        lease, owner = self.token("window"), self.token("op")
        ledger.reserve(lease, (0, 1, 1, 0), 10, start=3)
        before = ledger.snapshot
        for now in (2, 10):
            self.rejects(
                timed_reply.StateError,
                "expired",
                lambda: ledger.use(lease, owner, (0, 1, 1, 0), now),
            )
            self.assertEqual(ledger.snapshot, before)
        ledger.use(lease, owner, (0, 1, 1, 0), 3)

    def test_service_strict_hmax_initial_batch_and_profiles(self):
        for profile in ("2M", "4M", "PSK"):
            ident = replace(identity(), domain=profile, profile_generation=3)

            def job(r, v, c):
                return timed_reply.ServiceJob(
                    timed_reply.Stamp(ident, r), timed_reply.Stamp(ident, v), c
                )

            jobs = (job(0, 0, 2), job(1, 1, 2), job(10, 10, 1), job(10, 10, 1))
            cert = timed_reply.certify_service(ident, jobs, 2, 1, 4, initial=1)
            self.assertEqual(cert.h_max, 4)
            self.assertEqual(cert.departures, (7, 9, 11, 12))
            self.rejects(
                timed_reply.BudgetError,
                "deadline",
                lambda: timed_reply.certify_service(ident, jobs, 2, 1, 5, initial=1),
            )
            self.assertIsNone(timed_reply.certify_service(ident, jobs[:2], 2, 0, 0).h_max)

    def test_service_ready_burst_unknown_identity_and_overflow(self):
        ident = identity()

        def job(r, v, c):
            return timed_reply.ServiceJob(
                timed_reply.Stamp(ident, r), timed_reply.Stamp(ident, v), c
            )

        jobs = (job(0, 9, 1), job(1, 1, 1), job(10, 10, 1))
        self.rejects(
            timed_reply.BudgetError,
            "ready bound",
            lambda: timed_reply.certify_service(ident, jobs, 2, 0, 0),
        )
        for value in (None, True, -1, 1.0, 1 << 64):
            self.rejects(
                timed_reply.ValidationError,
                "startup",
                lambda: timed_reply.certify_service(ident, (), 2, value, 0),
            )
        other = replace(ident, profile_generation=ident.profile_generation + 1)
        self.rejects(
            timed_reply.IdentityError,
            "identity",
            lambda: timed_reply.certify_service(other, jobs, 2, 0, 0),
        )
        self.rejects(
            timed_reply.ValidationError,
            "departure",
            lambda: timed_reply.certify_service(ident, (job(0, (1 << 64) - 2, 2),), 2, 0, 0),
        )
        self.rejects(
            timed_reply.CapabilityError, "infinite", lambda: timed_reply.sustained_service()
        )


if __name__ == "__main__":
    unittest.main(testRunner=unittest.TextTestRunner(stream=sys.stdout, verbosity=2))
