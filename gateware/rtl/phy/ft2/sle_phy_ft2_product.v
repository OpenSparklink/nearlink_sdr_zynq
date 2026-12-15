// SPDX-License-Identifier: AGPL-3.0-only
module sle_phy_ft2_product (
    input wire clk,
    input wire signed [24:0] a,
    input wire signed [17:0] b,
    output reg signed [42:0] p
);
  always @(posedge clk) p <= a * b;
endmodule
