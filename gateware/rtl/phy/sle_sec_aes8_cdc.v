// SPDX-License-Identifier: AGPL-3.0-only
// One nonpreemptive AES block mailbox. Key/block and result buses remain held
// across the matching toggle ACK. Only toggles cross through synchronizers.
// reset_n is CCM's local live lease, NOT the mailbox reset: revocation waits
// for an outstanding block, then explicitly scrubs the fast core before ACK.
// A stopped fast clock cannot acknowledge erasure. No timeout creates success.
module sle_sec_aes8_cdc #(
    parameter CAPACITY = 251,
    parameter LOCAL_RESET_RELEASE = 0,
    parameter PAIRED_BLOCKS = 0,
    parameter SHARED_AES = 0
) (
    // Fast clock request {scrub, next, key, block}; reply {cleared, grant, valid, result}.
    output wire [257:0] ccm_aes_request,
    input wire [130:0] ccm_aes_reply,
    input wire clk,
    rst,
    fast_clk,
    input wire clear_token,
    keep_output,
    output wire scrub_write,
    scrub_output,
    output wire [10:0] scrub_address,
    input wire reset_n,
    next,
    input wire [127:0] key,
    input wire [(PAIRED_BLOCKS ? 130 : 128)-1:0] block,
    output wire ready,
    output wire [(PAIRED_BLOCKS ? 256 : 128)-1:0] result,
    output reg result_valid,
    output wire cleared
);
  localparam BLOCK_BITS   = PAIRED_BLOCKS ? 256 : 128;
  localparam REQUEST_BITS = PAIRED_BLOCKS ? 130 : 128;
  // Only the common reset enters this release boundary. Local lease loss
  // must drain the outstanding request and obtain a real scrub ACK.
  wire source_rst;
  generate
    if (LOCAL_RESET_RELEASE) begin : local_reset
      (* ASYNC_REG="TRUE" *) reg [1:0] reset_sync;
      always @(posedge clk or posedge rst)
        if (rst) reset_sync <= 0;
        else reset_sync <= {reset_sync[0], 1'b1};
      assign source_rst = !reset_sync[1];
    end else begin : legacy_reset
      assign source_rst = rst;
    end
  endgenerate
  localparam [1:0] INIT = 0, IDLE = 1, WAIT_ACK = 2;
  reg [1:0] state;
  reg request, command_clear, clear_cert, clear_seen, command_preserve;
  reg [REQUEST_BITS-1:0] command_bundle;
  (* ASYNC_REG="TRUE" *) reg [1:0] ack_sync;
  reg ack;
  reg [BLOCK_BITS-1:0] answer_bundle;
  (* KEEP = "TRUE" *) reg [BLOCK_BITS-1:0] answer_local;
  assign result = result_valid ? answer_local : {BLOCK_BITS{1'b0}};
  assign ready = !source_rst && reset_n && state == IDLE;
  assign cleared = !source_rst && !reset_n && state == IDLE && clear_cert && clear_seen == clear_token;
  // Clear held toggles even with this clock stopped: the other endpoint
  // must never observe a pre-reset request/ACK after its own release.
  always @(posedge clk or posedge source_rst) begin
    if (source_rst) begin
      state <= INIT;
      request <= 0;
      command_clear <= 1;
      command_bundle <= 0;
      clear_cert <= 0;
      clear_seen <= 0;
      command_preserve <= 0;
      ack_sync <= 0;
      result_valid <= 0;
      answer_local <= 0;
    end else begin
      ack_sync <= {ack_sync[0], ack};
      if (!reset_n || (state == IDLE && next)) answer_local <= 0;
      else if (state == WAIT_ACK && ack_sync[1] == request && !command_clear)
        answer_local <= answer_bundle;
      if (!reset_n) result_valid <= 0;
      case (state)
        INIT: begin
          command_clear <= 1;
          clear_seen <= clear_token;
          command_preserve <= keep_output;
          command_bundle <= 0;
          request <= ~request;
          state <= WAIT_ACK;
        end
        IDLE: begin
          if (!reset_n && (!clear_cert || clear_seen != clear_token)) begin
            command_clear <= 1;
            clear_seen <= clear_token;
            command_preserve <= keep_output;
            command_bundle <= 0;
            request <= ~request;
            state <= WAIT_ACK;
          end else if (next && reset_n) begin
            command_clear <= 0;
            command_bundle <= block;
            clear_cert <= 0;
            result_valid <= 0;
            request <= ~request;
            state <= WAIT_ACK;
          end
        end
        WAIT_ACK:
        if (ack_sync[1] == request) begin
          command_bundle <= 0;
          clear_cert <= command_clear;
          if (!command_clear && reset_n) result_valid <= 1;
          state <= IDLE;
        end
      endcase
    end
  end

  // Common instance reset asserts asynchronously; each domain releases it
  // locally. Session revocation uses the mailbox, never resets its toggles.
  (* ASYNC_REG="TRUE" *) reg [1:0] reset_sync_fast;
  always @(posedge fast_clk or posedge rst)
    if (rst) reset_sync_fast <= 0;
    else reset_sync_fast <= {reset_sync_fast[0], 1'b1};
  (* ASYNC_REG="TRUE" *) reg [1:0] request_sync_fast;
  localparam [2:0] F_IDLE = 0, F_WAKE = 1, F_KICK = 2, F_WAIT = 3, F_CLEAR = 4, F_COMMAND = 5;
  reg [2:0] fast_state;
  localparam SCRUB_CYCLES = CAPACITY > 200 ? CAPACITY : 200;
  reg [10:0] scrub_count;
  reg clear_fast, preserve_fast;
  assign scrub_write   = reset_sync_fast[1] && fast_state == F_CLEAR && scrub_count < CAPACITY;
  assign scrub_output  = scrub_write && !preserve_fast;
  assign scrub_address = scrub_count;
  reg core_live;
  // The owner holds the key and command through the matching ACK.
  (* KEEP = "TRUE" *) reg [REQUEST_BITS-1:0] arguments_fast;
  (* KEEP = "TRUE" *) reg [127:0] key_fast;
  reg second_block;
  wire first_mac = PAIRED_BLOCKS && arguments_fast[REQUEST_BITS-1];
  wire with_counter = PAIRED_BLOCKS && arguments_fast[REQUEST_BITS-2];
  reg [103:0] ctr_nonce;
  reg [7:0] ctr_index;  // Up to 128 blocks for the largest 2043-byte CCM profile.
  wire [127:0] mac_argument = PAIRED_BLOCKS && !first_mac ?
      arguments_fast[127:0] ^ answer_bundle[127:0] : arguments_fast[127:0];
  wire core_ready, core_valid;
  wire [127:0] core_result;
  wire [127:0] core_block = PAIRED_BLOCKS && second_block ?
      {8'h01, ctr_nonce, 8'd0, ctr_index} : mac_argument;
  wire shared_clear;
  if (SHARED_AES) begin : shared_core
    assign ccm_aes_request = {fast_state == F_CLEAR, fast_state == F_KICK, key_fast, core_block};
    assign {shared_clear, core_ready, core_valid, core_result} = ccm_aes_reply;
  end else begin : local_aes8
    assign ccm_aes_request = 0;
    assign shared_clear = 1;
    sle_sec_aes8 core (
        .clk(fast_clk),
        .reset_n(core_live),
        .next(fast_state == F_KICK),
        .key(key_fast),
        .block(core_block),
        .ready(core_ready),
        .result(core_result),
        .result_valid(core_valid)
    );
  end
  always @(posedge fast_clk or negedge reset_sync_fast[1]) begin
    if (!reset_sync_fast[1]) begin
      request_sync_fast <= 0;
      fast_state <= F_IDLE;
      second_block <= 0;
      ctr_nonce <= 0;
      ctr_index <= 0;
      ack <= 0;
      core_live <= 0;
      answer_bundle <= 0;
      scrub_count <= 0;
      arguments_fast <= 0;
      key_fast <= 0;
      clear_fast <= 0;
      preserve_fast <= 0;
    end else begin
      request_sync_fast <= {request_sync_fast[0], request};
      case (fast_state)
        F_IDLE:
        if (request_sync_fast[1] != ack) begin
          // Capture the held control bits here so resets and scrub enables
          // are driven only by fast-domain controls.
          arguments_fast <= command_bundle;
          key_fast <= key;
          clear_fast <= command_clear;
          preserve_fast <= command_preserve;
          fast_state <= F_COMMAND;
        end
        F_COMMAND: begin
          second_block <= 0;
          if (clear_fast) begin
            arguments_fast <= 0;
            key_fast <= 0;
            core_live <= 0;
            answer_bundle <= 0;
            scrub_count <= 0;
            ctr_nonce <= 0;
            ctr_index <= 0;
            fast_state <= F_CLEAR;
          end else begin
            core_live  <= 1;
            fast_state <= SHARED_AES ? F_KICK : F_WAKE;
          end
        end
        F_WAKE: if (core_ready) fast_state <= F_KICK;
        F_KICK:
        if (!SHARED_AES || core_ready) begin
          // A pair starts with CBC-MAC. B0 binds the nonce and resets the
          // counter. Later pairs reuse the preceding MAC and counter locally.
          if (first_mac && !second_block) begin
            ctr_nonce <= arguments_fast[119:16];
            ctr_index <= 0;
          end
          fast_state <= F_WAIT;
        end
        F_WAIT:
        if (core_valid) begin
          // The final MAC omits CTR. The first result stays local as the
          // next CBC chain; the owner needs only its top word for the tag.
          if (with_counter && !second_block) begin
            answer_bundle[127:0] <= core_result;
            second_block <= 1;
            fast_state <= F_KICK;
          end else begin
            if (PAIRED_BLOCKS && second_block) begin
              answer_bundle[BLOCK_BITS-1-:128] <= core_result;
              ctr_index <= ctr_index + 1'b1;
            end else answer_bundle <= core_result;
            arguments_fast <= 0;
            key_fast <= 0;
            ack <= request_sync_fast[1];
            fast_state <= F_IDLE;
          end
        end
        // Existing AES8 contract: 180 zero-block clocks plus 16
        // key-chain shifts. Two hundred full fast edges cover both.
        F_CLEAR: begin
          if (scrub_count == SCRUB_CYCLES - 1) begin
            if (shared_clear) begin
              ack <= request_sync_fast[1];
              fast_state <= F_IDLE;
            end
          end else scrub_count <= scrub_count + 1'b1;
        end
      endcase
    end
  end
endmodule
