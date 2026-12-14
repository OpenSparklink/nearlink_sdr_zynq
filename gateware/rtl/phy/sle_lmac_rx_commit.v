// SPDX-License-Identifier: AGPL-3.0-only
// Single-clock RX owner: exact private wire comparison and atomic publication.
// Opaque context/protocol/operation IDs must bind the complete agreed identity;
// operation IDs cannot be reused while any old reference may exist. Protocol
// identity excludes only explicitly permitted mutable header fields, not payload.
// SEC verdict is an externally authenticated result bound to this operation.
// plain_take/last observe ACTUAL writes into the reserved private plaintext slot,
// not an assertion that an asynchronous copy will eventually complete.
// delivery_valid is the publication barrier for those external plaintext slots.
// Their data/zeroization/access fences remain IO-owned; settled must certify them.
// Wire RAM is exclusively owned here, never exposed to IO. A new commit swaps
// the private and previous wire banks; a duplicate neither publishes nor advances.
// No TX ACK state, nonce construction, RF grant, CDC or recovery is implemented.
// MIC_BYTES=0 supports nonempty LMAC plaintext: finish_status attests CRC/identity,
// not authentication. The default protected path retains its MIC failure policy.
// Reset may only follow global ownership reconciliation. Install is once per
// bank; the default configuration has one bank.
module sle_lmac_rx_commit #(
    parameter ID_WIDTH = 256,
    parameter CAPACITY = 251,
    parameter MIC_BYTES = 4,
    // Plaintext IO may write its private bank on the same edge as wire input.
    // Publication still requires the later CRC verdict and joint commit.
    parameter PLAIN_EARLY_COPY = 0,
    parameter RUNTIME_SECURITY = 0,
    parameter integer CONTEXT_COUNT = 1,
    parameter HISTORY_ERASE = 0,
    parameter RESIDENT_ERASE=0,
    parameter integer BRAM_CONTEXT = 0,
    parameter integer SECURITY_COUNTERS = 1,
    parameter integer CHECK_DUPLICATE_IN_HW = 1
) (
    input wire clk,
    reset,
    freeze,
    cancel,
    input wire history_write_zero,
    input wire [11:0] history_address,
    input wire security_enabled,
    output wire plain_duplicate,
    input wire install_valid,
    output wire install_ready,
    input wire [ID_WIDTH-1:0] install_context,
    input wire [39:0] install_counter,
    input wire install_sn,
    input wire live_valid,
    input wire [ID_WIDTH-1:0] live_context,
    output reg quarantined,
    output wire [39:0] next_counter,
    output reg expected_sn,
    output reg previous_valid,
    input wire begin_valid,
    output wire begin_ready,
    output wire begin_accept,
    output reg reject,
    input wire [ID_WIDTH-1:0] operation_id,
    protocol_id,
    input wire [10:0] wire_length,
    input wire peer_sn,
    input wire result_reserved,
    delivery_reserved,
    delivery_slot,
    input wire wire_valid,
    input wire [7:0] wire_data,
    input wire [10:0] wire_index,
    input wire finish_valid,
    output wire finish_ready,
    input wire [ID_WIDTH-1:0] finish_id,
    finish_context,
    input wire [38:0] finish_counter,
    input wire finish_previous,
    input wire [1:0] finish_status,
    output wire [38:0] operation_counter,
    output wire operation_previous,
    input wire plain_take,
    plain_last,
    output wire decision_valid,
    output wire decision_new,
    input wire commit,
    output reg result_valid,
    output reg [1:0] result_status,
    output reg [ID_WIDTH-1:0] result_id,
    input wire result_release,
    private_settled,
    output reg [1:0] delivery_valid,
    output wire [2*ID_WIDTH-1:0] delivery_ids,
    output wire [21:0] delivery_lengths,
    input wire consume_valid,
    consume_slot,
    access_settled,
    input wire [ID_WIDTH-1:0] consume_id,
    // The caller must drain the RX copy, SEC and cross-clock paths before
    // asserting idle. Keep the outgoing live binding through the accepting
    // edge; the incoming binding must be visible before the following edge.
    output wire mic_blocked,
    input wire erase_valid,
    input wire [2:0] erase_slot,
    input wire context_switch_valid,
    input wire context_switch_idle,
    input wire [2:0] context_switch_slot,
    output wire context_switch_ready,
    output wire context_switch_accept,
    output wire context_switch_reject,
    output wire [2:0] context_slot
);
  localparam AW = CAPACITY + MIC_BYTES > 1 ? $clog2(CAPACITY + MIC_BYTES) : 1, BANK_BYTES = 1 << AW;
  localparam [39:0] EXHAUSTED = 40'h8000000000;
  localparam ADDR_WIDTH = AW + 1 + $clog2(CONTEXT_COUNT);
  (* ram_style="block" *) reg [7:0] wire_ram[0:2*BANK_BYTES*CONTEXT_COUNT-1];
  reg secure_hold, previous_plain, operation_plain;
  reg start_control_match, previous_start_control;
  wire secure_mode = RUNTIME_SECURITY ? secure_hold : MIC_BYTES != 0;
  reg installed, active, finished, duplicate, bad, slot;
  reg previous_bank, work_bank, previous_sn;
  reg [ID_WIDTH-1:0] context_hold, id_hold, protocol_hold, previous_protocol;
  reg [ID_WIDTH-1:0] delivery_id[0:1];
  reg [10:0] length_hold, previous_length, wire_count, plain_count;
  reg [10:0] delivery_length[0:1];
  reg [1:0] auth_status;
  reg compare_pending;
  reg [7:0] compare_data, compare_read;
  // Each connection keeps a previous/work RAM pair. Only the metadata swaps
  // on the accepting edge; staged bytes and published delivery slots never
  // move between connections.
  localparam BASE_BITS  = 2 * ID_WIDTH + 19;
  localparam SAVED_BITS = BASE_BITS + (SECURITY_COUNTERS ? 40 : 0);
  wire [BASE_BITS-1:0] base_state = {
    installed,
    context_hold,
    secure_hold,
    expected_sn,
    previous_valid,
    previous_bank,
    previous_sn,
    previous_protocol,
    previous_length,
    previous_plain,
    previous_start_control
  };
  wire [SAVED_BITS-1:0] current_state, saved_state;
  wire [BASE_BITS-1:0] restored_base;
  wire [39:0] restored_next;
  wire restore_empty;
  wire [2:0] restore_slot;
  if (SECURITY_COUNTERS) begin : counter_state
    assign current_state = {base_state, next_counter};
    assign {restored_base, restored_next} = saved_state;
  end else begin : plain_state
    assign current_state = base_state;
    assign restored_base = saved_state;
    assign restored_next = 0;
  end
  wire clear_slot = RESIDENT_ERASE && erase_valid;
  reg [CONTEXT_COUNT-1:0] mic_fault;
  wire retained_mic_fault = RESIDENT_ERASE && mic_fault[context_slot];
  assign mic_blocked = retained_mic_fault;
  always @(posedge clk)
    if (reset) mic_fault <= 0;
    else if (clear_slot) mic_fault[erase_slot] <= 0;
    else if (finish_valid && finish_ready && finish_status == 1) mic_fault[context_slot] <= 1;
  wire clear_active = clear_slot && erase_slot == context_slot;
  wire switch_request = CONTEXT_COUNT > 1 && context_switch_valid;
  wire accept_install = install_valid && install_ready && (!SECURITY_COUNTERS || install_counter <= EXHAUSTED);
  wire duplicate_context, switch_pending;
  wire switch_start = switch_request && context_switch_ready;
  wire switch_busy = switch_request || switch_pending;
  generate
    if (CONTEXT_COUNT < 1 || CONTEXT_COUNT > 8) begin : invalid_context_count
      initial $error("CONTEXT_COUNT must be in 1..8");
    end
    if (BRAM_CONTEXT && CONTEXT_COUNT > 1) begin : block_context
      localparam SLOT_WIDTH = $clog2(CONTEXT_COUNT);
      localparam SW_IDLE = 1'b0, SW_LOAD = 1'b1;
      reg sw_state;
      reg [SLOT_WIDTH-1:0] selected, sw_target;
      reg [CONTEXT_COUNT-1:0] slot_initialized;
      reg target_initialized;
      (* ram_style = "block" *) reg [SAVED_BITS-1:0] saved_ram[0:CONTEXT_COUNT-1];
      reg [SAVED_BITS-1:0] saved_q;

      assign context_slot = selected;
      assign switch_pending = sw_state == SW_LOAD;
      assign saved_state = saved_q;
      assign restore_empty = !target_initialized;
      assign restore_slot = sw_target;
      wire [2:0] write_slot = clear_slot ? erase_slot : selected;
      always @(posedge clk) begin
        if (clear_slot || switch_start)
          saved_ram[write_slot] <= clear_slot ? {SAVED_BITS{1'b0}} : current_state;
        if (switch_start) begin
          saved_q <= saved_ram[context_switch_slot[SLOT_WIDTH-1:0]];
          target_initialized <= slot_initialized[context_switch_slot[SLOT_WIDTH-1:0]];
        end else if (clear_slot && erase_slot == sw_target) target_initialized <= 0;
      end
      always @(posedge clk) begin
        if (reset) begin
          sw_state <= SW_IDLE;
          selected <= 0;
          slot_initialized <= 0;
        end else if (clear_slot) slot_initialized[erase_slot] <= 0;
        else if (switch_start) begin
          sw_state <= SW_LOAD;
          sw_target <= context_switch_slot[SLOT_WIDTH-1:0];
          slot_initialized[selected] <= 1'b1;
        end else if (switch_pending) begin
          sw_state <= SW_IDLE;
          if (context_switch_accept) selected <= sw_target;
        end
      end
      if (CHECK_DUPLICATE_IN_HW) begin : directory
        reg [ID_WIDTH-1:0] connection[0:CONTEXT_COUNT-1];
        reg [CONTEXT_COUNT-1:0] occupied;
        always @(posedge clk) begin
          if (reset) occupied <= 0;
          else if (accept_install) begin
            occupied[selected]   <= 1'b1;
            connection[selected] <= install_context;
          end
        end
        wire [CONTEXT_COUNT-1:0] duplicate;
        genvar i;
        for (i = 0; i < CONTEXT_COUNT; i = i + 1) begin : identity
          assign duplicate[i] = occupied[i] && i != selected && connection[i] == install_context;
        end
        assign duplicate_context = |duplicate;
      end else assign duplicate_context = 1'b0;
    end else if (CONTEXT_COUNT > 1) begin : context_bank
      localparam SLOT_WIDTH = $clog2(CONTEXT_COUNT);
      reg [SAVED_BITS-1:0] saved[0:CONTEXT_COUNT-1];
      reg [SLOT_WIDTH-1:0] selected;
      wire [CONTEXT_COUNT-1:0] duplicate;
      integer bank;
      genvar i;
      for (i = 0; i < CONTEXT_COUNT; i = i + 1) begin : identity
        assign duplicate[i] = i != selected && saved[i][SAVED_BITS-1] &&
              saved[i][SAVED_BITS-2-:ID_WIDTH] == install_context;
      end
      assign duplicate_context = CHECK_DUPLICATE_IN_HW ? |duplicate : 1'b0;
      assign switch_pending = 1'b0;
      assign saved_state = saved[context_switch_slot[SLOT_WIDTH-1:0]];
      assign restore_empty = 1'b0;
      assign restore_slot = context_switch_slot;
      assign context_slot = selected;
      always @(posedge clk) begin
        if (reset) begin
          for (bank = 0; bank < CONTEXT_COUNT; bank = bank + 1) saved[bank] <= 0;
          selected <= 0;
        end else if (context_switch_accept) begin
          saved[selected] <= current_state;
          selected <= context_switch_slot[SLOT_WIDTH-1:0];
        end
      end
    end else begin : single_context
      assign switch_pending = 1'b0;
      assign saved_state = 0;
      assign restore_empty = 1'b0;
      assign restore_slot = 0;
      assign context_slot = 0;
      assign duplicate_context = 0;
    end
  endgenerate
  // Only the exact last plaintext security-start control may repeat across
  // activation. The existing previous-wire RAM comparison still verifies
  // every byte/protocol/SN before committing the duplicate.
  wire plain_retry_offer = RUNTIME_SECURITY && secure_mode && previous_plain && previous_valid &&
        peer_sn != expected_sn && wire_length == 3 && previous_length == 3 &&
        previous_protocol[1:0] == 0 && previous_start_control;
  assign plain_duplicate = active || result_valid ? operation_plain : plain_retry_offer;
  wire [10:0] mic_length = secure_mode && !(active ? operation_plain : plain_retry_offer) ? MIC_BYTES : 0;
  wire early_copy = PLAIN_EARLY_COPY && !secure_mode;
  // Keep the complete live comparison combinational on the committing edge.
  // Bounded groups prevent synthesis from mapping the 256-bit equality into
  // one long carry chain on every publication enable. No stored permission
  // or reduced/hash identity may replace this same-edge full-width witness.
  localparam CONTEXT_GROUPS = (ID_WIDTH + 7) / 8;
  (* keep="true" *) wire [CONTEXT_GROUPS-1:0] context_equal;
  genvar g;
  generate
    for (g = 0; g < CONTEXT_GROUPS; g = g + 1) begin : live_context_group
      localparam BITS = (ID_WIDTH - g * 8 < 8) ? ID_WIDTH - g * 8 : 8;
      assign context_equal[g] = live_context[g*8+:BITS] == context_hold[g*8+:BITS];
    end
  endgenerate
  wire context_matches = &context_equal;
  wire owner_ok = installed && !quarantined && live_valid && context_matches;
  wire stopped = reset || freeze || cancel || !owner_ok;
  wire [10:0] payload_length = length_hold - mic_length;
  // Select between completed comparisons on the commit edge. Both byte
  // counts use the same 11-bit arithmetic as payload_length.
  wire plain_eq = plain_count == length_hold;
  wire secure_eq = plain_count + 11'd4 == length_hold;
  wire payload_complete = mic_length[2] ? secure_eq : plain_eq;
  wire ordered_byte = active && !stopped && !finished && wire_valid && wire_index == wire_count &&
        wire_count < length_hold;
  wire [ADDR_WIDTH-1:0] write_address, read_address;
  generate
    if (CONTEXT_COUNT > 1) begin : bank_address
      localparam SLOT_WIDTH = $clog2(CONTEXT_COUNT);
      assign write_address = {context_slot[SLOT_WIDTH-1:0], work_bank, wire_index[AW-1:0]};
      assign read_address  = {context_slot[SLOT_WIDTH-1:0], previous_bank, wire_index[AW-1:0]};
    end else begin : single_address
      assign write_address = {work_bank, wire_index[AW-1:0]};
      assign read_address  = {previous_bank, wire_index[AW-1:0]};
    end
  endgenerate
  wire [ADDR_WIDTH-1:0] erase_address = history_address;
  wire erase_byte = HISTORY_ERASE && history_write_zero &&
      history_address < 2*BANK_BYTES*CONTEXT_COUNT;
  always @(posedge clk) begin
    // Share the write port with the secure queue's full-session scrub.
    // Per-delivery reclamation must leave duplicate history intact.
    if (erase_byte || ordered_byte)
      wire_ram[erase_byte ? erase_address : write_address] <= erase_byte ? 8'd0 : wire_data;
    if (erase_byte) compare_read <= 0;
    else if (ordered_byte && duplicate) compare_read <= wire_ram[read_address];
  end
  // A pending prefetch certifies the outgoing owner was drained. Admission
  // stays closed through load. Recheck live binding and all external vetoes
  // on the load edge so a revoke or competing command still wins.
  wire switch_fence = CONTEXT_COUNT > 1 && context_switch_idle &&
        !reset && !freeze && !cancel &&
        (!quarantined || retained_mic_fault) && (!installed || (live_valid && context_matches)) &&
        !(RUNTIME_SECURITY && security_enabled && installed && !secure_hold) &&
        !(BRAM_CONTEXT && (erase_byte || clear_slot)) &&
        !install_valid && !begin_valid && !consume_valid;
  wire switch_drained = !active && !compare_pending && !result_valid && delivery_valid == 0;
  wire switch_target_valid = context_switch_slot < CONTEXT_COUNT && context_switch_slot != context_slot;
  assign context_switch_ready = !switch_pending && switch_fence && switch_drained && switch_target_valid;
  assign context_switch_accept = BRAM_CONTEXT ? switch_pending && switch_fence : switch_start;
  assign context_switch_reject = switch_busy && !(switch_pending ? switch_fence : context_switch_ready);
  assign install_ready = !reset && !installed && (CONTEXT_COUNT == 1 ||
        (!switch_busy && !freeze && !cancel && live_valid && install_context == live_context &&
         !duplicate_context));
  assign begin_ready = owner_ok && !reset && !freeze && !cancel && !active && !result_valid &&
        !switch_busy;
  assign finish_ready = active && !stopped && !finished;
  assign decision_valid = active && !stopped && finished && auth_status == 0 && !bad &&
        !compare_pending && !wire_valid && !plain_take && wire_count == length_hold &&
        (duplicate || (payload_complete && next_counter < EXHAUSTED));
  assign decision_new = decision_valid && !duplicate;
  assign operation_previous = duplicate;
  // Unpublished slots read zero; their staged metadata is never exposed.
  assign delivery_ids = {
    delivery_valid[1] ? delivery_id[1] : {ID_WIDTH{1'b0}},
    delivery_valid[0] ? delivery_id[0] : {ID_WIDTH{1'b0}}
  };
  assign delivery_lengths = {
    delivery_valid[1] ? delivery_length[1] : 11'd0, delivery_valid[0] ? delivery_length[0] : 11'd0
  };
  wire accept_begin = begin_valid && begin_ready && result_reserved && delivery_reserved &&
        !delivery_valid[delivery_slot] && wire_length > mic_length &&
        wire_length <= CAPACITY + MIC_BYTES &&
        (peer_sn != expected_sn || next_counter < EXHAUSTED) &&
        !(delivery_valid[0] && operation_id == delivery_id[0]) &&
        !(delivery_valid[1] && operation_id == delivery_id[1]);
  assign begin_accept = accept_begin;
  if (SECURITY_COUNTERS) begin : counter_datapath
    // Keep the cursor FF outputs at the arithmetic inputs. Vivado can
    // otherwise duplicate the cursor and put its load mux before DSP CREG.
    (* keep = "true" *)reg  [39:0] next_counter_r;
    reg  [38:0] operation_counter_r;
    (* use_dsp = "yes" *)wire [39:0] incremented_counter;
    (* use_dsp = "yes" *)wire [38:0] begin_counter;
    assign next_counter = next_counter_r;
    assign operation_counter = operation_counter_r;
    assign incremented_counter = next_counter_r + 1'b1;
    // In 39 bits the replicated retry flag adds either zero or minus one.
    assign begin_counter = next_counter_r[38:0] + {39{peer_sn != expected_sn}};
    always @(posedge clk) begin
      // Install and restore load the full cursor. Only a new joint commit
      // advances it, including into the exhausted value.
      if (reset || clear_active || (context_switch_accept && restore_empty)) next_counter_r <= 0;
      else if (context_switch_accept) next_counter_r <= restored_next;
      else if (accept_install) next_counter_r <= install_counter;
      else if (commit && decision_new) next_counter_r <= incremented_counter;
      if (reset || clear_active) operation_counter_r <= 0;
      else if (accept_begin) operation_counter_r <= begin_counter;
    end
  end else begin : no_counter_datapath
    assign next_counter = 0;
    assign operation_counter = 0;
  end
  integer n;
  always @(posedge clk) begin
    if (reset || clear_active) begin
      installed <= 0;
      secure_hold <= 0;
      previous_plain <= 0;
      operation_plain <= 0;
      start_control_match <= 0;
      previous_start_control <= 0;
      active <= 0;
      finished <= 0;
      duplicate <= 0;
      bad <= 0;
      slot <= 0;
      context_hold <= 0;
      id_hold <= 0;
      protocol_hold <= 0;
      previous_protocol <= 0;
      expected_sn <= 0;
      previous_valid <= 0;
      quarantined <= 0;
      previous_bank <= 0;
      work_bank <= 1;
      previous_sn <= 0;
      length_hold <= 0;
      previous_length <= 0;
      wire_count <= 0;
      plain_count <= 0;
      auth_status <= 0;
      compare_pending <= 0;
      compare_data <= 0;
      result_valid <= 0;
      result_status <= 0;
      result_id <= 0;
      delivery_valid <= 0;
      reject <= 0;
      for (n = 0; n < 2; n = n + 1) begin
        delivery_id[n] <= 0;
        delivery_length[n] <= 0;
      end
    end else if (context_switch_accept) begin
      quarantined <= RESIDENT_ERASE && mic_fault[restore_slot];
      {
        installed, context_hold, secure_hold, expected_sn,
        previous_valid, previous_bank, previous_sn, previous_protocol,
        previous_length, previous_plain, previous_start_control
      } <= restore_empty ? {BASE_BITS{1'b0}} : restored_base;
      reject <= 0;
    end else begin
      reject <= (begin_valid && !accept_begin) ||
                (install_valid && (!install_ready || (SECURITY_COUNTERS && install_counter > EXHAUSTED)));
      compare_pending <= 0;
      if (accept_install) begin
        installed <= 1;
        secure_hold <= security_enabled;
        context_hold <= install_context;
        expected_sn <= install_sn;
      end
      if (RUNTIME_SECURITY && security_enabled && installed && !secure_hold &&
                !active && !result_valid)
        secure_hold <= 1;
      if (installed && (!live_valid || !context_matches)) quarantined <= 1;
      // A published slot is not reclaimed by operation-result release.
      // External IO must finish reads AND any required scrub before consume.
      if (consume_valid && access_settled && delivery_valid[consume_slot] &&
                consume_id == delivery_id[consume_slot]) begin
        delivery_valid[consume_slot] <= 0;
        delivery_id[consume_slot] <= 0;
        delivery_length[consume_slot] <= 0;
      end
      if (result_valid && result_release && private_settled) result_valid <= 0;
      if (accept_begin) begin
        active <= 1;
        operation_plain <= plain_retry_offer;
        start_control_match <= wire_length == 3;
        finished <= 0;
        bad <= 0;
        auth_status <= 0;
        duplicate <= peer_sn != expected_sn;
        slot <= delivery_slot;
        id_hold <= operation_id;
        protocol_hold <= protocol_id;
        length_hold <= wire_length;
        // Stage wide metadata now: result_valid is low and the target
        // slot is unpublished, so the commit edge only flips valid bits.
        result_id <= operation_id;
        delivery_id[delivery_slot] <= operation_id;
        delivery_length[delivery_slot] <= wire_length - mic_length;
        wire_count <= 0;
        plain_count <= 0;
        work_bank <= !previous_bank;
        if (peer_sn != expected_sn &&
                    (!previous_valid || peer_sn != previous_sn ||
                     protocol_id != previous_protocol || wire_length != previous_length))
          bad <= 1;
      end else if (active) begin
        if (compare_pending && compare_read != compare_data) bad <= 1;
        if (wire_valid) begin
          if (!ordered_byte) bad <= 1;
          else begin
            wire_count <= wire_count + 1'b1;
            // For a three-byte control, ordered_byte admits indices 0, 1, 2.
            // The wire RAM independently retains every byte for the retry comparison.
            if (wire_data != (wire_count == 0 ? 8'h06 : 8'h00)) start_control_match <= 0;
            if (duplicate) begin
              compare_pending <= 1;
              compare_data <= wire_data;
            end
          end
        end
        if (plain_take) begin
          if ((early_copy ? (!ordered_byte || plain_count != wire_index) :
                         (!finished || auth_status != 0)) || plain_count >= payload_length ||
                        plain_last != (plain_count == payload_length - 1'b1))
            bad <= 1;
          else plain_count <= plain_count + 1'b1;
        end
        if (finish_valid && finish_ready) begin
          finished <= 1;
          auth_status <= finish_status;
          if (finish_id != id_hold || finish_context != context_hold ||
                        finish_counter != operation_counter || finish_previous != duplicate ||
                        wire_count != length_hold || compare_pending)
            bad <= 1;
          if (finish_status == 1) quarantined <= 1;  // explicit MIC failure policy
        end
        if (stopped || (finished && (bad || auth_status != 0))) begin
          active <= 0;
          result_valid <= 1;
          result_status <= 2;
        end else if (commit && decision_valid) begin
          active <= 0;
          result_valid <= 1;
          result_status <= duplicate ? 1 : 0;
          if (!duplicate) begin
            expected_sn <= !expected_sn;
            previous_valid <= 1;
            previous_bank <= work_bank;
            previous_sn <= expected_sn;
            previous_protocol <= protocol_hold;
            previous_length <= length_hold;
            previous_plain <= !secure_mode;
            previous_start_control <= start_control_match;
            delivery_valid[slot] <= 1;
          end
        end
      end
    end
  end
  generate
    if ((MIC_BYTES != 0 && MIC_BYTES != 4) || (PLAIN_EARLY_COPY && MIC_BYTES != 0 && !RUNTIME_SECURITY) || CAPACITY < 1 ||
            CAPACITY + MIC_BYTES > 2047 || ID_WIDTH < 1) begin : invalid_parameters
      initial
        $error(
            "RX commit requires MIC_BYTES=0/4, nonempty payload, wire <=2047, positive ID_WIDTH"
        );
    end
  endgenerate
endmodule
