// SPDX-License-Identifier: AGPL-3.0-only
// Two unique frames between the RX deduplicator and the control READ copier.
// All ports share clk except the FAST_AES interface.
// The source holds metadata/payload until s_consume;
// its rd_data is synchronous (address sampled on one rising edge). The queue
// releases that source only AFTER the last byte has landed in its own RAM.
// Legacy full queues backpressure; RETAINED consumes unreserved groups without writes.
// Neither path overwrites a sealed frame.
// Legacy rst/cancel revoke ownership. RETAIN_SLOTS keeps published slots on
// cancel; only reset destroys them. cancel is NOT the STOP contract.
// Phase 6 STOP cut (RETAINED only): freeze is the coordinator-registered l_clk level
// that also closed parser admission on its own edge. A candidate whose IDLE
// admission decision is made while freeze is high loses (FREEZE wins on the
// edge): a credited one settles its reservation FAILED/STOPPED (21) with the
// body disqualified (0x42) and no bytes; an uncredited one is consumed and
// counted in capacity_drops. A frame already copying, and published frames,
// are untouched. keep_window exempts bank 0 of a reply EVENT, whose ARM-time
// permission may already have flipped NESN for a decided frame (no ACK
// without delivery); bank 1 and failures of other EVENTs are still cut.
module sle_phy_rx_frame_queue #(
    parameter integer LONG_TX = 0,
    parameter RESIDENT_CACHE = 0,
    parameter integer RETAINED_DIAGNOSTICS = 0,
    parameter integer RETAIN_SLOTS = 0,
    parameter integer RX_RESERVATIONS = 0,
    parameter integer RX_LMAC = 0,
    parameter integer TX_LMAC = 0,
    parameter integer SECURITY = 0,
    parameter integer FAST_AES = 0,
    parameter SHARED_AES = 0,
    parameter integer TAKE_CDC = 0,
    parameter integer LOCAL_RESET_RELEASE = 0,
    parameter integer CONTEXT_COUNT = 1,
    parameter integer ID_WIDTH = 64,
    parameter integer BRAM_CONTEXT = 0,
    parameter integer SECURITY_COUNTERS = 1,
    parameter integer CHECK_DUPLICATE_IN_HW = 1,
    parameter integer CRYPTO_CONTEXT_COUNT = CONTEXT_COUNT
) (
    // Source-clock transaction. The caller fences external producers and host
    // requests, holds the old binding through accept and installs the new
    // live connection and security bundle on that edge.
    input wire context_switch_valid,
    context_switch_idle,
    input wire [2:0] context_switch_slot,
    output wire context_switch_accept,
    output wire [2:0] active_context_slot,
    // Fast clock request {scrub, next, key, block}; reply {cleared, grant, valid, result}.
    output wire [257:0] ccm_aes_request,
    input wire [130:0] ccm_aes_reply,
    input wire fast_clk,
    input wire clk,
    // Independent host reads require a successful retained-slot COPY grant.
    // Caller holds the bank pinned until all reads finish and copy_done crosses.
    output wire host_drained,
    output wire host_transport_idle,
    input wire rst,
    input wire cancel,
    input wire take_pending,
    output wire take_ready,
    // Producer copy/classification only; held FRAMEs are not in-flight work.
    output wire groups_drained,
    input wire s_valid,
    output wire s_consume,
    input wire s_connect,
    input wire s_crc32,
    input wire [10:0] s_length,
    input wire [19:0] s_info,
    input wire [63:0] s_sample,
    input wire [63:0] s_segment,
    input wire [1:0] s_phase,
    output wire [10:0] s_rd_addr,
    input wire [7:0] s_rd_data,
    output wire frame_valid,
    input wire frame_ready,
    output wire frame_connect,
    output wire frame_crc32,
    output wire [10:0] frame_length,
    output wire [19:0] frame_info,
    output wire [63:0] frame_sample,
    output wire [63:0] frame_segment,
    output wire [1:0] frame_phase,
    input wire [10:0] rd_addr,
    output reg [7:0] rd_data,
    // Request is a pulse when slot_ready is high;
    // hold arguments through slot_done. One shared operation/copy at a time.
    // 0 COPY acquire, 1 ACK_ALL, 2 RELEASE, 3 PRODUCER_DRAINED, 4 TRY_RECLAIM.
    // ACK_ALL is the caller's assertion that EVERY established result is ACKed.
    input wire slot_request,
    input wire [2:0] slot_op,
    input wire slot_index,
    input wire [31:0] slot_generation,
    output wire slot_ready,
    output wire slot_done,
    // 0 OK, 1 stale/unoccupied, 2 not ready/released, 3 invalid operation.
    output wire [1:0] slot_code,
    // COPY pins the read bank until the copier pulses copy_done AFTER its last
    // snapshot write. RELEASE forbids new COPY but never revokes a pinned one.
    input wire copy_done,
    output reg [1:0] held,
    output reg [1:0] exhausted,  // permanently unavailable after generation exhaustion
    output reg [1:0] release_requested,
    output reg [1:0] all_results_acked,
    output reg [1:0] copy_in_progress,
    output reg [1:0] producer_drained,
    output reg [31:0] generation0,
    output reg [31:0] generation1,
    output reg published,
    output reg published_slot,
    output wire oldest_slot,
    // Phase-4 source-domain interface, ALL on clk. Requires RETAIN_SLOTS.
    // Reserve only with producer/window closed. The coordinator issues a fresh
    // 4-bit token once per reservation; full EVENT identity stays with it.
    // Class 0=window/bank0, 1=other/bank1. Historical peer/self names do
    // NOT identify the transmitter. Only one EVENT may be outstanding.
    // Token wrap is safe ONLY after all old producers, failures and observations
    // drain and both banks are empty; never re-stamp an old group with a new token.
    // The owner registers request/arguments, then waits for reserve_done and
    // installs the returned grant before opening RX/ARM. No MMIO transport here.
    input wire reserve_request,
    input wire [3:0] reserve_token,
    input wire [1:0] reserve_mask,
    output reg reserve_ready,
    output reg reserve_done,
    output reg [3:0] credit_token,
    output reg [1:0] credit_mask,
    output reg [1:0] reservation_ok,
    // Release an unused obligation or ACKed observation only after its source
    // group is drained. Does NOT release FRAME bytes (existing slot ops do).
    input wire [1:0] observation_retire,
    // Install the token and half-open window before opening RX/ARM and hold
    // them until all groups drain. Tags and bounds use the same relative sample
    // domain. The coordinator must bound the EVENT and all admitted/held tags
    // to less than 2^31 samples around window_open (including delayed groups),
    // and 0 < window_close-window_open < 2^31. This makes low-32 modular order
    // exact even across wrap; it is NOT a license to relabel an old group.
    // Per-group class is registered while s_valid holds metadata in IDLE:
    // two compare stages, then admission. The producer keeps its synchronous
    // byte-read port stable until consume; WAIT_BYTE/COPY_BYTE are unchanged.
    input wire [3:0] observation_token,
    input wire [31:0] observation_window_open,
    input wire [31:0] observation_window_close,
    output reg observation_self,
    input wire [23:0] s_last_low,
    input wire failure_valid,
    input wire failure_crc,
    input wire [63:0] failure_anchor,
    input wire [23:0] failure_terminal_low,
    input wire [19:0] failure_info,
    output reg [15:0] capacity_drops,
    // Held facts until observation_retire; full identity is coordinator-owned.
    // Combinational views of the existing metadata, NOT duplicate registers:
    // [127] FRAME present; [126:124] status; [123:116] reason;
    // [115:108] crc_state; [107:88] raw header; [87:64] terminal low 24;
    // [63:0] sync tag. Failure length is zero in length_mem.
    // Phase 4 reconstructs terminal from sample[63:24] and terminal low 24:
    // register (last_low < sample[23:0]), then register the high-word + carry.
    // The frame span (< 66000 samples) must be < 2^24. No wide sum/compare
    // belongs in admission/reply enables; absolute-domain conversion is later.
    output reg [1:0] observation_valid,
    output wire [10:0] observation_length0,
    observation_length1,
    output wire [127:0] observation0,
    output wire [127:0] observation1,
    input wire freeze,
    input wire freeze_keep_window,
    // Opt-in LMAC RX_ONLY owner; all signals share clk. Binding reset is legal
    // only after lmac_quiet, or the common instance reset. lmac_allow is the
    // current source-domain EVENT/deadline grant, never a saved RX verdict.
    input wire lmac_enable,
    lmac_reset,
    lmac_install,
    lmac_initial_sn,
    lmac_initial_nesn,
    lmac_allow,
    input wire [ID_WIDTH-1:0] lmac_connection,
    output wire lmac_ready,
    lmac_quiet,
    output wire [175:0] lmac_state,
    output wire [79:0] lmac_counters,
    input wire lmac_bidirectional,
    input wire lmac_reserve,
    lmac_seal,
    lmac_prepare,
    lmac_take,
    input wire [ID_WIDTH-1:0] lmac_frame_id,
    lmac_take_id,
    input wire [38:0] lmac_seal_counter,
    output wire lmac_reserve_accept,
    lmac_reserve_reject,
    lmac_reserve_sn,
    output wire [38:0] lmac_reserve_counter,
    output wire lmac_seal_accept,
    lmac_seal_reject,
    lmac_prepare_accept,
    lmac_prepare_reject,
    output wire lmac_take_accept,
    lmac_take_reject,
    output wire lmac_current_valid,
    lmac_current_sn,
    lmac_lookahead_valid,
    lmac_lookahead_sn,
    output wire lmac_expected_nesn,
    output wire [ID_WIDTH-1:0] lmac_current_id,
    lmac_lookahead_id,
    output wire lmac_reply_commit,
    lmac_reply_valid,
    lmac_reply_nesn,
    output wire [ID_WIDTH-1:0] lmac_reply_id,
    output wire lmac_ack_valid,
    output wire [ID_WIDTH-1:0] lmac_acked_id,
    input wire [720:0] security,
    output wire retained_secure_drained,
    mic_blocked,
    input wire erase_write,
    input wire [(LONG_TX ? 14 : 11):0] erase_address,
    input wire [103:0] candidate_meta,
    output wire [103:0] candidate_restore,
    input wire security_live,
    security_destroy,
    input wire sec_tx_job,
    output wire sec_tx_job_ready,
    sec_tx_job_reject,
    sec_tx_cached,
    sec_tx_cache_slot,
    input wire [63:0] sec_tx_id,
    input wire [95:0] sec_tx_ref,
    input wire [10:0] sec_tx_length,
    input wire sec_tx_byte_valid,
    sec_tx_byte_last,
    input wire [7:0] sec_tx_byte_data,
    output wire sec_tx_byte_ready,
    output wire sec_tx_result_valid,
    sec_tx_result_failed,
    input wire sec_tx_result_ack,
    sec_tx_read,
    input wire [10:0] sec_tx_read_index,
    output wire sec_tx_read_ready,
    sec_tx_read_valid,
    output wire [7:0] sec_tx_read_data,
    input wire sec_tx_read_accept,
    sec_tx_access_settled,
    input wire diagnostic_hold,
    output wire [31:0] diagnostic_state
);
  if (!(RX_LMAC && SECURITY)) assign ccm_aes_request = 0;
  localparam [1:0] IDLE = 0, WAIT_BYTE = 1, COPY_BYTE = 2, SEAL = 3;
  reg [1:0] state, count;
  reg head, tail;
  reg [10:0] copy_addr, copy_length;
  reg connect_mem[0:1], crc32_mem[0:1];
  reg [10:0] length_mem[0:1];
  reg [19:0] info_mem  [0:1];
  reg [63:0] sample_mem[0:1], segment_mem[0:1];
  reg [1:0] phase_mem[0:1];
  wire retained_path = RX_RESERVATIONS && RETAIN_SLOTS;
  reg [118:0] metadata_data;
  reg [67:0] frame_metadata_data;
  reg [1:0] metadata_pending;
  reg frame_metadata_pending;
  wire [118:0] metadata_view[0:1];
  wire [10:0] metadata_length[0:1];
  (* ram_style = "block" *) reg [7:0] payload_ram[0:4095];
  // Opt-in local business reset. rst remains the common reset for the
  // host-slot and crypto/AES mailboxes; cancel/freeze never reset them.
  wire queue_rst;
  generate
    if (LOCAL_RESET_RELEASE) begin : local_reset
      (* ASYNC_REG = "TRUE" *) reg [1:0] reset_sync;
      always @(posedge clk or posedge rst)
        if (rst) reset_sync <= 0;
        else reset_sync <= {reset_sync[0], 1'b1};
      assign queue_rst = !reset_sync[1];
    end else begin : legacy_reset
      assign queue_rst = rst;
    end
  endgenerate

  wire live = !queue_rst && !cancel;
  // This mode is part of the held RX-owner installation bundle.
  // A failed authenticated packet never selects the cleartext path.
  wire secure_mode = SECURITY && security[720];
  wire cache_switch_ready, crypto_retained_idle;
  if (!RETAIN_SLOTS || !RX_LMAC) assign {context_switch_accept, active_context_slot} = 0;
  wire crypto_ready, crypto_idle, crypto_drained, crypto_cancel;
  wire crypto_wire_ready, crypto_auth_valid, crypto_plain_valid, crypto_plain_last;
  wire [ 1:0] crypto_auth_status;
  wire [10:0] crypto_plain_index;
  wire [ 7:0] crypto_plain_data;
  wire crypto_reserve, crypto_seal, owner_reserve_ready;
  localparam CRYPTO_ID_WIDTH = ID_WIDTH < 64 ? ID_WIDTH : 64;
  wire [CRYPTO_ID_WIDTH-1:0] crypto_reserve_id, crypto_seal_id;
  wire [38:0] crypto_seal_counter, owner_rx_counter;
  wire owner_plain_duplicate;
  wire [39:0] owner_next_rx, owner_next_tx;
  assign lmac_counters = RX_LMAC && RETAIN_SLOTS ? {owner_next_tx, owner_next_rx} : 80'd0;
  generate
    if (!SECURITY) begin : no_crypto
      assign cache_switch_ready = 1;
      assign {crypto_ready, crypto_idle, crypto_drained, crypto_wire_ready,crypto_retained_idle} = 5'b11111;
      assign {crypto_cancel, crypto_auth_valid, crypto_plain_valid, crypto_plain_last,
            crypto_auth_status, crypto_plain_index, crypto_plain_data, crypto_reserve,
            crypto_seal, crypto_reserve_id, crypto_seal_id, crypto_seal_counter,
            sec_tx_job_ready, sec_tx_job_reject, sec_tx_cached, sec_tx_cache_slot, sec_tx_byte_ready,
            sec_tx_result_valid, sec_tx_result_failed, sec_tx_read_ready,
            sec_tx_read_valid, sec_tx_read_data} = 0;
    end
  endgenerate
  reg scrub_active, scrub_all, security_cleared;
  reg [11:0] scrub_address, scrub_end;
  reg [1:0] scrub_pending;
  wire scrub_busy = scrub_active || |scrub_pending;
  // The external cursor keeps the TX bank stride. Its first 256 bytes per
  // bank own the history port, including during a full-session erase.
  localparam TX_BYTE_BITS = LONG_TX ? 11 : 8;
  wire history_erase = RESIDENT_CACHE && erase_write && erase_address[TX_BYTE_BITS-1:0] < 256;
  wire history_scrub = scrub_active && scrub_all && !history_erase;
  wire [11:0] history_address = history_erase ?
      {erase_address[TX_BYTE_BITS+3:TX_BYTE_BITS], erase_address[7:0]} : scrub_address;

  reg copy_slot, retained_consume;
  wire read_slot = RETAIN_SLOTS ? copy_slot : head;
  assign oldest_slot = head;
  wire [67:0] frame_metadata_view = retained_path && metadata_pending[read_slot] &&
      frame_metadata_pending ? frame_metadata_data :
      {connect_mem[read_slot], crc32_mem[read_slot], segment_mem[read_slot], phase_mem[read_slot]};
  wire [162:0] queue_read_metadata = {
    frame_metadata_view[67:66],
    metadata_view[read_slot][118:24],
    frame_metadata_view[65:0]
  };
  wire slot_request_local, slot_index_local, copy_done_local;
  wire [ 2:0] slot_op_local;
  wire [31:0] slot_generation_local;
  reg slot_ready_local, slot_done_local;
  reg [1:0] slot_code_local;
  generate
    if (1) begin : local_slot_port
      assign {slot_request_local, slot_op_local, slot_index_local, slot_generation_local,
                copy_done_local} = {
        slot_request, slot_op, slot_index, slot_generation, copy_done
      };
      assign {slot_ready, slot_done, slot_code} = {
        slot_ready_local, slot_done_local, slot_code_local
      };
      assign {frame_connect, frame_crc32, frame_length, frame_info,
                frame_sample, frame_segment, frame_phase} = queue_read_metadata;
      assign frame_valid = RETAIN_SLOTS ? (|held) : live && count != 0;
      assign host_drained = !(|copy_in_progress) && slot_ready_local && !slot_request;
      assign host_transport_idle = slot_ready_local && !slot_request;
    end
  endgenerate
  assign s_rd_addr = copy_addr;
  assign s_consume = RETAIN_SLOTS ? retained_consume : live && state == SEAL && s_valid;
  wire lmac_accept, lmac_commit, lmac_new, lmac_result_valid, lmac_crc_ready;
  wire [1:0] lmac_result_status;
  reg lmac_owned, lmac_finish_wait, lmac_finish_delay, lmac_finish_sent, lmac_header_failure;
  wire lmac_failed = lmac_result_valid && lmac_result_status == 2;
  wire lmac_terminal = lmac_owned && state == SEAL && (lmac_commit || lmac_failed);
  wire push = RETAIN_SLOTS ? live && s_valid && state == SEAL &&
        (!lmac_owned || (lmac_commit && lmac_new)) : s_consume;
  wire reclaim;
  wire reclaim_slot;
  wire pop = RETAIN_SLOTS ? reclaim : frame_valid && frame_ready;
  wire copy_paused = RETAINED_DIAGNOSTICS && diagnostic_hold;
  assign diagnostic_state = RETAINED_DIAGNOSTICS ? {17'd0, held, copy_addr, state} : 32'd0;
  wire copy_step = !copy_paused && (!secure_mode || !lmac_owned || owner_plain_duplicate || crypto_wire_ready);
  wire copy_write = live && state == COPY_BYTE && s_valid && copy_step;
  wire plain_write = secure_mode && crypto_plain_valid && lmac_owned && s_info[3] == lmac_expected_nesn;

  reg [23:0] last_low_mem[0:1];
  integer metadata_bank;
  reg [1:0] observation_frame, observation_crc_failed, observation_stopped;
  reg [1:0] observation_duplicate, observation_lmac_failed, observation_mode_denied;
  reg [1:0] observation_expired, observation_header_only, observation_mic_failed;
  genvar fact;
  wire [127:0] observations[0:1];
  generate
    for (fact = 0; fact < 2; fact = fact + 1) begin : observation_view
      // Forward the accepted metadata while the registered write is pending.
      // Failure facts can be visible to the observer on the acceptance edge.
      assign metadata_view[fact] = retained_path && metadata_pending[fact] ? metadata_data :
          {length_mem[fact], info_mem[fact], sample_mem[fact], last_low_mem[fact]};
      assign metadata_length[fact] = metadata_view[fact][118:108];
      assign observations[fact] = {
        observation_frame[fact],
        (observation_frame[fact] || observation_duplicate[fact] ||
                 observation_header_only[fact]) ? 3'd0 : 3'd5,
        (observation_frame[fact] || observation_header_only[fact]) ? 8'd0 : observation_stopped[fact] ? 8'd21 :
                    observation_expired[fact] ? 8'd9 : observation_mode_denied[fact] ? 8'd26 :
                    observation_mic_failed[fact] ? 8'd13 :
                    (observation_duplicate[fact] || observation_lmac_failed[fact]) ? 8'd14 :
                    (observation_crc_failed[fact] ? 8'd11 : 8'd12),
        (observation_frame[fact] || observation_duplicate[fact] || observation_header_only[fact] ||
                 observation_lmac_failed[fact] || observation_mode_denied[fact] || observation_mic_failed[fact]) ?
                    (metadata_length[fact] == 0 ? 8'h02 : 8'h22) :
                    (observation_crc_failed[fact] && !observation_stopped[fact] ? 8'h32 : 8'h42),
        metadata_view[fact][107:88],
        metadata_view[fact][23:0],
        metadata_view[fact][87:24]
      };
    end
  endgenerate
  assign observation_length0 = retained_path ? metadata_length[0] : 11'd0;
  assign observation_length1 = retained_path ? metadata_length[1] : 11'd0;
  assign observation0 = retained_path ? observations[0] : 128'd0;
  assign observation1 = retained_path ? observations[1] : 128'd0;
  reg [1:0] class_stage;
  reg [1:0] lower_gt, upper_lt;
  reg lower_hi_eq, upper_hi_eq, window_wrap;
  wire lower_in = lower_gt[1] || (lower_hi_eq && lower_gt[0]);
  wire upper_in = upper_lt[1] || (upper_hi_eq && upper_lt[0]);
  // Six 16-bit predicates stop at registers. The next edge combines them
  // into a registered class, which alone selects a bank on the third edge.
  // No 64-bit compare or arithmetic feeds a memory write enable.
  always @(posedge clk) begin
    if (queue_rst || !retained_path || cancel || state != IDLE || !s_valid || retained_consume) begin
      class_stage <= 0;
      observation_self <= 0;
    end else begin
      case (class_stage)
        0: begin
          lower_gt[0] <= s_sample[15:0] >= observation_window_open[15:0];
          lower_gt[1] <= s_sample[31:16] > observation_window_open[31:16];
          lower_hi_eq <= s_sample[31:16] == observation_window_open[31:16];
          upper_lt[0] <= s_sample[15:0] < observation_window_close[15:0];
          upper_lt[1] <= s_sample[31:16] < observation_window_close[31:16];
          upper_hi_eq <= s_sample[31:16] == observation_window_close[31:16];
          window_wrap <= observation_window_open > observation_window_close;
          class_stage <= 1;
        end
        1: begin
          observation_self <= !(window_wrap ? lower_in || upper_in : lower_in && upper_in);
          class_stage <= 2;
        end
        default: begin
        end
      endcase
    end
  end
  wire frame_attempt = live && !scrub_busy && state == IDLE && s_valid && !retained_consume &&
        !(TAKE_CDC && take_pending) &&
        (!retained_path || class_stage == 2);
  // Actual takes precede later RX admission. SEC reserve_valid already waits
  // on owner reserve_ready (which withdraws under take), so do not feed that
  // dependent request back into this ready expression and create a loop.
  assign take_ready = TAKE_CDC && state == IDLE && !lmac_owned &&
        !lmac_reset && !lmac_install && !lmac_reserve && !lmac_seal &&
        !lmac_prepare && !crypto_seal;
  wire queue_idle = state == IDLE && !s_valid && !failure_valid && !retained_consume && class_stage == 0;
  assign groups_drained = queue_idle && !scrub_busy && (!SECURITY || crypto_idle);
  wire credited = reservation_ok[observation_self] && credit_mask[observation_self];
  // Reply verdicts are associated only with the accepted receive window.
  // A coincident other group must never redirect its failure to bank 1.
  wire failure_credited = reservation_ok[0] && credit_mask[0];
  wire accept_failure = retained_path && failure_valid && failure_credited;
  wire ingest_slot = retained_path ? (accept_failure ? 1'b0 : observation_self) : held[0] || exhausted[0];
  wire cut_frame = retained_path && freeze && !(freeze_keep_window && !observation_self);
  wire cut_failure = retained_path && freeze && !freeze_keep_window;
  wire stop_frame = frame_attempt && cut_frame && credited && !held[observation_self] && !failure_valid;
  wire lmac_target = RX_LMAC && lmac_enable && !observation_self;
  wire bidirectional = TX_LMAC && lmac_bidirectional;
  wire lmac_supported = s_connect && s_length <= 255 &&
        (!secure_mode || s_length == 0 || s_length > 4 || owner_plain_duplicate) &&
        ((s_length != 0 && !s_info[2]) || (bidirectional && s_length == 0 && s_info[2])) &&
        (s_info[1:0] == 0 || s_info[1:0] == 3);
  wire lmac_failure_offer = bidirectional && RX_LMAC && lmac_enable && accept_failure &&
        state == IDLE && lmac_allow && !cut_failure && !secure_mode;
  wire lmac_offer = (frame_attempt && lmac_target && lmac_supported && lmac_allow &&
        credited && !held[0] && !failure_valid && !cut_frame && (!secure_mode || crypto_ready)) || lmac_failure_offer;
  wire mode_denied = frame_attempt && lmac_target && !lmac_supported &&
        credited && !held[0] && !failure_valid && !cut_frame;
  wire discard_frame = retained_path && frame_attempt &&
        (!credited || held[observation_self] || failure_valid || cut_frame || (secure_mode && !lmac_target && !(s_connect && s_length == 0 && s_info[2])) ||
         (lmac_target && (!lmac_supported || !lmac_accept)));
  wire drop_frame = discard_frame && !stop_frame && !mode_denied;
  wire discard_failure = retained_path && failure_valid && !failure_credited;
  wire accept_frame = frame_attempt && (retained_path ? !discard_frame : ((held | exhausted) != 2'b11));
  // Acceptance and owner state still advance on the original edge. Only
  // the metadata bank write follows a clock later, from local registers.
  always @(posedge clk) begin
    metadata_pending <= !queue_rst && retained_path &&
        (accept_frame || accept_failure || stop_frame || mode_denied) ? (2'b01 << ingest_slot) : 0;
    // Observer-only facts leave the existing frame snapshot fields alone.
    frame_metadata_pending <= accept_frame;
    frame_metadata_data <= {s_connect, s_crc32, s_segment, s_phase};
    metadata_data <= {
      accept_failure || stop_frame ? 11'd0 :
          (secure_mode && !owner_plain_duplicate && lmac_target && s_length != 0 ?
            s_length - 11'd4 : s_length),
      accept_failure ? {failure_info, failure_anchor, failure_terminal_low} :
          {s_info, s_sample, s_last_low}
    };
  end
  // The admission verdict arrives late. Compute both saturated increments
  // from the counter alone, then select after the verdict; do not append
  // a carry chain to the RX selection/LMAC/discard combinational path.
  wire [15:0] drops_one = (&capacity_drops) ? 16'hffff : capacity_drops + 16'd1;
  wire [15:0] drops_two = (&capacity_drops[15:1]) ? 16'hffff : capacity_drops + 16'd2;

  // One short compare, one source-registered permission per class. Install
  // context and wait two edges before opening RX/ARM; late grants cannot
  // retroactively change the permission latched by the reply executor.
  always @(posedge clk) begin
    if (queue_rst || !retained_path) reservation_ok <= 0;
    else begin
      reservation_ok <= {2{observation_token == credit_token}} & credit_mask & ~observation_retire;
      if (reserve_request && reserve_ready) reservation_ok <= 0;
      if (accept_frame || stop_frame || mode_denied) reservation_ok[observation_self] <= 0;
      if (accept_failure) reservation_ok[0] <= 0;
    end
  end

  // The RAM is scrubbed through its write port. The consume
  // edge reads the OLD head; consumers must qualify that byte by the edge's
  // frame_valid. Unsealed/stale bytes are never a publishable frame.
  wire payload_write = scrub_active || plain_write || (copy_write && (!secure_mode || !lmac_owned));
  wire [11:0] payload_write_address = scrub_active ? scrub_address :
        {tail, plain_write ? crypto_plain_index : copy_addr};
  wire [7:0] payload_write_data = scrub_active ? 8'd0 : plain_write ? crypto_plain_data : s_rd_data;
  always @(posedge clk) begin
    if (payload_write) payload_ram[payload_write_address] <= payload_write_data;
  end
  generate
    if (1) begin : queue_read
      always @(posedge clk)
        if (SECURITY && scrub_active && scrub_all) rd_data <= 0;
        else if (RETAIN_SLOTS ? (|copy_in_progress) : frame_valid)
          rd_data <= payload_ram[{read_slot, rd_addr}];
    end
  endgenerate

  // A secure build erases the actual published/private RAM after its last
  // read and release. Failed unpublished copies are erased too. Reset uses
  // the ordinary write port, preserving block RAM inference.
  always @(posedge clk) begin
    if (queue_rst) begin
      scrub_active <= SECURITY != 0;
      scrub_all <= 1;
      scrub_address <= 0;
      scrub_end <= 4095;
      scrub_pending <= 0;
      security_cleared <= 0;
    end else if (SECURITY) begin
      if (!security_destroy) security_cleared <= 0;
      // Empty frames never write payload RAM. Its bank was initialized
      // or scrubbed before reservation, so reclaim adds no secret bytes.
      if (secure_mode && pop && metadata_length[reclaim_slot] != 0) scrub_pending[reclaim_slot] <= 1;
      if (secure_mode && ((lmac_terminal && !push) || (cancel && lmac_owned)))
        scrub_pending[0] <= 1;
      if (scrub_active) begin
        if (scrub_all && history_erase) begin
          // Completion certifies both RAMs, including a contested last byte.
          scrub_address <= scrub_address;
        end else if (scrub_address == scrub_end) begin
          scrub_active <= 0;
          if (scrub_all && security_destroy) security_cleared <= 1;
        end else scrub_address <= scrub_address + 1'b1;
      end else if (security_destroy && !security_cleared && queue_idle && held == 0 && copy_in_progress == 0) begin
        scrub_active <= 1;
        scrub_all <= 1;
        scrub_address <= 0;
        scrub_end <= 4095;
        scrub_pending <= 0;
      end else if (|scrub_pending && queue_idle) begin
        scrub_active <= 1;
        scrub_all <= 0;
        scrub_address <= {!scrub_pending[0], 11'd0};
        scrub_end <= {!scrub_pending[0], 11'h7ff};
        scrub_pending[!scrub_pending[0]] <= 0;
      end
    end
  end

  generate
    if (RETAIN_SLOTS) begin : retained
      localparam [2:0] C_IDLE = 0, C_MATCH = 1, C_APPLY = 2, C_FREE = 3, C_DONE = 4;
      reg [2:0] command_state, op;
      reg index, matched;
      assign reclaim_slot = index;
      // Never recycle a wrapped generation into an old identity. Exhausted
      // banks remain unavailable until reset; software must end the instance.
      wire [31:0] current_generation = index ? generation1 : generation0;
      wire [31:0] next_generation = current_generation + 1'b1;
      assign reclaim = (command_state == C_FREE || command_state == C_IDLE) && held[index] &&
                release_requested[index] && all_results_acked[index] &&
                !copy_in_progress[index] && producer_drained[index];
      if (RX_LMAC) begin : lmac
        wire installed, quarantined, expected_sn, link_valid;
        reg  owner_retire_pending;
        wire owner_release = observation_retire[0] || owner_retire_pending;
        // Formatter retirement can coincide with the physical FRAME
        // scrub. Hold its one-shot release until private access drains.
        always @(posedge clk) begin
          if (queue_rst || lmac_reset) owner_retire_pending <= 0;
          else if (owner_release && groups_drained) owner_retire_pending <= 0;
          else if (observation_retire[0]) owner_retire_pending <= 1;
        end
        wire result_new, result_duplicate, result_nesn, result_sn;
        wire result_ack;
        wire [ID_WIDTH-1:0] result_ack_id;
        wire [63:0] result_seq;
        wire reply_valid_wire;
        wire [ID_WIDTH-1:0] reply_id_wire;
        reg reply_commit_q, reply_valid_q, reply_nesn_q;
        reg counter_capture;
        reg [79:0] result_counters;
        reg [ID_WIDTH-1:0] reply_id_q;
        // The owner checks the wire length separately (connected info[19:9]).
        wire [ID_WIDTH-1:0] protocol_id = s_info & 20'hfffe7;
        // Keep the event token and the low generation bits in narrow owner IDs.
        localparam GEN_BITS = (ID_WIDTH < 37) ? ID_WIDTH - 5 : 32;
        wire [ID_WIDTH-1:0] operation_id = {credit_token, 1'b0, generation0[GEN_BITS-1:0]};
        wire crc_finish = lmac_owned && state == SEAL && lmac_finish_delay &&
                    !lmac_finish_sent && lmac_crc_ready;
        reg owner_byte_valid, owner_plain_take, owner_plain_last;
        reg [ 7:0] owner_byte;
        reg [11:0] owner_byte_index;
        always @(posedge clk) begin
          if (queue_rst || lmac_reset) begin
            owner_byte_valid <= 0;
            owner_plain_take <= 0;
            owner_plain_last <= 0;
            owner_byte <= 0;
            owner_byte_index <= 0;
          end else begin
            owner_byte_valid <= copy_write && lmac_owned;
            owner_plain_take <= !secure_mode && copy_write && lmac_owned &&
                            s_info[3] == expected_sn;
            owner_plain_last <= copy_write && lmac_owned && copy_addr + 12'd1 == copy_length;
            if (copy_write && lmac_owned) begin
              owner_byte <= s_rd_data;
              owner_byte_index <= copy_addr;
            end else begin
              owner_byte <= 0;
              owner_byte_index <= 0;
            end
          end
        end

        // FREEZE closes admission even when an idle crypto engine
        // remains ready. The coordinator observes this cut before ACK.
        assign lmac_ready = installed && !quarantined && !lmac_reset && lmac_enable && !freeze &&
                    (!scrub_busy && (!secure_mode || crypto_ready));
        // Only the session teardown may discard saved owners. Drain held
        // results before clearing the RX/TX state and per-connection sequences.
        wire erase_owners = CONTEXT_COUNT > 1 && SECURITY && security_destroy &&
            security_cleared && groups_drained && held == 0 && observation_valid == 0 &&
            !lmac_result_valid;
        assign lmac_quiet = groups_drained && held == 0 && observation_valid == 0 &&
                    !owner_byte_valid && !owner_plain_take && !lmac_result_valid && (!SECURITY || (crypto_drained &&
                    (!security_destroy || (security_cleared && (CONTEXT_COUNT == 1 || !installed)))));
        assign lmac_state = lmac_result_valid && link_valid && observation_valid[0] ?
                    {result_counters, result_seq, 21'd0, owner_plain_duplicate, 1'b0, 1'b1, 4'd0, result_duplicate, result_new, result_nesn, result_sn} : 176'd0;
        assign lmac_ack_valid = lmac_result_valid && link_valid && observation_valid[0] && result_ack;
        assign lmac_acked_id = lmac_ack_valid ? result_ack_id : {ID_WIDTH{1'b0}};
        assign lmac_expected_nesn = expected_sn;
        // Publish the atomic owner's decision after its commit edge.
        // The reply bank comparison no longer shares the parser's
        // final-byte / CRC / commit combinational path.
        always @(posedge clk) begin
          if (queue_rst || lmac_reset) begin
            reply_commit_q <= 0;
            counter_capture <= 0;
            result_counters <= 0;
            reply_valid_q <= 0;
            reply_nesn_q <= 0;
            reply_id_q <= 0;
          end else begin
            // Capture the existing owners after their atomic commit edge.
            // Later TX sealing cannot change this retained RX snapshot.
            counter_capture <= secure_mode && lmac_commit;
            if (counter_capture) result_counters <= {owner_next_tx, owner_next_rx};
            reply_commit_q <= bidirectional && lmac_commit;
            if (bidirectional && lmac_commit) begin
              reply_valid_q <= reply_valid_wire;
              reply_nesn_q <= expected_sn ^ lmac_new;
              reply_id_q <= reply_id_wire;
            end
          end
        end
        assign lmac_reply_commit = reply_commit_q;
        assign lmac_reply_valid = reply_valid_q;
        assign lmac_reply_nesn = reply_nesn_q;
        assign lmac_reply_id = reply_id_q;
        // A queued PS request must not inhibit the old reserved frame's
        // owner admission. Expose switch intent only after that work retires.
        wire observations_idle = held == 0 && credit_mask == 0 && observation_valid == 0 &&
            !reserve_request;
        wire switch_window = context_switch_idle && queue_idle && observations_idle;
        assign retained_secure_drained = observations_idle && groups_drained && host_transport_idle &&
            (!RESIDENT_CACHE || crypto_retained_idle) && !owner_retire_pending &&
            !counter_capture && !reply_commit_q && !owner_byte_valid && !owner_plain_take &&
            !lmac_owned && !lmac_result_valid && !(TAKE_CDC && take_pending) &&
            !lmac_reset && !cancel && !freeze && (!SECURITY || !security_destroy);
        wire switch_drained = context_switch_idle && retained_secure_drained;
        wire owner_switch_ready;
        wire switch_prefetch = context_switch_valid && switch_window && owner_switch_ready;
        if (SECURITY) begin : secure
          // An encrypted build requires a persistent counter for each nonce.
          if (!SECURITY_COUNTERS) begin : invalid_counter_mode
            initial $fatal(1, "SECURITY requires SECURITY_COUNTERS");
          end
          // A zero FRAME never enters the cache. Map a nonrepresentable
          // request to zero for cache probes/reads, and reject its job.
          wire [CRYPTO_ID_WIDTH-1:0] cache_connection = lmac_connection;
          wire [CRYPTO_ID_WIDTH-1:0] cache_operation = operation_id;
          wire [CRYPTO_ID_WIDTH-1:0] cache_current = lmac_current_id;
          wire [CRYPTO_ID_WIDTH-1:0] cache_lookahead = lmac_lookahead_id;
          wire job_id_fits = (sec_tx_id >> ID_WIDTH) == 0;
          wire [CRYPTO_ID_WIDTH-1:0] tx_id = job_id_fits ? sec_tx_id[CRYPTO_ID_WIDTH-1:0] : 0;
          wire job_ready, job_reject;
          assign sec_tx_job_ready  = job_id_fits && job_ready;
          assign sec_tx_job_reject = (sec_tx_job && !job_id_fits) || job_reject;
          wire [2:0] cache_switch_slot;
          if (BRAM_CONTEXT && CRYPTO_CONTEXT_COUNT > 1) begin : staged_switch
            reg pending;
            reg [2:0] target;
            always @(posedge clk) begin
              if (queue_rst || lmac_reset || erase_owners) pending <= 0;
              else begin
                pending <= switch_prefetch;
                if (switch_prefetch) target <= context_switch_slot;
              end
            end
            assign cache_switch_slot = pending ? target : context_switch_slot;
          end else assign cache_switch_slot = context_switch_slot;
          // A banked cache scrubs after reset is released. The owner can stay
          // in reset while unbound, including while BIND waits for that scrub.
          reg lmac_reset_q;
          always @(posedge clk) lmac_reset_q <= queue_rst || lmac_reset;
          reg install_q, secure_q;
          always @(posedge clk) begin
            if (queue_rst || lmac_reset) begin
              install_q <= 0;
              secure_q  <= 0;
            end else begin
              install_q <= lmac_install;
              secure_q  <= secure_mode;
            end
          end
          // Global reset is common to both AES clock domains. Runtime
          // installation keeps its original common-reset semantics;
          // cancel/lock/destroy still use the clear/ACK protocol.
          // A per-slot install must preserve all other cached ciphertext.
          wire install_reset = CRYPTO_CONTEXT_COUNT == 1 ? secure_mode &&
              (!secure_q || (CONTEXT_COUNT == 1 && lmac_install && !install_q)) :
              !RESIDENT_CACHE && lmac_reset && !lmac_reset_q;
          wire cache_switch_ready_raw;
          assign cache_switch_ready = CRYPTO_CONTEXT_COUNT > 1 ? cache_switch_ready_raw :
              !secure_mode && crypto_drained;
          sle_sec_queue_crypto #(
              .LONG_TX(LONG_TX),
              .ID_WIDTH(CRYPTO_ID_WIDTH),
              .RESIDENT_CACHE(RESIDENT_CACHE),
              .SEPARATE_AES_RESET(LOCAL_RESET_RELEASE),
              .FAST_AES(FAST_AES),
              .SHARED_AES(SHARED_AES),
              .PAIRED_BLOCKS(FAST_AES && CONTEXT_COUNT > 1),
              .CONTEXT_COUNT(CRYPTO_CONTEXT_COUNT)
          ) crypto (
              .erase_write(erase_write),
              .erase_address(erase_address),
              .candidate_meta(candidate_meta),
              .candidate_restore(candidate_restore),
              .context_prefetch(switch_prefetch),
              .context_switch_valid(CRYPTO_CONTEXT_COUNT > 1 ? context_switch_accept : 1'b0),
              .context_switch_idle(switch_drained),
              .context_switch_slot(cache_switch_slot),
              .context_switch_ready(cache_switch_ready_raw),
              .ccm_aes_request(ccm_aes_request),
              .ccm_aes_reply(ccm_aes_reply),
              .fast_clk(fast_clk),
              .clk(clk),
              .reset(queue_rst || install_reset),
              .aes_reset(rst || install_reset),
              .live_valid(lmac_enable && secure_mode && security_live),
              .quiesce(freeze),
              .destroy(security_destroy),
              .rx_cancel(cancel || (lmac_owned && (!lmac_allow || freeze))),
              .connection(cache_connection),
              .security(security),
              .rx_reserved(|credit_mask || reserve_request),
              .rx_job(secure_mode && !owner_plain_duplicate && lmac_accept && !s_info[2] && !lmac_failure_offer),
              .rx_id(cache_operation),
              .rx_wire_length(s_length),
              .rx_counter(owner_rx_counter),
              .rx_wire_valid(secure_mode && !owner_plain_duplicate && copy_write && lmac_owned),
              .rx_wire_ready(crypto_wire_ready),
              .rx_wire_data(s_rd_data),
              .rx_auth_valid(crypto_auth_valid),
              .rx_auth_ready(lmac_crc_ready),
              .rx_auth_status(crypto_auth_status),
              .rx_plain_valid(crypto_plain_valid),
              .rx_plain_last(crypto_plain_last),
              .rx_plain_index(crypto_plain_index),
              .rx_plain_data(crypto_plain_data),
              .rx_done(lmac_result_valid),
              .ready(crypto_ready),
              .idle(crypto_idle),
              .drained(crypto_drained),
              .retained_secure_drained(crypto_retained_idle),
              .owner_cancel(crypto_cancel),
              .tx_job(sec_tx_job && job_id_fits),
              .tx_job_ready(job_ready),
              .tx_job_reject(job_reject),
              .tx_cached(sec_tx_cached),
              .tx_cache_slot(sec_tx_cache_slot),
              .tx_id(tx_id),
              .tx_security(sec_tx_ref),
              .tx_length(sec_tx_length),
              .tx_byte_valid(sec_tx_byte_valid),
              .tx_byte_last(sec_tx_byte_last),
              .tx_byte_ready(sec_tx_byte_ready),
              .tx_byte_data(sec_tx_byte_data),
              .tx_result_valid(sec_tx_result_valid),
              .tx_result_failed(sec_tx_result_failed),
              .tx_result_ack(sec_tx_result_ack),
              .tx_read(sec_tx_read),
              .tx_read_index(sec_tx_read_index),
              .tx_read_ready(sec_tx_read_ready),
              .tx_read_valid(sec_tx_read_valid),
              .tx_read_data(sec_tx_read_data),
              .tx_read_accept(sec_tx_read_accept),
              .tx_access_settled(sec_tx_access_settled),
              .reserve_valid(crypto_reserve),
              .reserve_id(crypto_reserve_id),
              .reserve_ready(owner_reserve_ready),
              .reserve_accept(lmac_reserve_accept),
              .reserve_reject(lmac_reserve_reject),
              .reserve_counter(lmac_reserve_counter),
              .seal_valid(crypto_seal),
              .seal_id(crypto_seal_id),
              .seal_counter(crypto_seal_counter),
              .seal_accept(lmac_seal_accept),
              .seal_reject(lmac_seal_reject),
              .current_valid(lmac_current_valid),
              .lookahead_valid(lmac_lookahead_valid),
              .current_id(cache_current),
              .lookahead_id(cache_lookahead)
          );
        end
        wire [ID_WIDTH-1:0] reserve_id = secure_mode ? crypto_reserve_id : lmac_frame_id;
        wire [ID_WIDTH-1:0] seal_id = secure_mode ? crypto_seal_id : lmac_frame_id;
        sle_lmac_plain_owner #(
            .ID_WIDTH(ID_WIDTH),
            .CAPACITY(255),
            .COPY_WITH_WIRE(1),
            .HEADER_ARQ(TX_LMAC),
            .MIC_BYTES(SECURITY ? 4 : 0),
            .RUNTIME_SECURITY(SECURITY),
            .CONTEXT_COUNT(CONTEXT_COUNT),
            .RESIDENT_ERASE(RESIDENT_CACHE),
            .BRAM_CONTEXT(BRAM_CONTEXT),
            .SECURITY_COUNTERS(SECURITY_COUNTERS),
            .CHECK_DUPLICATE_IN_HW(CHECK_DUPLICATE_IN_HW),
            .HISTORY_ERASE(SECURITY)
        ) owner (
            .mic_blocked(mic_blocked),
            .erase_valid((history_erase || history_scrub) && history_address[8:0] == 0),
            .erase_slot(history_address[11:9]),
            .history_write_zero(history_erase || history_scrub),
            .history_address(history_address),
            .context_switch_valid(context_switch_valid && switch_window),
            .context_switch_idle(switch_drained && cache_switch_ready),
            .context_switch_slot(context_switch_slot),
            .context_switch_accept(context_switch_accept),
            .context_switch_ready(owner_switch_ready),
            .context_slot(active_context_slot),
            .security_enabled(secure_mode),
            .rx_plain_duplicate(owner_plain_duplicate),
            .clk(clk),
            .reset(queue_rst || lmac_reset || erase_owners),
            .freeze(freeze && lmac_enable),
            .cancel(cancel || (lmac_owned && !lmac_allow) || (secure_mode && crypto_cancel)),
            .live_valid(lmac_enable && (!secure_mode || security_live)),
            .live_connection(lmac_connection),
            .install_valid(lmac_install),
            .install_connection(lmac_connection),
            .initial_rx_sn(lmac_initial_nesn),
            .initial_tx_sn(lmac_initial_sn),
            .initial_rx_counter(SECURITY ? security[422:384] : 39'd0),
            .initial_tx_counter(SECURITY ? security[461:423] : 39'd0),
            .auth_status(owner_plain_duplicate ? 2'd0 : crypto_auth_status),
            .rx_operation_counter(owner_rx_counter),
            .rx_operation_previous(),
            .rx_next_counter(owner_next_rx),
            .tx_next_counter(owner_next_tx),
            .install_ready(),
            .install_accept(),
            .installed(installed),
            .quarantined(quarantined),
            .link_state_seq(),
            .rx_valid(lmac_offer),
            .rx_ready(),
            .rx_accept(lmac_accept),
            .rx_reject(),
            .rx_id(operation_id),
            .rx_protocol(protocol_id),
            .rx_length(lmac_failure_offer ? 11'd0 : s_length),
            .rx_empty(lmac_failure_offer || s_info[2]),
            .peer_sn(lmac_failure_offer ? failure_info[3] : s_info[3]),
            .peer_nesn(lmac_failure_offer ? failure_info[4] : s_info[4]),
            .result_reserved(lmac_failure_offer || credited),
            .delivery_reserved(!held[0]),
            .delivery_slot(1'b0),
            .byte_valid(owner_byte_valid),
            .byte_data(owner_byte),
            .byte_index(owner_byte_index[10:0]),
            .crc_valid(secure_mode && !owner_plain_duplicate ? crypto_auth_valid : crc_finish),
            .crc_ok(!secure_mode || owner_plain_duplicate || crypto_auth_status == 0),
            .crc_ready(lmac_crc_ready),
            .copy_take(secure_mode ? plain_write : owner_plain_take),
            .copy_last(secure_mode ? crypto_plain_last : owner_plain_last),
            .final_allow(lmac_owned && state == SEAL && live && lmac_allow && !freeze),
            .decision_valid(),
            .decision_new(lmac_new),
            .expected_sn(expected_sn),
            .joint_commit(lmac_commit),
            .current_acked(),
            .response_valid(reply_valid_wire),
            .selected_is_lookahead(),
            .selected_sn(),
            .selected_id(reply_id_wire),
            .result_valid(lmac_result_valid),
            .result_status(lmac_result_status),
            .result_id(),
            .result_link_valid(link_valid),
            .result_new_rx(result_new),
            .result_duplicate(result_duplicate),
            .result_rx_nesn(result_nesn),
            .result_tx_sn(result_sn),
            .result_ack_valid(result_ack),
            .result_acked_id(result_ack_id),
            .result_link_seq(result_seq),
            .result_release(owner_release),
            .private_settled(groups_drained),
            .delivery_valid(),
            .delivery_ids(),
            .delivery_lengths(),
            .consume_valid(pop && !index),
            .consume_slot(1'b0),
            .access_settled(1'b1),
            .consume_id(operation_id),
            .reserve_valid(secure_mode ? crypto_reserve : bidirectional && lmac_reserve),
            .reserve_id(reserve_id),
            .reserve_ready(owner_reserve_ready),
            .reserve_accept(lmac_reserve_accept),
            .reserve_reject(lmac_reserve_reject),
            .reserve_slot(),
            .reserve_sn(lmac_reserve_sn),
            .reserve_counter(lmac_reserve_counter),
            .seal_valid(secure_mode ? crypto_seal : bidirectional && lmac_seal),
            .seal_id(seal_id),
            .seal_counter(secure_mode ? crypto_seal_counter : lmac_seal_counter),
            .seal_success(1'b1),
            .seal_accept(lmac_seal_accept),
            .seal_reject(lmac_seal_reject),
            .prepare_valid(bidirectional && lmac_prepare),
            .prepare_id(lmac_frame_id),
            .prepare_accept(lmac_prepare_accept),
            .prepare_reject(lmac_prepare_reject),
            .take_valid(bidirectional && lmac_take),
            .take_id(lmac_take_id),
            .take_accept(lmac_take_accept),
            .take_reject(lmac_take_reject),
            .current_valid(lmac_current_valid),
            .current_sn(lmac_current_sn),
            .current_prepared(),
            .current_taken(),
            .current_id(lmac_current_id),
            .lookahead_valid(lmac_lookahead_valid),
            .lookahead_sn(lmac_lookahead_sn),
            .lookahead_prepared(),
            .lookahead_id(lmac_lookahead_id)
        );
      end else begin : no_lmac
        assign {lmac_accept, lmac_commit, lmac_new, lmac_result_valid, lmac_crc_ready,
                        lmac_result_status, lmac_ready, lmac_quiet, lmac_state} = 0;
      end
      always @(posedge clk) begin
        if (queue_rst) begin
          state <= IDLE;
          count <= 0;
          head <= 0;
          tail <= 0;
          copy_addr <= 0;
          copy_length <= 0;
          copy_slot <= 0;
          retained_consume <= 0;
          held <= 0;
          release_requested <= 0;
          all_results_acked <= 0;
          copy_in_progress <= 0;
          producer_drained <= 0;
          generation0 <= 0;
          generation1 <= 0;
          published <= 0;
          published_slot <= 0;
          exhausted <= 0;
          command_state <= C_IDLE;
          op <= 0;
          index <= 0;
          matched <= 0;
          slot_ready_local <= 1;
          slot_done_local <= 0;
          slot_code_local <= 0;
          reserve_ready <= retained_path && !SECURITY;
          reserve_done <= 0;
          credit_token <= 0;
          credit_mask <= 0;
          capacity_drops <= 0;
          observation_valid <= 0;
          observation_frame <= 0;
          observation_crc_failed <= 0;
          observation_stopped <= 0;
          observation_duplicate <= 0;
          observation_lmac_failed <= 0;
          observation_mode_denied <= 0;
          observation_expired <= 0;
          observation_mic_failed <= 0;
          observation_header_only <= 0;
          lmac_header_failure <= 0;
          lmac_owned <= 0;
          lmac_finish_wait <= 0;
          lmac_finish_delay <= 0;
          lmac_finish_sent <= 0;
        end else begin
          retained_consume <= 0;
          published <= push;
          slot_done_local <= 0;
          reserve_done <= 0;
          if (retained_path) begin
            // Independent terminal and sealed groups can coincide.
            // Count both; parser sync-overflow is a different counter.
            case ({
              drop_frame, discard_failure
            })
              2'b01, 2'b10: capacity_drops <= drops_one;
              2'b11: capacity_drops <= drops_two;
              default: begin
              end
            endcase
            reserve_ready <= !scrub_busy && state == IDLE && !(|credit_mask) &&
                            !(|held) && !(|observation_valid) && !s_valid && !failure_valid &&
                            (!RX_LMAC || !lmac_enable || lmac_ready);
            if (reserve_request && reserve_ready) begin
              reserve_done  <= 1;
              reserve_ready <= 0;
              credit_token  <= reserve_token;
              credit_mask   <= reserve_mask & ~exhausted;
            end
            if (|observation_retire) begin
              credit_mask <= credit_mask & ~observation_retire;
              observation_valid <= observation_valid & ~observation_retire;
              observation_duplicate <= observation_duplicate & ~observation_retire;
              observation_lmac_failed <= observation_lmac_failed & ~observation_retire;
              observation_mode_denied <= observation_mode_denied & ~observation_retire;
              observation_expired <= observation_expired & ~observation_retire;
              observation_header_only <= observation_header_only & ~observation_retire;
              observation_mic_failed <= observation_mic_failed & ~observation_retire;
            end
            if (accept_failure) begin
              credit_mask[0] <= 0;
              observation_valid[0] <= !lmac_failure_offer || !lmac_accept;
              observation_frame[0] <= 0;
              observation_crc_failed[0] <= failure_crc;
              observation_stopped[0] <= cut_failure;
            end
            if (mode_denied) begin
              credit_mask[0] <= 0;
              observation_valid[0] <= 1;
              observation_frame[0] <= 0;
              observation_mode_denied[0] <= 1;
              observation_stopped[0] <= 0;
            end
            if ((lmac_terminal && !push) || (cancel && lmac_owned)) begin
              observation_valid[0] <= 1;
              observation_frame[0] <= 0;
              observation_duplicate[0] <= lmac_commit && !lmac_header_failure && metadata_length[0] != 0;
              observation_header_only[0] <= lmac_commit && !lmac_header_failure && metadata_length[0] == 0;
              observation_lmac_failed[0] <= !lmac_commit && !lmac_header_failure;
              observation_mic_failed[0] <= secure_mode && crypto_auth_status == 1;
              observation_stopped[0] <= freeze || cancel;
              observation_expired[0] <= !lmac_allow && !freeze && !cancel;
            end
            if (stop_frame) begin
              credit_mask[observation_self] <= 0;
              observation_valid[observation_self] <= 1;
              observation_frame[observation_self] <= 0;
              observation_crc_failed[observation_self] <= 0;
              observation_stopped[observation_self] <= 1;
            end
          end
          case ({
            push, pop
          })
            2'b10: count <= count + 1'b1;
            2'b01: count <= count - 1'b1;
            default: begin
            end
          endcase
          // With two banks the oldest bit plus held[] is the entire
          // publication order record. Reclaiming the younger bank does
          // not move head. A simultaneous last-pop/push names the new one.
          if (pop && head == index) head <= ~head;
          if (push) begin
            held[tail] <= 1;
            release_requested[tail] <= 0;
            all_results_acked[tail] <= 0;
            copy_in_progress[tail] <= 0;
            producer_drained[tail] <= 0;
            published_slot <= tail;
            if (count == 0 || (pop && count == 1)) head <= tail;
            if (retained_path) begin
              observation_valid[tail]   <= 1;
              observation_frame[tail]   <= 1;
              observation_stopped[tail] <= 0;
            end
          end
          if (pop) begin
            held[index] <= 0;
            if (&current_generation) exhausted[index] <= 1;
            else if (index) generation1 <= next_generation;
            else generation0 <= next_generation;
          end
          for (metadata_bank = 0; metadata_bank < 2; metadata_bank = metadata_bank + 1) begin
            if (retained_path && metadata_pending[metadata_bank]) begin
              {length_mem[metadata_bank], info_mem[metadata_bank], sample_mem[metadata_bank],
               last_low_mem[metadata_bank]} <= metadata_data;
              if (frame_metadata_pending)
                {connect_mem[metadata_bank], crc32_mem[metadata_bank],
                 segment_mem[metadata_bank], phase_mem[metadata_bank]} <= frame_metadata_data;
            end
          end
          // Only this producer FSM sees cancel. Existing copies and
          // ownership commands remain usable after session/config clear.
          if (cancel) begin
            state <= IDLE;
            lmac_owned <= 0;
            lmac_finish_wait <= 0;
            lmac_finish_delay <= 0;
            lmac_finish_sent <= 0;
          end else
            case (state)
              IDLE: begin
                if (retained_path) begin
                  if (lmac_failure_offer && lmac_accept) begin
                    lmac_owned <= 1;
                    lmac_header_failure <= 1;
                    lmac_finish_wait <= 0;
                    lmac_finish_delay <= 0;
                    lmac_finish_sent <= 0;
                    state <= SEAL;
                  end else if (frame_attempt) begin
                    if (discard_frame) retained_consume <= 1;
                    else begin
                      tail <= observation_self;
                      credit_mask[observation_self] <= 0;
                      copy_addr <= 0;
                      copy_length <= s_length;
                      lmac_owned <= lmac_target;
                      lmac_header_failure <= 0;
                      lmac_finish_wait <= 0;
                      lmac_finish_delay <= 0;
                      lmac_finish_sent <= 0;
                      state <= s_length == 0 ? SEAL : WAIT_BYTE;
                    end
                  end
                end else if (s_valid && !retained_consume && ((held | exhausted) != 2'b11)) begin
                  tail <= held[0] || exhausted[0];
                  connect_mem[held[0]||exhausted[0]] <= s_connect;
                  crc32_mem[held[0]||exhausted[0]] <= s_crc32;
                  length_mem[held[0]||exhausted[0]] <= s_length;
                  info_mem[held[0]||exhausted[0]] <= s_info;
                  sample_mem[held[0]||exhausted[0]] <= s_sample;
                  segment_mem[held[0]||exhausted[0]] <= s_segment;
                  phase_mem[held[0]||exhausted[0]] <= s_phase;
                  copy_addr <= 0;
                  copy_length <= s_length;
                  state <= s_length == 0 ? SEAL : WAIT_BYTE;
                end
              end
              WAIT_BYTE: if (!copy_paused) state <= s_valid ? COPY_BYTE : IDLE;
              COPY_BYTE: begin
                if (!s_valid) state <= IDLE;
                else if (copy_step && {1'b0, copy_addr} + 12'd1 == {1'b0, copy_length})
                  state <= SEAL;
                else if (copy_step) begin
                  copy_addr <= copy_addr + 1'b1;
                  state <= WAIT_BYTE;
                end
              end
              SEAL: begin
                if (!lmac_owned || lmac_terminal) begin
                  retained_consume <= s_valid;
                  state <= IDLE;
                  lmac_owned <= 0;
                end else begin
                  // Leave one edge for the final duplicate byte compare.
                  lmac_finish_wait  <= 1;
                  // Registered wire beat plus synchronous duplicate RAM compare.
                  lmac_finish_delay <= lmac_finish_wait;
                  if (lmac_finish_delay && lmac_crc_ready) lmac_finish_sent <= 1;
                end
              end
              default:   state <= IDLE;
            endcase
          // Copy completion has its own pin, so ACK/RELEASE may be
          // processed while the shared read bank is pinned. A completion
          // arriving during another command is remembered in the facts;
          // the idle scanner eventually reclaims either eligible bank.
          if (copy_done_local) copy_in_progress[copy_slot] <= 0;
          case (command_state)
            C_IDLE: begin
              if (slot_request_local && slot_ready_local) begin
                op <= slot_op_local;
                index <= slot_index_local;
                slot_ready_local <= 0;
                command_state <= C_MATCH;
              end else begin
                index <= ~index;
              end
            end
            C_MATCH: begin
              // The requester holds its source-registered arguments through
              // done; avoid a redundant 32-bit generation shadow here.
              matched <= held[index] && slot_generation_local == current_generation;
              command_state <= C_APPLY;
            end
            C_APPLY: begin
              slot_code_local <= 0;
              if (!matched) slot_code_local <= 1;
              else
                case (op)
                  0:
                  if (release_requested[index] || (|copy_in_progress)) slot_code_local <= 2;
                  else begin
                    copy_slot <= index;
                    copy_in_progress[index] <= 1;
                  end
                  1: all_results_acked[index] <= 1;
                  2: release_requested[index] <= 1;
                  3: producer_drained[index] <= 1;
                  4:
                  if (!(release_requested[index] && all_results_acked[index] &&
                                         !copy_in_progress[index] && producer_drained[index]))
                    slot_code_local <= 2;
                  default: slot_code_local <= 3;
                endcase
              slot_done_local <= 1;
              command_state   <= matched && op <= 4 ? C_FREE : C_DONE;
            end
            C_FREE: begin
              // Generation was checked before any operation. Background
              // reclamation uses only current source-domain facts. A
              // COPY request coinciding with reclaim is validated later
              // against the advanced generation and is rejected.
              command_state <= C_DONE;
            end
            C_DONE: begin
              slot_ready_local <= 1;
              command_state <= C_IDLE;
            end
            default: command_state <= C_IDLE;
          endcase
        end
      end
    end else begin : legacy
      assign {lmac_accept, lmac_commit, lmac_new, lmac_result_valid, lmac_crc_ready,
                    lmac_result_status, lmac_ready, lmac_quiet, lmac_state} = 0;
      always @(posedge clk) begin
        lmac_owned <= 0;
        lmac_finish_wait <= 0;
        lmac_finish_delay <= 0;
        lmac_finish_sent <= 0;
        observation_duplicate <= 0;
        observation_lmac_failed <= 0;
        observation_mode_denied <= 0;
        observation_expired <= 0;
      end
      assign reclaim = 1'b0;
      assign reclaim_slot = 1'b0;
      // Procedural, not assign: these are regs, and .v files compile as Verilog.
      always @(posedge clk)
        {slot_ready_local, slot_done_local, slot_code_local, held, exhausted, release_requested,
                 all_results_acked, copy_in_progress, producer_drained,
                 generation0, generation1, published, published_slot,
                 copy_slot, retained_consume} <= 0;
      always @(posedge clk)
        {reserve_ready, reserve_done, credit_token, credit_mask, capacity_drops,
                 observation_valid, observation_frame, observation_crc_failed,
                 observation_stopped} <= 0;
      always @(posedge clk) begin
        if (!live) begin
          state <= IDLE;
          count <= 0;
          head <= 0;
          tail <= 0;
          copy_addr <= 0;
          copy_length <= 0;
        end else begin
          // One update owns occupancy. Simultaneous publication/consumption
          // preserves count and moves BOTH pointers; no false empty pulse.
          case ({
            push, pop
          })
            2'b10: count <= count + 1'b1;
            2'b01: count <= count - 1'b1;
            default: begin
            end
          endcase
          if (pop) head <= ~head;
          if (push) tail <= ~tail;
          case (state)
            IDLE:
            if (s_valid && count < 2) begin
              connect_mem[tail] <= s_connect;
              crc32_mem[tail] <= s_crc32;
              length_mem[tail] <= s_length;
              info_mem[tail] <= s_info;
              sample_mem[tail] <= s_sample;
              segment_mem[tail] <= s_segment;
              phase_mem[tail] <= s_phase;
              copy_addr <= 0;
              copy_length <= s_length;
              state <= s_length == 0 ? SEAL : WAIT_BYTE;
            end
            WAIT_BYTE: state <= s_valid ? COPY_BYTE : IDLE;
            COPY_BYTE: begin
              if (!s_valid) state <= IDLE;
              else if ({1'b0, copy_addr} + 12'd1 == {1'b0, copy_length}) state <= SEAL;
              else begin
                copy_addr <= copy_addr + 1'b1;
                state <= WAIT_BYTE;
              end
            end
            SEAL: state <= IDLE;
            default: state <= IDLE;
          endcase
        end
      end
    end
  endgenerate
endmodule
