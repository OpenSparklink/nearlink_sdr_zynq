# SPDX-License-Identifier: AGPL-3.0-only
"""Finite, offline TIMED_REPLY semantic examples; not a production ABI or RTL backend.

See reply/CONTRACT.md,
verification/fpga/phy/tx_chain/CONTRACT.md, and the frame TX primitive.
Only standard-library value operations are used: no I/O, crypto, MIC checking,
RF, clock measurement, scheduling, or recovery of actual hardware ownership.
Examples cover frame fields, budget arithmetic, single-owner TX transactions,
protected nonempty RX admission and atomic delivery, and context installation
under externally supplied readiness, quiescence and resource-clear assertions.
RX uses external CRC and security results. The model assumes no F/S default
or peer ACK effect on TX and does not install keys or control hardware.
"""

from dataclasses import dataclass

MODEL_ABI = "timed_reply-offline-v1"
U64_MAX = (1 << 64) - 1
COUNTER_LIMIT = 1 << 39
MIC_BYTES = 4
FRAME_SCOPE = (
    "Fixed type1/1Msymbol/s/4MSps numerical model, not production capability, "
    "CRC/MIC verification, waveform generation, or RF duration evidence."
)
BUDGET_SCOPE = (
    "Conditional arithmetic on caller-declared worst-case processing bounds; "
    "not measured or proven hardware latency and not complete ARM admission. "
    "No cross-domain/calibration mapping, TX duration, RF tail, release reserve, "
    "queue/service capacity, or physical absolute-time proof is included."
)
TX_SCOPE = (
    "Single-owner in-memory TX transaction example with opaque synthetic wire "
    "bytes; no encryption, MIC authentication, peer ACK validation, hardware "
    "quiescence, persistence, or cross-instance key/IV reuse protection. "
    "One instance represents one already-established security context; never "
    "recreate an instance to recover or reset that context."
)


class ContractError(ValueError):
    """Base class for every modeled input or transition rejection."""


class ValidationError(ContractError):
    """Unknown, malformed, non-integral, negative, or overflowing input."""


class CapabilityError(ContractError):
    """Well-formed but unsupported capability combination."""


class IdentityError(ContractError):
    """A reference belongs to a different transaction or identity."""


class BudgetError(ContractError):
    """The declared processing bounds do not fit the supplied interval."""


class StateError(ContractError):
    """A transition would violate the modeled ownership or counter rules."""


def _uint(name, value, maximum=U64_MAX):
    # Deliberately excludes bool, floats (including NaN), coercion and subclasses.
    if type(value) is not int or not 0 <= value <= maximum:
        raise ValidationError(f"{name}: expected integer in 0..{maximum}")
    return value


def _text(name, value):
    if type(value) is not str or not value.strip():
        raise ValidationError(f"{name}: expected nonempty string")


def _bool(name, value):
    if type(value) is not bool:
        raise ValidationError(f"{name}: expected bool")


def _object(name, value, cls):
    if type(value) is not cls:
        raise ValidationError(f"{name}: expected {cls.__name__}")


def _bytes(name, value):
    if type(value) is not bytes:
        raise ValidationError(f"{name}: expected immutable bytes")


@dataclass(frozen=True)
class FrameCaps:
    """Limits of this model, never a declaration of implemented PL support."""

    model_abi: str = MODEL_ABI
    max_a1_wire: int = 255
    max_a2_wire: int = 2047
    protected_a2: bool = True

    def __post_init__(self):
        if type(self.model_abi) is not str or self.model_abi != MODEL_ABI:
            raise CapabilityError("unsupported model ABI")
        _uint("max_a1_wire", self.max_a1_wire, 255)
        _uint("max_a2_wire", self.max_a2_wire, 2047)
        _bool("protected_a2", self.protected_a2)


@dataclass(frozen=True)
class FrameSpec:
    kind: str
    wire_len: int
    info: int
    lid: int
    white_seed: int
    crc_width: int = 24
    crc_init: int = 0x555555
    protected: bool = False
    plaintext_len: int | None = None
    algorithm: str = "none"


@dataclass(frozen=True)
class FrameLayout:
    wire_len: int
    mic_len: int
    crc_init: int
    bit_count: int
    sample_pairs: int
    duration_ns: int
    scope: str = FRAME_SCOPE


def _valid_a2_lid(lid):
    # Same sync admission rule as the primitive: BCH(31,26), MSEQ31,
    # appended zero; reject runs >=7 or >=26 transitions across all 32 bits.
    data = (lid << 2) | 1
    remainder = data << 5
    while remainder.bit_length() >= 6:
        remainder ^= 0x25 << (remainder.bit_length() - 6)
    sync = (data | (remainder << 26)) ^ 0x0DD4259F
    # The primitive also excludes the reserved A1 broadcast sync word.
    if sync == 0x5A2BDA62:
        return False
    previous, run, transitions = None, 0, 0
    for index in range(32):
        bit = (sync >> index) & 1
        if bit == previous:
            run += 1
        else:
            transitions += previous is not None
            run = 1
        if run >= 7:
            return False
        previous = bit
    return transitions < 26


