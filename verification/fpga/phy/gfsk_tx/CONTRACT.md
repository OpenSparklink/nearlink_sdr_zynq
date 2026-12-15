<!-- SPDX-License-Identifier: AGPL-3.0-only -->

# FT1 hardware GFSK transmitter

`gateware/rtl/phy/ft1/sle_phy_gfsk_tx.v` converts preloaded chronological encoded frame bits
to signed IQ. The E310 frame chain latches the requested profile on accepted FIRE.
The same Gaussian phase accumulator, sine ROM and envelope datapath serve all profiles.

| FIRE rate | Symbol rate | DAC sample rate | Samples/symbol | Preamble symbols | Deviation | Total samples for N encoded bits |
| --- | --- | --- | ---: | ---: | ---: | --- |
| 0 | 1 Msym/s | 4 MS/s | 4 | 10 | 250 kHz | `4*N+56` |
| 1 | 2 Msym/s | 16 MS/s | 8 | 20 | 500 kHz | `8*N+192` |
| 2 | 4 Msym/s | 16 MS/s | 4 | 40 | 1 MHz | `4*N+176` |

## Port and ownership contract

Widths below describe the default `MAX_BITS=4096` configuration.
The [TX chain](../tx_chain/CONTRACT.md) also checks `MAX_BITS=16472`
with 15-bit counts and a 17-bit sample index.

| Port | Meaning |
| --- | --- |
| `clk`, `rst`, `cancel` | Single core clock; synchronous reset/cancel. Either immediately suppresses input/output handshakes, then flushes loading, busy state and pending IQ at its rising edge. |
| `cfg_load`, `cfg_bit_count[12:0]` | Pulse while idle to start a new load of 1 through 4096 encoded bits, excluding the preamble. Invalid count or a busy configuration is rejected without changing the current transaction. |
| `s_valid`, `s_ready`, `s_bit` | Sequential writes to the 4096x1-bit RAM on valid/ready. The source supplies chronological bits starting at the frame sync word; any encoding/CRC/scrambling is upstream. |
| `loaded` | All configured bits have arrived and RAM is locked. Stays asserted through transmission and completion, allowing replay by start; a valid new load or reset/cancel invalidates it. |
| `start_rate[1:0]` | With `MULTIRATE=1`, codes 0–2 select the profile, and 3 rejects the start. With the default parameter, the waveform is fixed at 1 Msym/s. |
| `start`, `busy` | Start is a pulse, accepted only if idle and loaded. `busy` stays high until the last IQ is accepted; incomplete or busy start is rejected. |
| `m_valid`, `m_ready`, signed `m_i[15:0]`, signed `m_q[15:0]` | IQ stream. Pending I/Q/last/index remain stable under backpressure. Consumers may stall indefinitely. |
| `m_last`, `m_index[14:0]` | Index starts at zero, includes both ramps and preamble, and advances on accepted IQ. Last is true only for the final falling-envelope sample. Invalid-cycle values are unspecified. |
| `reject_count[31:0]` | Saturating count of rejected config/start requests, one per asserted invalid-request cycle. |
| `write_reject_count[31:0]` | Saturating count of cycles with `s_valid && !s_ready`, except reset/cancel cycles. This includes blocked writes on config/start cycles; it counts attempts, not accepted stream transactions. |

Only reset clears the counters; cancel preserves them. Control priority is
reset, cancel, config, start, input data. Simultaneous config/start gives config
priority; the start is not independently counted. Config/start suppress
`s_ready` for their cycle. **Rejected busy config/start do not suppress
`m_valid` or stop output progress.** This preserves already-promised output
handshakes. After cancel, a complete new load is required before start.

RAM contents and ROM read registers are not reset. Validity, count and FSM
state make their old contents inaccessible. The complete configured bit range
is immutable during every transmission, including output stalls. No following
frame can be queued while busy; a higher-level owner must coordinate loading.

## Waveform and numeric choices

The 1M software reference is `software/controller/phy/wave.rs`. Both FT1
sync words produced by the framer begin with zero. For high rates the wave
engine also retains the first loaded bit per bank, so the alternating preamble
begins with the selected sync bit. The duration is 10 µs. Each end of the
burst has an additional two-symbol raised-cosine amplitude ramp.

1. At `S` samples per symbol, the leading `2*S` samples have Q=0 and
   I equal to `round(8000*(0.5-0.5*cos(pi*n/(2*S-1))))`. Phase starts at zero.
2. The body applies normalized Gaussian taps at sample offsets `-2*S .. +2*S`
   to the repeated NRZ symbols, using zero padding outside the burst. The tap
   standard deviation is `sqrt(ln(2))*S/(2*pi*0.5)`. Each sample depends on
   the center symbol and two neighbors on either side.
3. Each phase increment is `round_away(2^32 * filtered_NRZ / (4*S))`. The
   80 possible five-symbol windows group by padding shape: 32 interior, 16
   left-padded by one, 16 right-padded by one, 8 left-padded by two, and 8
   right-padded by two. The remaining symbol bits form a binary index within
   each group. Addresses 0–639 hold the eight-sample increments, 640–959 hold
   four-sample increments, and 960–1023 are zero. The accumulator wraps at one
   turn and advances before producing each body sample.
