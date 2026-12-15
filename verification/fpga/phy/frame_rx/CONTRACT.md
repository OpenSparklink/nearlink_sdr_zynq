<!-- SPDX-License-Identifier: AGPL-3.0-only -->

# A1 / A2 receiver contract

The RX decoder owns its configuration and partial frame. A sealed frame stays
immutable until its authorized consumer releases it. Public RESULT/FRAME
ownership follows the [Transport RTL](../../../../gateware/rtl/control/transport/sle_io_transport.v).

## Event, result and transmit observation

- A reserved RX EVENT owns the acceptance window and result credit. Use
  epoch, event identity and sample window to qualify each observation. On
  rearm, old lane candidates must not inherit a new EVENT's permission.
- A header shared across phases qualifies a single group. Keep the chosen
  sealed metadata and payload stable during backpressure. When the winning
  bank is consumed, retire duplicate lanes belonging to the same group.
- CDC mailboxes hold command, result and fault identity to acknowledgement.
  Fault and event completion retain the corresponding generation. A result
  ACK, frame release and drained producer are separate retirement facts.
- Capture the final RX/owner snapshot atomically. A qualified reply completion
  records physical DAC sink acceptance and matching epoch/job, independently
  of the posted FIRE and the final buffered IQ write. Suppress stale take
  indications across reset or cancellation.

## Configuration and error ports

The decoder and IQ chain share these new ports, all in `clk`:

```verilog
input  wire        cfg_load;
input  wire        cfg_connect;       // 0 A1, 1 A2
input  wire [23:0] cfg_lid;
input  wire [6:0]  cfg_seed;
input  wire        cfg_crc32;         // 0 CRC24A, 1 CRC32
input  wire [31:0] cfg_crc_init;
output wire        cfg_busy;
output wire        cfg_valid;
output wire        cfg_reject;        // one-cycle notification
output wire [2:0]  cfg_error;         // latched until load/reset/cancel
output wire [31:0] cfg_reject_count;
```

`cfg_load` captures all fields on its rising clock edge and invalidates every
old context, partial candidate, sealed frame and qualified read. It also clears
the IQ discriminator and top dedup. A new load during configuration restarts
configuration; there is no request queue. `rst` and `cancel` take priority over
load; controls must cross at least one rising edge. Cancel disables reception
until a new successful load. All controls immediately suppress data handshakes.

For A1, the interface requires `cfg_lid=24'hffffff`, `cfg_crc32=0` and
`cfg_crc_init=32'h00555555`, with caller-supplied broadcast channel seed. This
strict combination check is an engineering API contract, not another wire
field. It prevents contradictory settings from being silently ignored. The
fixed sync is `0x5a2bda62`; successful A1 configuration is valid immediately
after the load edge, once cfg_load is deasserted.

For A2, both CRC choices are supported. CRC24 uses only the low 24 initial bits;
CRC32 uses all 32. The supplied seed is the complete seven-bit event context;
this module does not derive it from a scheduler or validate its relationship to
an event. Direction-specific LID/CRC/seed selection belongs to the caller.

The runtime LID is converted to sync in PL:
`a_tilde=(lid<<2)|1`, `c=(a_tilde<<5) mod 0o45`, concatenate the 26 information
coefficients and five remainder coefficients, XOR the fixed 31-bit m-sequence,
then append zero. Polynomial coefficients are indexed low degree first. The
BCH division uses 26 cycles, packing one cycle, and sync validation 32 cycles.
An A2 load accepted at N completes after edge N+59; earliest data acceptance is
N+60. `cfg_busy` stays high during that work and input ready stays low. Context
pins can change after their capture edge. A failed configuration leaves the
receiver disabled, and does not restore the old context.

| cfg_error | Meaning |
|---|---|
| 0 | No current rejection |
| 1 | Contradictory A1 LID/CRC type/initial value |
| 2 | A2 LID would generate the reserved broadcast synchronization sequence |
| 3 | Generated A2 sync has a run of at least seven equal bits or at least 26 transitions |

`cfg_reject` pulses on rejection, `cfg_error` persists. The saturating rejection
counter commits on the following rising edge and clears only on rst; it is
preserved by cancel/load, like the decoder diagnostic counters.

## Data, frame and read ports

`sle_phy_frame_rx` accepts `s_valid/s_ready/s_bit/s_discontinuity/s_sample[63:0]`.
The chain instead accepts `s_valid/s_ready/s_i signed[15:0]/s_q signed[15:0]/
s_sample[63:0]`, and uses the existing discriminator's segment marker.

Frame interface is inherited, with widened lengths/addresses and two mode flags:

```verilog
output wire        frame_valid;
input  wire        frame_ready;
output wire        frame_connect, frame_crc32;
output wire [10:0] frame_length;
output wire [19:0] frame_info;
output wire [63:0] frame_sample, frame_segment;
output wire [1:0]  frame_phase;
input  wire [10:0] rd_addr;
output wire [7:0]  rd_data;
```

