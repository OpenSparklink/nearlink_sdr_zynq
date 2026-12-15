<!-- SPDX-License-Identifier: AGPL-3.0-only -->

# Frame TX chain

`sle_phy_tx_frame_chain` connects the actual `sle_phy_frame_tx_bits` to
`sle_phy_gfsk_tx #(.MAX_BITS(16472))`. Transport owns TX admission and connects the
chain to the shared DAC boundary.

## Configuration and ownership

TX `load_begin && load_ready` replaces the current descriptor. Supply explicit
`load_connect`, `load_lid[23:0]`, `load_white_seed[6:0]`, `load_crc32`,
`load_crc_init[31:0]`, `load_info[19:0]` and `load_length[10:0]`. `load_ready`
indicates request admission, not successful content validation.

A1 requires LID `0xffffff`, CRC24, init `0x00555555`, length0..255 and
`load_info[19:12] == load_length`. A2 requires nonzero length1..2047,
`load_info[2] == 0` and `load_info[19:9] == load_length`. The primitive generates
and checks A2 synchronization in RTL; the wrapper does not bypass this delayed
check. CRC24 uses low24 init bits, CRC32 all32. Empty A2 uses length0,
`load_info[2] == 1` and a zero header length, with no body CRC under the
project's existing D-A2-CRC inference.
These constraints reuse the primitive contracts; this wrapper makes no new
standard interpretation. In particular A1 contradictory LID/init are rejected
here, even though the TX primitive alone ignores them.

After an admitted replacement, honor `s_ready` while writing exactly the stated
payload bytes. `loaded` indicates complete payload plus accepted synchronization
context in the IDLE stage; it is distinct from `prepared`. `prepare_ready`
permits PREPARE to configure the wave count and stream the hardware-framed bits
into wave RAM. `prepared/fire_ready` become true only after complete bit loading.
FIRE starts IQ generation. `done` pulses after the final IQ handshake; it is not
an RF/DAC completion guarantee. There is no automatic retransmission or next
frame queue by default. A new complete load is required after a completed
transmission unless `RETAIN_PREPARED=1`.

`DUAL_BANK=1` adds two sealed bit stores sharing one framer and GFSK modulator.
`load_bank` selects the store replaced by LOAD/PREPARE; `fire_bank` selects a
prepared store for FIRE. Preparation and generation are serialized.
`prepared_banks` reports both stores; `prepared/fire_ready` describe the selected
store when preparation is idle. Each store retains its own bit count and A2
qualification for `fire_flip`, including the header CRC12 correction.
With `RETAIN_PREPARED=1`, completed generation leaves both stores reusable.
In dual-bank mode `abort_run` stops generation without retiring either store;
connect DAC `producer_cancel` here for transport cleanup, and use `cancel` for
connection teardown. Neither FIRE nor the final IQ write proves a DAC take.

An admitted replacement always invalidates the old prepared wave, including
malformed config and delayed LID rejection. Structurally invalid input also
cancels the lower framer so that its prior payload cannot be prepared again.
`config_reject` pulses for structural or delayed synchronization rejection.
The framer exports `cfg_reject_event` at the rejecting clock edge; this event
is independent of its saturating diagnostic counter. The wrapper registers
that public port directly, with no hierarchical production connection or
counter-delta detection. Reset/cancel suppress the event. An accepted new
configuration on the final check edge supersedes the old pending rejection;
a malformed new wrapper request emits its own structural rejection instead.
`reject_count` saturates and counts wrapper rejected-request cycles or newly
primitive rejection event, once per cycle. Reset clears it; cancel preserves
it. Busy load/prepare/fire requests are rejected without disrupting in-flight
IQ. Such rejected busy requests are not queued and do not withdraw that active
transaction; explicit cancel is required to withdraw it. A caller holds controls
for one request cycle, not until readiness changes.