def frame_layout(
    spec: FrameSpec, caps: FrameCaps = FrameCaps(), *, model_abi: str = MODEL_ABI
) -> FrameLayout:
    """Validate a fixed numerical profile and return exact counts, no encoding.

    Raw header consistency follows the existing primitive; other header fields
    are not a full protocol validator. Seed is an explicit seven-bit primitive
    value (including zero), not a negotiated/production whitening declaration.
    Protected A1 and protected empty plaintext are outside this finite model.
    """
    _object("spec", spec, FrameSpec)
    _object("caps", caps, FrameCaps)
    if type(model_abi) is not str or model_abi != caps.model_abi:
        raise CapabilityError("unsupported model ABI")
    _uint("wire_len", spec.wire_len, 2047)
    _uint("info", spec.info, (1 << 20) - 1)
    _uint("lid", spec.lid, (1 << 24) - 1)
    _uint("white_seed", spec.white_seed, 127)
    _uint("crc_width", spec.crc_width, 32)
    _uint("crc_init", spec.crc_init, (1 << 32) - 1)
    _bool("protected", spec.protected)
    if type(spec.kind) is not str or spec.kind not in ("A1", "A2"):
        raise CapabilityError("only A1 and nonempty A2 are modeled")
    if spec.crc_width not in (24, 32):
        raise CapabilityError("only CRC24/CRC32 are modeled")
    if spec.protected:
        if spec.kind != "A2" or not caps.protected_a2:
            raise CapabilityError("protected capability unavailable")
        if type(spec.algorithm) is not str or spec.algorithm != "AES-128-CCM":
            raise CapabilityError("protected frames require AES-128-CCM")
        _uint("plaintext_len", spec.plaintext_len, 2043)
        if spec.plaintext_len == 0:
            raise CapabilityError("empty protected plaintext is not modeled")
        if spec.wire_len != spec.plaintext_len + MIC_BYTES:
            raise ValidationError("wire_len must include exactly four MIC bytes")
        mic_len = MIC_BYTES
    else:
        if type(spec.algorithm) is not str or spec.algorithm != "none":
            raise CapabilityError("unprotected frames require algorithm='none'")
        if spec.plaintext_len is not None:
            _uint("plaintext_len", spec.plaintext_len, 2047)
            if spec.plaintext_len != spec.wire_len:
                raise ValidationError("unprotected plaintext_len must equal wire_len")
        mic_len = 0
    if spec.kind == "A1":
        if spec.wire_len > caps.max_a1_wire or spec.crc_width != 24:
            raise CapabilityError("A1 length/CRC outside model capabilities")
        if spec.lid != 0xFFFFFF or spec.crc_init != 0x555555:
            raise ValidationError("A1 requires broadcast LID and fixed CRC init")
        if spec.info >> 12 != spec.wire_len:
            raise ValidationError("A1 header length contradicts wire_len")
    else:
        if not 1 <= spec.wire_len <= caps.max_a2_wire:
            raise CapabilityError("A2 requires nonempty bounded wire payload")
        if spec.info & 4 or spec.info >> 9 != spec.wire_len:
            raise ValidationError("A2 header length/type contradicts descriptor")
        if not _valid_a2_lid(spec.lid):
            raise CapabilityError("A2 LID fails primitive sync admission")
    bits = 64 + 8 * spec.wire_len + spec.crc_width
    pairs = 4 * bits + 56
    return FrameLayout(
        spec.wire_len,
        mic_len,
        spec.crc_init & ((1 << spec.crc_width) - 1),
        bits,
        pairs,
        pairs * 250,
    )


@dataclass(frozen=True)
class Identity:
    device: str
    build: str
    session: str
    epoch: int
    domain: str
    profile_generation: int
    context_generation: int
    observation: str

    def __post_init__(self):
        for name in ("device", "build", "session", "domain", "observation"):
            _text(name, getattr(self, name))
        for name in ("epoch", "profile_generation", "context_generation"):
            _uint(name, getattr(self, name))


@dataclass(frozen=True)
class Stamp:
    identity: Identity
    sample: int

    def __post_init__(self):
        _object("identity", self.identity, Identity)
        # U64_MAX may be an exclusive endpoint elsewhere, never an actual sample.
        _uint("sample", self.sample, U64_MAX - 1)


@dataclass(frozen=True)
class DeclaredBudget:
    """All seven terms are caller-supplied upper bounds in 4MSps sample pairs.

    Zero is an explicit assumed zero cost, not an unknown marker. The caller
    must justify it. None/NaN/negative values never stand for unknown bounds.
    Identity binds the assumed build/profile/timebase, not a measured proof.
    """

    identity: Identity
    rx_decision: int
    sec_rx: int
    lmac: int
    sec_tx: int
    tx_prepare: int
    cdc_gate: int
    guard: int

    def __post_init__(self):
        _object("identity", self.identity, Identity)
        for value in self.terms:
            _uint("budget term", value)

    @property
    def terms(self):
        return (
            self.rx_decision,
            self.sec_rx,
            self.lmac,
            self.sec_tx,
            self.tx_prepare,
            self.cdc_gate,
            self.guard,
        )


@dataclass(frozen=True)
class Admission:
    required_pairs: int
    available_pairs: int
    slack_pairs: int
    scope: str = BUDGET_SCOPE


def admit_budget(rx_end: Stamp, tx_target: Stamp, budget: DeclaredBudget) -> Admission:
    """Check only declared processing latency at a common digital observation.

    Both anchors must already be in exactly the same domain AND observation;
    this function does not relabel RX and TX hardware timestamps or calibrate
    their offset. Equality at the budget bound passes; target <= end fails.
    """
    _object("rx_end", rx_end, Stamp)
    _object("tx_target", tx_target, Stamp)
    _object("budget", budget, DeclaredBudget)
    if rx_end.identity != tx_target.identity or rx_end.identity != budget.identity:
        raise IdentityError("budget/anchors must have identical complete identities")
    total = _uint("sum of declared bounds", sum(budget.terms))
    _uint("earliest release sample", rx_end.sample + total, U64_MAX - 1)
    if tx_target.sample <= rx_end.sample:
        raise BudgetError("target must be after RX end")
    available = tx_target.sample - rx_end.sample
    if total > available:
        raise BudgetError("declared processing bound misses target")
    return Admission(total, available, available - total)


@dataclass(frozen=True)
class SecurityContext:
    identity: Identity
    security_generation: int
    key_id: str
    iv: bytes
    direction: int

    def __post_init__(self):
        _object("identity", self.identity, Identity)
        _uint("security_generation", self.security_generation)
        _text("key_id", self.key_id)
        _bytes("iv", self.iv)
        if len(self.iv) != 8:
            raise ValidationError("IV must contain eight bytes")
        _uint("direction", self.direction, 1)


@dataclass(frozen=True)
class PacketRef:
    context: SecurityContext
    object_id: str
    generation: int

    def __post_init__(self):
        _object("context", self.context, SecurityContext)
        _text("object_id", self.object_id)
        _uint("generation", self.generation)


