// SPDX-License-Identifier: AGPL-3.0-only
// One real STREAM_INPUT CCM, two nonpreemptive clients (0 RX, 1 TX).
// Packed buses put client 0 in the least significant slice. Lease is acquired
// BEFORE RX descriptor installation/header; an idle cipher is not a free lease.
// Caller supplies a certified TX total occupancy, including waits/copy/scrub,
// in the same tick domain as now_tick. Unknown/zero/overflow budgets are denied.
// This admission bound is not a proof of caller service or future RX schedules.
// Changing a reserved deadline after granting TX cannot preempt its secret state.
// Context loss/cancel poisons the lease and cancels the cipher. The owner must
// consume its terminal result, reconcile accesses, and explicitly release after
// scrub. Inactive clients see no result/data/ready. Release cannot coincide with
// any new cipher command. Reset requires global ownership reconciliation.
module sle_sec_shared_ccm #(
    parameter ID_WIDTH = 256,
    parameter CAPACITY = 251,
    parameter AES8 = 0,
    parameter FAST_AES = 0,
    parameter PAIRED_BLOCKS = 0,
    // SECURE serialized PREPARE: the caller prevents installing/opening any RX
    // reservation until TX result/clear/release completes. No future deadline
    // is promised in this mode; the normal scheduled-client policy is unchanged.
    parameter EXCLUSIVE_TX_PREPARE = 0,
    // Separate the local business reset from the common AES mailbox reset.
    parameter SEPARATE_AES_RESET = 0,
    parameter SHARED_AES = 0
) (
    // Fast clock request {scrub, next, key, block}; reply {cleared, grant, valid, result}.
    output wire [257:0] ccm_aes_request,
    input wire [130:0] ccm_aes_reply,
    // Ignored in legacy mode, so existing unconnected callers remain valid.
    input wire aes_reset,
    input wire fast_clk,
    input wire clk,
    reset,
    input wire live_valid,
    input wire [ID_WIDTH-1:0] live_context,
    input wire [1:0] lease_request,
    lease_release,
    access_settled,
    input wire [2*ID_WIDTH-1:0] lease_context,
    input wire rx_reserved,
    tx_budget_known,
    time_healthy,
    input wire [63:0] now_tick,
    rx_start,
    tx_total_ticks,
    output wire [1:0] granted,
    quiescent,
    output reg occupied,
    owner,
    poisoned,
    input wire [1:0] load_begin,
    start,
    finish_valid,
    finish_ok,
    input wire [1:0] decrypt,
    in_valid,
    cancel,
    consume,
    out_ready,
    input wire [21:0] length,
    input wire [2*ID_WIDTH-1:0] operation_id,
    input wire [255:0] key,
    input wire [207:0] nonce,
    input wire [63:0] expected_tag,
    input wire [15:0] in_data,
    output wire [1:0] load_ready,
    start_ready,
    finish_ready,
    in_ready,
    output wire [1:0] reject,
    result_valid,
    out_valid,
    out_last,
    output wire [3:0] result_status,
    output wire [2*ID_WIDTH-1:0] result_id,
    output wire [21:0] result_length,
    output wire [63:0] result_tag,
    output wire [15:0] out_data
);
  reg [ID_WIDTH-1:0] context_hold;
  localparam CONTEXT_WORDS = (ID_WIDTH + 15) / 16;
  // Each client's lease is compared on its own and owner selects one bit,
  // keeping owner off the front of a full-width multiplexer.
  (* KEEP="TRUE" *)
  wire [CONTEXT_WORDS-1:0] live_words, lease_words_0, lease_words_1, request_words_0,
        request_words_1;
  genvar w;
  generate
    for (w = 0; w < CONTEXT_WORDS; w = w + 1) begin : context_compare
      localparam BITS = (ID_WIDTH - w * 16 < 16) ? ID_WIDTH - w * 16 : 16;
      assign live_words[w] = live_context[w*16+:BITS] == context_hold[w*16+:BITS];
      assign lease_words_0[w] = lease_context[w*16+:BITS] == context_hold[w*16+:BITS];
      assign lease_words_1[w] = lease_context[ID_WIDTH+w*16+:BITS] == context_hold[w*16+:BITS];
      assign request_words_0[w] = lease_context[w*16+:BITS] == live_context[w*16+:BITS];
      assign request_words_1[w] = lease_context[ID_WIDTH+w*16+:BITS] == live_context[w*16+:BITS];
    end
  endgenerate
  // Live epoch convention: live_context changes only while live_valid is
  // low, and a client's lease context is fixed while it requests or holds
  // the lease. Every full-width comparison is therefore registered and
  // only live_valid revokes on the same edge. While free, the next hold is
  // the live context, so the lease comparison samples the request against
  // it. A stale grant comparison only faults the granted lease next edge.
  wire [1:0] request_live = {&request_words_1, &request_words_0};
  reg live_match_q;
  reg [1:0] lease_match_q, request_live_q;
  always @(posedge clk)
    if (reset) begin
      live_match_q   <= 0;
      lease_match_q  <= 0;
      request_live_q <= 0;
    end else begin
      live_match_q   <= !occupied || (&live_words);
      lease_match_q  <= occupied ? {&lease_words_1, &lease_words_0} : request_live;
      request_live_q <= request_live;
    end
  wire lease_ok = owner ? lease_match_q[1] : lease_match_q[0];
  wire context_ok = live_valid && live_match_q && lease_ok;
  wire context_fault = occupied && !context_ok;
  wire fault = context_fault || (occupied && cancel[owner]);
  wire enabled = occupied && !reset && !poisoned && !fault;
  wire [64:0] tx_end = {1'b0, now_tick} + {1'b0, tx_total_ticks};
  wire tx_admit = time_healthy && (EXCLUSIVE_TX_PREPARE ? !rx_reserved :
        (tx_budget_known && tx_total_ticks != 0 && !tx_end[64] &&
        (!rx_reserved || (now_tick < rx_start && tx_end <= {1'b0, rx_start}))));
  wire lr, sr, fr, ir, rj, rv, ov, ol, core_quiescent;
  wire [1:0] rs;
  wire [ID_WIDTH-1:0] rid;
  wire [10:0] rl;
  wire [31:0] rt;
  wire [7:0] od;
  wire sealed_tap, held_tap, last_tap;
  wire [7:0] byte_tap;
  wire [31:0] tag_tap;
  wire commands = load_begin[owner] || start[owner] || finish_valid[owner] || in_valid[owner] ||
        cancel[owner];
  assign granted = reset ? 2'b00 : occupied ? (owner ? 2'b10 : 2'b01) : 2'b00;
  always @(posedge clk) begin
    if (reset) begin
      occupied <= 0;
      owner <= 0;
      poisoned <= 0;
      context_hold <= 0;
    end else if (!occupied) begin
      if (core_quiescent && live_valid && lease_request[0] && request_live_q[0] && !cancel[0]) begin
        occupied <= 1;
        owner <= 0;
        context_hold <= live_context;
        poisoned <= 0;
      end
            else if (core_quiescent && live_valid && !lease_request[0] && lease_request[1] &&
                     tx_admit && request_live_q[1] && !cancel[1]) begin
        occupied <= 1;
        owner <= 1;
        context_hold <= live_context;
        poisoned <= 0;
      end
    end else begin
      if (fault) poisoned <= 1;
      // context_hold is compared only while occupied and is not secret;
      // keeping it on release keeps its 256-bit enable off the release cone.
      if (lease_release[owner] && access_settled[owner] && core_quiescent && !commands) begin
        occupied <= 0;
        poisoned <= 0;
      end
    end
  end
  sle_sec_ccm #(
      .ID_WIDTH(ID_WIDTH),
      .CAPACITY(CAPACITY),
      .STREAM_INPUT(1),
      .AES8(AES8),
      .FAST_AES(FAST_AES),
      .PAIRED_BLOCKS(PAIRED_BLOCKS),
      .SEPARATE_AES_RESET(SEPARATE_AES_RESET),
      .SHARED_AES(SHARED_AES)
  ) core (
      .aes_reset(aes_reset),
      .ccm_aes_request(ccm_aes_request),
      .ccm_aes_reply(ccm_aes_reply),
      .fast_clk(fast_clk),
      .clk(clk),
      .rst(reset),
      .cancel(fault && !poisoned),
      .load_begin(enabled && load_begin[owner]),
      .load_ready(lr),
      .start(enabled && start[owner]),
      .start_ready(sr),
      .decrypt(decrypt[owner]),
      .length(length[owner*11+:11]),
      .operation_id(operation_id[owner*ID_WIDTH+:ID_WIDTH]),
      .key(key[owner*128+:128]),
      .nonce(nonce[owner*104+:104]),
      .finish_valid(enabled && finish_valid[owner]),
      .finish_ready(fr),
      .finish_ok(finish_ok[owner]),
      .expected_tag(expected_tag[owner*32+:32]),
      .in_valid(enabled && in_valid[owner]),
      .in_ready(ir),
      .in_data(in_data[owner*8+:8]),
      .reject(rj),
      .reject_reason(),
      .reject_id(),
      .result_valid(rv),
      .result_status(rs),
      .result_id(rid),
      .result_length(rl),
      .result_tag(rt),
      .consume(occupied && !reset && consume[owner]),
      .out_valid(ov),
      .out_ready(enabled && out_ready[owner]),
      .out_data(od),
      .out_last(ol),
      .clear_done(),
      .quiescent(core_quiescent),
      .sealed_tap(sealed_tap),
      .out_held_tap(held_tap),
      .out_last_tap(last_tap),
      .out_byte_tap(byte_tap),
      .tag_tap(tag_tap)
  );
  genvar i;
  generate
    for (i = 0; i < 2; i = i + 1) begin : client
      wire selected = occupied && !reset && owner == i;
      // While selected, cancel[owner]/consume[owner] are this client's own
      // inputs. Rebuild the core's gated result/out view from its state taps
      // with them, so the other client's same-edge abort/consume does not
      // route through the owner multiplexer into this client's outputs.
      wire own_fault = context_fault || cancel[i];
      wire own_rv = !reset && !(own_fault && !poisoned) && sealed_tap;
      wire own_ov = own_rv && held_tap && !(occupied && !reset && consume[i]);
      assign quiescent[i] = selected && core_quiescent;
      assign load_ready[i] = selected && lr && !poisoned && !fault;
      assign start_ready[i] = selected && sr && !poisoned && !fault;
      assign finish_ready[i] = selected && fr && !poisoned && !fault;
      assign in_ready[i] = selected && ir && !poisoned && !fault;
      assign reject[i] = selected && rj;
      // Poisoned terminal metadata must remain consumable for reconciliation.
      assign result_valid[i] = selected && own_rv;
      assign result_status[i*2+:2] = selected && own_rv ?
                ((poisoned || own_fault) ? 2'd2 : rs) : 2'd0;
      // Identity/length are stable metadata owned by this lease, meaningful
      // only under result_valid. Do not route live fault -> core validity ->
      // metadata zero mux -> full identity comparison in one cycle. The
      // non-owner still sees zero; tags and plaintext keep their live gates.
      // The synchronized reset is likewise left to result_valid, keeping
      // its high-fanout net out of the metadata select.
      wire leased = occupied && owner == i;
      assign result_id[i*ID_WIDTH+:ID_WIDTH] = leased ? rid : {ID_WIDTH{1'b0}};
      assign result_length[i*11+:11] = leased ? rl : 11'd0;
      assign result_tag[i*32+:32] = selected && own_rv && !poisoned && !own_fault && rs == 0 ?
                tag_tap : 32'd0;
      assign out_valid[i] = selected && own_ov && !poisoned && !own_fault;
      assign out_last[i] = out_valid[i] && last_tap;
      assign out_data[i*8+:8] = out_valid[i] ? byte_tap : 8'd0;
    end
  endgenerate
endmodule
