// SPDX-License-Identifier: AGPL-3.0-only
// Matching byte enables on both ports preserve the 7-series TDP template.
// Only the source clock reads. The fast clock can only write zeros.
(* keep_hierarchy="yes" *)
module sle_sec_ccm_word_ram #(
    parameter integer DEPTH = 190
) (
    input wire clk,
    clear,
    read,
    input wire [7:0] address,
    input wire [3:0] write_enable,
    input wire [31:0] data,
    output reg [31:0] result,
    input wire fast_clk,
    input wire [3:0] scrub_enable,
    input wire [7:0] scrub_address
);
  (* ram_style="block" *) reg [31:0] mem[0:DEPTH-1];
  integer i, j;
  always @(posedge clk) begin
    for (i = 0; i < 4; i = i + 1) if (write_enable[i]) mem[address][i*8+:8] <= data[i*8+:8];
    if (clear) result <= 0;
    else if (read) result <= mem[address];
  end
  always @(posedge fast_clk) begin
    for (j = 0; j < 4; j = j + 1) if (scrub_enable[j]) mem[scrub_address][j*8+:8] <= 8'd0;
  end
endmodule
