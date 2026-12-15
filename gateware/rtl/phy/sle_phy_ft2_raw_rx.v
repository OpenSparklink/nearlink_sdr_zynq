// SPDX-License-Identifier: AGPL-3.0-only
module sle_phy_ft2_raw_rx (
    input wire clk,
    clear,
    s_valid,
    search_enable,
    require_preamble,
    input wire signed [15:0] s_i,
    s_q,
    input wire [9:0] in_idx,
    input wire [30:0] ref_r,
    ref_i,
    output wire claim,
    output wire [9:0] claim_idx,
    output wire [2:0] center_phase,
    output reg [2:0] input_phase,
    phase,
    output reg diff_valid,
    output reg signed [2:0] timing_error,
    output wire signed [15:0] i0,
    q0,
    i1,
    q1,
    i8,
    q8
);
  // The lag-one-symbol product cancels the unknown initial carrier phase.
  // There is no frequency search: the symbol-to-symbol carrier increment and
  // noise must jointly leave the differential symbol in its correct quadrant.
  reg signed [15:0] delay_i[0:8], delay_q[0:8];
  reg signed [31:0] ii, qq, qi, iq;
  (* use_dsp = "yes" *) reg signed [32:0] diff_re, diff_im;
  reg [2:0] product_phase;
  reg product_valid;
  reg [9:0] product_idx, idx, candidate_start;
  // Sign-quantized complex Gardner detector on the same sliding, eight-sample
  // interval as the differential product. A transitioning rail contributes
  // +1 when its early and midpoint signs agree, -1 when they differ.
  function signed [1:0] gardner_rail(input early_neg, mid_neg, late_neg);
    if (early_neg == late_neg) gardner_rail = 2'sd0;
    else gardner_rail = early_neg == mid_neg ? 2'sd1 : -2'sd1;
  endfunction
  reg signed [1:0] gardner_i, gardner_q;
  assign {i0, q0, i1, q1, i8, q8} = {
    delay_i[0], delay_q[0], delay_i[1], delay_q[1], delay_i[8], delay_q[8]
  };
  integer t;
  always @(posedge clk) begin
    if (s_valid) begin
      for (t = 8; t > 0; t = t - 1) begin
        delay_i[t] <= delay_i[t-1];
        delay_q[t] <= delay_q[t-1];
      end
      delay_i[0] <= s_i;
      delay_q[0] <= s_q;
      gardner_i <= gardner_rail(delay_i[7][15], delay_i[3][15], s_i[15]);
      gardner_q <= gardner_rail(delay_q[7][15], delay_q[3][15], s_q[15]);
      ii <= s_i * delay_i[7];
      qq <= s_q * delay_q[7];
      qi <= s_q * delay_i[7];
      iq <= s_i * delay_q[7];
      product_idx <= in_idx;
      product_phase <= input_phase;
    end
    if (product_valid) begin
      timing_error <= gardner_i + gardner_q;
      diff_re <= $signed({ii[31], ii}) + $signed({qq[31], qq});
      diff_im <= $signed({qi[31], qi}) - $signed({iq[31], iq});
      phase <= product_phase;
      idx <= product_idx;
    end
    if (clear) begin
      input_phase <= 0;
      product_valid <= 0;
      diff_valid <= 0;
    end else begin
      if (s_valid) input_phase <= input_phase + 1'b1;
      product_valid <= s_valid;
      diff_valid <= product_valid;
    end
  end

  reg [327:0] re_history, im_history;
  always @(posedge clk) begin
    if (diff_valid) begin
      re_history <= {re_history[326:0], diff_re[32]};
      im_history <= {im_history[326:0], diff_im[32]};
    end
  end
  wire [30:0] symbols_match;
  genvar k;
  for (k = 0; k < 31; k = k + 1) begin : sync_symbol
    if (k == 0) begin : current
      assign symbols_match[k] = diff_re[32] == ref_r[k] && diff_im[32] == ref_i[k];
    end else begin : past
      assign symbols_match[k] = re_history[8*k-1] == ref_r[k] && im_history[8*k-1] == ref_i[k];
    end
  end
  reg [7:0] warm_samples;
  wire match_sync = (&symbols_match) && warm_samples == 248;
  reg [2:0] hits, first_phase;
  // Collect the consecutive passing sample phases and use their midpoint.
  // At most eight candidates are examined before the first control symbol.



  // While decoding a body, a new sync may replace a truncated candidate.
  // Also require eight alternating differential preamble symbols (indices
  // 10..17 of 20, preceding the 32-symbol sync) at the very same phase.
  wire [7:0] preamble_match;
  for (k = 34; k <= 41; k = k + 1) begin : preamble_symbol
    assign preamble_match[k-34] = !re_history[8*k-1] && im_history[8*k-1] == (k % 2 == 0);
  end
  wire passing_phase = search_enable && match_sync && (!require_preamble || (&preamble_match));
  wire take_sync = hits != 0 && (!passing_phase || hits == 7);

  assign claim = !clear && diff_valid && take_sync;
  wire [2:0] mid_offset = (hits == 7 && passing_phase) ? 3'd4 : {1'b0, hits[2:1]};
  assign center_phase = first_phase + mid_offset;
  assign claim_idx = candidate_start + mid_offset;
  always @(posedge clk) begin
    if (clear) begin
      hits <= 0;
      warm_samples <= 0;
    end else if (diff_valid) begin
      if (warm_samples != 248) warm_samples <= warm_samples + 1'b1;
      if (take_sync) hits <= 0;
      else if (passing_phase) begin
        if (hits == 0) begin
          first_phase <= phase;
          candidate_start <= idx - 10'd248;
        end
        hits <= hits + 1'b1;
      end
    end
  end
endmodule
