// SPDX-License-Identifier: AGPL-3.0-only
// Connection sync signal 2. Divide LID*x^39 by the BCH generator MSB first,
// then transmit the systematic LID and parity LSB first, XOR with m63.
module sle_phy_ft2_sync (
    input wire clk,
    rst,
    load,
    input wire [23:0] lid,
    output reg valid,
    output reg [63:0] word
);
  reg [23:0] shift, saved_lid;
  reg [38:0] remainder;
  reg [4:0] left;
  wire [38:0] next_rem = {remainder[37:0],1'b0} ^
                          ({39{remainder[38] ^ shift[23]}} & 39'h769ac20921);
  always @(posedge clk) begin
    if (rst) begin
      valid <= 0;
      left  <= 0;
    end else if (load) begin
      shift <= lid;
      saved_lid <= lid;
      remainder <= 0;
      left <= 24;
      valid <= 0;
    end else if (left != 0) begin
      shift <= {shift[22:0], 1'b0};
      remainder <= next_rem;
      left <= left - 1'b1;
      if (left == 1) begin
        word  <= {1'b0, next_rem, saved_lid} ^ 64'h0218a7a392dd9abf;
        valid <= 1;
      end
    end
  end
endmodule
