// SPDX-License-Identifier: AGPL-3.0-only
// Block adapter for the pinned ChengluJin/8bit_datapath_AES core (MIT, unchanged).
// AES-128 forward only, 179 clocks from next to result_valid. key and block must
// stay stable until ready returns. next is a one-clock request, ignored unless ready.
//
// The upstream core has no datapath reset and streams key and block byte by byte.
// reset_n low first runs one all-zero block, which overwrites every secret-bearing
// register including r_redun, then holds the core so the key chain shifts to zero.
// The caller must keep the clock running with reset_n low for at least SCRUB_END+16
// clocks. A stopped clock gives no erasure.
module sle_sec_aes8 (
    input wire clk,
    input wire reset_n,
    input wire next,
    output wire ready,
    input wire [127:0] key,
    input wire [127:0] block,
    output wire [127:0] result,
    output wire result_valid
);
  localparam [1:0] IDLE = 0, FEED = 1, WAIT = 2, TAKE = 3;
  localparam [7:0] SCRUB_END = 180;
  reg [1:0] state = IDLE;
  reg [3:0] index = 0;
  reg [127:0] result_reg = 0;
  reg valid = 0;
  reg [7:0] scrub = 0;

  wire [7:0] key_byte = key[127-index*8-:8];
  wire [7:0] block_byte = block[127-index*8-:8];
  wire feeding = reset_n && state == FEED;
  wire scrubbing = !reset_n && scrub != 0 && scrub != SCRUB_END;
  // Restart the upstream FSM on the first scrub edge even if a block was
  // being fed. The following edges run the all-zero block from byte zero.
  wire core_rst = (!reset_n || state == IDLE) && !scrubbing;
  wire [7:0] core_out;
  wire core_valid;

  assign ready = state == IDLE;
  assign result = result_reg;
  assign result_valid = reset_n && valid;

  always @(posedge clk) begin
    if (reset_n) scrub <= 0;
    else if (scrub != SCRUB_END) scrub <= scrub + 1'b1;
  end

  // The lease/scrub controller is clocked here and holds reset through
  // the scrub window. Clear the wrapper on an edge, including its result.
  always @(posedge clk) begin
    if (!reset_n) begin
      state <= IDLE;
      index <= 0;
      result_reg <= 0;
      valid <= 0;
    end else begin
      case (state)
        IDLE:
        if (next) begin
          valid <= 0;
          index <= 0;
          state <= FEED;
        end
        FEED: begin
          index <= index + 1'b1;
          if (index == 4'hf) state <= WAIT;
        end
        WAIT:
        if (core_valid) begin
          result_reg <= {result_reg[119:0], core_out};
          index <= 1;
          state <= TAKE;
        end
        TAKE: begin
          result_reg <= {result_reg[119:0], core_out};
          index <= index + 1'b1;
          if (index == 4'hf) begin
            valid <= 1;
            state <= IDLE;
          end
        end
      endcase
    end
  end

  aes_8_bit upstream (
      core_rst,
      clk,
      feeding ? key_byte : 8'b0,
      feeding ? block_byte : 8'b0,
      core_out,
      core_valid
  );
endmodule