@dataclass(frozen=True)
class SealTicket:
    ref: PacketRef
    counter: int
    plaintext: bytes

    def __post_init__(self):
        _object("ref", self.ref, PacketRef)
        _uint("counter", self.counter, COUNTER_LIMIT - 1)
        _bytes("plaintext", self.plaintext)
        if not 1 <= len(self.plaintext) <= 2043:
            raise CapabilityError("ticket plaintext must be 1..2043 B")


@dataclass(frozen=True)
class TxSnapshot:
    state: str
    next_counter: int
    pending: SealTicket | None
    wire: bytes | None
    attempts: int
    scope: str = TX_SCOPE


class TxCounterModel:
    """One linear owner, one security context/direction, one pending packet.

    READY -> SEALING -> SEALED -> WAIT_ACK -> READY. Only a matching external
    peer-ACK assertion after transmit releases the cached packet. transmit()
    models an observed digital take, not a request, RF completion, or ACK.
    Quarantine/closure are terminal here; there is deliberately no rekey,
    recovery, reset-to-zero, or restore API. Constructor next_counter is a
    fixed scenario's initial condition, not permission to restore a session.

    The opaque wire input is a synthetic stand-in for a fully sealed SEC
    response. Checking its length does NOT check its MIC or encrypt anything.
    Reference equality and immutable bytes model transport binding only.
    """

    def __init__(self, context: SecurityContext, *, next_counter: int = 0):
        _object("context", context, SecurityContext)
        _uint("next_counter", next_counter, COUNTER_LIMIT)
        self._context = context
        self._next_counter = next_counter
        self._state = "READY"
        self._pending = None
        self._wire = None
        self._attempts = 0
        self._used_refs = set()

    @property
    def snapshot(self) -> TxSnapshot:
        return TxSnapshot(
            self._state, self._next_counter, self._pending, self._wire, self._attempts
        )

    def _active(self):
        if self._state in ("QUARANTINED", "CLOSED"):
            raise StateError("context is terminal; no recovery proof is modeled")

    def _match(self, ref):
        _object("ref", ref, PacketRef)
        if ref.context != self._context:
            raise IdentityError("security/time/context identity mismatch")
        if self._pending is None or ref != self._pending.ref:
            raise IdentityError("no matching pending packet")

    def reserve(self, ref: PacketRef, plaintext: bytes) -> SealTicket:
        self._active()
        _object("ref", ref, PacketRef)
        if ref.context != self._context:
            raise IdentityError("security/time/context identity mismatch")
        _bytes("plaintext", plaintext)
        if not 1 <= len(plaintext) <= 2043:
            raise CapabilityError("model protected A2 plaintext must be 1..2043 B")
        if self._state != "READY":
            raise StateError("one unresolved transaction per direction")
        if ref in self._used_refs:
            raise IdentityError("retired packet identity cannot be reused")
        if self._next_counter >= COUNTER_LIMIT:
            raise StateError("39-bit counter exhausted; no wraparound")
        ticket = SealTicket(ref, self._next_counter, plaintext)
        self._used_refs.add(ref)
        self._pending = ticket
        self._state = "SEALING"
        return ticket

    def seal(self, ticket: SealTicket, wire: bytes) -> None:
        self._active()
        _object("ticket", ticket, SealTicket)
        if ticket != self._pending:
            raise IdentityError("SEC response does not match reserved transaction")
        if self._state != "SEALING":
            raise StateError("transaction already sealed or not sealing")
        _bytes("wire", wire)
        if len(wire) != len(ticket.plaintext) + MIC_BYTES:
            raise ValidationError("opaque wire must contain plaintext length plus MIC4")
        # No other operation advances this counter, and no cancellation rolls it back.
        self._wire = wire
        self._next_counter += 1
        self._state = "SEALED"

    def transmit(self, ref: PacketRef) -> bytes:
        self._active()
        self._match(ref)
        if self._state not in ("SEALED", "WAIT_ACK"):
            raise StateError("only completely sealed wire can be transmitted")
        attempts = _uint("attempts", self._attempts + 1)
        self._attempts = attempts
        self._state = "WAIT_ACK"
        return self._wire

    def ack(self, ref: PacketRef) -> None:
        """Assert an externally validated peer ACK; not local PHY completion."""
        self._active()
        self._match(ref)
        if self._state != "WAIT_ACK":
            raise StateError("cannot ACK a packet without a modeled digital take")
        self._pending = None
        self._wire = None
        self._attempts = 0
        self._state = "READY"

    def cancel(self, ref: PacketRef, *, outcome: str = "unknown") -> None:
        """Cancel an action, never discard its allocated counter or cached bytes.

        before_take is a caller assertion of confirmed cancellation before any
        modeled take. SEALING is still quarantined: SEC may have used the nonce.
        stopped_after_take/unknown quarantine because tail/recovery proof is
        outside this model. No cancellation opens a path to the next packet.
        """
        self._active()
        self._match(ref)
        if type(outcome) is not str or outcome not in (
            "before_take",
            "stopped_after_take",
            "unknown",
        ):
            raise ValidationError("unknown cancel outcome classification")
        if outcome == "before_take" and self._attempts:
            raise StateError("before_take contradicts recorded digital take")
        if outcome == "stopped_after_take" and not self._attempts:
            raise StateError("stopped_after_take requires a recorded digital take")
        if self._state == "SEALING" or outcome != "before_take":
            self._state = "QUARANTINED"
        # Confirmed unsent SEALED remains SEALED, retaining the same nonce/wire.

    def discard(self, ref: PacketRef) -> None:
        """Abandon the security session, retaining evidence, never skip a counter."""
        self._active()
        self._match(ref)
        self._state = "CLOSED"

    def reset(self) -> None:
        """Loss of execution certainty isolates even an otherwise idle context."""
        if self._state != "CLOSED":
            self._state = "QUARANTINED"


@dataclass(frozen=True)
class TxCandidate:
    ticket: SealTicket
    sn: int
    wire: bytes | None = None
    prepared: bool = False
    attempts: int = 0


@dataclass(frozen=True)
class DualTxSnapshot:
    state: str
    next_counter: int
    tx_sn: int
    current: TxCandidate | None
    lookahead: TxCandidate | None


