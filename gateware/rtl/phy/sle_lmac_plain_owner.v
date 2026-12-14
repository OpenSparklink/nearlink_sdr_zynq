// SPDX-License-Identifier: AGPL-3.0-only
// LMAC/SECURE single-clock RX/TX owner composition. This is not a PHY/IO
// adapter or an RF grant. connection_id names a new connection, not a context
// parameter generation. Reset requires global ownership reconciliation.
// IO owns the immutable payload slots and attests actual completed writes.
// RX CRC completion follows the final byte/compare drain. copy_take records
// actual writes into the reserved private slot, after CRC by default or
// with each wire byte under the explicit COPY_WITH_WIRE configuration.
// final_allow is the caller's SAME-EDGE event/context/deadline permission.
// A duplicate must exactly match prior wire bytes and protocol identity.
// HEADER_ARQ adds qualified header-only ACKs (empty A2 or failed body CRC).
// rx_valid must already attest the A2 header CRC and connection/window identity.
// Such ACKs never publish a body or alter RX NESN. MIC_BYTES=4 requires an
// authenticated finish and forbids ACK-on-body-failure; empty A2 remains a
// header-only decision. The default retains the adopted plaintext behavior.
module sle_lmac_plain_owner #(
    parameter integer ID_WIDTH = 64,
    parameter integer CAPACITY = 255,
    parameter COPY_WITH_WIRE = 0,
    parameter HEADER_ARQ = 0,
    // Protected builds reuse these SAME RX/TX owners. Their finish input is
    // the authenticated CCM result; plaintext builds retain CRC-only finish.
    parameter MIC_BYTES = 0,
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
    // Held connection mode, installed once and unchanged until reset.
    input wire history_write_zero,
    input wire [11:0] history_address,
    input wire security_enabled,
    output wire rx_plain_duplicate,
    input wire live_valid,
    input wire [ID_WIDTH-1:0] live_connection,
    input wire install_valid,
    input wire [ID_WIDTH-1:0] install_connection,
    input wire initial_rx_sn,
    initial_tx_sn,
    input wire [38:0] initial_rx_counter,
    initial_tx_counter,
    input wire [1:0] auth_status,
    output wire [38:0] rx_operation_counter,
    output wire rx_operation_previous,
    output wire [39:0] rx_next_counter,
    tx_next_counter,
    output wire install_ready,
    install_accept,
    output wire installed,
    output wire quarantined,
    output wire [63:0] link_state_seq,
    input wire rx_valid,
    output wire rx_ready,
    rx_accept,
    rx_reject,
    input wire [ID_WIDTH-1:0] rx_id,
    rx_protocol,
    input wire [10:0] rx_length,
    input wire rx_empty,
    input wire peer_sn,
    peer_nesn,
    input wire result_reserved,
    delivery_reserved,
    delivery_slot,
    input wire byte_valid,
    input wire [7:0] byte_data,
    input wire [10:0] byte_index,
    input wire crc_valid,
    crc_ok,
    output wire crc_ready,
    input wire copy_take,
    copy_last,
    input wire final_allow,
    output wire decision_valid,
    decision_new,
    expected_sn,
    output wire joint_commit,
    current_acked,
    response_valid,
    output wire selected_is_lookahead,
    selected_sn,
    output wire [ID_WIDTH-1:0] selected_id,
    output wire result_valid,
    output wire [1:0] result_status,
    output wire [ID_WIDTH-1:0] result_id,
    // Immutable commit facts for IO's RESULT formatter, qualified by
    // result_valid && result_link_valid. Selection is only a plan; this
    // snapshot deliberately does not claim a subsequent physical TX take.
    output reg result_link_valid,
    result_new_rx,
    result_duplicate,
    output reg result_rx_nesn,
    result_tx_sn,
    result_ack_valid,
    output wire [ID_WIDTH-1:0] result_acked_id,
    output wire [63:0] result_link_seq,
    input wire result_release,
    private_settled,
    output wire [1:0] delivery_valid,
    output wire [2*ID_WIDTH-1:0] delivery_ids,
    output wire [21:0] delivery_lengths,
    input wire consume_valid,
    consume_slot,
    access_settled,
    input wire [ID_WIDTH-1:0] consume_id,
    input wire reserve_valid,
    input wire [ID_WIDTH-1:0] reserve_id,
    output wire reserve_ready,
    reserve_accept,
    reserve_reject,
    reserve_slot,
    reserve_sn,
    output wire [38:0] reserve_counter,
    input wire seal_valid,
    input wire [ID_WIDTH-1:0] seal_id,
    input wire [38:0] seal_counter,
    input wire seal_success,
    output wire seal_accept,
    seal_reject,
    input wire prepare_valid,
    input wire [ID_WIDTH-1:0] prepare_id,
    output wire prepare_accept,
    prepare_reject,
    input wire take_valid,
    input wire [ID_WIDTH-1:0] take_id,
    output wire take_accept,
    take_reject,
    output wire current_valid,
    current_sn,
    current_prepared,
    current_taken,
    output wire [ID_WIDTH-1:0] current_id,
    output wire lookahead_valid,
    lookahead_sn,
    lookahead_prepared,
    output wire [ID_WIDTH-1:0] lookahead_id,
    // Caller holds outgoing live identity through the accepting edge and
    // supplies the destination identity/mode before the next rising edge.
    // BRAM: valid && ready starts the synchronous read. Keep the executor
    // drained through the following edge, where accept commits the latched
    // target. Loss of a shared safety grant cancels the pending switch.
    output wire mic_blocked,
    input wire erase_valid,
    input wire [2:0] erase_slot,
    input wire context_switch_valid,
    input wire context_switch_idle,
    input wire [2:0] context_switch_slot,
    output wire context_switch_ready,
    output wire context_switch_accept,
    output wire [2:0] context_slot
);
  wire secure_mode = RUNTIME_SECURITY ? security_enabled : MIC_BYTES != 0;
  wire rx_install_ready, tx_install_ready, rx_begin_ready;
  wire clear_slot = RESIDENT_ERASE && erase_valid;
  wire clear_active = clear_slot && erase_slot == context_slot;
  wire rx_quarantined, tx_quarantined, tx_installed;
  wire [38:0] rx_counter;
  wire previous, tx_sn_state;
  assign rx_operation_counter  = rx_counter;
  assign rx_operation_previous = previous;
  wire data_accept, data_decision, data_new, data_result, data_crc_ready;
  wire [1:0] data_status;
  wire [ID_WIDTH-1:0] data_id;
  reg empty_active, empty_result, empty_failed, crc_failed, header_committed, header_aborted;
  reg snapshot_valid, snapshot_current_valid, saved_nesn;
  reg [ID_WIDTH-1:0] empty_id, snapshot_current_id;
  // Both owners install and switch together. An admitted RX holds the installed
  // connection until release; the live input still qualifies every header.
  wire [ID_WIDTH-1:0] installed_connection;
  // The snapshot outlives the commit and any TX promotion until the next RX.
  assign result_acked_id = result_ack_valid ? snapshot_current_id : {ID_WIDTH{1'b0}};
  wire tx_mutation = reserve_valid || seal_valid || prepare_valid || take_valid;
  wire tx_commands_allowed = !snapshot_valid || result_valid;
  wire tx_reserve_ready, tx_reserve_reject, tx_seal_reject, tx_prepare_reject, tx_take_reject;
  assign reserve_ready = tx_commands_allowed && tx_reserve_ready;
  assign reserve_reject = tx_reserve_reject || (reserve_valid && !tx_commands_allowed);
  assign seal_reject = tx_seal_reject || (seal_valid && !tx_commands_allowed);
  assign prepare_reject = tx_prepare_reject || (prepare_valid && !tx_commands_allowed);
  assign take_reject = tx_take_reject || (take_valid && !tx_commands_allowed);

  // An outstanding snapshot prevents a slot switch or a new RX commit.
  assign result_link_seq = result_link_valid ? link_state_seq : 64'd0;
  wire seq_exhausted = &link_state_seq;
  wire tx_switch_eligible;
  wire drained = context_switch_idle && !snapshot_valid && !rx_valid &&
      !install_valid && !tx_mutation && !seq_exhausted;
  wire [63:0] restored_seq;
  wire restore_empty;
  // RX sees TX's local eligibility. Its full grant then gates TX. Raw switch
  // intent goes to both owners so command arbitration cannot feed back from grant.
  wire switch_start = context_switch_valid && context_switch_ready;
  generate
    if (BRAM_CONTEXT && CONTEXT_COUNT > 1) begin : block_sequence
      (* ram_style = "block" *) reg [63:0] saved_seq[0:CONTEXT_COUNT-1];
      reg [63:0] seq_q;
      reg [CONTEXT_COUNT-1:0] initialized;
      reg target_initialized;
      wire [2:0] write_slot = clear_slot ? erase_slot : context_slot;
      always @(posedge clk) begin
        if (clear_slot || switch_start)
          saved_seq[write_slot] <= clear_slot ? 64'd0 : link_state_seq;
        if (switch_start && !clear_slot) begin
          seq_q <= saved_seq[context_switch_slot];
          target_initialized <= initialized[context_switch_slot];
        end
        if (reset) initialized <= 0;
        else if (switch_start) initialized[context_slot] <= 1'b1;
      end
      assign restored_seq  = seq_q;
      assign restore_empty = !target_initialized;
    end else if (CONTEXT_COUNT > 1) begin : sequence_bank
      reg [63:0] saved_seq[0:CONTEXT_COUNT-1];
      integer i;
      assign restored_seq  = saved_seq[context_switch_slot];
      assign restore_empty = 0;
      always @(posedge clk) begin
        if (reset) begin
          for (i = 0; i < CONTEXT_COUNT; i = i + 1) saved_seq[i] <= 0;
        end else if (context_switch_accept) saved_seq[context_slot] <= link_state_seq;
      end
    end else begin : single_sequence
      assign restored_seq  = 0;
      assign restore_empty = 0;
    end
  endgenerate

  // Calculate the next sequence from the current lanes alone. Owner
  // arbitration selects a load or increment only at the register input.
  reg [31:0] seq_low, seq_high;
  (* use_dsp = "yes" *) wire [31:0] next_seq_low, next_seq_high;
  assign next_seq_low = seq_low + 1'b1;
  assign next_seq_high = seq_high + (&seq_low);
  assign link_state_seq = {seq_high, seq_low};
  always @(posedge clk) begin
    if (reset || clear_active || (context_switch_accept && restore_empty)) begin
      seq_low  <= 0;
      seq_high <= 0;
    end else if (context_switch_accept) begin
      {seq_high, seq_low} <= restored_seq;
    end else if (joint_commit) begin
      seq_low  <= next_seq_low;
      seq_high <= next_seq_high;
    end
  end
  assign quarantined   = rx_quarantined || tx_quarantined || seq_exhausted;
  assign install_ready = rx_install_ready && tx_install_ready && !tx_mutation;
  wire tx_install_accept;
  assign installed = tx_installed;
  assign install_accept = tx_install_accept;
  assign rx_ready = rx_begin_ready && tx_installed && !quarantined &&
        !snapshot_valid && !install_valid && !tx_mutation;
  wire empty_offer = HEADER_ARQ && rx_empty && rx_length == 0;
  wire begin_offer = rx_valid && rx_ready && (!HEADER_ARQ || !rx_empty);
  wire empty_accept = rx_valid && rx_ready && empty_offer && result_reserved;
  assign rx_accept = data_accept || empty_accept;
  wire begin_reject;
  assign rx_reject = (rx_valid && !rx_accept) || begin_reject;
  wire header_live = snapshot_valid && live_valid && live_connection == installed_connection &&
        !reset && !freeze && !cancel && !quarantined;
  wire header_decision = HEADER_ARQ && header_live && !header_committed && !header_aborted &&
        (empty_active || (!secure_mode && data_result && crc_failed));
  assign decision_valid = data_decision || header_decision;
  assign decision_new = data_new;
  assign crc_ready = data_crc_ready;
  assign result_valid = empty_result || (data_result &&
        (!HEADER_ARQ || !crc_failed || header_committed || header_aborted));
  assign result_status = empty_result ? (empty_failed ? 2'd2 : 2'd0) : data_status;
  assign result_id = empty_result ? empty_id : data_id;
  wire joint_request = snapshot_valid && decision_valid && final_allow && !quarantined;
  always @(posedge clk) begin
    if (reset) begin
      snapshot_valid <= 0;
      snapshot_current_valid <= 0;
      snapshot_current_id <= 0;
      empty_id <= 0;
      saved_nesn <= 0;
      result_link_valid <= 0;
      result_new_rx <= 0;
      result_duplicate <= 0;
      result_rx_nesn <= 0;
      result_tx_sn <= 0;
      result_ack_valid <= 0;
      empty_active <= 0;
      empty_result <= 0;
      empty_failed <= 0;
      crc_failed <= 0;
      header_committed <= 0;
      header_aborted <= 0;
    end else if (context_switch_accept) begin
      result_link_valid <= 0;
    end else begin
      if (result_valid && result_release && private_settled) begin
        snapshot_valid <= 0;
        empty_result   <= 0;
      end
      if (rx_accept) begin
        snapshot_valid <= 1;
        empty_active <= empty_accept;
        empty_failed <= 0;
        crc_failed <= 0;
        header_committed <= 0;
        header_aborted <= 0;
        result_link_valid <= 0;
        result_new_rx <= 0;
        result_duplicate <= 0;
        result_rx_nesn <= 0;
        result_tx_sn <= 0;
        result_ack_valid <= 0;
        snapshot_current_valid <= current_valid;
        snapshot_current_id <= current_id;
        if (empty_accept) empty_id <= rx_id;
        // A queued but unsent frame cannot be ACKed. Ignore that ACK
        // without dropping an otherwise valid incoming body/header.
        saved_nesn <= HEADER_ARQ && current_valid && !current_taken ? current_sn : peer_nesn;
      end
      if (HEADER_ARQ && !secure_mode && crc_valid && data_crc_ready && !crc_ok) crc_failed <= 1;
      if (HEADER_ARQ && snapshot_valid && !header_live) begin
        header_aborted <= 1;
        if (empty_active) begin
          empty_active <= 0;
          empty_result <= 1;
          empty_failed <= 1;
        end
      end
      if (joint_commit) begin
        if (header_decision) begin
          header_committed <= 1;
          if (empty_active) begin
            empty_active <= 0;
            empty_result <= 1;
          end
        end
        result_link_valid <= 1;
        result_new_rx <= decision_new;
        result_duplicate <= data_decision && !decision_new;
        result_rx_nesn <= expected_sn ^ decision_new;
        result_tx_sn <= tx_sn_state ^ current_acked;
        result_ack_valid <= current_acked;
      end
    end
  end
  sle_lmac_rx_commit #(
      .ID_WIDTH(ID_WIDTH),
      .CAPACITY(CAPACITY - MIC_BYTES),
      .MIC_BYTES(MIC_BYTES),
      .PLAIN_EARLY_COPY(COPY_WITH_WIRE && (MIC_BYTES == 0 || RUNTIME_SECURITY)),
      .RUNTIME_SECURITY(RUNTIME_SECURITY),
      .RESIDENT_ERASE(RESIDENT_ERASE),
      .BRAM_CONTEXT(BRAM_CONTEXT),
      .SECURITY_COUNTERS(SECURITY_COUNTERS),
      .CHECK_DUPLICATE_IN_HW(CHECK_DUPLICATE_IN_HW),
      .CONTEXT_COUNT(CONTEXT_COUNT),
      .HISTORY_ERASE(HISTORY_ERASE)
  ) rx (
      .mic_blocked(mic_blocked),
      .history_write_zero(history_write_zero),
      .history_address(history_address),
      .erase_valid(erase_valid),
      .erase_slot(erase_slot),
      .context_switch_valid(context_switch_valid),
      .context_switch_slot(context_switch_slot),
      .context_switch_idle(drained && tx_switch_eligible),
      .context_switch_ready(context_switch_ready),
      .context_switch_accept(context_switch_accept),
      .context_slot(context_slot),
      .security_enabled(security_enabled),
      .clk(clk),
      .reset(reset),
      .freeze(freeze),
      .cancel(cancel),
      .plain_duplicate(rx_plain_duplicate),
      .install_valid(install_accept),
      .install_ready(rx_install_ready),
      .install_context(install_connection),
      .install_counter({1'b0, initial_rx_counter}),
      .install_sn(initial_rx_sn),
      .live_valid(live_valid),
      .live_context(live_connection),
      .quarantined(rx_quarantined),
      .next_counter(rx_next_counter),
      .expected_sn(expected_sn),
      .previous_valid(),
      .begin_valid(begin_offer),
      .begin_ready(rx_begin_ready),
      .begin_accept(data_accept),
      .reject(begin_reject),
      .operation_id(rx_id),
      .protocol_id(rx_protocol),
      .wire_length(rx_length),
      .peer_sn(peer_sn),
      .result_reserved(result_reserved),
      .delivery_reserved(delivery_reserved),
      .delivery_slot(delivery_slot),
      .wire_valid(byte_valid),
      .wire_data(byte_data),
      .wire_index(byte_index),
      .finish_valid(crc_valid),
      .finish_ready(data_crc_ready),
      // RX stages data_id with operation_id on its accepted begin edge.
      .finish_id(data_id),
      .finish_context(installed_connection),
      .finish_counter(rx_counter),
      .finish_previous(previous),
      .finish_status(!secure_mode ? (crc_ok ? 2'd0 : 2'd2) : auth_status),
      .operation_counter(rx_counter),
      .operation_previous(previous),
      .plain_take(copy_take),
      .plain_last(copy_last),
      .decision_valid(data_decision),
      .decision_new(data_new),
      .commit(joint_commit && data_decision),
      .result_valid(data_result),
      .result_status(data_status),
      .result_id(data_id),
      .result_release(result_release && result_valid),
      .private_settled(private_settled),
      .delivery_valid(delivery_valid),
      .delivery_ids(delivery_ids),
      .delivery_lengths(delivery_lengths),
      .consume_valid(consume_valid),
      .consume_slot(consume_slot),
      .access_settled(access_settled),
      .consume_id(consume_id)
  );
  sle_lmac_tx_commit #(
      .ID_WIDTH(ID_WIDTH),
      .RESIDENT_ERASE(RESIDENT_ERASE),
      .BRAM_CONTEXT(BRAM_CONTEXT),
      .SECURITY_COUNTERS(SECURITY_COUNTERS),
      .CHECK_DUPLICATE_IN_HW(CHECK_DUPLICATE_IN_HW),
      .CONTEXT_COUNT(CONTEXT_COUNT)
  ) tx (
      .erase_valid(erase_valid),
      .erase_slot(erase_slot),
      .context_switch_valid(context_switch_valid),
      .context_switch_slot(context_switch_slot),
      .context_switch_idle(context_switch_ready || (BRAM_CONTEXT && context_switch_accept)),
      .context_switch_eligible(tx_switch_eligible),
      .clk(clk),
      .reset(reset),
      .freeze(!secure_mode && freeze),
      .cancel(cancel),
      // TX rejects simultaneous mutations itself. Gating its INSTALL by
      // reserve_valid would feed reserve_ready back through that request.
      .install_valid(install_valid && rx_install_ready),
      .install_context(install_connection),
      .install_counter({1'b0, initial_tx_counter}),
      .install_sn(initial_tx_sn),
      .install_ready(tx_install_ready),
      .install_accept(tx_install_accept),
      .install_reject(),
      .live_valid(live_valid),
      .live_context(live_connection),
      .reserve_valid(reserve_valid && tx_commands_allowed),
      .reserve_id(reserve_id),
      .reserve_context(live_connection),
      .reserve_ready(tx_reserve_ready),
      .reserve_accept(reserve_accept),
      .reserve_reject(tx_reserve_reject),
      .reserve_slot(reserve_slot),
      .reserve_counter(reserve_counter),
      .reserve_sn(reserve_sn),
      .seal_valid(seal_valid && tx_commands_allowed),
      .seal_id(seal_id),
      .seal_context(live_connection),
      .seal_counter(seal_counter),
      .seal_success(seal_success),
      .seal_accept(seal_accept),
      .seal_reject(tx_seal_reject),
      .prepare_valid(prepare_valid && tx_commands_allowed),
      .prepare_id(prepare_id),
      .prepare_context(live_connection),
      .prepare_accept(prepare_accept),
      .prepare_reject(tx_prepare_reject),
      .take_valid(take_valid && tx_commands_allowed),
      .take_id(take_id),
      .take_context(live_connection),
      .take_accept(take_accept),
      .take_reject(tx_take_reject),
      .joint_request(joint_request),
      .rx_decision_valid(decision_valid),
      .final_allow(final_allow),
      .peer_nesn(saved_nesn),
      .snapshot_current_valid(snapshot_current_valid),
      .snapshot_current_id(snapshot_current_id),
      .joint_context(installed_connection),
      .joint_commit(joint_commit),
      .joint_reject(),
      .joint_current_acked(current_acked),
      .joint_response(response_valid),
      .joint_selected_valid(),
      .joint_selected_is_lookahead(selected_is_lookahead),
      .joint_selected_id(selected_id),
      .joint_selected_counter(),
      .joint_selected_sn(selected_sn),
      .installed(tx_installed),
      .quarantined(tx_quarantined),
      .exhausted(),
      .context_id(installed_connection),
      .next_counter(tx_next_counter),
      .tx_sn(tx_sn_state),
      .current_valid(current_valid),
      .current_id(current_id),
      .current_context(),
      .current_counter(),
      .current_sn(current_sn),
      .current_sealed(),
      .current_prepared(current_prepared),
      .current_taken(current_taken),
      .lookahead_valid(lookahead_valid),
      .lookahead_id(lookahead_id),
      .lookahead_context(),
      .lookahead_counter(),
      .lookahead_sn(lookahead_sn),
      .lookahead_sealed(),
      .lookahead_prepared(lookahead_prepared),
      .lookahead_taken()
  );
endmodule