Cancel masks valid/ready/prepared immediately, resets TX ownership on the next
clock and cancels both framer and waveform. RX cancel/reconfiguration is
independent and invalidates its own history/partial/sealed frames. RX config
ports expose busy/valid/reject/error/count unchanged; wait for `rx_cfg_valid`,
then obey `rx_ready`. A2 setup needs the primitive's 59-clock configuration
work. Frame metadata and synchronous byte reads remain owned until frame_ready.
No output timestamp claims RF time or production TIME_VALID.

## Selected RX and TX commit

The RX candidate is keyed by epoch, segment and exact source sample. The
selected source owns its header and payload until the consumer accepts the
last byte and returns ownership. Candidates with the same synchronization
group are deduplicated. The scoped EVENT verifies that window, context and
generation still match when it commits. CRC completion alone grants neither
delivery nor a reply.

The DAC transport distinguishes enqueue from physical take. Producer cancel
withdraws its work, while the consumer returns the job identity and last
accepted sample only after its own drain. A short reset in either clock domain
cannot acknowledge the next job. Keep the waveform bank pinned through the
acceptance fence when retransmitting an existing frame.

## Offline regression

Run from the repository root. Use a fresh directory for persistent OOC inputs.

```sh
python -B verification/fpga/phy/tx_chain/check_frame_tx.py --out local/build/phy-frame-tx-check
python -B verification/fpga/phy/ooc/check_runner.py --proof local/build/phy-frame-tx-check/result.json
python -B verification/fpga/phy/tx_chain/run.py
python -B verification/fpga/phy/tx_chain/run.py --dac
```

The first check compares the [shared C adapter](oracle.c) with polynomial
division in Python, then exercises the frame serializer under stalls, bad
requests, empty A2 and cancellation. Its [capacity test](../gfsk_tx/tb_wave_capacity.sv)
checks a 12-byte A1 and the 16,472-bit CRC32 A2, including every IQ component,
last index and unstalled interval. The OOC admission test intercepts Vivado.
The [GFSK regression](../gfsk_tx/CONTRACT.md) uses the same adapter for its
three broadcast lengths.

The retained-frame test compares both single and dual banks against a fresh
frame, including NESN flip, CRC correction, replacement and backpressure.
Use `--dac` to add [multirate checks](check_multirate.py) and both LMAC modes.
Set `SLE_FPGA_HDL_LIBRARY` to the ADI HDL `library/` directory when it is outside
the default dependency directory. See the [reply contract](../reply/CONTRACT.md)
for final sample ownership.

## Ports and handshake

| Port | Definition |
| --- | --- |
| `clk`, `rst`, `cancel` | Single clock. Synchronous reset/cancel flush descriptor, preparation, incomplete payload and pending output; they also suppress all handshakes while asserted. RAM bytes are not reset. |
| `cfg_load`, `cfg_ready` | Idle configuration request. `cfg_ready` means the module can process the request, not that its content is valid. Invalid content increments rejection count; a valid new configuration replaces the idle descriptor/preparation. |
| `cfg_connect` | 0 selects broadcast A1; 1 selects connection A2. |
| `cfg_length[10:0]` | Payload byte count, including already-prepared integrity information if applicable, excluding body CRC. A1 permits 0..255; A2 permits 1..2047, or 0 for empty A2. |
| `cfg_info[19:0]` | Raw chronological header bits, with the first transmitted information bit in bit0. Its length must agree with `cfg_length`; A2 empty=1 requires length 0 and empty=0 requires length 1..2047. |
| `cfg_seed[6:0]` | Complete effective whitening seed; no guessing, seed search or slot-number derivation. |
| `cfg_lid[23:0]` | Effective directional A2 link ID, used by the PL to generate and validate synchronization. Ignored for A1. |
| `cfg_crc32` | A2: 0=CRC24A, 1=CRC32. A1 requires 0; A1 CRC32 is rejected. |
| `cfg_crc_init[31:0]` | Effective directional A2 initial value. CRC24 uses only low 24 bits; CRC32 uses all 32 bits. A1 ignores it and uses `0x555555`. |
| `s_valid`, `s_ready`, `s_byte[7:0]` | Sequential payload-byte writes. Each byte is serialized bit0 first. Writes can overlap synchronization preparation, but no writes are accepted while transmitting or after the declared length is filled. |
| `loaded` | A valid descriptor, all bytes loaded, and completed successful synchronization preparation. Remains true while transmitting, then becomes false when the last bit is consumed. |
| `start`, `start_ready`, `busy` | Start is accepted only on `start && start_ready`; `busy` then covers serialization through final accepted CRC bit. Preparation itself is not `busy`; readiness must use `loaded/start_ready`. |
| `m_valid`, `m_ready`, `m_bit`, `m_last`, `m_index[14:0]` | Chronological bit stream; index starts at zero at each accepted start. Bit/index/last hold under backpressure. One read-bubble cycle per payload byte; other serialized fields can emit one bit per clock. |
| `frame_bit_count[14:0]` | Count fixed when a configuration is accepted, available for waveform loading. It does not by itself signify successful preparation. A1 count is `88+8*length`; A2 is `64+8*length+CRC_width`. |
| `done` | One-cycle pulse after the final bit handshake. No pulse on cancel or rejected start. |
| `reject_count[31:0]`, `write_reject_count[31:0]` | Saturating diagnostic counters. Reset clears them; cancel preserves them. |