class DualTxCounterModel:
    """TIMED_REPLY two-candidate contract, not a hardware/SEC implementation.

    One sealing transaction, one current air packet, one lookahead. seal() and
    prepared() accept external completion assertions tied to immutable refs;
    transmit() asserts an actual take; ack() asserts a validated peer ACK.
    No crypto, RF, timing, simultaneous RX commit or shared-engine arbitration
    is modeled. Constructor state is a scenario, never a recovery API.
    """

    def __init__(self, context: SecurityContext, *, next_counter=0, tx_sn=0):
        _object("context", context, SecurityContext)
        _uint("next_counter", next_counter, COUNTER_LIMIT)
        _uint("tx_sn", tx_sn, 1)
        self._context = context
        self._next_counter = next_counter
        self._tx_sn = tx_sn
        self._current = self._lookahead = None
        self._state = "ACTIVE"
        self._used_refs = set()

    @property
    def snapshot(self):
        return DualTxSnapshot(
            self._state, self._next_counter, self._tx_sn, self._current, self._lookahead
        )

    def _active(self):
        if self._state != "ACTIVE":
            raise StateError("context is terminal; no recovery proof is modeled")

    def _locate(self, ref):
        _object("ref", ref, PacketRef)
        if ref.context != self._context:
            raise IdentityError("security/time/context identity mismatch")
        for slot in ("_current", "_lookahead"):
            candidate = getattr(self, slot)
            if candidate is not None and candidate.ticket.ref == ref:
                return slot, candidate
        raise IdentityError("no matching candidate")

    def reserve(self, ref, plaintext):
        self._active()
        _object("ref", ref, PacketRef)
        if ref.context != self._context or ref in self._used_refs:
            raise IdentityError("context mismatch or reused packet identity")
        if any(c is not None and c.wire is None for c in (self._current, self._lookahead)):
            raise StateError("one unresolved sealing transaction")
        if self._lookahead is not None:
            raise StateError("both candidates occupied")
        if self._next_counter >= COUNTER_LIMIT:
            raise StateError("39-bit counter exhausted; no wraparound")
        ticket = SealTicket(ref, self._next_counter, plaintext)
        slot = "_current" if self._current is None else "_lookahead"
        setattr(self, slot, TxCandidate(ticket, self._tx_sn ^ (slot == "_lookahead")))
        self._used_refs.add(ref)
        return ticket

    def seal(self, ticket, wire):
        self._active()
        _object("ticket", ticket, SealTicket)
        slot, candidate = self._locate(ticket.ref)
        if candidate.ticket != ticket:
            raise IdentityError("SEC response differs from reserved transaction")
        if candidate.wire is not None:
            raise StateError("candidate already sealed")
        _bytes("wire", wire)
        if len(wire) != len(ticket.plaintext) + MIC_BYTES:
            raise ValidationError("wire length must include MIC4")
        if ticket.counter != self._next_counter:
            raise StateError("counter reservation no longer current")
        setattr(self, slot, TxCandidate(ticket, candidate.sn, wire))
        self._next_counter += 1

    def prepared(self, ref):
        self._active()
        slot, c = self._locate(ref)
        if c.wire is None:
            raise StateError("prepare requires sealed wire")
        # Idempotent assertion: the prepared image belongs to this exact ref.
        setattr(self, slot, TxCandidate(c.ticket, c.sn, c.wire, True, c.attempts))

    def transmit(self, ref):
        self._active()
        slot, c = self._locate(ref)
        if slot != "_current" or not c.prepared:
            raise StateError("only prepared current candidate can take")
        attempts = _uint("attempts", c.attempts + 1)
        self._current = TxCandidate(c.ticket, c.sn, c.wire, True, attempts)
        return c.wire

    def ack(self, ref):
        self._active()
        slot, c = self._locate(ref)
        if slot != "_current" or not c.attempts:
            raise StateError("ACK requires current candidate with actual take")
        # Promotion never allocates a nonce or fabricates PREPARED. A sealing
        # lookahead can become current, but cannot take until seal + prepare.
        self._current, self._lookahead = self._lookahead, None
        self._tx_sn ^= 1

    def cancel(self, ref, *, outcome="unknown"):
        self._active()
        _, c = self._locate(ref)
        if type(outcome) is not str or outcome not in (
            "before_take",
            "stopped_after_take",
            "unknown",
        ):
            raise ValidationError("unknown cancel outcome classification")
        if outcome == "before_take" and c.attempts:
            raise StateError("before_take contradicts recorded digital take")
        if outcome == "stopped_after_take" and not c.attempts:
            raise StateError("stopped_after_take requires a recorded digital take")
        if c.wire is None or outcome != "before_take":
            self._state = "QUARANTINED"
        # A proved unsent sealed candidate retains its counter, wire and slot.

    def discard(self, ref):
        self._active()
        self._locate(ref)
        self._state = "CLOSED"

    def reset(self):
        if self._state != "CLOSED":
            self._state = "QUARANTINED"


RX_SCOPE = (
    "Single-owner protected nonempty RX engineering contract; opaque synthetic "
    "wire and external CRC/SEC assertions, not crypto or header authentication. "
    "No MIC-failure air action, F/S rule, standard profile, peer ACK effect on "
    "TX, key installation, recovery, or cross-instance context reuse protection."
)


@dataclass(frozen=True)
class RxFrame:
    """An immutable observation, separate from its declared protocol identity.

    ref.object_id/generation identify the received object, NOT the protocol
    packet. ref.context (including its Identity.observation anchor) stays
    fixed for this instance. protocol_identity is an opaque, complete, stable
    byte descriptor supplied by the caller: peer/link, frame/PDU type and all
    other protocol qualifiers for replay equality, excluding SN and wire,
    which are explicit here. It is not an arbitrary per-reception ID or a
    claim that these fields are MIC-covered. This finite model neither parses
    headers nor decides which header changes a future profile may permit.

    Only already-classified protected nonempty frames are represented. wire
    contains ciphertext plus MIC4; its length does not prove authentication.
    """

    ref: PacketRef
    protocol_identity: bytes
    sn: int
    wire: bytes

    def __post_init__(self):
        _object("ref", self.ref, PacketRef)
        _bytes("protocol_identity", self.protocol_identity)
        if not self.protocol_identity:
            raise ValidationError("complete protocol identity is required")
        _uint("sn", self.sn, 1)
        _bytes("wire", self.wire)
        if not MIC_BYTES < len(self.wire) <= 2047:
            raise CapabilityError("protected nonempty RX wire must be 5..2047 B")

    def same_packet(self, other: "RxFrame") -> bool:
        _object("other", other, RxFrame)
        return (
            self.ref.context == other.ref.context
            and self.protocol_identity == other.protocol_identity
            and self.sn == other.sn
            and self.wire == other.wire
        )


