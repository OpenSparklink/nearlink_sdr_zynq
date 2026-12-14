// SPDX-License-Identifier: AGPL-3.0-only
// Latest coherent state snapshots. No queue or per-write transaction promise.
module pl_io_vcxo_cdc (
    input wire axi_clk,
    input wire sample_clk,
    input wire reset_async,
    input wire pll_locked,
    input wire [18:0] config_axi,
    output wire [18:0] config_sample,
    input wire [16:0] status_sample,
    output wire [16:0] status_axi
);
  (* ASYNC_REG = "TRUE", SHREG_EXTRACT = "NO" *) reg [2:0] sample_rst_sync = 3'b111;
  always @(posedge sample_clk or posedge reset_async)
    if (reset_async) sample_rst_sync <= 3'b111;
    else sample_rst_sync <= {sample_rst_sync[1:0], 1'b0};
  // Both domains must actually clock through the ADI source synchronous
  // reset before either destination may observe a request. Assertion is
  // asynchronous even if one clock is stopped; release needs local clocks.
  (* ASYNC_REG = "TRUE", SHREG_EXTRACT = "NO" *)reg [2:0] axi_ready = 3'b000;
  (* ASYNC_REG = "TRUE", SHREG_EXTRACT = "NO" *)reg [2:0] sample_ready = 3'b000;
  (* ASYNC_REG = "TRUE", SHREG_EXTRACT = "NO" *)reg [1:0] sample_ready_axi = 2'b00;
  (* ASYNC_REG = "TRUE", SHREG_EXTRACT = "NO" *)reg [1:0] axi_ready_sample = 2'b00;
  (* ASYNC_REG = "TRUE", SHREG_EXTRACT = "NO" *)reg [1:0] plllck_axi_sync;
  always @(posedge axi_clk or posedge reset_async)
    if (reset_async) plllck_axi_sync <= 0;
    else plllck_axi_sync <= {plllck_axi_sync[0], pll_locked};
  always @(posedge axi_clk or posedge reset_async)
    if (reset_async) axi_ready <= 3'b000;
    else if (!plllck_axi_sync[1]) axi_ready <= 3'b000;
    else axi_ready <= {axi_ready[1:0], 1'b1};
  always @(posedge axi_clk or posedge reset_async)
    if (reset_async) sample_ready_axi <= 2'b00;
    else sample_ready_axi <= {sample_ready_axi[0], sample_ready[2]};
  (* ASYNC_REG = "TRUE", SHREG_EXTRACT = "NO" *) reg [1:0] plllck_sample_sync;
  always @(posedge sample_clk or posedge sample_rst_sync[2])
    if (sample_rst_sync[2]) plllck_sample_sync <= 0;
    else plllck_sample_sync <= {plllck_sample_sync[0], pll_locked};
  always @(posedge sample_clk or posedge sample_rst_sync[2])
    if (sample_rst_sync[2]) sample_ready <= 3'b000;
    else if (!plllck_sample_sync[1]) sample_ready <= 3'b000;
    else sample_ready <= {sample_ready[1:0], 1'b1};
  always @(posedge sample_clk or posedge sample_rst_sync[2])
    if (sample_rst_sync[2]) axi_ready_sample <= 2'b00;
    else axi_ready_sample <= {axi_ready_sample[0], axi_ready[2]};
  // verilog_format: off
    wire axi_joined = axi_ready[2] && sample_ready_axi[1];
    wire sample_joined = sample_ready[2] && axi_ready_sample[1];
    // verilog_format: on
  reg axi_d_rst;
  always @(posedge axi_clk or posedge reset_async)
    if (reset_async) axi_d_rst <= 1'b1;
    else axi_d_rst <= !plllck_axi_sync[1] || !axi_joined;
  reg sample_d_rst;
  always @(posedge sample_clk or posedge sample_rst_sync[2])
    if (sample_rst_sync[2]) sample_d_rst <= 1'b1;
    else sample_d_rst <= !plllck_sample_sync[1] || !sample_joined;
  up_xfer_cntrl #(
      .DATA_WIDTH(19)
  ) i_config (
      .up_rstn(axi_joined),
      .up_clk(axi_clk),
      .up_data_cntrl(config_axi),
      .up_xfer_done(),
      .d_rst(sample_d_rst),
      .d_clk(sample_clk),
      .d_data_cntrl(config_sample)
  );
  // up_xfer_status accumulates bitwise events and is unsuitable for numbers.
  // Reverse the original control snapshot handshake for numerical status.
  up_xfer_cntrl #(
      .DATA_WIDTH(17)
  ) i_status (
      .up_rstn(sample_joined),
      .up_clk(sample_clk),
      .up_data_cntrl(status_sample),
      .up_xfer_done(),
      .d_rst(axi_d_rst),
      .d_clk(axi_clk),
      .d_data_cntrl(status_axi)
  );
endmodule