Configuration takes priority over simultaneous start/input. Rejected busy
configuration/start does not suppress a valid output handshake or alter the
current waveform bits. An invalid idle configuration preserves the previous
descriptor, so the caller must observe the rejection rather than assume that a
new descriptor replaced it. Accepted replacement clears previous payload
ownership and restarts synchronization preparation.

An attempted incomplete start is counted as rejected. If an input byte is
simultaneously valid/ready on that cycle, that byte can still be accepted;
the rejected start is not queued. An accepted start is possible only after
payload completion, so it cannot coincide with an accepted payload byte.

`reject_count` counts cycles containing an invalid config/start request or a
failed synchronization validation. Config has priority over simultaneous start;
coincident rejection reasons count once. Accepted reconfiguration replaces an
old preparation without counting its canceled result. `write_reject_count`
counts cycles of `s_valid && !s_ready`, excluding reset/cancel. These are
attempt/event counts, not unique-packet counts. Empty A2 with nonzero length
and nonempty zero-length A2 increment rejection count and cannot create a
startable new descriptor.

## Header layout and CRC

| Mode | Raw `cfg_info` layout |
| --- | --- |
| A1 | `[2:0]` broadcast type, `[5:3]` packet type, `[11:6]` RFU, `[19:12]` byte length |
| A2 | `[1:0]` packet type, `[2]` empty (1 only with length 0), `[3]` SN, `[4]` NESN, `[5]` flow, `[6]` management receive, `[8:7]` RFU, `[19:9]` byte length |

Other raw header bits are passed through rather than semantically validated;
the caller owns reserved-field and link-level policy. Payload storage is a
2048x8 synchronous-read RAM, with a declared payload maximum of 2047 bytes.
No stale byte beyond `cfg_length` is read.

Header CRC12 uses polynomial `0x80f` and the generated sync word's low 12 bits.
Body CRC24A uses `0x00065b`, or CRC32 uses `0x04c11db7`, selected explicitly by
configuration. State shifts MSB first, without final XOR. Header information
and payload bytes serialize LSB first; CRC sequences serialize MSB first.
Whitening starts after sync and remains continuous through header, header CRC,
payload and body CRC, using feedback mask `0x11` with old bit6 as output.

The caller supplies the already-selected directional LID/CRC type/init/seed.
This module does not infer direction from packet contents or derive CRC init
from LID. **Empty A2 (empty=1, length 0) is 64 bits: sync, header and CRC12,
with no data part or body CRC** (project inference).
A1 zero-length frames still contain CRC24, as in the existing A1 path.

## PL-generated connection sync