@dataclass(frozen=True)
class RxTicket:
    """Exact SEC input and serial, including captured pre-commit ARQ state."""

    serial: int
    frame: RxFrame
    counter: int
    expected_sn: int
    duplicate: bool

    def __post_init__(self):
        _uint("serial", self.serial)
        _object("frame", self.frame, RxFrame)
        _uint("counter", self.counter, COUNTER_LIMIT - 1)
        _uint("expected_sn", self.expected_sn, 1)
        _bool("duplicate", self.duplicate)


@dataclass(frozen=True)
class RxDelivery:
    ticket: RxTicket
    plaintext: bytes


@dataclass(frozen=True)
class RxCommit:
    """Local successful-receive ACK eligibility for exactly this observation.

    Returned only by commit; not a transmitted ACK or a peer ACK assertion.
    expected_sn is the resulting local receive sequence (RX NESN).
    """

    ticket: RxTicket
    next_counter: int
    expected_sn: int

    @property
    def success_ack_allowed(self) -> bool:
        return True


@dataclass(frozen=True)
class RxFailure:
    ticket: RxTicket


@dataclass(frozen=True)
class RxSnapshot:
    state: str
    next_counter: int
    expected_sn: int
    pending: RxTicket | None
    cached: RxTicket | None
    deliveries: tuple[RxDelivery, ...]
    delivery_capacity: int
    results: tuple[RxCommit | RxFailure, ...] = ()
    scope: str = RX_SCOPE

    @property
    def available_slots(self) -> int:
        return (
            self.delivery_capacity
            - len(self.deliveries)
            - int(self.pending is not None and not self.pending.duplicate)
        )


class RxCounterModel:
    """One established context/direction, one pending ticket, one replay cache.

    begin -> AUTHENTICATING -> authenticate -> AUTHENTICATED -> commit.
    Exact cached replay starts AUTHENTICATED without another SEC operation.
    Only commit returns successful-receive ACK eligibility. Authentication
    failure assumes private storage cleared and emits a durable failure result. Result and
    possible delivery capacity are reserved before accepting a new ticket.

    commit checks capacity and publishes in one synchronous, single-owner
    operation. Results are durable until exact consumption; this model assumes
    access is settled at consumption. No real IO atomicity is claimed.
    Committed deliveries persist until consumed by their complete ticket;
    there is no notification-driven release. reset is terminal quarantine,
    retaining unresolved resources and committed deliveries. Already committed
    deliveries remain queryable/consumable after quarantine; pending plaintext
    never appears in a public snapshot. No reset/rekey/recovery path exists.
    Constructor values are scenario conditions, not session restoration.
    """

    def __init__(
        self,
        context: SecurityContext,
        *,
        delivery_capacity: int,
        next_counter: int = 0,
        expected_sn: int = 0,
        result_capacity: int = 2,
    ):
        _object("context", context, SecurityContext)
        _uint("result_capacity", result_capacity)
        _uint("delivery_capacity", delivery_capacity)
        _uint("next_counter", next_counter, COUNTER_LIMIT)
        _uint("expected_sn", expected_sn, 1)
        self._context = context
        self._capacity = delivery_capacity
        self._result_capacity = result_capacity
        self._results = ()
        self._next_counter = next_counter
        self._expected_sn = expected_sn
        self._serial = 0
        self._state = "READY"
        self._pending = None
        self._plaintext = None
        self._cached = None
        self._deliveries = ()

    @property
    def snapshot(self) -> RxSnapshot:
        return RxSnapshot(
            self._state,
            self._next_counter,
            self._expected_sn,
            self._pending,
            self._cached,
            self._deliveries,
            self._capacity,
            self._results,
        )

    def _active(self):
        if self._state == "QUARANTINED":
            raise StateError("RX context is quarantined; no recovery is modeled")

    def _match(self, ticket):
        _object("ticket", ticket, RxTicket)
        if ticket != self._pending:
            raise IdentityError("SEC/commit ticket does not match current RX input")

    def begin(self, frame: RxFrame, *, crc_ok: bool) -> RxTicket:
        """Assert complete CRC classification; bind exactly one SEC counter.

        Failed CRC is rejected before acquiring resources. Only exact replay
        of the last committed packet bypasses SEC, even at counter exhaustion.
        Different bytes/identity with the old SN never inherit authentication.
        """
        self._active()
        _object("frame", frame, RxFrame)
        _bool("crc_ok", crc_ok)
        if frame.ref.context != self._context:
            raise IdentityError("RX security/time/context identity mismatch")
        if self._state != "READY":
            raise StateError("one unresolved RX transaction per direction")
        if not crc_ok:
            raise StateError("RX CRC assertion failed")
        duplicate = self._cached is not None and frame.same_packet(self._cached.frame)
        if duplicate:
            counter = self._cached.counter
        else:
            if frame.sn != self._expected_sn:
                raise IdentityError("unexpected SN without exact authenticated replay")
            if self._next_counter >= COUNTER_LIMIT:
                raise StateError("39-bit RX counter exhausted; no wraparound")
            counter = self._next_counter
        if len(self._results) >= self._result_capacity:
            raise StateError("no RX result capacity")
        if not duplicate and len(self._deliveries) >= self._capacity:
            raise StateError("no atomic delivery capacity")
        serial = _uint("RX transaction serial", self._serial + 1)
        ticket = RxTicket(serial, frame, counter, self._expected_sn, duplicate)
        self._serial = serial
        self._pending = ticket
        self._state = "AUTHENTICATED" if duplicate else "AUTHENTICATING"
        return ticket

    def authenticate(
        self, ticket: RxTicket, *, success: bool, plaintext: bytes | None = None
    ) -> None:
        """External SEC assertion for the exact ticket, NOT a MIC verifier.

        ticket binds serial, immutable wire, observed object, complete context
        (including security generation/key/IV/direction), counter and expected
        SN. A success cannot publish plaintext or grant ACK eligibility here.
        """
        self._active()
        self._match(ticket)
        _bool("success", success)
        if self._state != "AUTHENTICATING":
            raise StateError("SEC result already resolved or cached replay")
        if success:
            _bytes("plaintext", plaintext)
            if len(plaintext) + MIC_BYTES != len(ticket.frame.wire):
                raise ValidationError("SEC plaintext must match bound wire length")
            self._plaintext = plaintext
            self._state = "AUTHENTICATED"
        else:
            if plaintext is not None:
                raise ValidationError("failed authentication must not supply plaintext")
            self._results += (RxFailure(ticket),)
            self._pending = None
            self._state = "READY"

    def commit(self, ticket: RxTicket) -> RxCommit:
        """Atomically publish once, advance counter/SN and replace replay cache.

        A cached duplicate already has a committed delivery, so requires no
        new slot, does not replace that delivery/cache and never advances SN
        or counter. Full capacity on a new packet changes nothing at all.
        """
        self._active()
        self._match(ticket)
        if self._state != "AUTHENTICATED":
            raise StateError("RX authentication is unresolved")
        next_counter, expected_sn = self._next_counter, self._expected_sn
        deliveries, cached = self._deliveries, self._cached
        if not ticket.duplicate:
            if len(deliveries) >= self._capacity:
                raise StateError("no atomic delivery capacity; RX remains pending")
            next_counter += 1
            expected_sn ^= 1
            deliveries += (RxDelivery(ticket, self._plaintext),)
            cached = ticket
        result = RxCommit(ticket, next_counter, expected_sn)
        self._results += (result,)
        self._next_counter, self._expected_sn = next_counter, expected_sn
        self._deliveries, self._cached = deliveries, cached
        self._pending = None
        self._plaintext = None
        self._state = "READY"
        return result

    def consume_result(self, ticket: RxTicket) -> RxCommit | RxFailure:
        """Consume the exact durable result; this simple model assumes access settled."""
        _object("ticket", ticket, RxTicket)
        for result in self._results:
            if result.ticket == ticket:
                self._results = tuple(r for r in self._results if r.ticket != ticket)
                return result
        raise IdentityError("no unconsumed result for this complete ticket")

    def delivery(self, ticket: RxTicket) -> RxDelivery:
        """Query a durable committed delivery without releasing its slot."""
        _object("ticket", ticket, RxTicket)
        for item in self._deliveries:
            if item.ticket == ticket:
                return item
        raise IdentityError("no unconsumed delivery for this complete ticket")

    def consume(self, ticket: RxTicket) -> RxDelivery:
        """Release exactly the queried committed object, never a notification."""
        item = self.delivery(ticket)
        self._deliveries = tuple(d for d in self._deliveries if d.ticket != ticket)
        return item

    def reset(self) -> None:
        """Terminal isolation; retain all pending resources and committed state."""
        self._state = "QUARANTINED"


