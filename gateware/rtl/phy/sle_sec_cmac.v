// SPDX-License-Identifier: AGPL-3.0-only
// RFC 4493 AES-128-CMAC with a byte stream in caller order. The first byte of
// a packed key, AES block or result is at [127:120]. reverse_io reverses the
// whole message, key and result. ECB uses the same byte order and takes 16 B.
//
// start/ready accepts one command; reject pulses for an invalid length.
// Send exactly length bytes with in_valid/in_ready. Hold each input until it
// is accepted. result_valid holds until result_ready or cancellation.
//
// aes_req/aes_grant transfers one block. The arbiter returns aes_result_valid
// only for this client's accepted request. The key and block stay stable
// through the response, including when an in-flight command is cancelled.
// The arbiter may give CCM priority at every block boundary.
//
// abort and scrub_req cancel the command, drain an accepted AES request, and
// erase local secrets. scrub_done acknowledges both, and stays high until
// both inputs are low. The AES owner separately runs the shared core's scrub.
// rst resets both the client and its AES ownership externally; this client
// walks the RAM before accepting commands after reset.
module sle_sec_cmac (
    input wire clk,
    input wire rst,
    input wire start,
    output wire ready,
    output reg reject,
    input wire reverse_io,
    input wire aes_ecb,
    input wire [127:0] key,
    input wire [7:0] length,
    input wire in_valid,
    output wire in_ready,
    input wire [7:0] in_data,
    output wire result_valid,
    input wire result_ready,
    output wire [127:0] result,
    input wire abort,
    input wire scrub_req,
    output wire scrub_done,
    output wire aes_req,
    input wire aes_grant,
    output wire [127:0] aes_key,
    output wire [127:0] aes_block,
    input wire [127:0] aes_result,
    input wire aes_result_valid
);
  localparam [3:0] IDLE = 0, LOAD = 1, REQUEST_SUBKEY = 2, WAIT_SUBKEY = 3,
      FETCH = 4, PACK = 5, MIX = 6, REQUEST_BLOCK = 7, WAIT_BLOCK = 8,
      RESULT = 9, DRAIN = 10, SCRUB = 11, SCRUBBED = 12;

  reg [3:0] state;
  reg reverse_hold, ecb_hold, padded;
  reg [7:0] remaining;
  reg [6:0] address;
  reg [3:0] byte_index;
  reg [127:0] key_hold, subkey, block_hold, chain;

  (* ram_style = "block" *) reg [7:0] message_ram[0:127];
  reg [7:0] ram_data;
  wire cancel = abort || scrub_req;
  wire write_byte = in_ready && in_valid;
  wire read_byte = state == FETCH && remaining != 0;
  wire clear_data = rst || state == SCRUB || (result_valid && result_ready);

  always @(posedge clk) begin
    if (!rst && (state == SCRUB || write_byte))
      message_ram[address] <= state == SCRUB ? 8'b0 : in_data;
    if (clear_data) ram_data <= 0;
    else if (read_byte) ram_data <= message_ram[address];
  end

  function [127:0] reverse_bytes;
    input [127:0] value;
    integer i;
    begin
      for (i = 0; i < 16; i = i + 1) reverse_bytes[i*8+:8] = value[127-i*8-:8];
    end
  endfunction

  function [127:0] double_block;
    input [127:0] value;
    begin
      double_block = {value[126:0], 1'b0} ^ (value[127] ? 128'h87 : 128'b0);
    end
  endfunction

  wire valid_length = length <= 8'd128 && (!aes_ecb || length == 8'd16);
  wire [6:0] last_address = remaining[6:0] - 1'b1;
  wire loaded = reverse_hold ? address == 0 : address == last_address;
  wire [127:0] k1 = double_block(aes_result);
  wire complete = remaining != 0 && remaining[3:0] == 0;
  wire last_block = remaining == 0;
  wire [7:0] message_byte = last_block ? (padded ? 8'h00 : 8'h80) : ram_data;
  wire in_flight = state == WAIT_SUBKEY || state == WAIT_BLOCK;

  assign ready = state == IDLE && !rst && !cancel;
  assign in_ready = state == LOAD && !rst && !cancel;
  assign result_valid = state == RESULT && !rst && !cancel;
  assign result = result_valid ? chain : 128'b0;
  assign scrub_done = state == SCRUBBED && !rst;
  assign aes_req = (state == REQUEST_SUBKEY || state == REQUEST_BLOCK) && !rst && !cancel;
  assign aes_key = key_hold;
  assign aes_block = block_hold;

  always @(posedge clk) begin
    reject <= 0;
    if (clear_data) begin
      key_hold <= 0;
      subkey <= 0;
      block_hold <= 0;
      chain <= 0;
      reverse_hold <= 0;
      ecb_hold <= 0;
      padded <= 0;
      remaining <= 0;
      byte_index <= 0;
      if (rst) begin
        address <= 0;
        state   <= SCRUB;
      end else if (state == SCRUB) begin
        address <= address + 1'b1;
        if (&address) state <= SCRUBBED;
      end else begin
        address <= 0;
        state   <= IDLE;
      end
    end else if (state == SCRUBBED) begin
      if (!cancel) state <= IDLE;
    end else if (state == DRAIN) begin
      if (aes_result_valid) state <= SCRUB;
    end else if (cancel) begin
      address <= 0;
      state   <= in_flight && !aes_result_valid ? DRAIN : SCRUB;
    end else begin
      case (state)
        IDLE:
        if (start) begin
          if (valid_length) begin
            key_hold <= reverse_io ? reverse_bytes(key) : key;
            reverse_hold <= reverse_io;
            ecb_hold <= aes_ecb;
            remaining <= length;
            // Store reversed bytes in descending addresses, then read forwards.
            address <= reverse_io ? length[6:0] - 1'b1 : 7'd0;
            state <= length == 0 ? REQUEST_SUBKEY : LOAD;
          end else reject <= 1;
        end
        LOAD:
        if (write_byte) begin
          if (loaded) begin
            address <= 0;
            state   <= ecb_hold ? FETCH : REQUEST_SUBKEY;
          end else address <= reverse_hold ? address - 1'b1 : address + 1'b1;
        end
        REQUEST_SUBKEY: if (aes_grant) state <= WAIT_SUBKEY;
        WAIT_SUBKEY:
        if (aes_result_valid) begin
          subkey <= complete ? k1 : double_block(k1);
          state  <= FETCH;
        end
        FETCH: state <= PACK;
        PACK: begin
          block_hold <= {block_hold[119:0], message_byte};
          byte_index <= byte_index + 1'b1;
          if (last_block) padded <= 1;
          else begin
            address   <= address + 1'b1;
            remaining <= remaining - 1'b1;
          end
          state <= (&byte_index) ? MIX : FETCH;
        end
        MIX: begin
          if (!ecb_hold) block_hold <= block_hold ^ chain ^ (last_block ? subkey : 128'b0);
          state <= REQUEST_BLOCK;
        end
        REQUEST_BLOCK: if (aes_grant) state <= WAIT_BLOCK;
        WAIT_BLOCK:
        if (aes_result_valid) begin
          chain <= last_block && reverse_hold ? reverse_bytes(aes_result) : aes_result;
          state <= last_block ? RESULT : FETCH;
        end
        RESULT: begin
        end
        default: begin
          address <= 0;
          state   <= SCRUB;
        end
      endcase
    end
  end
endmodule
