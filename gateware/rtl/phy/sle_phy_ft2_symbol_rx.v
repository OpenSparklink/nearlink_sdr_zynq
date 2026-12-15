// SPDX-License-Identifier: AGPL-3.0-only
module sle_phy_ft2_symbol_rx #(
    parameter integer DATA_BITS = 11,
    parameter integer PILOT_INTERVAL = 16,
    parameter integer LLR_SHIFT = 6
) (
    input wire clk,
    rst,
    enable,
    cancel,
    s_valid,
    input wire signed [15:0] s_i,
    s_q,
    input wire [63:0] s_sample,
    input wire [63:0] sync_word,
    input wire [DATA_BITS-1:0] last_data_pos,
    input wire [1:0] rate,
    input wire half_sample,
    input wire pilot4,
    input wire no_data_pilot,
    output reg [63:0] sync_sample,
    last_sample,
    output reg active,
    frame_start,
    llr_valid,
    llr_payload,
    llr_first,
    llr_last,
    output reg signed [7:0] llr
);

  function [1:0] quarter_turn(input first_bit, input second_bit);
    case ({
      first_bit, second_bit
    })
      2'b00: quarter_turn = 0;
      2'b01: quarter_turn = 1;
      2'b10: quarter_turn = 3;
      2'b11: quarter_turn = 2;
    endcase
  endfunction

  function [2:0] sync_angle(input [63:0] word, input integer k);
    sync_angle = {quarter_turn(word[2*k], word[2*k+1]), 1'b0} + (k % 2 == 0);
  endfunction
  reg [30:0] ref_r, ref_i;
  genvar k;
  for (k = 0; k < 31; k = k + 1) begin : diff_ref
    wire [2:0] angle = sync_angle(sync_word, 31 - k) - sync_angle(sync_word, 30 - k);
    always @(posedge clk) begin
      ref_r[k] <= angle == 3 || angle == 5;
      ref_i[k] <= angle == 5 || angle == 7;
    end
  end

  reg [63:0] latest_sample;
  reg latest_half;
  reg  [ 9:0] latest_idx;
  wire [ 9:0] in_idx = latest_idx + 10'd1;
  always @(posedge clk) begin
    if (s_valid) begin
      latest_sample <= s_sample;
      latest_half   <= half_sample;
    end
    if (rst) latest_idx <= 0;
    else if (s_valid) latest_idx <= in_idx;
  end

  reg raw_owner;
  reg odd_symbol, payload;
  wire raw_claim, coherent_claim;
  wire take_sync = raw_claim || coherent_claim;
  wire search_enable = !active || payload;
  wire clear = rst || cancel || !enable;
  wire [9:0] raw_idx, acquired_idx, replay_idx;
  wire [2:0] raw_center_phase, raw_input_phase;
  wire signed [15:0] raw_i0, raw_q0, raw_i1, raw_q1, raw_i8, raw_q8;
  wire signed [2:0] raw_error;
  wire raw_diff_valid;
  wire [2:0] raw_phase;
  sle_phy_ft2_raw_rx raw (
      .clk(clk),
      .clear(clear || (frame_start && !raw_owner)),
      .s_valid(s_valid),
      .search_enable(search_enable),
      .require_preamble(active),
      .s_i(s_i),
      .s_q(s_q),
      .in_idx(in_idx),
      .ref_r(ref_r),
      .ref_i(ref_i),
      .claim(raw_claim),
      .claim_idx(raw_idx),
      .center_phase(raw_center_phase),
      .input_phase(raw_input_phase),
      .diff_valid(raw_diff_valid),
      .phase(raw_phase),
      .timing_error(raw_error),
      .i0(raw_i0),
      .q0(raw_q0),
      .i1(raw_i1),
      .q1(raw_q1),
      .i8(raw_i8),
      .q8(raw_q8)
  );
  wire replay_valid, noisy_sync;
  wire signed [15:0] replay_i, replay_q;
  wire signed [11:0] carrier_step;
  wire [11:0] carrier_end_phase;
  wire [3:0] carrier_shift;
  sle_phy_ft2_capture acquire (
      .clk(clk),
      .clear(clear || raw_claim),
      .search_enable(search_enable),
      .require_preamble(active),
      .replay_enable(!raw_owner || coherent_claim),
      .s_valid(s_valid),
      .s_i(s_i),
      .s_q(s_q),
      .in_idx(in_idx),
      .sync_word(sync_word),
      .ref_r(ref_r),
      .ref_i(ref_i),
      .start(coherent_claim),
      .sync_tag(acquired_idx),
      .carrier_step(carrier_step),
      .carrier_end_phase(carrier_end_phase),
      .carrier_shift(carrier_shift),
      .noisy_sync(noisy_sync),
      .replay_valid(replay_valid),
      .replay_i(replay_i),
      .replay_q(replay_q),
      .replay_idx(replay_idx)
  );

  reg signed [15:0] delay_i[0:7], delay_q[0:7];
  reg [2:0] replay_phase, product_phase, filtered_phase, symbol_phase;
  reg [3:0] body_warm;
  reg product_valid, filtered_valid;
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
    if (clear || take_sync) begin
      replay_phase <= 1;
      body_warm <= 0;
      product_valid <= 0;
      filtered_valid <= 0;
    end else begin
      if (replay_valid) begin
        replay_phase <= replay_phase + 1'b1;
        if (body_warm != 15) body_warm <= body_warm + 1'b1;
      end
      product_valid  <= replay_valid;
      filtered_valid <= product_valid;
    end
  end

  wire raw_input = raw_owner || !active;
  wire diff_valid = raw_input ? raw_diff_valid : filtered_valid;
  wire [2:0] phase = raw_input ? raw_phase : filtered_phase;
  wire signed [2:0] timing_error = raw_input ? raw_error : filtered_error;
  reg narrow_timing;
  // Packet-local PI in Q15 ADC samples. Kp = 1/128 sample and Ki = 1/32768
  // sample/symbol per error unit. Limit the rate contribution to +/-1/256
  // sample/symbol. Crossing one sample shifts the integer center and leaves
  // a signed residual for interpolation. A noisy sync halves Kp and quarters
  // Ki, reducing loop bandwidth while retaining the same slew limit.
  // Interpolate the Gardner discriminator itself at the NCO phase.
  // At nominal center + 1, the last two enabled detector values are
  // the center and left neighbor. All three are from the same symbol.
  wire symbol_strobe = diff_valid && active && (raw_owner || body_warm >= 12) && phase == symbol_phase + 3'd1;
  reg signed [2:0] prior_error, before_prior_error;
  reg signed [12:0] timing_rate;
  reg signed [15:0] timing_fraction;
  reg signed [16:0] timing_drift, timing_total;
  reg signed [4:0] symbol_error;
  wire signed [16:0] rounded_fraction = $signed({timing_fraction[15], timing_fraction}) + 17'sd4096;
  wire signed [3:0] quarters = rounded_fraction[16:13];
  reg timing_pending, timing_ready;
  wire signed [2:0] neighbor_error = quarters[3] ? before_prior_error : timing_error;
  wire signed [4:0] center_x4 = {prior_error, 2'b0};
  wire signed [4:0] neighbor_x4 = {neighbor_error, 2'b0};
  wire signed [4:0] delta_error = neighbor_error - prior_error;
  reg signed  [4:0] interpolated_error;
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
  always @(posedge clk) begin
    if (clear || take_sync) begin
      timing_rate <= 0;
      timing_fraction <= 0;
      timing_total <= 0;
      timing_pending <= 0;
      timing_ready <= 0;
      if (take_sync) begin
        symbol_phase  <= raw_claim ? raw_center_phase : 0;
        narrow_timing <= !raw_claim && noisy_sync;
      end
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
      // Commit halfway between decisions so adding one to the selected phase
      // cannot strobe the immediately following input sample a second time.
      if (timing_ready && diff_valid && phase == (symbol_phase ^ 3'd4)) begin
        timing_ready <= 0;
        timing_fraction <= {timing_total[16], timing_total[14:0]};
        case (timing_total[16:15])
          2'b01:   symbol_phase <= symbol_phase + 1'b1;
          2'b10:   symbol_phase <= symbol_phase - 1'b1;
          default: ;
        endcase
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
  wire [9:0] body_idx = raw_owner ? in_idx : replay_idx;
  wire [2:0] input_phase = raw_owner ? raw_input_phase : replay_phase;
  wire interpolate = active && (raw_owner ? s_valid : replay_valid && body_warm >= 9)
                         && input_phase == symbol_phase + 3'd1;
  reg slope_valid, center_valid, first_center;
  reg signed [15:0] center_i, center_q;
  reg signed [15:0] previous_i, previous_q;
  always @(posedge clk) begin
    if (take_sync) first_center <= 1;
    else if (interpolate) begin
      first_center <= 0;
      if (first_center) begin
        previous_i <= raw_i8;
        previous_q <= raw_q8;
      end
    end else if (center_valid) begin
      previous_i <= center_i;
      previous_q <= center_q;
    end
  end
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
  reg [9:0] decision_idx;
  always @(posedge clk) begin
    if (clear || take_sync) begin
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
  reg [5:0] control_pos;
  reg [DATA_BITS-1:0] data_pos;
  reg [$clog2(PILOT_INTERVAL+1)-1:0] since_pilot;
  wire pilot = payload ? !no_data_pilot && (pilot4 ? since_pilot == 4 : since_pilot == PILOT_INTERVAL) : (control_pos == 16 || control_pos == 33);
  reg [1:0] prev_turn;
  wire [1:0] turn = prev_turn + odd_symbol;
  wire decision_valid;
  wire hard_i, hard_q;
  wire end_symbol = payload ? data_pos == last_data_pos : control_pos == 32;
  wire [9:0] target_idx = raw_claim ? raw_idx : coherent_claim ? acquired_idx : decision_idx;
  wire [9:0] sample_age = latest_idx - target_idx;
  // The correlator counts eight samples per symbol at all three rates.
  wire [10:0] twice_age = {1'b0, sample_age} + !latest_half;
  wire [10:0] raw_age = rate == 0 ? {sample_age,1'b0} :
                        rate == 2 ? {1'b0,twice_age[10:1]} : {1'b0,sample_age};
  wire [63:0] physical_sample = latest_sample - {53'd0, raw_age};
  wire signed [7:0] soft_i, soft_q;
  sle_phy_ft2_carrier #(
      .LLR_SHIFT(LLR_SHIFT)
  ) carrier (
      .clk(clk),
      .rst(rst),
      .cancel(cancel || !enable),
      .seed_valid(take_sync),
      .seed_phase(carrier_end_phase),
      .seed_step(carrier_step),
      .seed_shift(carrier_shift),
      .symbol_valid(center_valid),
      .symbol_pilot(pilot),
      .symbol_odd(odd_symbol),
      .raw_owner(raw_owner),
      .turn(turn),
      .previous_i(previous_i),
      .previous_q(previous_q),
      .hard_i(hard_i),
      .hard_q(hard_q),
      .symbol_i(center_i),
      .symbol_q(center_q),
      .soft_valid(decision_valid),
      .soft_i(soft_i),
      .soft_q(soft_q)
  );
  reg pending, pending_last;

  always @(posedge clk) begin
    frame_start <= 0;
    llr_valid <= 0;
    llr_first <= 0;
    llr_last <= 0;
    if (clear) begin
      raw_owner <= 0;
      active <= 0;
      pending <= 0;
      llr_payload <= 0;
      llr <= 0;
    end else begin
      if (pending) begin
        llr <= soft_i;
        llr_valid <= 1;
        llr_last <= pending_last;
        if (pending_last && llr_payload) active <= 0;
        pending <= 0;
      end
      if (take_sync) begin
        pending <= 0;
        llr_valid <= 0;
        llr_last <= 0;
        sync_sample <= physical_sample;
        raw_owner <= raw_claim;
        prev_turn <= quarter_turn(sync_word[62], sync_word[63]);
        active <= 1;
        frame_start <= 1;
        odd_symbol <= 0;
        payload <= 0;
        control_pos <= 0;
        data_pos <= 0;
        since_pilot <= 0;
      end else if (active && decision_valid) begin
        odd_symbol <= !odd_symbol;
        prev_turn  <= pilot ? 2'd0 : quarter_turn(hard_q, hard_i);
        if (!pilot) begin
          llr <= soft_q;
          if (end_symbol) last_sample <= physical_sample;
          llr_valid <= 1;
          llr_payload <= payload;
          llr_first <= payload ? data_pos == 0 : control_pos == 0;
          pending <= 1;
          pending_last <= end_symbol;
        end
        if (payload) begin
          if (pilot) since_pilot <= 0;
          else begin
            since_pilot <= since_pilot + 1'b1;
            data_pos <= data_pos + 1'b1;
          end
        end else if (control_pos == (no_data_pilot ? 32 : 33)) payload <= 1;
        else control_pos <= control_pos + 1'b1;
      end
    end
  end
endmodule
