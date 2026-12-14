// SPDX-License-Identifier: AGPL-3.0-only
// Bounded TIMED_REPLY TX owner and RX/TX joint commit leaf.
//
// This leaf owns two immutable TX candidate slots.  SEC completion, private
// cache completion, PREPARE and PHY take are caller assertions carried with the
// exact candidate identity; this module implements no crypto, nonce bytes, RF
// or IO.  A successful seal permanently advances next_counter.  The 40-bit
// cursor represents the exhausted value 2^39, while candidate counters remain
// legal 39-bit values.
//
// joint_commit is combinational and is never a saved grant.  Its consumer must
// use it on the same edge.  An ACK can only promote the existing lookahead;
// promotion preserves that candidate's ID, counter, SN, sealed and prepared
// state, including an unresolved seal.  A qualified RX decision may commit
// without any TX candidate and therefore produce no response.
module sle_lmac_tx_commit #(
    parameter integer ID_WIDTH = 256,
    parameter integer CONTEXT_COUNT = 1,
    parameter RESIDENT_ERASE=0,
    parameter integer BRAM_CONTEXT = 0,
    parameter integer SECURITY_COUNTERS = 1,
    parameter integer CHECK_DUPLICATE_IN_HW = 1
) (
    input wire clk,
    input wire reset,

    input wire install_valid,
    input wire [ID_WIDTH-1:0] install_context,
    input wire [39:0] install_counter,
    input wire install_sn,
    input wire live_valid,
    input wire [ID_WIDTH-1:0] live_context,
    input wire cancel,
    input wire freeze,
    output wire install_ready,
    output wire install_accept,
    output wire install_reject,

    input wire reserve_valid,
    input wire [ID_WIDTH-1:0] reserve_id,
    input wire [ID_WIDTH-1:0] reserve_context,
    output wire reserve_ready,
    output wire reserve_accept,
    output wire reserve_reject,
    output wire reserve_slot,
    output wire [38:0] reserve_counter,
    output wire reserve_sn,

    input wire seal_valid,
    input wire [ID_WIDTH-1:0] seal_id,
    input wire [ID_WIDTH-1:0] seal_context,
    input wire [38:0] seal_counter,
    input wire seal_success,
    output wire seal_accept,
    output wire seal_reject,

    input wire prepare_valid,
    input wire [ID_WIDTH-1:0] prepare_id,
    input wire [ID_WIDTH-1:0] prepare_context,
    output wire prepare_accept,
    output wire prepare_reject,

    input wire take_valid,
    input wire [ID_WIDTH-1:0] take_id,
    input wire [ID_WIDTH-1:0] take_context,
    output wire take_accept,
    output wire take_reject,

    input wire joint_request,
    input wire rx_decision_valid,
    input wire final_allow,
    input wire peer_nesn,
    input wire snapshot_current_valid,
    input wire [ID_WIDTH-1:0] snapshot_current_id,
    input wire [ID_WIDTH-1:0] joint_context,
    output wire joint_commit,
    output wire joint_reject,
    output wire joint_current_acked,
    output wire joint_response,
    output wire joint_selected_valid,
    output wire joint_selected_is_lookahead,
    output wire [ID_WIDTH-1:0] joint_selected_id,
    output wire [38:0] joint_selected_counter,
    output wire joint_selected_sn,

    output wire installed,
    output wire quarantined,
    output wire exhausted,
    output wire [ID_WIDTH-1:0] context_id,
    output wire [39:0] next_counter,
    output wire tx_sn,

    output wire current_valid,
    output wire [ID_WIDTH-1:0] current_id,
    output wire [ID_WIDTH-1:0] current_context,
    output wire [38:0] current_counter,
    output wire current_sn,
    output wire current_sealed,
    output wire current_prepared,
    output wire current_taken,

    output wire lookahead_valid,
    output wire [ID_WIDTH-1:0] lookahead_id,
    output wire [ID_WIDTH-1:0] lookahead_context,
    output wire [38:0] lookahead_counter,
    output wire lookahead_sn,
    output wire lookahead_sealed,
    output wire lookahead_prepared,
    output wire lookahead_taken,

    // Optional connection metadata banks, disabled in existing compositions.
    // The coordinator asserts idle only after EVENT, SEC/cache writes, PHY take
    // CDC and result publication drain. Cache bytes and RX/SEC state must switch
    // on this same accepting edge. Keep the outgoing live_context until the
    // edge, then bind the selected context before the next edge. This is not a
    // public restore interface: only internally saved state can be reactivated.
    input wire erase_valid,
    input wire [2:0] erase_slot,
    input wire context_switch_valid,
    input wire context_switch_idle,
    input wire [2:0] context_switch_slot,
    output wire context_switch_ready,
    output wire context_switch_accept,
    output wire context_switch_reject,
    output wire [2:0] context_slot,
    // Local readiness before the shared executor drain/peer grant.
    output wire context_switch_eligible
);
  localparam [38:0] MAX_COUNTER = {39{1'b1}};
  localparam [39:0] EXHAUSTED_COUNTER = {1'b1, 39'd0};

  reg installed_r, quarantined_r;
  reg [ID_WIDTH-1:0] context_r;
  reg [39:0] next_counter_r;
  reg tx_sn_r;

  // Candidate identity/counter metadata lives in two physical slots; head_r
  // names the current one. Promotion flips head_r instead of copying the wide
  // metadata, so same-edge joint_commit never enables a wide register.
  reg head_r;
  // A slot is published only under live_binding with reserve_context ==
  // live_context == context_r, and context_r is frozen once installed_r,
  // so every valid slot's context is context_r: no per-slot copy is kept.
  reg [ID_WIDTH-1:0] slot_id_r[0:1];
  reg [38:0] slot_counter_r[0:1];

  reg current_valid_r;
  wire [ID_WIDTH-1:0] current_id_r = slot_id_r[head_r];
  wire [38:0] current_counter_r = SECURITY_COUNTERS ? slot_counter_r[head_r] : 39'd0;
  reg current_sn_r, current_sealed_r, current_prepared_r, current_taken_r;

  reg lookahead_valid_r;
  wire [ID_WIDTH-1:0] lookahead_id_r = slot_id_r[!head_r];
  wire [38:0] lookahead_counter_r = SECURITY_COUNTERS ? slot_counter_r[!head_r] : 39'd0;
  reg lookahead_sn_r, lookahead_sealed_r, lookahead_prepared_r, lookahead_taken_r;

  // Save physical slot order as well as logical publication flags: the sibling
  // wire-cache uses these slot numbers. Quarantined state cannot be switched.
  localparam BASE_BITS  = 3 * ID_WIDTH + 13;
  localparam SAVED_BITS = BASE_BITS + (SECURITY_COUNTERS ? 118 : 0);
  wire [BASE_BITS-1:0] base_state = {
    installed_r,
    context_r,
    slot_id_r[0],
    slot_id_r[1],
    tx_sn_r,
    head_r,
    current_valid_r,
    current_sn_r,
    current_sealed_r,
    current_prepared_r,
    current_taken_r,
    lookahead_valid_r,
    lookahead_sn_r,
    lookahead_sealed_r,
    lookahead_prepared_r,
    lookahead_taken_r
  };
  wire [SAVED_BITS-1:0] current_state, saved_state;
  wire [BASE_BITS-1:0] restored_base;
  wire [39:0] restored_next;
  wire [38:0] restored_first, restored_second;
  if (SECURITY_COUNTERS) begin : counter_state
    assign current_state = {base_state, next_counter_r, slot_counter_r[0], slot_counter_r[1]};
    assign {restored_base, restored_next, restored_first, restored_second} = saved_state;
  end else begin : plain_state
    assign current_state = base_state;
    assign restored_base = saved_state;
    assign {restored_next, restored_first, restored_second} = 0;
  end
  wire clear_slot = RESIDENT_ERASE && erase_valid;
  wire clear_active = clear_slot && erase_slot == context_slot;
  wire switch_request = CONTEXT_COUNT > 1 && context_switch_valid;
  wire switch_idle = CONTEXT_COUNT > 1 && context_switch_idle;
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
      (* ram_style = "block" *) reg [SAVED_BITS-1:0] saved_ram[0:CONTEXT_COUNT-1];
      reg [SAVED_BITS-1:0] saved_q;

      assign context_slot = selected;
      assign switch_pending = sw_state == SW_LOAD;
      assign saved_state = slot_initialized[sw_target] ? saved_q : {SAVED_BITS{1'b0}};
      wire [2:0] write_slot = clear_slot ? erase_slot : selected;
      always @(posedge clk) begin
        if (clear_slot || switch_start)
          saved_ram[write_slot] <= clear_slot ? {SAVED_BITS{1'b0}} : current_state;
        if (switch_start && !clear_slot)
          saved_q <= saved_ram[context_switch_slot[SLOT_WIDTH-1:0]];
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
          else if (install_accept) begin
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
      assign context_slot = 0;
      assign duplicate_context = 0;
    end
  endgenerate

  wire active = installed_r && !quarantined_r;
  // Grouped equality keeps the live binding a shallow LUT tree rather than a
  // full-width carry chain ahead of freeze_fault.
  localparam LIVE_GROUPS = (ID_WIDTH + 7) / 8;
  (* keep="true" *) wire [LIVE_GROUPS-1:0] live_equal;
  genvar lg;
  generate
    for (lg = 0; lg < LIVE_GROUPS; lg = lg + 1) begin : live_group
      localparam BITS = (ID_WIDTH - lg * 8 < 8) ? ID_WIDTH - lg * 8 : 8;
      assign live_equal[lg] = live_context[lg*8+:BITS] == context_r[lg*8+:BITS];
    end
  endgenerate
  wire live_context_equal = &live_equal;
  wire live_binding = active && live_valid && live_context_equal;
  wire live_loss = installed_r && (!live_valid || !live_context_equal);
  wire freeze_fault = reset || cancel || freeze || live_loss;
  wire exhausted_i = next_counter_r == EXHAUSTED_COUNTER;

  wire mutation_valid = install_valid || reserve_valid || seal_valid || prepare_valid || take_valid;
  wire command_collision =
        (install_valid && (reserve_valid || seal_valid || prepare_valid || take_valid)) ||
        (reserve_valid && (seal_valid || prepare_valid || take_valid)) ||
        (seal_valid && (prepare_valid || take_valid)) || (prepare_valid && take_valid);
  wire joint_mutation_conflict = (joint_request && mutation_valid) || command_collision || switch_busy;

  // An unfinished seal still owns a counter/cache write and cannot migrate.
  // Idle is an upstream drain assertion, not inferred from absence of a pulse.
  wire switch_grant = switch_idle && context_switch_eligible;
  assign context_switch_ready = !switch_pending && switch_grant;
  assign context_switch_eligible = CONTEXT_COUNT > 1 && !freeze_fault && !quarantined_r &&
        (!installed_r || live_binding) && !mutation_valid && !joint_request &&
        (!current_valid_r || current_sealed_r) &&
        (!lookahead_valid_r || lookahead_sealed_r) && (switch_pending || (context_switch_slot < CONTEXT_COUNT && context_switch_slot != context_slot));
  assign context_switch_accept = BRAM_CONTEXT ? switch_pending && switch_grant : switch_start;
  assign context_switch_reject = switch_busy && !switch_grant;

  wire reserve_slot_i = !current_valid_r;
  wire reserve_counter_ok = !exhausted_i;
  wire reserve_context_ok = live_binding && reserve_context == live_context;
  wire reserve_unique = (!current_valid_r || reserve_id != current_id_r) &&
        (!lookahead_valid_r || reserve_id != lookahead_id_r);
  // Ready must not depend on reserve_valid: the SEC adapter may wait for
  // owner admission before opening its private cache. Other mutations
  // withdraw readiness; with reserve_valid high this is the same collision
  // rule used by the accepted reservation.
  wire reserve_space = active && !freeze_fault && !joint_request && !switch_busy &&
        !install_valid && !seal_valid && !prepare_valid && !take_valid &&
        !((current_valid_r && !current_sealed_r) || (lookahead_valid_r && !lookahead_sealed_r)) &&
        (!current_valid_r || !lookahead_valid_r) && reserve_counter_ok;
  wire reserve_accept_i = reserve_valid && reserve_space && reserve_context_ok && reserve_unique;

  wire current_seal_match = current_valid_r && !current_sealed_r && seal_id == current_id_r &&
        seal_counter == current_counter_r;
  wire lookahead_seal_match = lookahead_valid_r && !lookahead_sealed_r &&
        seal_id == lookahead_id_r && seal_counter == lookahead_counter_r;
  wire seal_exact = active && !freeze_fault && !joint_mutation_conflict && !joint_request &&
        live_binding && seal_success && seal_context == live_context &&
        (current_seal_match || lookahead_seal_match);
  wire seal_accept_i = seal_valid && seal_exact;

  wire current_prepare_match = current_valid_r && prepare_id == current_id_r;
  wire lookahead_prepare_match = lookahead_valid_r && prepare_id == lookahead_id_r;
  wire prepare_exact = active && !freeze_fault && !joint_mutation_conflict && !joint_request &&
        live_binding && prepare_context == live_context &&
        ((current_prepare_match && current_sealed_r) ||
         (lookahead_prepare_match && lookahead_sealed_r));
  wire prepare_accept_i = prepare_valid && prepare_exact;

  wire take_exact = active && !freeze_fault && !joint_mutation_conflict && !joint_request &&
        live_binding && take_context == live_context && current_valid_r &&
        current_id_r == take_id && current_sealed_r && current_prepared_r;
  wire take_accept_i = take_valid && take_exact;

  wire snapshot_match = snapshot_current_valid == current_valid_r &&
        (!snapshot_current_valid || snapshot_current_id == current_id_r);
  wire ack_requested = current_valid_r && (peer_nesn != current_sn_r);
  wire ack_qualified = !ack_requested || current_taken_r;
  wire joint_qualified = active && !freeze_fault && !joint_mutation_conflict && joint_request &&
        rx_decision_valid && final_allow && live_binding && joint_context == live_context &&
        snapshot_match && ack_qualified;

  wire response_from_current = !ack_requested && current_valid_r && current_prepared_r;
  wire response_from_next = ack_requested && lookahead_valid_r && lookahead_prepared_r;
  wire selected_valid_i = joint_qualified && (response_from_current || response_from_next);

  wire install_ready_i;
  assign install_ready_i = ((!reset) && (!installed_r) && (!freeze_fault) && (!joint_request) &&
                              (!command_collision) && !switch_busy &&
                              !duplicate_context &&
                              live_valid && (install_context == live_context
                              ) && (!SECURITY_COUNTERS || install_counter <= EXHAUSTED_COUNTER));
  assign install_ready = install_ready_i;
  assign install_accept = install_valid && install_ready;
  assign install_reject = install_valid && !install_accept;

  assign reserve_ready = reserve_space && reserve_context_ok && reserve_unique;
  assign reserve_accept = reserve_accept_i;
  assign reserve_reject = reserve_valid && !reserve_accept_i;
  assign reserve_slot = !reserve_slot_i;
  assign reserve_counter = SECURITY_COUNTERS && reserve_counter_ok ? next_counter_r[38:0] : 39'd0;
  assign reserve_sn = reserve_slot_i ? tx_sn_r : ~tx_sn_r;

  assign seal_accept = seal_accept_i;
  assign seal_reject = seal_valid && !seal_accept_i;
  assign prepare_accept = prepare_accept_i;
  assign prepare_reject = prepare_valid && !prepare_accept_i;
  assign take_accept = take_accept_i;
  assign take_reject = take_valid && !take_accept_i;

  assign joint_commit = joint_request && joint_qualified;
  assign joint_reject = joint_request && !joint_commit;
  assign joint_current_acked = joint_commit && ack_requested;
  assign joint_response = selected_valid_i;
  assign joint_selected_valid = selected_valid_i;
  assign joint_selected_is_lookahead = selected_valid_i && ack_requested;
  assign joint_selected_id = selected_valid_i ?
        (ack_requested ? lookahead_id_r : current_id_r) : {ID_WIDTH{1'b0}};
  assign joint_selected_counter = selected_valid_i ?
        (ack_requested ? lookahead_counter_r : current_counter_r) : 39'd0;
  assign joint_selected_sn = selected_valid_i ? (ack_requested ? lookahead_sn_r : current_sn_r) :
        1'b0;

  assign installed = installed_r;
  assign quarantined = quarantined_r;
  assign exhausted = exhausted_i;
  assign context_id = installed_r ? context_r : {ID_WIDTH{1'b0}};
  assign next_counter = SECURITY_COUNTERS ? next_counter_r : 40'd0;
  assign tx_sn = tx_sn_r;

  // Unpublished slot metadata is prewritten below; publish it only under valid.
  assign current_valid = current_valid_r;
  assign current_id = current_valid_r ? current_id_r : {ID_WIDTH{1'b0}};
  assign current_context = current_valid_r ? context_r : {ID_WIDTH{1'b0}};
  assign current_counter = current_valid_r ? current_counter_r : 39'd0;
  assign current_sn = current_sn_r;
  assign current_sealed = current_sealed_r;
  assign current_prepared = current_prepared_r;
  assign current_taken = current_taken_r;

  assign lookahead_valid = lookahead_valid_r;
  assign lookahead_id = lookahead_valid_r ? lookahead_id_r : {ID_WIDTH{1'b0}};
  assign lookahead_context = lookahead_valid_r ? context_r : {ID_WIDTH{1'b0}};
  assign lookahead_counter = lookahead_valid_r ? lookahead_counter_r : 39'd0;
  assign lookahead_sn = lookahead_sn_r;
  assign lookahead_sealed = lookahead_sealed_r;
  assign lookahead_prepared = lookahead_prepared_r;
  assign lookahead_taken = lookahead_taken_r;

  always @(posedge clk) begin
    if (reset || clear_active) begin
      installed_r <= 1'b0;
      quarantined_r <= 1'b0;
      next_counter_r <= 40'd0;
      tx_sn_r <= 1'b0;
      head_r <= 1'b0;
      current_valid_r <= 1'b0;
      current_sn_r <= 1'b0;
      current_sealed_r <= 1'b0;
      current_prepared_r <= 1'b0;
      current_taken_r <= 1'b0;
      lookahead_valid_r <= 1'b0;
      lookahead_sn_r <= 1'b0;
      lookahead_sealed_r <= 1'b0;
      lookahead_prepared_r <= 1'b0;
      lookahead_taken_r <= 1'b0;
    end else if (context_switch_accept) begin
      installed_r <= restored_base[BASE_BITS-1];
      {tx_sn_r, head_r, current_valid_r, current_sn_r, current_sealed_r, current_prepared_r, current_taken_r,
       lookahead_valid_r, lookahead_sn_r, lookahead_sealed_r, lookahead_prepared_r, lookahead_taken_r}
        <= restored_base[11:0];
      next_counter_r <= restored_next;
    end else if (freeze_fault) begin
      // Security uncertainty never rolls back the allocated cursor.
      quarantined_r <= installed_r;
    end else if (!quarantined_r) begin
      if (install_accept) begin
        installed_r <= 1'b1;
        next_counter_r <= SECURITY_COUNTERS ? install_counter : 40'd0;
        tx_sn_r <= install_sn;
      end else if (joint_commit) begin
        if (ack_requested) begin
          current_valid_r <= lookahead_valid_r;
          current_sn_r <= lookahead_sn_r;
          current_sealed_r <= lookahead_sealed_r;
          current_prepared_r <= lookahead_prepared_r;
          current_taken_r <= lookahead_taken_r;
          lookahead_valid_r <= 1'b0;
          lookahead_sn_r <= 1'b0;
          lookahead_sealed_r <= 1'b0;
          lookahead_prepared_r <= 1'b0;
          lookahead_taken_r <= 1'b0;
          head_r <= !head_r;
          tx_sn_r <= ~tx_sn_r;
        end
      end else if (reserve_accept_i) begin
        if (!current_valid_r) begin
          current_valid_r <= 1'b1;
          current_sn_r <= tx_sn_r;
          current_sealed_r <= 1'b0;
          current_prepared_r <= 1'b0;
          current_taken_r <= 1'b0;
        end else begin
          lookahead_valid_r <= 1'b1;
          lookahead_sn_r <= ~tx_sn_r;
          lookahead_sealed_r <= 1'b0;
          lookahead_prepared_r <= 1'b0;
          lookahead_taken_r <= 1'b0;
        end
      end else if (seal_accept_i) begin
        if (current_seal_match) begin
          current_sealed_r <= 1'b1;
        end else begin
          lookahead_sealed_r <= 1'b1;
        end
        next_counter_r <= SECURITY_COUNTERS ? next_counter_r + 1'b1 : 40'd0;
      end else if (prepare_accept_i) begin
        if (current_prepare_match) current_prepared_r <= 1'b1;
        else lookahead_prepared_r <= 1'b1;
      end else if (take_accept_i) begin
        current_taken_r <= 1'b1;
      end else if (seal_valid && active && !joint_mutation_conflict && !joint_request) begin
        // A failed or mismatched SEC/cache completion is uncertainty.
        quarantined_r <= 1'b1;
      end
    end
  end

  // Non-secret identity/counter metadata of an unpublished slot follows the
  // reservation bus, so the wide enables are the registered valid bits and
  // not same-edge reserve acceptance. Acceptance only publishes valid; a
  // published slot is frozen until it is retired as the old current slot.
  wire [1:0] slot_valid = head_r ?
        {current_valid_r, lookahead_valid_r} : {lookahead_valid_r, current_valid_r};
  integer k;
  always @(posedge clk) begin
    if (reset || clear_active) begin
      context_r <= {ID_WIDTH{1'b0}};
      for (k = 0; k < 2; k = k + 1) begin
        slot_id_r[k] <= {ID_WIDTH{1'b0}};
        slot_counter_r[k] <= 39'd0;
      end
    end else if (context_switch_accept) begin
      {context_r, slot_id_r[0], slot_id_r[1]} <= restored_base[12+:3*ID_WIDTH];
      {slot_counter_r[0], slot_counter_r[1]}  <= {restored_first, restored_second};
    end else begin
      // context_r is read only under installed_r; until then it follows
      // install_context, so installation only sets installed_r.
      if (!installed_r) context_r <= install_context;
      for (k = 0; k < 2; k = k + 1)
      if (!slot_valid[k]) begin
        slot_id_r[k] <= reserve_id;
        slot_counter_r[k] <= next_counter_r[38:0];
      end
    end
  end
endmodule