4. The sine ROM has 16384 signed 16-bit values
   `round_away(8000*sin(2*pi*address/16384))`. The phase address is nearest-rounded
   via `(phase+0x20000) modulo 2^32`, taking bits 31:18. Ties move to the next
   address. Cosine uses that address plus 4096 modulo 16384. Both reads are
   synchronous ports on the same logical ROM.
5. The final body phase is held for `2*S` tail samples. Factors are unsigned
   Q15 values `round_away(32768*(0.5+0.5*cos(pi*n/(2*S-1))))`, including 32768.
   Each factor is zero-extended to a **signed 17-bit** nonnegative operand and
   multiplied by the last quantized signed 16-bit I/Q into a signed 33-bit
   product. A signed 34-bit intermediate adds 16384 for nonnegative products,
   16383 for negative products, then arithmetic-shifts 15 bits. This implements
   nearest rounding with half ties away from zero. Amplitude remains within
   signed 16-bit range; no saturation or implicit wrap is used for I/Q.

On each body-symbol advance, the old `b+3` becomes the new rightmost symbol.
Preamble bits are generated directly; encoded bits are fetched using the
**synchronous bit RAM read** and consumed on the following clock. Beyond the
configured final symbol, the new digit is zero. The future lookahead is retained
at the preamble/data boundary and the end of the frame; output backpressure
does not advance this window or phase.

## Core-clock service bound

At 1 Msym/s with `m_ready` continuously high:

- Accepted start to first accepted IQ: 3 clocks.
- Leading-envelope sample interval: 3 clocks.
- Body sample interval: 5 clocks; at symbol boundaries 6 clocks for a generated
  preamble/padding symbol, or 7 clocks when a RAM fetch is needed.
- Final-body to first tail sample and subsequent tail intervals: 4 clocks.

At 2M/4M, the output holding state issues the next phase lookup within
the current symbol. The interval is 4 clocks in the interior and at most 7
across a symbol boundary. Thus a full eight-sample symbol takes at most 35
source clocks and a four-sample symbol at most 19. Both sustain 16 MS/s from
83⅓ MHz FCLK0 with the existing 16-sample prefill. The independent consumers
in the simulation use the actual ADI FIFO and one DAC take every 62.5 ns.

## Generated artifacts and finite comparison

`gen_rom.py` produces these original local mathematical tables in `gateware/rtl/phy/ft1/`:

- `gfsk_dphase.mem`: 1024 x 32 bits, 960 active addresses.
- `gfsk_sine.mem`: 4096 x 16 bits (quarter wave), two synchronous read ports.
- `gfsk_envelope.mem`: 48 x 16 bits, leading amplitudes and tail factors for 8- and 16-sample ramps.

No external file is downloaded. `python verification/fpga/phy/gfsk_tx/gen_rom.py
--check` compares tables without writing. Generation refuses to replace an
existing differing table. Actual physical memory inference/resource use must
be checked in synthesis; the attributes request block memories
for bit, phase and sine storage, but are not proof of the resulting mapping.

Run the bounded check from the repository root with a new output directory:

```sh
python verification/fpga/phy/gfsk_tx/check_gfsk.py --out local/build/phy-gfsk-UNIQUE
```

The checker builds the [shared C adapter](../tx_chain/oracle.c) around `sle_encode_broadcast`,
`sle_gfsk_with_preamble` and `sle_gfsk_mod`, generates just three A1 waveforms
(0/12/255 payload bytes), and checks every accepted I/Q component against the
floating-point PHY result within four counts. The existing cases also exercise output
stalls, incomplete start, busy write/config/start rejection, cancel while a
sample is held, and clean restart. A canceled replay checks a prefix but does
not count as a completed transaction. The 4096-bit storage-capacity endpoint
is implemented but not additionally waveform-tested by this finite A1 set.

The simulation works from the new output directory; ROM files are copied there
and `$readmemh` uses the three basenames above. The OOC flow also needs these ROMs in its working directory.
`inputs.json` maps repository-relative source/ROM paths to SHA-256 values;
`result.json` contains `status`, `input_hashes_unchanged` and
`cases[{name:"gfsk_tx",cycles,transactions}]`. Commands, exit statuses, fixture
files and logs are retained. The C comparison is numerical consistency with the
project implementation, not an independent standards conformance oracle.

Run the shared-profile framer-to-DAC comparison with

```sh
python verification/fpga/phy/tx_chain/check_multirate.py
```

The test switches the same frame chain and transport DAC bridge through 2M, 4M
and 1M. For empty A2 and the 255-byte E310 wire limit it checks every DAC IQ
sample against full-burst floating-point convolution, demodulates all bits
and compares them against an independent BCH/whitening/CRC12/CRC32 oracle.
FIFO result, both last markers and continuous DAC cadence must agree.

## Standards boundary

T/XS 10002-2025 §6.2.1.1 and §6.3.2 (PDF pp. 15, 30) specify BT=0.5,
modulation index 0.45–0.55, positive frequency for bit 1, negative for bit 0,
the FT1 preamble and the 32-symbol sync. The implementation uses h=0.5.
The finite Gaussian support, ramp duration, IQ amplitude and ROM precision
are engineering choices. Spectrum and RF crossing limits require RF tests.