For A2, form `Atilde=1+(LID<<2)`. A serial 5-bit remainder register processes
its 26 coefficients MSB first to produce `(Atilde<<5) mod 0x25`, corresponding
to BCH generator octal 045 (`x^5+x^2+1`). Remainder bits occupy positions
26..30. XOR the resulting 31-bit codeword with the specified m-sequence and
append bit31=0.

The m-sequence is an original constant derived from G1 Fig3: five registers
initially one, output old register4, new register0=old register1 XOR register4.
Packing successive outputs into bits0..30 yields `0x0dd4259f`. It is not an
externally supplied or privately copied bitstream.

Preparation takes 26 core clocks for BCH and 32 clocks for validation after
accepted configuration. The serial check rejects runs of at least seven equal
bits, at least 26 transitions, or equality with broadcast sync `0x5a2bda62`.
Only successful preparation asserts `sync_ready` internally and permits
`loaded`. Payload may load during those 58 clocks. A failed check invalidates
the attempted descriptor, increments `reject_count`, and requires a new valid
configuration. A1 instead captures fixed sync immediately.

## Wave capacity parameterization

`sle_phy_gfsk_tx.v` now accepts `MAX_BITS`, default 4096. Only override
`MAX_BITS`; leave the derived `COUNT_WIDTH` and `SAMPLE_WIDTH` defaults intact.
Count width is `$clog2(MAX_BITS+1)`; sample-index width is
`$clog2(4*(MAX_BITS+10)+17)`. Address width derives from RAM capacity; the
internal symbol counter additionally includes preamble and `b+3` lookahead.
The algorithm, FSM behavior, envelope and three ROM files are unchanged.

| Configuration | Count width | IQ index width | Valid maximum frame example |
| --- | --- | --- | --- |
| Default `MAX_BITS=4096` | 13 | 15 | Existing A1 callers keep their port widths and behavior |
| `MAX_BITS=16472` | 15 | 17 | A2 length2047/CRC32: 16472 encoded bits, 65944 IQ samples, last index65943 |

The maximum A2 count includes 32 sync bits, 20 header information bits,
12 header CRC bits, 16376 payload bits and 32 body CRC bits. Each bank stores
16384 bits in block RAM and the final 88 bits in distributed RAM. Both
paths have a one-cycle read latency. The capacity test loads inverted data
in bank one before comparing every sample from bank zero. The waveform generator still adds its own ten-bit preamble
and eight-sample rise/fall envelopes. At continuous `m_ready`, the existing
seven-core-clock maximum output interval remains the implementation target.

## DAC stream transport

The [DAC stream](../../../../gateware/rtl/phy/tx_dac/sle_phy_dac_stream.v) accepts one job at a time. The first qualified `dac_take` is the digital transmit observation. Analog settling and RF silence require independent measurements.

### Interface and identity

- Submit `job_begin` when `job_ready` is high. Provide a valid source profile, nonzero epoch and job ID, and 1–65,944 samples. The count is 17 bits. The default epoch and ID widths are 16 bits and the gate time is 32 bits.
- Hold the job identity, optional frame tag and gate target through the clock-domain handshake. `FRAME_TAG` is enabled by default. The FIFO accepts IQ only on `s_valid && s_ready`. The final accepted sample must match `s_last`.
- Both domains prefill up to 16 samples, capped at job length. A gated start uses the shared sample counter and `now_valid`. The DAC consumes only qualified ticks with valid cadence, data and profile. FIFO writes cannot establish the first DAC time.

### Stop, reset ordering and CDC ownership

Each domain synchronizes reset release locally. Keep bundled values stable through acknowledgement. Cancellation must reach the producer. Observe sink acknowledgement, final sample count, job identity and flush completion before reusing the path. Clock loss or incomplete teardown requires explicit recovery.

Check `result_valid` and `result_code` with the returned identity. Defined outcomes include cancellation, source or sink count mismatch, underrun, invalid profile, cadence or clock failure, result mismatch and lateness. A reset alone does not confirm completion.