CONTEXT_CONSUMERS = ("MODE", "PHY", "LMAC", "SEC", "RADIO", "IO")
CONTEXT_SCOPE = (
    "EVENT-coordinated, stopped-and-drained context switch example. Complete "
    "configuration is caller-declared opaque bytes; all consumer acknowledgments "
    "are external assertions. No key installation/zeroization, concurrent CDC, "
    "RF quiescence, resource reclamation or integrated backend is proved."
)


@dataclass(frozen=True)
class ContextImage:
    """Complete immutable candidate including all dependent configuration refs.

    configuration identifies the entire bundle, including security/radio and
    calibration references. The model does not parse or validate its contents;
    callers must not substitute a single changed field for a complete bundle.
    No secret key bytes are needed in this offline example.
    """

    identity: Identity
    configuration: bytes

    def __post_init__(self):
        _object("identity", self.identity, Identity)
        _bytes("configuration", self.configuration)
        if not self.configuration:
            raise ValidationError("complete configuration bundle is required")


@dataclass(frozen=True)
class ContextTicket:
    serial: int
    previous: ContextImage
    candidate: ContextImage
    event_id: int

    def __post_init__(self):
        _uint("serial", self.serial)
        _object("previous", self.previous, ContextImage)
        _object("candidate", self.candidate, ContextImage)
        _uint("event_id", self.event_id)


@dataclass(frozen=True)
class ContextSnapshot:
    state: str
    active: ContextImage
    pending: ContextTicket | None
    prepared: tuple[str, ...]
    quiesced: tuple[str, ...]
    cleared: tuple[str, ...]
    last_event: int
    scope: str = CONTEXT_SCOPE

    @property
    def admission_open(self) -> bool:
        return self.state == "READY"


