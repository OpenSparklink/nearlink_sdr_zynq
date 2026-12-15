// SPDX-License-Identifier: AGPL-3.0-only
// ADI TX DMA-input seam: requests update a held word, not a one-cycle pulse.
// axi_ad9361_tx_channel samples dma_data every l_clk before its valid pipeline.
// This register adds a defined request-to-input latency; no RF-time claim.
module sle_phy_dac_hold (
    input wire dac_clk,
    input wire resetn,
    input wire active,
    input wire profile_ok,
    input wire take,
    input wire signed [15:0] s_i,
    input wire signed [15:0] s_q,
    output reg signed [15:0] dac_i,
    output reg signed [15:0] dac_q
);
  (* ASYNC_REG="TRUE" *) reg [1:0] release_sync;
  always @(posedge dac_clk or negedge resetn)
    if (!resetn) release_sync <= 0;
    else release_sync <= {release_sync[0], 1'b1};
  wire local_resetn = release_sync[1];
  always @(posedge dac_clk or negedge local_resetn) begin
    if (!local_resetn) begin
      dac_i <= 0;
      dac_q <= 0;
    end else if (!active || !profile_ok) begin
      dac_i <= 0;
      dac_q <= 0;
    end else if (take) begin
      dac_i <= s_i;
      dac_q <= s_q;
    end
  end
endmodule
