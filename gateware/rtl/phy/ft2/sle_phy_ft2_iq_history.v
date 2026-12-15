// SPDX-License-Identifier: AGPL-3.0-only
// One block RAM with an independent, synchronous read port.
module sle_phy_ft2_iq_history #(
    parameter OUTPUT_REG = 0
) (
    input wire clk,
    wr,
    rd,
    input wire [8:0] wr_addr,
    rd_addr,
    input wire [31:0] wr_data,
    output wire [31:0] rd_data
);
  (* ram_style="block" *) reg [31:0] samples[0:511];
  reg [31:0] read_word;
  always @(posedge clk) begin
    if (wr) samples[wr_addr] <= wr_data;
    if (rd) read_word <= samples[rd_addr];
  end
  if (OUTPUT_REG) begin
    reg [31:0] read_q;
    always @(posedge clk) read_q <= read_word;
    assign rd_data = read_q;
  end else assign rd_data = read_word;
endmodule