class ContextInstallModel:
    """READY -> STAGING -> CLEARING -> READY under one EVENT owner.

    stage closes admission immediately. Candidate preparation is inactive;
    quiesced asserts old work and accesses have drained for that consumer.
    Only the exact requested boundary with ALL acknowledgments switches the
    entire active bundle. Missing/late boundary proof quarantines; no partial
    installation or implicit retry is allowed. Clearing is a separate phase:
    all old resources, including SEC materials, remain retained in the ticket
    until every consumer confirms clearing. No online-switch capability,
    hardware STOP implementation, elapsed-time guarantee or recovery exists.
    """

    def __init__(self, active: ContextImage, *, last_event: int = 0):
        _object("active", active, ContextImage)
        _uint("last_event", last_event)
        self._active_image = active
        self._last_event = last_event
        self._serial = 0
        self._state = "READY"
        self._pending = None
        self._prepared = set()
        self._quiesced = set()
        self._cleared = set()

    @property
    def snapshot(self) -> ContextSnapshot:
        ordered = lambda values: tuple(n for n in CONTEXT_CONSUMERS if n in values)
        return ContextSnapshot(
            self._state,
            self._active_image,
            self._pending,
            ordered(self._prepared),
            ordered(self._quiesced),
            ordered(self._cleared),
            self._last_event,
        )

    def _live(self):
        if self._state == "QUARANTINED":
            raise StateError("context installation is quarantined; no recovery")

    def _match(self, ticket):
        _object("ticket", ticket, ContextTicket)
        if ticket != self._pending:
            raise IdentityError("acknowledgment does not match context ticket")

    def stage(self, candidate: ContextImage, *, event_id: int) -> ContextTicket:
        self._live()
        _object("candidate", candidate, ContextImage)
        _uint("event_id", event_id)
        if self._state != "READY":
            raise StateError("one unresolved context installation")
        old, new = self._active_image.identity, candidate.identity
        for name in ("device", "build", "session", "epoch", "domain", "observation"):
            if getattr(old, name) != getattr(new, name):
                raise IdentityError("context switch must retain execution identity")
        if new.context_generation <= old.context_generation:
            raise IdentityError("context generation must strictly increase")
        if new.profile_generation < old.profile_generation:
            raise IdentityError("profile generation must not decrease")
        if event_id <= self._last_event:
            raise StateError("context boundary must be a future event")
        serial = _uint("context transaction serial", self._serial + 1)
        ticket = ContextTicket(serial, self._active_image, candidate, event_id)
        self._serial = serial
        self._pending = ticket
        self._state = "STAGING"
        return ticket

    def _ack(self, ticket, owner, state, acknowledged):
        self._live()
        self._match(ticket)
        if type(owner) is not str or owner not in CONTEXT_CONSUMERS:
            raise ValidationError("unknown context consumer")
        if self._state != state:
            raise StateError("acknowledgment in wrong installation phase")
        if owner in acknowledged:
            raise StateError("duplicate consumer acknowledgment")
        acknowledged.add(owner)

    def prepared(self, ticket: ContextTicket, owner: str) -> None:
        """Assert complete candidate validation/staging, without activating it."""
        self._ack(ticket, owner, "STAGING", self._prepared)

    def quiesced(self, ticket: ContextTicket, owner: str) -> None:
        """Assert old accesses drained; a STOP request alone is insufficient."""
        self._ack(ticket, owner, "STAGING", self._quiesced)

    def boundary(self, ticket: ContextTicket, *, event_id: int) -> None:
        self._live()
        self._match(ticket)
        _uint("event_id", event_id)
        if self._state != "STAGING":
            raise StateError("boundary outside staging phase")
        if event_id < ticket.event_id:
            raise StateError("context boundary has not arrived")
        self._last_event = event_id
        if (
            event_id != ticket.event_id
            or self._prepared != set(CONTEXT_CONSUMERS)
            or self._quiesced != set(CONTEXT_CONSUMERS)
        ):
            self._state = "QUARANTINED"
            raise StateError("missed or unready context boundary; quarantined")
        self._active_image = ticket.candidate
        self._state = "CLEARING"

    def cleared(self, ticket: ContextTicket, owner: str) -> None:
        """Assert old resources cleared, including SEC zeroization completion."""
        self._ack(ticket, owner, "CLEARING", self._cleared)
        if self._cleared == set(CONTEXT_CONSUMERS):
            self._pending = None
            self._prepared.clear()
            self._quiesced.clear()
            self._cleared.clear()
            self._state = "READY"

    def abort(self, ticket: ContextTicket) -> None:
        """Unknown preparation/install outcome retains both bundles isolated."""
        self._live()
        self._match(ticket)
        self._state = "QUARANTINED"

    def reset(self) -> None:
        """Reset alone cannot establish old accesses or key material cleared."""
        self._state = "QUARANTINED"


# These models are conditional arithmetic and ownership examples only. In
# particular they do not implement a STOP path or prove a hardware server.
SERVICE_SCOPE = (
    "Finite caller-declared trace in one integer timebase; not a "
    "measurement, hardware guarantee, or infinite service proof. "
    "TODO(HIL): establish actual resource and server bounds."
)
POOLS = ("ordinary", "rx_result", "delivery", "stop")


@dataclass(frozen=True)
class CreditToken:
    identity: Identity
    token: str

    def __post_init__(self):
        _object("identity", self.identity, Identity)
        _text("token", self.token)


