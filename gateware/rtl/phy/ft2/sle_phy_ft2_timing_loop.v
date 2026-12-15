// SPDX-License-Identifier: AGPL-3.0-only
// Replay Gardner detector and packet-local timing loop. The owner supplies
// the decision strobes and commits integer and fractional timing together.
module sle_phy_ft2_timing_loop (
    input wire clk,
    clear,
    input wire replay_valid,
    input wire [2:0] replay_phase,
    input wire signed [15:0] replay_i,
    replay_q,
    input wire raw_input,
    raw_owner,
    input wire signed [2:0] raw_error,
    input wire signed [15:0] s_i,
    s_q,
    raw_i0,
    raw_q0,
    raw_i1,
    raw_q1,
    input wire diff_valid,
    symbol_strobe,
    narrow_timing,
    commit,
    input wire interpolate,
    input wire [9:0] body_idx,
    output reg filtered_valid,
    output reg [2:0] filtered_phase,
    output reg timing_ready,
    output wire [1:0] phase_step,
    output reg center_valid,
    output reg signed [15:0] center_i,
    center_q,
    output reg [9:0] decision_idx
);
  reg signed [15:0] delay_i[0:7], delay_q[0:7];
  reg [2:0] product_phase;
  reg product_valid;
  // Sign-quantized complex Gardner detector on each sliding eight-sample
  // interval. A transitioning rail contributes
  // +1 when its early and midpoint signs agree, -1 when they differ.
  function signed [1:0] gardner_rail(input early_neg, mid_neg, late_neg);
    if (early_neg == late_neg) gardner_rail = 2'sd0;
    else gardner_rail = early_neg == mid_neg ? 2'sd1 : -2'sd1;
  endfunction
  reg signed [1:0] gardner_i, gardner_q;
  reg signed [2:0] filtered_error;
  integer t;
  always @(posedge clk) begin
    if (replay_valid) begin
      for (t = 7; t > 0; t = t - 1) begin
        delay_i[t] <= delay_i[t-1];
        delay_q[t] <= delay_q[t-1];
      end
      delay_i[0] <= replay_i;
      delay_q[0] <= replay_q;
      gardner_i <= gardner_rail(delay_i[7][15], delay_i[3][15], replay_i[15]);
      gardner_q <= gardner_rail(delay_q[7][15], delay_q[3][15], replay_q[15]);
      product_phase <= replay_phase;
    end
    if (product_valid) begin
      filtered_error <= gardner_i + gardner_q;
      filtered_phase <= product_phase;
    end
    if (clear) begin
      product_valid  <= 0;
      filtered_valid <= 0;
    end else begin
      product_valid  <= replay_valid;
      filtered_valid <= product_valid;
    end
  end

  wire signed [2:0] timing_error = raw_input ? raw_error : filtered_error;
  // Packet-local PI in Q15 ADC samples. Kp = 1/128 sample and Ki = 1/32768
  // sample/symbol per error unit. Limit the rate contribution to +/-1/256
  // sample/symbol. Crossing one sample shifts the integer center and leaves
  // a signed residual for interpolation. A noisy sync halves Kp and quarters
  // Ki, reducing loop bandwidth while retaining the same slew limit.
  // Interpolate the Gardner discriminator itself at the NCO phase.
  // At nominal center + 1, the last two enabled detector values are
  // the center and left neighbor. All three are from the same symbol.
  reg signed [2:0] prior_error, before_prior_error;
  reg signed [12:0] timing_rate;
  reg signed [15:0] timing_fraction;
  reg signed [16:0] timing_drift, timing_total;
  reg signed [4:0] symbol_error;
  wire signed [16:0] rounded_fraction = $signed({timing_fraction[15], timing_fraction}) + 17'sd4096;
  wire signed [3:0] quarters = rounded_fraction[16:13];
  reg timing_pending;
  wire signed [2:0] neighbor_error = quarters[3] ? before_prior_error : timing_error;
  wire signed [4:0] center_x4 = {prior_error, 2'b0};
  wire signed [4:0] neighbor_x4 = {neighbor_error, 2'b0};
  wire signed [4:0] delta_error = neighbor_error - prior_error;
  reg signed [4:0] interpolated_error;
  always @* begin
    case (quarters)
      -4'sd1, 4'sd1: interpolated_error = center_x4 + delta_error;
      -4'sd2, 4'sd2: interpolated_error = center_x4 + (delta_error <<< 1);
      -4'sd3, 4'sd3: interpolated_error = neighbor_x4 - delta_error;
      -4'sd4, 4'sd4: interpolated_error = neighbor_x4;
      default: interpolated_error = center_x4;
    endcase
  end
  always @(posedge clk) begin
    if (diff_valid) begin
      prior_error <= timing_error;
      before_prior_error <= prior_error;
    end
  end
  wire signed [12:0] err_step = {{8{interpolated_error[4]}}, interpolated_error};
  wire signed [12:0] next_rate = timing_rate + (narrow_timing ? err_step : (err_step <<< 2));
  // Round the Q19 rate to Q15 for the phase accumulator (ties round up).
  wire signed [12:0] round_rate = timing_rate + 13'sd8;
  assign phase_step = timing_total[16:15];
  always @(posedge clk) begin
    if (clear) begin
      timing_rate <= 0;
      timing_fraction <= 0;
      timing_total <= 0;
      timing_pending <= 0;
      timing_ready <= 0;
    end else begin
      timing_pending <= symbol_strobe;
      if (symbol_strobe) begin
        if (next_rate > 13'sd2048) timing_rate <= 13'sd2048;
        else if (next_rate < -13'sd2048) timing_rate <= -13'sd2048;
        else timing_rate <= next_rate;
        timing_drift <= $signed(
            {timing_fraction[15], timing_fraction}
        ) + $signed(
            {{8{round_rate[12]}}, round_rate[12:4]}
        );
        symbol_error <= interpolated_error;
      end
      if (timing_pending) begin
        timing_ready <= 1;
        if (narrow_timing)
          timing_total <= timing_drift + $signed({{7{symbol_error[4]}}, symbol_error, 5'b0});
        else timing_total <= timing_drift + $signed({{6{symbol_error[4]}}, symbol_error, 6'b0});
      end
      if (commit) begin
        timing_ready <= 0;
        timing_fraction <= {timing_total[16], timing_total[14:0]};
      end
    end
  end
  // Use the filtered sample on either side of the NCO center. One input
  // sample of lookahead allows symmetric, quarter-sample linear interpolation.
  wire signed [15:0] current_i = raw_owner ? s_i : replay_i;
  wire signed [15:0] current_q = raw_owner ? s_q : replay_q;
  wire signed [15:0] prior_i = raw_owner ? raw_i0 : delay_i[0];
  wire signed [15:0] prior_q = raw_owner ? raw_q0 : delay_q[0];
  wire signed [15:0] before_i = raw_owner ? raw_i1 : delay_i[1];
  wire signed [15:0] before_q = raw_owner ? raw_q1 : delay_q[1];
  wire signed [15:0] neighbor_i = quarters[3] ? before_i : current_i;
  wire signed [15:0] neighbor_q = quarters[3] ? before_q : current_q;
  reg slope_valid;
  reg signed [16:0] slope_i, slope_q;
  reg signed [15:0] origin_i, origin_q;
  reg signed [3:0] weight;
  // For +/-3 quarters, start at the selected neighbor and return one quarter.
  function signed [15:0] apply_weight(input signed [15:0] origin, input signed [16:0] slope,
                                      input signed [3:0] k);
    case (k)
      -4'sd1, 4'sd1: apply_weight = origin + (slope >>> 2);
      -4'sd2, 4'sd2: apply_weight = origin + (slope >>> 1);
      -4'sd3, 4'sd3: apply_weight = origin - (slope >>> 2);
      default: apply_weight = origin;
    endcase
  endfunction
  // Each packet decision is at least seven input samples from the next.
  // Hold the nearest physical input label through its shorter arithmetic pipeline.
  always @(posedge clk) begin
    if (clear) begin
      slope_valid  <= 0;
      center_valid <= 0;
    end else begin
      slope_valid  <= interpolate;
      center_valid <= slope_valid;
      if (interpolate) begin
        slope_i  <= $signed(neighbor_i) - $signed(prior_i);
        slope_q  <= $signed(neighbor_q) - $signed(prior_q);
        origin_i <= (quarters >= 3 || quarters <= -3) ? neighbor_i : prior_i;
        origin_q <= (quarters >= 3 || quarters <= -3) ? neighbor_q : prior_q;
        weight   <= quarters;
        if (quarters >= 2) decision_idx <= body_idx;
        else if (quarters < -2) decision_idx <= body_idx - 10'd2;
        else decision_idx <= body_idx - 10'd1;
      end
      if (slope_valid) begin
        center_i <= apply_weight(origin_i, slope_i, weight);
        center_q <= apply_weight(origin_q, slope_q, weight);
      end
    end
  end
endmodule