A1 supports 0..255 payload bytes, including CRC24 for zero length. Nonempty A2
supports 1..2047 bytes; empty A2 (`empty=1`, length 0) carries no payload. In A2 `frame_info` is the raw 20-bit header: packet type
`[1:0]`, empty `[2]`, SN `[3]`, NESN `[4]`, flow `[5]`, management receive `[6]`,
reserved `[8:7]`, length `[19:9]`. In A1 the field mapping remains broadcast
type `[2:0]`, packet type `[5:3]`, reserved `[11:6]`, length `[19:12]`.
Payload length includes a caller-generated optional integrity field, if any,
but excludes body CRC. This receiver treats payload/MIC as opaque bytes.

Each lane has one 2048-byte synchronous-read RAM, used up to address 2046 for
the largest legal A2 payload. Neither RAM nor its read register is reset.
Unsealed bytes cannot be published; sealing requires both header and body CRC.
Sealed bytes and metadata cannot be overwritten by arriving samples.

Hold frame_ready low while reading. Every rising edge with frame_valid samples
rd_addr and the selected lane; rd_data is valid after that edge. Address must be
less than frame_length. A read on the consume edge still returns the old frame's
byte. Outside a qualified read, or after control invalidation, data is stale or
unspecified. `frame_ready` releases the whole frame. A zero-length A1 frame has
no valid payload reads. Frame flags and metadata remain stable while held,
unless rst/cancel/cfg_load explicitly abort ownership.

Sample discontinuities clear unfinished candidates/search history while
preserving sealed slots. An explicit marker or nonconsecutive accepted tag,
including MAX wrap, increments the local segment once. The event's bit is
retained as the new segment's first search bit. `frame_sample` is synchronization
start (last sync bit minus 124 samples), not preamble/RF time. `frame_segment`
is a local generation, reset by controls, not a global production epoch.

Arbitration preserves the reviewed `(segment,sample)` order, phase as tie-break,
registered pair comparisons, and locked publication until consumption. It does
not wait for unfinished candidates. There are no extra queues behind the four
sealed slots, and segment exhaustion is not handled as a production epoch.
The decoder publishes phase candidates; the IQ chain suppresses candidates
within four samples of its last consumed unique frame in the same segment.
Its `duplicates` counter clears on any rst/cancel/cfg_load.

The [RX queue](../../../../gateware/rtl/phy/rx_queue/sle_phy_rx_frame_queue.v)
receives the deduplicated output. Candidate capacity, queue slots and
DMA buffers have separate lifetimes. See [result ownership](../reply/CONTRACT.md)
for the distinction between accepting an observation, delivering its payload
and releasing the associated FRAME.

## CRC, unsupported and counters

Header CRC12 covers raw 20-bit header, polynomial low terms `0x80f`, initialized
from the chosen sync's low 12 bits. Body CRC is explicitly selected CRC24A
(`0x65b`) or CRC32 (`0x04c11db7`). CRC bits are checked MSB first. Header/payload
fields follow the existing C integration's low-bit-first convention. Whitening
is continuous from header through body CRC and advances only on accepted lane
bits. No final XOR is added.

Empty A2 (`empty=1` **and** length zero) has no data part and no body CRC
(project inference). It
seals on a valid CRC12 and publishes a zero-length frame; the seal edge pulses
`ev_header_ok` and `ev_body_ok` together. Only after a valid header CRC, A2
`empty=1` with nonzero length, or `empty=0` with length zero, generates an
unsupported event and returns to search. Invalid header CRC counts as CRC12 failure,
not unsupported. Payload/CRC bytes after such an unsupported header are not
interpreted as its supported body; as with any SEARCH state, an exact new sync
could begin another candidate.

Decoder 32-bit counters saturate, clear only on rst, and survive cancel/load:

- `crc12_fail_count`, `crc24_fail_count`, `crc32_fail_count`: failed candidates,
  not unique waveforms. Only the configured body CRC counter can increment.
- `unsupported_count`: valid-header A2 candidates with empty/length disagreeing.
- `overflow_count`: exact-sync candidates observed by an occupied lane, not
  verified good frames lost; CRC is not checked for these dropped candidates.
- `gap_count`: accepted segment events, not a number of missing samples.

At most one phase receives a bit on a clock edge, so OR of the four lane events
equals one increment. Unsupported and CRC failures never set the sealed flag.

## Offline checks

```sh
python verification/fpga/phy/frame_rx/check_frame_rx.py
```

The checks cover configuration admission, bounded frames and cancellation.
Use `--bounds-only` to compare configuration boundaries against the C adapter
and `--read-clock` to exercise the independent read clock.
See the [FT2 checks](../ft2_rx/CONTRACT.md) and [IQ replay](../iq_replay/CONTRACT.md).
