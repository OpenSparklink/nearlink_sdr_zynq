// SPDX-License-Identifier: AGPL-3.0-only
// Normalize the fixed 16 MS/s radio stream to eight samples/symbol.
// 1M decimates by two with a centered [1,2,1] anti-alias filter.
// 4M interpolates a midpoint between raw samples, then emits the raw point
// on the following processing clock. Abort a candidate on input overrun.
module sle_phy_ft2_rate_norm (
    input wire clk,
    clear,
    s_valid,
    input wire signed [15:0] s_i,
    s_q,
    input wire [63:0] s_sample,
    input wire [1:0] rate,
    output wire decimate,
    midpoint,
    overrun,
    rate_valid,
    output wire signed [15:0] input_i,
    input_q,
    output wire [63:0] input_tag
);
  reg signed [15:0] prior_i, prior_q, older_i, older_q;
  reg [63:0] prior_tag;
  reg have_one, have_two, raw_pending;
  always @(posedge clk) begin
    if (clear) begin
      have_one <= 0;
      have_two <= 0;
      raw_pending <= 0;
    end else begin
      raw_pending <= rate == 2 && s_valid;
      if (s_valid) begin
        have_one  <= 1;
        have_two  <= have_one;
        prior_i   <= s_i;
        prior_q   <= s_q;
        prior_tag <= s_sample;
        older_i   <= prior_i;
        older_q   <= prior_q;
      end
    end
  end
  wire signed [17:0] filtered_i = s_i + older_i + ($signed(prior_i) <<< 1);
  wire signed [17:0] filtered_q = s_q + older_q + ($signed(prior_q) <<< 1);
  wire signed [16:0] mid_i = s_i + prior_i, mid_q = s_q + prior_q;
  wire interp = rate == 2;
  assign overrun = interp && s_valid && raw_pending;
  assign decimate = rate == 0;
  assign midpoint = interp && s_valid && have_one;
  assign rate_valid = decimate ? s_valid && have_two && s_sample[0] :
                    interp ? midpoint || raw_pending : s_valid;
  assign input_i = decimate ? filtered_i[17:2] : interp ? (midpoint ? mid_i[16:1] : prior_i) : s_i;
  assign input_q = decimate ? filtered_q[17:2] : interp ? (midpoint ? mid_q[16:1] : prior_q) : s_q;
  assign input_tag = interp || decimate ? prior_tag : s_sample;
endmodule
