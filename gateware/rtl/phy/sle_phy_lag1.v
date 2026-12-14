// SPDX-License-Identifier: AGPL-3.0-only
// Compute the FM decision bit and metric from successive I/Q samples.

`timescale 1 ns / 1 ns

module sle_phy_lag1 (
    clk,
    reset,
    clk_enable,
    i,
    q,
    prev_i,
    prev_q,
    ce_out,
    bit_rsvd,
    metric
);


  input clk;
  input reset;
  input clk_enable;
  input signed [15:0] i;  // int16
  input signed [15:0] q;  // int16
  input signed [15:0] prev_i;  // int16
  input signed [15:0] prev_q;  // int16
  output ce_out;
  output bit_rsvd;
  output signed [32:0] metric;  // sfix33


  wire enb;
  wire signed [31:0] p1_out1;  // int32
  reg signed [31:0] p1_reg_out1;  // int32
  wire signed [31:0] p2_out1;  // int32
  reg signed [31:0] p2_reg_out1;  // int32
  wire signed [32:0] im_1;  // sfix33
  wire signed [32:0] im_2;  // sfix33
  wire signed [32:0] im_out1;  // sfix33
  reg signed [32:0] im_reg_out1;  // sfix33
  wire signed [31:0] p3_out1;  // int32
  reg signed [31:0] p3_reg_out1;  // int32
  wire signed [31:0] radio_out1;  // int32
  reg signed [31:0] radio_reg_out1;  // int32
  wire signed [32:0] re_1;  // sfix33
  wire signed [32:0] re_2;  // sfix33
  wire signed [32:0] re_out1;  // sfix33
  wire cmp1_out1;
  wire cmp2_out1;
  reg signed [32:0] re_reg_out1;  // sfix33
  wire cmp3_out1;
  wire tie_out1;
  wire decision_out1;
  reg bit_reg_out1;
  reg signed [32:0] metric_reg_out1;  // sfix33


  assign p1_out1 = q * prev_i;

  assign enb = clk_enable;

  always @(posedge clk) begin : p1_reg_process
    if (reset == 1'b1) begin
      p1_reg_out1 <= 32'sb00000000000000000000000000000000;
    end else begin
      if (enb) begin
        p1_reg_out1 <= p1_out1;
      end
    end
  end

  assign p2_out1 = i * prev_q;

  always @(posedge clk) begin : p2_reg_process
    if (reset == 1'b1) begin
      p2_reg_out1 <= 32'sb00000000000000000000000000000000;
    end else begin
      if (enb) begin
        p2_reg_out1 <= p2_out1;
      end
    end
  end

  assign im_1 = {p1_reg_out1[31], p1_reg_out1};
  assign im_2 = {p2_reg_out1[31], p2_reg_out1};
  assign im_out1 = im_1 - im_2;

  always @(posedge clk) begin : im_reg_process
    if (reset == 1'b1) begin
      im_reg_out1 <= 33'sh000000000;
    end else begin
      if (enb) begin
        im_reg_out1 <= im_out1;
      end
    end
  end

  assign p3_out1 = i * prev_i;

  always @(posedge clk) begin : p3_reg_process
    if (reset == 1'b1) begin
      p3_reg_out1 <= 32'sb00000000000000000000000000000000;
    end else begin
      if (enb) begin
        p3_reg_out1 <= p3_out1;
      end
    end
  end

  assign radio_out1 = q * prev_q;

  always @(posedge clk) begin : radio_reg_process
    if (reset == 1'b1) begin
      radio_reg_out1 <= 32'sb00000000000000000000000000000000;
    end else begin
      if (enb) begin
        radio_reg_out1 <= radio_out1;
      end
    end
  end

  assign re_1 = {p3_reg_out1[31], p3_reg_out1};
  assign re_2 = {radio_reg_out1[31], radio_reg_out1};
  assign re_out1 = re_1 + re_2;

  assign cmp1_out1 = im_reg_out1 > 33'sh000000000;

  assign cmp2_out1 = im_reg_out1 == 33'sh000000000;

  always @(posedge clk) begin : re_reg_process
    if (reset == 1'b1) begin
      re_reg_out1 <= 33'sh000000000;
    end else begin
      if (enb) begin
        re_reg_out1 <= re_out1;
      end
    end
  end

  assign cmp3_out1 = re_reg_out1 < 33'sh000000000;

  assign tie_out1 = cmp2_out1 & cmp3_out1;

  assign decision_out1 = cmp1_out1 | tie_out1;

  always @(posedge clk) begin : bit_reg_process
    if (reset == 1'b1) begin
      bit_reg_out1 <= 1'b0;
    end else begin
      if (enb) begin
        bit_reg_out1 <= decision_out1;
      end
    end
  end

  assign bit_rsvd = bit_reg_out1;

  always @(posedge clk) begin : metric_reg_process
    if (reset == 1'b1) begin
      metric_reg_out1 <= 33'sh000000000;
    end else begin
      if (enb) begin
        metric_reg_out1 <= im_reg_out1;
      end
    end
  end

  assign metric = metric_reg_out1;

  assign ce_out = clk_enable;

endmodule  // sle_phy_lag1
