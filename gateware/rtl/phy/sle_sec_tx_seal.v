// SPDX-License-Identifier: AGPL-3.0-only
// SECURE TX adapter: existing owner reservation -> single shared CCM client ->
// actual immutable ciphertext/MIC cache -> existing owner seal. This module
// neither owns SN/ACK state nor chooses/advances a packet counter. SECURITY
// supplies key/IV/direction; nonce uses ONLY the accepted owner's 39-bit value.
// Session/epoch/profile are qualified by the caller's live_valid witness;
// live_connection and SECURITY material stay immutable through destroy/drain.
// QUIESCE blocks new jobs; an admitted seal finishes without losing its key,
// nonce, cached bytes or owner references. Abort poisons the owner's context;
// it requires teardown, never a retry with reset counters. Caller presents
// reserve/seal in an owner mutation window and uses actual acceptance edges.
// Persistent result is published only after CCM consume/scrub/lease release.
module sle_sec_tx_seal #(
    parameter RESIDENT_CACHE = 0,
    parameter integer CONTEXT_COUNT = 1,
    parameter integer ID_WIDTH = 64,
    parameter integer CAPACITY = 251
) (
    input wire clk,
    reset,
    input wire live_valid,
    security_installed,
    quiesce,
    destroy,
    input wire [ID_WIDTH-1:0] live_connection,
    input wire [95:0] security_ref,
    input wire [127:0] tx_key,
    input wire [63:0] tx_iv,
    input wire tx_direction,
    input wire job_valid,
    output wire job_ready,
    output reg job_reject,
    input wire [ID_WIDTH-1:0] job_id,
    job_connection,
    input wire [95:0] job_security,
    input wire [10:0] job_length,
    input wire plain_valid,
    output wire plain_ready,
    input wire [7:0] plain_data,
    input wire plain_last,
    output wire result_valid,
    output wire result_failed,
    output wire [ID_WIDTH-1:0] result_id,
    input wire result_ack,
    output wire idle,
    empty,
    output wire owner_cancel,
    output wire reserve_valid,
    output wire [ID_WIDTH-1:0] reserve_id,
    input wire reserve_ready,
    reserve_accept,
    reserve_reject,
    input wire [38:0] reserve_counter,
    output wire seal_valid,
    output wire [ID_WIDTH-1:0] seal_id,
    output wire [38:0] seal_counter,
    input wire seal_accept,
    seal_reject,
    input wire [ID_WIDTH-1:0] current_id,
    lookahead_id,
    input wire current_valid,
    lookahead_valid,
    // Existing private cache reads/retirement; read permission is not RF take.
    input wire read_valid,
    read_slot,
    input wire [ID_WIDTH-1:0] read_id,
    input wire [10:0] read_index,
    output wire read_ready,
    read_out_valid,
    input wire read_out_ready,
    output wire [7:0] read_data,
    input wire retire_valid,
    retire_slot,
    input wire [ID_WIDTH-1:0] retire_id,
    input wire access_settled,
    output wire retire_ready,
    output wire [1:0] bank_valid,
    output wire [2*ID_WIDTH-1:0] bank_ids,
    output wire [21:0] bank_lengths,
    output wire [77:0] bank_counters,
    // Client 1 of sle_sec_shared_ccm; all fields in its CPU/SEC clock domain.
    output wire lease_request,
    lease_release,
    lease_settled,
    output wire [ID_WIDTH-1:0] lease_context,
    input wire granted,
    ccm_quiescent,
    output wire ccm_load,
    ccm_start,
    ccm_finish,
    ccm_in_valid,
    output wire ccm_cancel,
    ccm_consume,
    ccm_out_ready,
    output wire [10:0] ccm_length,
    output wire [ID_WIDTH-1:0] ccm_id,
    output wire [127:0] ccm_key,
    output wire [103:0] ccm_nonce,
    output wire [7:0] ccm_in_data,
    input wire ccm_load_ready,
    ccm_start_ready,
    ccm_finish_ready,
    ccm_in_ready,
    input wire ccm_reject,
    ccm_result_valid,
    ccm_out_valid,
    ccm_out_last,
    input wire [1:0] ccm_status,
    input wire [ID_WIDTH-1:0] ccm_result_id,
    input wire [10:0] ccm_result_length,
    input wire [31:0] ccm_tag,
    input wire [7:0] ccm_out_data,
    input wire erase_write,
    input wire [(CAPACITY > 251 ? 14 : 11):0] erase_address,
    input wire [103:0] candidate_meta,
    output wire [103:0] candidate_restore,
    input wire context_prefetch,
    input wire context_switch_valid,
    context_switch_idle,
    input wire [2:0] context_switch_slot,
    output wire context_switch_ready
);
  reg [ID_WIDTH-1:0] id_hold, connection_hold;
  reg [95:0] security_hold;
  reg [10:0] length_hold, count;
  reg [38:0] counter_hold;
  reg failed, abort_q;
  reg [CONTEXT_COUNT-1:0] failed_slots;
  wire [2:0] cache_selected;
  wire session_failed = failed_slots[cache_selected];
  wire [15:0] action;
  wire busy = action[10];
  wire cache_ready, cache_idle, cache_empty, cache_fault, cache_seal;
  wire [ID_WIDTH-1:0] cache_seal_id, cache_context;
  wire [1:0] current_match, lookahead_match;
  wire cache_retire_ready;
  wire witness = live_valid && security_installed &&
        live_connection == connection_hold && security_ref == security_hold;
  localparam BYTE_BITS = CAPACITY > 251 ? 11 : 8;
  wire [2:0] erase_slot = erase_address[BYTE_BITS+3:BYTE_BITS+1];
  wire bad_last = plain_valid && plain_ready && plain_last != (count + 1'b1 == length_hold);
  // Sample downstream failures before cancel: CCM/cache validity is gated
  // by cancel, and owner rejection depends on the requests themselves.
  // Live revocation still inhibits commands and access on the same edge.
  wire response_fault = reserve_reject || seal_reject || ccm_reject ||
        cache_fault || bad_last || (ccm_result_valid && ccm_status != 0);
  wire stop_job = destroy || !witness || failed;
  wire fault = busy && !action[9] && stop_job;
  wire abort_request = destroy || (busy && !action[9] && stop_job);
  wire abort_edge = abort_request && !abort_q;
  assign owner_cancel = abort_edge;
  assign idle = !busy && cache_idle && !granted;
  // A terminal destroy covers dormant banks even when the selected one is
  // empty. Start the full RAM walk once, independently of job abort edges.
  wire erase_session;
  if (CONTEXT_COUNT > 1) begin : session_erase
    reg destroy_q;
    always @(posedge clk) destroy_q <= !reset && destroy;
    assign erase_session = destroy && !destroy_q;
  end else assign erase_session = 0;
  assign empty = idle && cache_empty && !erase_session;
  assign job_ready = !reset && !busy && cache_idle && bank_valid != 3 &&
        live_valid && security_installed && reserve_ready && !quiesce && !destroy && !session_failed;
  wire job_good = job_id != 0 && job_connection == live_connection &&
        job_security == security_ref && job_length != 0 && job_length <= CAPACITY &&
        !(current_valid && job_id == current_id) && !(lookahead_valid && job_id == lookahead_id);
  wire begin_job = job_valid && job_ready && job_good;
  assign result_valid = !reset && action[9];
  assign result_failed = failed;
  assign result_id = id_hold;
  tx_seal_sle_tx_seal_control control (
      .clk(clk),
      .reset(reset),
      .clk_enable(1'b1),
      .request(begin_job),
      .reserved(reserve_accept),
      .granted(granted),
      .load_ready(ccm_load_ready),
      .start_ready(ccm_start_ready),
      .last_byte(plain_valid && plain_ready && plain_last),
      .finish_ready(ccm_finish_ready),
      .sealed(seal_accept),
      .quiet(ccm_quiescent),
      .cache_idle(cache_idle),
      .acknowledge(result_ack),
      .fault(fault),
      .action(action),
      .ce_out()
  );
  // Preview the offered identity while idle so owner readiness includes
  // uniqueness, available counter and space before accepting the job.
  assign reserve_id = busy ? id_hold : job_id;
  assign reserve_valid = action[0] && cache_ready && reserve_ready && !stop_job;
  assign lease_request = action[1] && !stop_job;
  assign lease_release = action[8] && granted && ccm_quiescent && cache_idle;
  assign lease_settled = cache_idle && action[8];
  assign lease_context = connection_hold;
  assign ccm_load = action[2] && !stop_job;
  assign ccm_start = action[3] && !stop_job;
  assign plain_ready = action[4] && ccm_in_ready && !stop_job;
  // Invalid terminal framing aborts the private operation on this edge.
  assign ccm_in_valid = plain_valid && plain_ready && !bad_last;
  assign ccm_finish = action[5] && !stop_job;
  assign ccm_cancel = abort_edge;
  assign ccm_consume = action[7] && ccm_result_valid;
  assign ccm_length = length_hold;
  assign ccm_id = id_hold;
  assign ccm_key = tx_key;
  assign ccm_nonce = {
    counter_hold[7:0],
    counter_hold[15:8],
    counter_hold[23:16],
    counter_hold[31:24],
    tx_direction,
    counter_hold[38:32],
    tx_iv
  };
  assign ccm_in_data = plain_data;
  assign seal_valid = action[6] && cache_seal && !stop_job;
  assign seal_id = cache_seal_id;
  // Only one reservation can be open. Commit checks this same nonce counter
  // against its independently retained current or lookahead candidate.
  assign seal_counter = counter_hold;
  wire referenced = (current_valid && current_match[retire_slot]) ||
        (lookahead_valid && lookahead_match[retire_slot]);
  assign retire_ready = cache_retire_ready && !referenced;
  sle_lmac_tx_wire_cache #(
      .C(CAPACITY),
      .RESIDENT_CACHE(RESIDENT_CACHE),
      .ID_WIDTH(ID_WIDTH),
      .CONTEXT_COUNT(CONTEXT_COUNT)
  ) cache (
      .erase_write(erase_write),
      .erase_address(erase_address),
      .candidate_meta(candidate_meta),
      .candidate_restore(candidate_restore),
      .context_prefetch(context_prefetch),
      .context_switch_valid(context_switch_valid),
      .context_switch_idle(context_switch_idle && idle && !job_valid && !session_failed && !destroy),
      .context_switch_slot(context_switch_slot),
      .context_switch_ready(context_switch_ready),
      .context_switch_accept(),
      .context_slot(cache_selected),
      // Do not restart scrub after an already-empty cache has supplied the
      // SECURITY drain witness. Owner/CCM cancellation remains unconditional.
      .clk(clk),
      .reset(reset || erase_session),
      .cancel(abort_edge && !cache_empty),
      .freeze(1'b0),
      .live_valid(live_valid && security_installed),
      .live_context(live_connection),
      .begin_valid(reserve_accept),
      .begin_ready(cache_ready),
      .begin_id(id_hold),
      .begin_context(connection_hold),
      .begin_counter(39'd0),
      .begin_length(length_hold),
      .begin_slot(),
      .sec_abort(abort_edge),
      .result_valid(ccm_result_valid),
      .result_status(ccm_status),
      .result_id(ccm_result_id),
      .result_length(ccm_result_length),
      .result_tag(ccm_tag),
      .out_valid(ccm_out_valid),
      .out_ready(ccm_out_ready),
      .out_data(ccm_out_data),
      .out_last(ccm_out_last),
      .seal_valid(cache_seal),
      .seal_ready(seal_accept),
      .seal_slot(),
      .seal_id(cache_seal_id),
      .seal_context(cache_context),
      .seal_counter(),
      .seal_length(),
      .fault(cache_fault),
      .read_valid(read_valid),
      .read_ready(read_ready),
      .read_slot(read_slot),
      .read_id(read_id),
      .read_context(live_connection),
      .read_index(read_index),
      .read_out_valid(read_out_valid),
      .read_out_ready(read_out_ready),
      .read_data(read_data),
      .retire_valid(retire_valid && !referenced),
      .retire_ready(cache_retire_ready),
      .retire_slot(retire_slot),
      .retire_id(retire_id),
      .retire_context(live_connection),
      .access_settled(access_settled),
      .current_id(current_id),
      .lookahead_id(lookahead_id),
      .current_match(current_match),
      .lookahead_match(lookahead_match),
      .current_present(),
      .lookahead_present(),
      .bank_valid(bank_valid),
      .bank_published(),
      .bank_ids(bank_ids),
      .bank_lengths(bank_lengths),
      .bank_counters(bank_counters),
      .idle(cache_idle),
      .empty(cache_empty)
  );
  always @(posedge clk) begin
    if (reset) begin
      id_hold <= 0;
      connection_hold <= 0;
      security_hold <= 0;
      length_hold <= 0;
      count <= 0;
      counter_hold <= 0;
      failed <= 0;
      failed_slots <= 0;
      abort_q <= 0;
      job_reject <= 0;
    end else begin
      abort_q <= abort_request;
      if (RESIDENT_CACHE && erase_write && erase_slot == cache_selected && !busy) begin
        id_hold <= 0;
        connection_hold <= 0;
        security_hold <= 0;
        counter_hold <= 0;
        length_hold <= 0;
      end
      if (destroy) failed_slots <= RESIDENT_CACHE ? 0 : {CONTEXT_COUNT{1'b1}};
      else if (RESIDENT_CACHE && erase_write) failed_slots[erase_slot] <= 0;
      job_reject <= job_valid && job_ready && !job_good;
      if (begin_job) begin
        id_hold <= job_id;
        connection_hold <= job_connection;
        security_hold <= job_security;
        length_hold <= job_length;
        count <= 0;
        failed <= 0;
      end
      if (abort_edge || seal_accept) counter_hold <= 0;
      else if (reserve_accept) counter_hold <= reserve_counter;
      if (plain_valid && plain_ready) count <= count + 1'b1;
      if (fault || (busy && !action[9] && response_fault)) begin
        failed <= 1;
        failed_slots[cache_selected] <= 1;
      end
    end
  end
endmodule