class CreditLedger:
    """Finite lease commitments and exact owners; external facts are assertions.

    Each lease atomically reserves its whole window, including possible new RX
    deliveries. Transfer does not reserve again. No accounting is discarded on
    renewal. UNKNOWN remains occupied. STOP is only an independent pool here.
    """

    def __init__(self, identity, capacities=(1, 2, 2, 1)):
        _object("identity", identity, Identity)
        if type(capacities) is not tuple or len(capacities) != len(POOLS):
            raise ValidationError("capacities must specify every pool")
        for n in capacities:
            _uint("capacity", n)
        self.identity, self.capacities = identity, capacities
        self._leases, self._owners, self._used_tokens = {}, {}, set()

    @property
    def snapshot(self):
        return (
            tuple((k, tuple(v[0]), v[1], v[2]) for k, v in self._leases.items()),
            tuple(
                (k, tuple(v[0]), v[1], tuple(v[2]), tuple(v[3])) for k, v in self._owners.items()
            ),
            frozenset(self._used_tokens),
        )

    def _token(self, token):
        _object("token", token, CreditToken)
        if token.identity != self.identity:
            raise IdentityError("complete credit identity mismatch")

    def _new(self, token):
        self._token(token)
        if token in self._used_tokens:
            raise StateError("token already used")

    def _amounts(self, amounts):
        if type(amounts) is not tuple or len(amounts) != len(POOLS):
            raise ValidationError("amounts must specify every pool")
        for n in amounts:
            _uint("amount", n)
        if not any(amounts):
            raise ValidationError("empty reservation")

    def occupancy(self):
        return tuple(
            sum(v[0][i] for v in self._leases.values())
            + sum(v[0][i] for v in self._owners.values())
            for i in range(len(POOLS))
        )

    def reserve(self, lease, amounts, expiry, *, start=0):
        self._new(lease)
        self._amounts(amounts)
        _uint("expiry", expiry, U64_MAX - 1)
        _uint("start", start, U64_MAX - 1)
        if start >= expiry:
            raise ValidationError("empty or reversed lease window")
        if any(a + b > c for a, b, c in zip(self.occupancy(), amounts, self.capacities)):
            raise BudgetError("atomic pool reservation exceeds capacity")
        self._leases[lease] = [list(amounts), expiry, start]
        self._used_tokens.add(lease)

    def use(self, lease, owner, amounts, now):
        self._token(lease)
        self._new(owner)
        self._amounts(amounts)
        _uint("now", now, U64_MAX - 1)
        if lease not in self._leases:
            raise IdentityError("unknown lease")
        remaining, expiry, start = self._leases[lease]
        if now < start or now >= expiry:
            raise StateError("lease closed or expired")
        if any(a > b for a, b in zip(amounts, remaining)):
            raise BudgetError("lease commitment exceeded")
        if any(a > 1 for a in amounts):
            raise ValidationError("each owner binds at most one credit per pool")
        self._leases[lease][0] = [b - a for a, b in zip(amounts, remaining)]
        # status, consumed, access settled. Owners may span independent pools.
        self._owners[owner] = [list(amounts), "pending", [False] * len(POOLS), [False] * len(POOLS)]
        self._used_tokens.add(owner)

    def close(self, lease, *, source_closed, cdc_drained, boundary_resolved):
        self._token(lease)
        for name, value in (
            ("source_closed", source_closed),
            ("cdc_drained", cdc_drained),
            ("boundary_resolved", boundary_resolved),
        ):
            _bool(name, value)
        if lease not in self._leases:
            raise IdentityError("unknown lease")
        if not (source_closed and cdc_drained and boundary_resolved):
            raise StateError("lease boundary not resolved")
        del self._leases[lease]

    def transition(self, owner, action, pool=None):
        self._token(owner)
        if owner not in self._owners:
            raise IdentityError("unknown owner")
        if type(action) is not str:
            raise ValidationError("action must be a string")
        amounts, status, consumed, settled = self._owners[owner]
        if action == "seal" and status == "pending" and pool is None:
            status = "sealed"
        elif action == "unknown" and status in ("pending", "sealed") and pool is None:
            status = "unknown"
        elif action == "clear" and status == "pending" and pool is None:
            # External assertion: uncommitted delivery cleared and accesses
            # settled. Accepted work STILL owes a persistent cancellation result.
            amounts = amounts.copy()
            amounts[POOLS.index("delivery")] = 0
            if not any(amounts):
                del self._owners[owner]
                return
            status = "sealed"
        elif action in ("consume", "settle") and status == "sealed":
            if type(pool) is not str or pool not in POOLS:
                raise ValidationError("exact pool required")
            i = POOLS.index(pool)
            flags = consumed if action == "consume" else settled
            if not amounts[i] or flags[i]:
                raise StateError("invalid or repeated pool transition")
            flags = flags.copy()
            flags[i] = True
            if action == "consume":
                consumed = flags
            else:
                settled = flags
            amounts = amounts.copy()
            if consumed[i] and settled[i]:
                amounts[i] = 0
            if not any(amounts):
                del self._owners[owner]
                return
        else:
            raise StateError("invalid or repeated owner transition")
        self._owners[owner] = [amounts, status, consumed, settled]


@dataclass(frozen=True)
class ServiceJob:
    reserve: Stamp
    ready: Stamp
    cost: int

    def __post_init__(self):
        _object("reserve", self.reserve, Stamp)
        _object("ready", self.ready, Stamp)
        _uint("cost", self.cost)
        if self.reserve.identity != self.ready.identity:
            raise IdentityError("job timebase identity mismatch")
        if self.ready.sample < self.reserve.sample:
            raise ValidationError("ready precedes reserve")


@dataclass(frozen=True)
class ServiceCertificate:
    identity: Identity
    departures: tuple[int, ...]
    h_max: int | None
    scope: str = SERVICE_SCOPE


def certify_service(identity, jobs, capacity, startup, halt, *, initial=0):
    """Certify one bounded ordered FIFO trace; reserve wins equal-time ties.

    Initial occupants are the first `initial` jobs with reserve=0 and must have
    explicit ready/cost bounds. None h_max means this trace has no (N+1)th
    reservation and therefore places no finite upper bound on halt.
    """
    _object("identity", identity, Identity)
    if type(jobs) is not tuple:
        raise ValidationError("jobs must be a finite tuple")
    _uint("capacity", capacity)
    _uint("startup", startup)
    _uint("halt", halt)
    _uint("initial", initial)
    if capacity == 0 or initial > capacity or initial > len(jobs):
        raise ValidationError("invalid capacity or initial occupancy")
    for i, job in enumerate(jobs):
        _object("job", job, ServiceJob)
        if job.reserve.identity != identity:
            raise IdentityError("service identity mismatch")
        if i and job.reserve.sample < jobs[i - 1].reserve.sample:
            raise ValidationError("reservation order must be nondecreasing")
        if i < initial and job.reserve.sample != 0:
            raise ValidationError("initial occupancy must reserve at zero")
    d = _uint("startup plus halt", startup + halt, U64_MAX - 1)
    departures = []
    for job in jobs:
        d = _uint("service departure", max(job.ready.sample, d) + job.cost, U64_MAX - 1)
        departures.append(d)
    limits = []
    prefix = [0]
    for job in jobs:
        prefix.append(_uint("service cost sum", prefix[-1] + job.cost))
    # G_j is the release time caused by ready bounds with no startup delay.
    g = 0
    gs = []
    for job in jobs:
        g = _uint("ready service bound", max(job.ready.sample, g) + job.cost, U64_MAX - 1)
        gs.append(g)
    for i in range(capacity, len(jobs)):
        j = i - capacity
        deadline = jobs[i].reserve.sample - 1
        if gs[j] > deadline:
            raise BudgetError("ready bound misses strict reserve deadline")
        limit = deadline - startup - prefix[j + 1]
        if limit < 0:
            raise BudgetError("no nonnegative halt fits strict reserve deadline")
        limits.append(limit)
        if departures[j] > deadline:
            raise BudgetError("halt misses strict reserve deadline")
    return ServiceCertificate(identity, tuple(departures), min(limits) if limits else None)


def sustained_service(*args, **kwargs):
    """No infinite claim until periodic invariants and shared-server evidence exist."""
    raise CapabilityError("infinite sustained service has no modeled evidence")
