// SPDX-License-Identifier: AGPL-3.0-only
(* keep_hierarchy = "yes" *)
module sle_io_staging_ram (
    input wire clk,
    input wire [3:0] we,
    input wire [9:0] waddr,
    input wire [31:0] wdata,
    input wire [9:0] raddr,
    output reg [31:0] rdata
);
  (* ram_style = "block" *) reg [31:0] mem[0:1023];
  integer i;
  always @(posedge clk) begin
    for (i = 0; i < 4; i = i + 1) if (we[i]) mem[waddr][i*8+:8] <= wdata[i*8+:8];
    rdata <= mem[raddr];
  end
endmodule
